// MXU, the MX column (docs/isa.md MM, docs/mx_mxu.md): streams N rows x KB blocks of weights from
// DRAM (port B, one D-byte chunk per cycle, prefetched through a FIFO) and their scale rows (port
// A, 32-byte lines), and reuses each chunk across up to MCOLS stationary rows held in ACT RAM. Each
// output is one exact integer, accumulated in its column end over the whole row:
//   c   = sum_{i in g} act[j][i] * w[i]              group g: D/8 elements, a chain of the array
//   sh  = W - dw(n, k, g) - da[j][k][g/2]            W 16 (int8x), 11 (int4x, fp4x6), 13 (nvfp4)
//   acc = sum_k sum_g (sh >= 0 ? m(n, k, g) << sh : 0) * c                 48 bits, exact
// and one fp32 epilogue per output, in E lanes the columns share (the result FIFO between them):
//   y   = (i2f(acc) * Sw[n]) * (Sa[j] * 2^-W)          then ACC / ASCALE / RMAX as before
// 4-bit weights (flags[5:4] = WF: 1 int4, 2 E2M1, 3 NVFP4): a D-byte chunk holds two blocks (the
// low half first) and is consumed in two advances. PAIR (flags[6], 4-bit, 2M <= MCOLS; "Column
// reuse"): a chunk is consumed in one advance, columns j < M take its low block 2c (ACT block
// ab+2c), columns j+M its high block 2c+1 (ACT block ab+2c+1); the two columns accumulate
// separately and their integers are added before the result FIFO (+0 for the missing block of an
// odd KB: its multipliers are 0). RSC (flags[7]): each scale row is Sw alone. UNIT: Sw 1, dw 0, m 1.
//
// The array is the systolic one (docs/mxu_systolic.md): chains of CLS = min(CL, D/8) products
// (DSP48 cascades), so that every chain end is one group. A column end (otpu_mxce, rtl/tech) takes
// the column's eight group sums, multiplies each by its B = m << sh (the shift in fabric, two
// cycles ahead), sums them down a cascade and accumulates the row in a ninth DSP. The columns are
// skewed by a cycle each; their row sums are deskewed and registered, PAIR's halves added, and the
// row (MCOLS integers, the rows' Sa * 2^-W and Sw) written to the result FIFO. The drain picks up
// to E results of the head row a cycle (fewer at a TMEM bank conflict) into the lanes: i2f48 (round
// to nearest even), the two multiplies, then the TMEM write or the read-modify-write (ACC, ASCALE)
// as before; everything after the result FIFO advances only while the TMEM grant is given.
//
// The scale reader: for every advance the issuer asks port A for the 32-byte line that holds the
// advance's block data (int8x: one byte; int4x / fp4x6: a word, PAIR two; NVFP4: eight bytes,
// PAIR sixteen; RSC: Sw), and for a row's Sw: in the same line when Sw is in the line of the row's
// first advance or of the previous row's last one, else in a request of its own (a cycle without
// a chunk). A tag per request says what the line holds; the responses fill one scale entry per
// chunk ({Sw, the low block's data}, {the high block's data}) in the scale FIFO.
//
// Replay (ROWS > MCOLS, M > MCOLS): each streamed row is consumed G = ceil(M / MCOLS) times, once
// per group of MCOLS stationary rows (ACT RAM rows g*MCOLS ..). Group 0 pops the row's chunks from
// the FIFO without freeing them, the later groups read the same FIFO entries again (head + k) and
// the last group frees them, so a weight is streamed from DRAM once for all M rows (a row must fit
// the FIFO: KB <= DEPTH). Each (row, group) is a row of the pipeline and the drain; the drain steps
// its TMEM addresses by MCOLS * ors per group.
//
// The MXU holds two commands: the issuer streams the newer one's chunks while the consumer
// finishes (and drains) the older one. The issuer yields DRAM ports to the DMA and QST
// (a_gnt/b_gnt). A row's first advance pops only once all of the row's chunks and scales are in
// the FIFOs, so a row never stalls in its middle and the array needs no clock enable.
module otpu_mxu
  import otpu_pkg::*;
  import otpu_fp::*;
#(
  parameter int D     = 32,
  parameter int MCOLS = 8,
  parameter int ROWS  = MCOLS,   // ACT RAM rows: the most stationary rows of a command
  parameter int DEPTH = 16,
  parameter int LANES = 8,       // TMEM banks (the drain's lanes write distinct banks)
  parameter int IMPL  = 2,       // the dot product: 2 systolic (the only one; CFG_UARCH reports it)
  parameter int CL    = 16,      // products per cascade chain (at most D/8)
  parameter int E     = 0,       // epilogue lanes (0: MCOLS / 2, at least 1; more than MCOLS: MCOLS)
  parameter bit P2    = 1'b0, // experimental two-root M1 feed; ISA geometry stays MCOLS4
  // P4 (needs P2): FP4 PAIR M1 as four streams on the same four columns, two products a DSP
  // (otpu_pe4: the low field slots 0 / 1, the high field slots 2 / 3), a second column end per
  // column for the high field; other commands as with P2
  parameter bit P4    = 1'b0,
  parameter bit CHASH = 1'b1, // P4's feeds 3 / 4: the slice's channel map (otpu_native_dram)
  parameter bit FIFO_URAM = 1'b0, // both synchronous weight/scale contexts; never CDC
  parameter int SID   = 0
) (
  input  logic                  clk,
  input  logic                  rst,
  input  logic                  start,       // accept: the issuer may stream it
  input  logic                  go,          // release: the consumer may use it (in order)
  input  cmd_t                  cmd,
  output logic                  rdy,
  output logic                  done,
  output logic                  computing,   // a chunk is consumed this cycle (profiling)
  // profiling: this cycle's stream state (the FIFO level; work but no chunk / chunks but no
  // consumption) and, a cycle after a command ends, its counters {deny, frz, bp, starve}
  output logic [$clog2(DEPTH):0] pf_level,
  output logic                  pf_starve,
  output logic                  pf_block,
  output logic                  pf_u,
  output logic [3:0][31:0]      pf_uv,
  // ACT RAM read
  output logic [15:0]           act_blk,
  output logic [15:0]           act_blk2,    // PAIR: the odd block, read by the rows in act_hi
  output logic [MCOLS-1:0]      act_hi,
  output logic [7:0]            act_grp,
  output logic [MCOLS-1:0]      act_ren,     // per column: its ACT RAM read register advances
  input  logic [MCOLS*D*8-1:0]  act_data,
  input  logic [MCOLS*64-1:0]   act_scale,   // per column the record {da3, da2, da1, da0, Sa}
  // DRAM port A (scale lines) and B (chunks)
  output logic                  a_req,
  output logic [31:0]           a_addr,
  input  logic                  a_gnt,
  input  logic                  a_rvalid,
  input  logic [255:0]          a_rdata,     // the aligned 32 bytes holding word a_addr
  output logic                  b_req,
  output logic [31:0]           b_addr,
  input  logic                  b_gnt,
  input  logic                  b_rvalid,
  input  logic [D*8-1:0]        b_rdata,
  // Second ordered feed, used only by P2. Same address units as A/B.
  output logic a2_req,
  output logic [31:0] a2_addr,
  input logic a2_gnt, a2_rvalid,
  input logic [255:0] a2_rdata,
  output logic b2_req,
  output logic [31:0] b2_addr,
  input logic b2_gnt, b2_rvalid,
  input logic [D*8-1:0] b2_rdata,
  // P4's third and fourth feeds (slots 2, 3; index 0, 1) on their channels' native read ports
  // ([feed][channel], otpu_mxu_stream_feed); tied off without P4
  output logic [1:0][1:0]        s34_cvalid,
  input  logic [1:0][1:0]        s34_cready,
  output logic [1:0][1:0][24:0]  s34_caddr,
  input  logic [1:0][1:0]        s34_rvalid,
  input  logic [1:0][1:0][511:0] s34_rdata,
  input  logic                   s34_write_idle,   // the accelerator's writes are out
  input  logic                   s34_aflush,       // drop the feeds' reused scale beats
  output logic [1:0]             s34_rd_idle,
  // TMEM (read port for ACC, write port)
  output logic [LANES-1:0]        t_ren,
  output logic [LANES-1:0][31:0]  t_raddr,
  input  logic [LANES-1:0][31:0]  t_rdata,
  output logic [LANES-1:0]        t_wen,
  output logic [LANES-1:0][31:0]  t_waddr,
  output logic [LANES-1:0][31:0]  t_wdata,
  input  logic                    t_gnt
);
  // Dispatcher runs after register address resolution in the slice. Unsupported flags
  // retain the original engine. No instruction, layout, quantization or ISA hash changes.
  // A P2 command is represented internally as two result slots per synchronized N step.
  // Slot 0 is [0,floor(N/2)), slot 1 [floor(N/2),N). The shorter slot is masked
  // on the final odd-N step; it issues/pops no fictitious weight or scale entry.
  wire use_p2 = P2 && MCOLS == 4 && D == 128 && cmd.w6[23:16] == 1 &&
                cmd.w4[15:0] >= 2 && cmd.w4[23:16] != 0 && !cmd.flags[2] &&
                (!cmd.flags[7] || cmd.flags[0]) &&
                (cmd.flags[5:4] == 0 || (cmd.flags[5:4] == 2 && cmd.flags[6]));
  // P4: FP4 PAIR M1 with N >= 4 as four slots of q = ceil(N/4) rows, slot e from row e * q: slots
  // 0 and 1 have q rows, 2 and 3 q or fewer (possibly none). Internally M = 4 and ors = q, so the
  // drain writes slot e's row n at out + n + e * q: the MM's own row e * q + n.
  // INT8 M1 (P2's other format) runs as four slots too, one a column, without packing: columns
  // 1 / 3 take slots 2 / 3 on the high select (D = their weight), all four ACT row 0
  wire use_p4 = P4 && use_p2 && ((cmd.flags[5:4] == 2 && cmd.flags[6]) || cmd.flags[5:4] == 0) &&
                cmd.w4[15:0] >= 4;
  wire [15:0] p4_q  = (cmd.w4[15:0] + 16'd3) >> 2;
  wire [15:0] p4_n2 = (cmd.w4[15:0] <= 16'(2 * p4_q)) ? 16'd0 :
                      (cmd.w4[15:0] - 16'(2 * p4_q) < p4_q) ? cmd.w4[15:0] - 16'(2 * p4_q) : p4_q;
  wire [15:0] p4_n3 = (cmd.w4[15:0] <= 16'(3 * p4_q)) ? 16'd0 : cmd.w4[15:0] - 16'(3 * p4_q);
  cmd_t icmd;
  logic p2_mode, p4_mode, p4i8;            // p4i8: P4 of an INT8 command (no packing)
  logic [15:0] p2_lo, p2_pi, p2_di, p4_c2, p4_c3;
  // the accelerator's own stream (P2: the shorter slot 0) present in this step; P4: always
  wire p2_present = !p2_mode || p4_mode || p2_pi < p2_lo;
  wire p4_pr2 = p2_pi < p4_c2, p4_pr3 = p2_pi < p4_c3;   // P4 slots 2 / 3 in this pop step
  always_comb begin
    icmd = cmd;
    if (use_p2) begin
      icmd.w4[15:0] = cmd.w4[15:0] - (cmd.w4[15:0] >> 1);
      icmd.w6[23:16] = 8'd2;
      icmd.w6[15:0] = cmd.w4[15:0] >> 1;
    end
    if (use_p4) begin
      icmd.w4[15:0] = p4_q;
      icmd.w6[23:16] = 8'd4;
      icmd.w6[15:0] = p4_q;
    end
  end
  initial if (P4 && (!P2 || D / 8 / ((D / 8 < CL) ? D / 8 : CL) != 1))
    $fatal(1, "otpu_mxu: P4 needs P2 and one chain a group");
  initial if (P2 && (MCOLS != 4 || D != 128))
    $fatal(1, "otpu_mxu: P2 requires D128/MCOLS4");
  // Declared ahead of their use: inside the feeds' generate blocks a name not yet declared
  // in the module is an implicit net of that block (IEEE 1800 6.10). Vivado bound .pop to an
  // undriven g_p2_feed.pop (Synth 8-3848: the P2 FIFOs never popped, board M1 wrong 13.11.2026);
  // the simulator resolved it to the module's pop, so simulation passed
  logic pop, last_k, d_pop;
  logic [1:0] p4v0, p4v1;                   // P4: slots 2 / 3 in the block at S0 / S1
  logic p2_ready;
  logic [D*8-1:0] p2_w0;
  logic [95:0] p2_sr0;
  logic [63:0] p2_sr1;
  if (P2) begin : g_p2_feed
    otpu_mxu_p2_feed #(.D(D), .DEPTH(DEPTH), .FIFO_URAM(FIFO_URAM)) feed (
      .clk, .rst, .start(start && use_p2), .cmd, .ovr(use_p4), .o_lo(p4_q), .o_nr(p4_q),
      .pop(pop && p2_mode), .ready(p2_ready), .w0(p2_w0), .sr0(p2_sr0), .sr1(p2_sr1),
      .a_req(a2_req), .a_addr(a2_addr), .a_gnt(a2_gnt), .a_rvalid(a2_rvalid), .a_rdata(a2_rdata),
      .b_req(b2_req), .b_addr(b2_addr), .b_gnt(b2_gnt), .b_rvalid(b2_rvalid), .b_rdata(b2_rdata));
  end else begin : g_no_p2
    assign a2_req = 0; assign b2_req = 0; assign a2_addr = 0; assign b2_addr = 0;
    assign p2_ready = 1; assign p2_w0 = '0; assign p2_sr0 = '0; assign p2_sr1 = '0;
  end
  // P4's feeds 3 / 4: block RAM (URAM is width-bound: 1024 bits are 15 URAMs at any depth, and
  // two more feeds a slice overflow an SLR's URAM), P4D chunks deep: a row (at most 255 chunks)
  // and its prefetch fit
  localparam int P4D = (DEPTH < 512) ? DEPTH : 512;
  logic f3_ready, f4_ready;
  logic [D*8-1:0] f3_w0, f4_w0;
  logic [95:0] f3_sr0, f4_sr0;
  logic [63:0] f3_sr1, f4_sr1;
  if (P4) begin : g_p4_feed
    for (genvar k = 0; k < 2; k++) begin : g_f
      logic rdy;
      logic [D*8-1:0] w;
      logic [95:0] r0;
      logic [63:0] r1;
      otpu_mxu_stream_feed #(.D(D), .DEPTH(P4D), .CHASH(CHASH)) feed (
        .clk, .rst, .start(start && use_p4), .cmd, .ovr(1'b1),
        .o_lo(16'((2 + k) * p4_q)), .o_nr(k == 0 ? p4_n2 : p4_n3),
        .pop(pop && p4_mode && (k == 0 ? p4_pr2 : p4_pr3)), .ready(rdy), .w0(w), .sr0(r0), .sr1(r1),
        .write_idle(s34_write_idle), .aflush(s34_aflush), .rd_idle(s34_rd_idle[k]),
        .n_cvalid(s34_cvalid[k]), .n_cready(s34_cready[k]), .n_caddr(s34_caddr[k]),
        .n_rvalid(s34_rvalid[k]), .n_rdata(s34_rdata[k]));
      if (k == 0) begin : g3
        assign f3_ready = rdy; assign f3_w0 = w; assign f3_sr0 = r0; assign f3_sr1 = r1;
      end else begin : g4
        assign f4_ready = rdy; assign f4_w0 = w; assign f4_sr0 = r0; assign f4_sr1 = r1;
      end
    end
  end else begin : g_no_p4
    assign s34_cvalid = '0; assign s34_caddr = '0; assign s34_rd_idle = '1;
    assign f3_ready = 1'b1; assign f4_ready = 1'b1;
    assign f3_w0 = '0; assign f4_w0 = '0; assign f3_sr0 = '0; assign f4_sr0 = '0;
    assign f3_sr1 = '0; assign f4_sr1 = '0;
  end
  // Drain barrier: with P2 enabled there is one accepted MM at a time. A new
  // start cannot change the roots/late PE selects while an old command drains.
  always_ff @(posedge clk)
    if (rst) begin p2_mode <= 0; p2_lo <= 0; p2_pi <= 0; p2_di <= 0; p4_mode <= 0; p4i8 <= 0; p4_c2 <= 0; p4_c3 <= 0; end
    else begin
      if (start) begin
        p2_mode <= use_p2; p2_lo <= cmd.w4[15:0] >> 1; p2_pi <= 0; p2_di <= 0;
        p4_mode <= use_p4; p4i8 <= use_p4 && cmd.flags[5:4] == 0; p4_c2 <= p4_n2; p4_c3 <= p4_n3;
      end
      if (pop && last_k) p2_pi <= p2_pi + 1'b1;
      if (d_pop) p2_di <= p2_di + 1'b1;
    end
  localparam int BW = $clog2(LANES);
  localparam int PW = $clog2(DEPTH);
  localparam int LM = 2, LA = 4;
  // epilogue lanes; NL: the drain's lanes per step
  // (a target's E holds at a smaller MCOLS too: the card's 4 is 2 at MCOLS 2)
  localparam int EL = (E > MCOLS) ? MCOLS : (E > 0) ? E : ((MCOLS >= 2) ? MCOLS / 2 : 1);
  localparam int NL = EL;
  // chains of CLS products, CPG of them per group of D/8 elements (1, or 2 above D = 128)
  localparam int CLS = (D / 8 < CL) ? D / 8 : CL;
  localparam int CPG = D / 8 / CLS;
  // S0 to the columns' row sums, deskewed (the column end's accumulator is valid CLS + 6 + j
  // edges after S0, column j deskewed by MCOLS - 1 - j)
  localparam int LROW = CLS + MCOLS + 5;
  // result FIFO rows: a row pops only while fewer than RF are between the pop and the drain, so
  // RF covers the pipeline's rows in flight (one-advance rows: one per cycle of its latency)
  localparam int RF = (LROW + 7 <= 32) ? 32 : 64;
  localparam int RFW = $clog2(RF);
  localparam int MW = $clog2(MCOLS) + 1;
  localparam int TD = 128;                  // port A requests in flight (their tags)
  localparam int TDW = $clog2(TD);
  // a lane: the pick, i2f48 (4), x Sw, x Sa'
  localparam int LLAT = 1 + 4 + 2 * LM;
  initial if (IMPL != 2) $fatal(1, "otpu_mxu: IMPL 2 (systolic) is the only dot product");
  initial if (D % 16 != 0 || (D / 8) % CLS != 0 || CPG > 2)
    $fatal(1, "otpu_mxu: D a multiple of 16, D/8 a multiple of CLS, at most two chains a group");
  initial if (EL > LANES) $fatal(1, "otpu_mxu: E %0d > LANES", EL);
  initial if (ROWS < MCOLS || ROWS > 255) $fatal(1, "otpu_mxu: MCOLS <= ROWS < 256");

  // conflict-free drain run for a row stride: LANES / gcd(ors, LANES), at most NL
  function automatic logic [MW-1:0] drain_run(input logic [15:0] ors);
    int d;
    d = 1;                                   // ors a multiple of LANES: one lane per cycle
    for (int t = BW - 1; t >= 0; t--)        // the lowest set bit t: gcd = 2^t
      if (ors[t]) d = LANES >> t;
    return MW'((d < NL) ? d : NL);
  endfunction
  localparam logic [1:0] WF_W8 = 2'd0, WF_NV = 2'd3;
`ifndef SYNTHESIS
  // a replayed row (M > MCOLS) must fit the FIFO: its chunks (4-bit: two blocks each)
  always @(posedge clk) if (!rst && start) begin
    if (int'(icmd.w6[23:16]) > ROWS) $fatal(1, "otpu_mxu: M %0d > ROWS %0d", icmd.w6[23:16], ROWS);
    if (int'(icmd.w6[23:16]) > MCOLS && ((icmd.flags[5:4] != WF_W8) ?
        (int'(icmd.w4[23:16]) + 1) / 2 : int'(icmd.w4[23:16])) > DEPTH)
      $fatal(1, "otpu_mxu: a replayed row (M > MCOLS) must fit the FIFO: KB %0d, DEPTH %0d",
             icmd.w4[23:16], DEPTH);
    // (P4: M = 4 is its four slots on two column pairs, not four PAIR rows)
    if (icmd.flags[6] && icmd.flags[5:4] != WF_W8 && 2 * int'(icmd.w6[23:16]) > MCOLS && !use_p4)
      $fatal(1, "otpu_mxu: PAIR needs 2*M <= MCOLS");
  end
`endif

  // ================================================================== issuer
  logic        i_act, i_unit, i_w4, i_pair, i_rsc;
  logic        i_ini;                       // the command's first cycle: its addresses load
  logic [1:0]  i_wf;
  logic [7:0]  i_k0;
  logic [31:0] i_left, i_rs, i_srs;
  logic [15:0] i_KB, i_k;
  logic        i_klast, i_l1;               // i_k + 1 == i_KB; i_left == 1
  logic [31:0] row_addr, chunk_addr;
  logic [31:0] srow_addr, srow_next;        // the row's scale row; the next row's
  logic [31:0] scale_addr;                  // the advance's block data in the scale row
  logic [31:0] i_soff;                      // block k0's data offset in a scale row
  logic [4:0]  i_sstep;                     // the data address step per advance
  logic        i_swd;                       // the row's Sw came with an earlier line
  logic        i_swh;                       // the row's Sw is in the line of its first advance
  logic        i_swn;                       // the next row's Sw is in the advance's line
  logic        i_sws;                       // a request for the row's Sw alone comes first
  logic [PW:0] occ;                         // chunks issued and not yet popped (<= DEPTH)
  logic [TDW:0] tg_n;                       // port A requests in flight

  // ================================================================== command queue (2)
  // PAIR: 4-bit only; a row is ceil(KB/2) advances of one chunk each. KB is 8 bits, k0 above it
  wire        cmd_pair = icmd.flags[6] && icmd.flags[5:4] != WF_W8;
  wire [7:0]  cmd_KB8 = icmd.w4[23:16];
  wire [15:0] cmd_KBa = cmd_pair ? (16'(cmd_KB8) + 16'd1) >> 1 : 16'(cmd_KB8);
  wire [31:0] cmd_total = 32'(icmd.w4[15:0]) * 32'(cmd_KBa);   // advances (chunk requests)
  // cmd_total == 0 without the multiply (a product of two factors is zero iff one is)
  wire        cmd_tz = (icmd.w4[15:0] == 16'd0) || (cmd_KB8 == 8'd0);
`ifndef SYNTHESIS
  always @(posedge clk)
    if (!rst && start && cmd_tz != (cmd_total == 0))
      $fatal(1, "otpu_mxu: cmd_tz %0d but total %0d", cmd_tz, cmd_total);
`endif
  // The two entries are the head (h) and the next command (n), not two slots and a head pointer:
  // every head field is its own flop, with no 2:1 mux on a pointer in front of the consumer and
  // the drain. Completing the head swaps them (n keeps the old head, as the idle slot did).
  typedef struct packed {
    logic [31:0]      out, total;
    logic             tz;              // total == 0 (registered: off the drain path)
    logic [15:0]      KB, KBa;         // KBa: advances per row
    logic             pair;
    logic [MCOLS-1:0] hi;              // PAIR: the columns that take the odd blocks (j >= M)
    logic [31:0]      mxo;             // RMAX output base: out + M * ors (no multiply later)
    logic [7:0]       M, ab;
    logic [MW-1:0]    run;             // drain lanes per cycle without a bank conflict
    logic             unit, acc, rmax, asc, go, rsc;
    logic [1:0]       wf;
    logic [31:0]      asa;
    logic [MCOLS-1:0][31:0] jo;        // j * ors
    logic [7:0]       G;               // groups: ceil(M / MCOLS)
    logic [MW-1:0]    Ml;              // rows of the last group
    logic [31:0]      gs;              // drain address step to the next group (MCOLS * ors)
    logic             g1;              // G == 1: a row's first group is its last
    logic [MW-1:0]    dnl;             // the last group's first drain step: its lanes (min(run,
    logic             dfl;             // Ml)) and whether it drains the group (Ml <= run)
    logic [MCOLS-1:0] cm;              // the columns its advances read (act_ren)
  } qent_t;
  qent_t       h, n;                    // the head, the next command
  qent_t       cmd_e;                   // cmd as an entry (not yet released)
  logic [1:0]  q_n;

  always_comb begin
    int g;
    cmd_e = '0;
    cmd_e.out   = icmd.w3;
    cmd_e.total = cmd_total;
    cmd_e.tz    = cmd_tz;
    cmd_e.KB    = 16'(cmd_KB8);
    cmd_e.KBa   = cmd_KBa;
    cmd_e.pair  = cmd_pair;
    for (int j = 0; j < MCOLS; j++) cmd_e.hi[j] = cmd_pair && 32'(j) >= 32'(icmd.w6[23:16]);
    cmd_e.mxo   = icmd.w3 + 32'(icmd.w6[23:16]) * 32'(icmd.w6[15:0]);
    cmd_e.M     = icmd.w6[23:16];
    cmd_e.run   = drain_run(icmd.w6[15:0]);
    cmd_e.ab    = icmd.w6[31:24];
    cmd_e.unit  = icmd.flags[0];
    cmd_e.rsc   = icmd.flags[7] && !icmd.flags[0];
    cmd_e.wf    = icmd.flags[5:4];
    cmd_e.acc   = icmd.flags[1];
    cmd_e.rmax  = icmd.flags[2];
    cmd_e.asc   = icmd.flags[3];
    cmd_e.go    = 1'b0;
    cmd_e.asa   = icmd.w2;
    for (int j = 0; j < MCOLS; j++) cmd_e.jo[j] = 32'(j) * 32'(icmd.w6[15:0]);
    g = (int'(icmd.w6[23:16]) + MCOLS - 1) / MCOLS;
    if (g < 1) g = 1;
    cmd_e.G     = 8'(g);
    cmd_e.Ml    = MW'(int'(icmd.w6[23:16]) - (g - 1) * MCOLS);
    cmd_e.gs    = 32'(MCOLS) * 32'(icmd.w6[15:0]);
    cmd_e.g1    = (g == 1);
    cmd_e.dnl   = (cmd_e.run < cmd_e.Ml) ? cmd_e.run : cmd_e.Ml;
    cmd_e.dfl   = (cmd_e.Ml <= cmd_e.run);
    // the ACT RAM columns its advances read: every column with replay (G > 1), else rows j < M
    // (PAIR: and the high rows j < 2M); the others are no output's
    for (int j = 0; j < MCOLS; j++)
      cmd_e.cm[j] = (g > 1) || 32'(j) < (cmd_pair ? 32'd2 : 32'd1) * 32'(icmd.w6[23:16]);
    if (use_p2) begin
      cmd_e.hi = (cmd_pair || use_p4) ? MCOLS'(4'b1010) : '0;
      cmd_e.cm = cmd_pair ? MCOLS'(4'b0011) : MCOLS'(4'b0001);
    end
  end

  // Two heads (docs/mxu_systolic.md): the drain's head is h, the oldest command: its results are
  // drained, its completion signalled. The pop head is h, or n once the head's chunks have all
  // popped (pn), if the pipeline treats n alike (the same PAIR and M, the per-command state read
  // after S0): the next command's rows then enter the pipeline behind the head's instead of after
  // its drain. pop_q is the pop head's entry, a register loaded with h and n (pn ? n : h), so
  // neither the pop nor the drain reads its command through a mux.
  logic        pn;
  qent_t       pop_q, pop_e;
  assign pop_e = pop_q;

  wire [31:0] c_out = h.out;
  wire        c_tz = h.tz;
  // the pop head's (c_KB .. c_wf, p_*) and the drain head's (the rest)
  wire [15:0] c_KB = pop_e.KB, c_KBa = pop_e.KBa;
  wire        c_pair = pop_e.pair;
  wire [MCOLS-1:0] c_hi = pop_e.hi;
  wire [7:0]  c_M = h.M, c_ab = pop_e.ab;
  wire [7:0]  p_M = pop_e.M, p_G = pop_e.G;
  wire        p_act = (q_n != 0) && pop_e.go;
  wire [MW-1:0] c_run = h.run;
  wire        c_unit = pop_e.unit, c_rsc = pop_e.rsc, c_acc = h.acc, c_rmax = h.rmax;
  wire        c_asc = h.asc;
  wire [1:0]  c_wf = pop_e.wf;
  wire        c_w4 = (c_wf != WF_W8);
  wire [31:0] c_asa = h.asa;
  wire        c_act = (q_n != 0) && h.go;
  wire [7:0]  c_G = h.G;
  logic [31:0] alpha [MCOLS];
  logic [1:0]  al_st;                       // ASCALE factors: 0 to load, 1 requested (in TMEM's
                                            // request register), 3 read (the words arrive), 2 loaded
  logic [7:0]  al_i, mx_i;                  // next ASCALE factor to load / RMAX value to write

  // FIFOs of chunks and of their scale entries (one per chunk; the two DRAM ports return
  // independently, in order; an issued chunk's slot is reserved, so neither FIFO can overflow)
  // block RAM: written in their own reset-free process below. The chunk FIFO is its own module
  // (kept as a hierarchy): inline, Vivado absorbed its read register into the DSP input
  // registers of the products, which left an asynchronous read.
  logic [PW-1:0]  f_head, f_tail;
  logic [PW-1:0]  s_head, s_tail;
  logic [PW:0]    f_count, s_count;
  // FIFO read addresses, kept equal to (last group ? head : head + entry k of the row) by the
  // pops: a register, so no adder sits in front of the block RAM address
  logic [PW-1:0]  f_rd, s_rd;
  // The chunk FIFO is FG block RAM column groups (whole 36-bit BRAM columns each), each with its
  // own copies of the write and read addresses (f_tl, f_rdl: f_tail's and f_rd's updates): one
  // register no longer drives every block RAM of the chunk across its span. f_tail and f_rd remain
  // for the checks.
  localparam int FW = D * 8;
  localparam int FC = (FW + 35) / 36;       // 36-bit block RAM columns
  localparam int FG = (FC < 4) ? FC : 4;
  function automatic int fg_lo(input int g);
    int c;
    c = 0;
    for (int i = 0; i < g; i++) c = c + FC / FG + ((i < FC % FG) ? 1 : 0);
    return (36 * c < FW) ? 36 * c : FW;
  endfunction
  (* keep *) logic [FG-1:0][PW-1:0] f_tl, f_rdl;

  // ================================================================== consumer control
  logic [15:0] ck;
  logic [7:0]  cg;                          // the group of the row being consumed (replay)
  logic [31:0] c_left;                      // chunks of the pop head not yet freed
  // a command accepted last cycle became the head: c_left takes its total now, from h (a flop),
  // not from cmd_total in the start cycle. It cannot pop yet (released a cycle after its start at
  // the earliest), and nothing may treat the stale c_left == 0 as drained meanwhile
  logic        cl_ld;
  logic [RFW:0] rows_live;                  // the head's rows popped (first block), not drained
  logic [RFW:0] rows_p;                     // the pop head's, while it is not the head
  assign last_k = (ck + 1 == c_KBa);
  wire last_g   = (cg + 1 == p_G);          // the row's last group: its pops free FIFO entries
  wire more     = p_act && (c_left != 0);
  // the chunk of advance ck (4-bit without PAIR: two advances a chunk) and whether the advance
  // finishes it
  wire [15:0] ckc = (c_w4 && !c_pair) ? {1'b0, ck[15:1]} : ck;
  wire cdone    = !c_w4 || c_pair || ck[0] || last_k;
  // advance ck's chunk and scale entry are in the FIFOs: the next entries (one group), or entry
  // ckc of the row (group 0 of several; the later groups find the whole row)
  wire f_av     = !p2_present || ((p_G == 8'd1) ? (f_count != 0) : (cg != 0 || 32'(f_count) > 32'(ckc)));
  wire s_av     = !p2_present || ((p_G == 8'd1) ? (s_count != 0) : (cg != 0 || 32'(s_count) > 32'(ckc)));
  // pop: one block (PAIR: one chunk) advances into the pipeline; fpop: its chunk leaves the FIFO
  // (4-bit without PAIR: after the high half, or after the row's last block; replay: in the row's
  // last group). A row's first advance pops only once all of the row's chunks and scale entries
  // are in the FIFOs (a later group finds them there), so a row never stalls in its middle: a
  // cycle without a pop is a bubble between rows
  wire [15:0] c_rch = (c_w4 && !c_pair) ? 16'((32'(c_KBa) + 1) / 2) : c_KBa;   // chunks a row
  wire row_in   = (!p2_mode || p2_ready) &&
                  (!p4_mode || ((f3_ready || !p4_pr2) && (f4_ready || !p4_pr3))) && (!p2_present || cg != 0 ||
                  (32'(f_count) >= 32'(c_rch) && (c_unit || 32'(s_count) >= 32'(c_rch))));
  assign pop    = more && f_av && (c_unit || s_av) &&
                  (ck != 0 || (row_in && (RFW+2)'(rows_live) + (RFW+2)'(rows_p) < (RFW+2)'(RF)));
  wire fpop     = pop && last_g && cdone && p2_present;
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst) begin
    if (more && ck != 0 && !pop) $fatal(1, "otpu_mxu: row stalled at advance %0d", ck);
    if (more && 32'(c_rch) > DEPTH) $fatal(1, "otpu_mxu: a row (%0d chunks) must fit the FIFO", c_rch);
  end
  always @(posedge clk) if (!rst && more) begin
    if (f_rd != (last_g ? f_head : f_head + PW'(ckc)))
      $fatal(1, "otpu_mxu: FIFO read address %0d, head %0d, k %0d", f_rd, f_head, ck);
    if (!c_unit && s_rd != (last_g ? s_head : s_head + PW'(ckc)))
      $fatal(1, "otpu_mxu: scale read address %0d, head %0d, k %0d", s_rd, s_head, ck);
  end
`endif
  // The issuer walks advances: a chunk request with every 8-bit block, every even 4-bit block (an
  // odd one's chunk is already on its way, so it needs no FIFO slot) and every PAIR chunk; a scale
  // line request with each advance (RSC: with each chunk), and the row's Sw line first when it is
  // in neither neighbour's line (i_sws: a cycle of its own, port A only).
  wire adv_b    = !i_w4 || i_pair || !i_k[0];
  wire need_b   = !i_sws && adv_b;
  wire need_a   = !i_unit && (i_sws || !i_rsc || adv_b);
  wire want_iss = i_act && (!need_b || occ < (PW+1)'(DEPTH)) && (!need_a || !tg_n[TDW]);
  wire go_iss   = want_iss && (!need_b || b_gnt) && (!need_a || a_gnt);
  // the tag of this cycle's port A request
  typedef struct packed {
    logic [1:0] wf;
    logic       pair, rsc;
    logic [4:0] doff;          // the block data's byte in the line
    logic [1:0] hv;            // the entry's halves it writes (01 low, 10 high, 11 both)
    logic       ent;           // it writes the entry (data, or RSC's Sw)
    logic       cpl;           // ... and completes it
    logic       swe;           // the entry's Sw is this line's word swo
    logic [2:0] swo;
    logic       swr;           // the next rows' Sw is this line's word sro (Sw-only: the row's)
    logic [2:0] sro;
  } atag_t;
  atag_t a_tag;
  always_comb begin
    a_tag = '0;
    a_tag.wf = i_wf; a_tag.pair = i_pair; a_tag.rsc = i_rsc;
    a_tag.doff = scale_addr[4:0];
    a_tag.swo = srow_addr[4:2];
    a_tag.sro = i_sws ? srow_addr[4:2] : srow_next[4:2];
    if (i_sws) begin
      a_tag.swr = 1'b1;
    end else if (i_rsc) begin
      a_tag.ent = 1'b1; a_tag.cpl = 1'b1; a_tag.swe = 1'b1;
    end else begin
      a_tag.ent = 1'b1;
      a_tag.hv = (i_pair || !i_w4) ? (i_pair ? 2'b11 : 2'b01) : (i_k[0] ? 2'b10 : 2'b01);
      a_tag.cpl = !i_w4 || i_pair || i_k[0] || i_klast;
      a_tag.swe = (i_k == 0) && !i_swd && i_swh;
      a_tag.swr = i_klast && !i_l1 && i_swn;
    end
  end

  assign rdy = !i_act && !i_ini && (q_n < 2) && (!P2 || q_n == 0);
  assign computing = pop;
  assign pf_level  = f_count;
  assign pf_starve = more && f_count == 0;
  assign pf_block  = more && f_count != 0 && !pop;
  assign b_req  = go_iss && need_b;
  // not gated with b_req: the address (and the slice's parity of it) does not wait for b_gnt
  assign b_addr = chunk_addr >> 2;
  assign a_req  = go_iss && need_a;
  assign a_addr = !a_req ? '0 : (i_sws || i_rsc) ? (srow_addr >> 2) : (scale_addr >> 2);
  assign act_blk = 16'(c_ab) + (c_pair ? {ck[14:0], 1'b0} : ck);
  // past an odd KB the high block is not the MM's (block ab + KB, outside its ACT range: a later
  // QACT may be writing it, and the scoreboard does not hold that one back): the high rows read
  // the even block again, which their zero multipliers (m0.o low) ignore
  assign act_blk2 = 16'(c_ab) + {ck[14:0], !(last_k && c_KB[0])};
  assign act_hi = c_hi;
  assign act_grp = cg;
`ifndef SYNTHESIS
  // co-sim statistic of the scale reads: port A line requests, and those that fetch a row's Sw
  // alone (i_sws: its Sw in neither neighbour's line). Totals in xs_a / xs_sw (otpu_slice prints
  // them at the dump: rtlsim's stats["mxu_scale"]); under +trace one line a command as its
  // issue ends, "MXS<sid> a=<requests> sw=<Sw alone>", in issue order (= the MMs' order;
  // tools/perf_qwen.py's MM table). Not a trace event: the board does not record it.
  longint unsigned xs_a, xs_sw;
  int unsigned     xc_a, xc_sw;
  bit              xs_trace;
  initial begin
    xs_a = 0; xs_sw = 0; xc_a = 0; xc_sw = 0;
    xs_trace = $test$plusargs("trace");
  end
  always @(posedge clk)
    if (rst) begin
      xc_a = 0; xc_sw = 0;
    end else if (go_iss) begin
      if (a_req) begin
        xs_a++; xc_a++;
        if (i_sws) begin xs_sw++; xc_sw++; end
      end
      if (!i_sws && i_left == 1) begin
        if (xs_trace) $display("MXS%0d a=%0d sw=%0d", SID, xc_a, xc_sw);
        xc_a = 0; xc_sw = 0;
      end
    end
`endif
  // The ACT RAM's read enables (one per column): an advance reads its block in the cycle it pops
  // (S0 takes the read register's output), and only the columns of an output row read it. A
  // column's enable is the pop head's cm, gated with the head being released (p_act: every pop
  // has it), so a command of M < MCOLS rows (decode: M = 1) reads M of the MCOLS columns, and no
  // column reads while no command is released. Both are registers (pop_q, q_n) one LUT from the
  // block RAMs' enables: pop itself is not on that path. A column that does not read holds its
  // last block, which only its own products (no output's) take.
  assign act_ren = {MCOLS{p_act}} & pop_e.cm;
`ifndef SYNTHESIS
  // every column of an output row reads its block when the advance pops: rows j < Ml of a
  // command's last group (PAIR: and its high rows j < 2M), every row of the earlier groups
  always @(posedge clk)
    if (!rst && pop)
      for (int j = 0; j < MCOLS; j++)
        if (!p2_mode && !act_ren[j] && (!last_g || 32'(j) < (c_pair ? 32'd2 : 32'd1) * 32'(pop_e.Ml)))
          $fatal(1, "otpu_mxu: column %0d of an output row does not read its ACT block (M %0d)",
                 j, p_M);
  // co-sim statistic of the ACT RAM reads (otpu_slice prints them at the dump: rtlsim's
  // stats["act_reads"]): cycles, column reads (enabled), pops, and the columns of output rows at
  // the pops, and the columns that ever read. Each column read is D bytes and an 8-byte scale
  // record.
  longint unsigned xa_cyc, xa_rd, xa_pop, xa_use;
  logic [MCOLS-1:0] xa_any;
  initial begin xa_cyc = 0; xa_rd = 0; xa_pop = 0; xa_use = 0; xa_any = '0; end
  always @(posedge clk)
    if (!rst) begin
      xa_cyc++;
      xa_rd += longint'($countones(act_ren));
      xa_any |= act_ren;
      if (pop) begin
        xa_pop++;
        for (int j = 0; j < MCOLS; j++)
          if (!last_g || 32'(j) < (c_pair ? 32'd2 : 32'd1) * 32'(pop_e.Ml)) xa_use++;
      end
    end
`endif

  // ---- the tags of the requests in flight (LUT RAM) and the responses: a response is
  // registered with its tag (R1), then written into the scale entry at s_tail (R2)
  atag_t       tgm [TD];
  logic [TDW-1:0] tg_t, tg_h;
  always_ff @(posedge clk) if (a_req) tgm[tg_t] <= a_tag;
  logic        rv1;
  logic [255:0] ln1;
  atag_t       tg1;
  always_ff @(posedge clk) begin
    rv1 <= !rst && a_rvalid;
    if (a_rvalid) begin
      ln1 <= a_rdata;
      tg1 <= tgm[tg_h];
    end
  end
  // the entry's data from the line: {Sw, the low block's}, {the high block's}
  logic [31:0] r_sw, r_swe, r_swr;          // the current rows' Sw; the line's words
  logic [95:0] r_wd0;
  logic [63:0] r_wd1;
  logic        r_we0, r_we1;
  always_comb begin
    logic [7:0]   xb;
    logic [31:0]  xw;
    logic [63:0]  x8;
    logic [127:0] x16;
    logic [63:0]  h0, h1;
    xb  = ln1[8 * tg1.doff +: 8];
    xw  = ln1[32 * tg1.doff[4:2] +: 32];
    x8  = ln1[64 * tg1.doff[4:3] +: 64];
    x16 = ln1[128 * tg1.doff[4] +: 128];
    if (tg1.rsc) begin
      h0 = '0; h1 = '0;
    end else if (tg1.wf == WF_W8) begin
      h0 = {56'd0, xb}; h1 = '0;
    end else if (tg1.wf == WF_NV) begin
      h0 = tg1.pair ? x16[63:0] : x8; h1 = tg1.pair ? x16[127:64] : x8;
    end else begin
      h0 = {32'd0, tg1.pair ? x8[31:0] : xw}; h1 = {32'd0, tg1.pair ? x8[63:32] : xw};
    end
    r_swe = ln1[32 * tg1.swo +: 32];
    r_swr = ln1[32 * tg1.sro +: 32];
    r_wd0 = {tg1.swe ? r_swe : r_sw, h0};
    r_wd1 = h1;
    r_we0 = rv1 && tg1.ent && tg1.hv != 2'b10;
    r_we1 = rv1 && tg1.ent && tg1.hv[1];
  end
  wire r_cpl = rv1 && tg1.ent && tg1.cpl;
  always_ff @(posedge clk)
    if (rv1) begin
      if (tg1.swr) r_sw <= r_swr;
      else if (tg1.swe) r_sw <= r_swe;
    end
  logic [95:0] sr0;                          // the S0 scale entry: {Sw, low block}, high block
  logic [63:0] sr1;
  otpu_ram_1r1w #(.W(96), .N(DEPTH), .STYLE(FIFO_URAM ? "ultra" : "block")) u_fs0 (
    .clk, .we(r_we0), .wa(s_tail), .wd(r_wd0), .re(1'b1), .ra(s_rd), .rd(sr0));
  otpu_ram_1r1w #(.W(64), .N(DEPTH), .STYLE(FIFO_URAM ? "ultra" : "block")) u_fs1 (
    .clk, .we(r_we1), .wa(s_tail), .wd(r_wd1), .re(1'b1), .ra(s_rd), .rd(sr1));

  // ================================================================== compute pipeline
  typedef struct packed {
    logic       v;
    logic       last;     // last block of its row (the row's group)
    logic       first;    // first block of its row (the row's group)
    logic       h;        // 4-bit: the chunk's high half
    logic       o;        // PAIR: the chunk's high block is in the row (not past an odd KB)
  } cm_t;

  cm_t                 m0;
  logic [D*8-1:0]      w0;                  // the chunk (FIFO read register)
  logic [MCOLS*D*8-1:0] a0;
  // S0's ACT RAM block and scale records are the ACT RAM's registered read
  for (genvar j = 0; j < MCOLS; j++) begin : g_p2_act
    localparam int R = j % 2;
    assign a0[j*D*8 +: D*8] = (P2 && p2_mode) ? act_data[((P4 && p4i8) ? 0 : R)*D*8 +: D*8] : act_data[j*D*8 +: D*8];
  end
  wire [MCOLS*64-1:0] as0;
  for (genvar j = 0; j < MCOLS; j++) begin : g_p2_as
    localparam int R = j % 2;
    assign as0[j*64 +: 64] = (P2 && p2_mode) ? act_scale[((P4 && p4i8) ? 0 : R)*64 +: 64] : act_scale[j*64 +: 64];
  end
  logic cu0, pr0, rs0;
  logic [1:0] wf0;
  logic [MCOLS-1:0] hi0;                    // PAIR: the columns of the high block
  logic [7:0] M0;                           // the command's M (constant while its blocks flow)
  wire  w40 = (wf0 != WF_W8);
  // 4-bit elements: nibble i of the chunk half; int4 two's complement, E2M1 as twice its value
  // ({0, 1, 2, 3, 4, 6, 8, 12}, sign in bit 3); NVFP4 elements are E2M1's
  function automatic logic [7:0] dec4(input logic [3:0] c, input logic fp);
    if (!fp) return {{4{c[3]}}, c};
    case (c)
      4'd5: return 8'd6;
      4'd6: return 8'd8;
      4'd7: return 8'd12;
      4'd8: return 8'd0;
      4'd9: return -8'sd1;
      4'd10: return -8'sd2;
      4'd11: return -8'sd3;
      4'd12: return -8'sd4;
      4'd13: return -8'sd6;
      4'd14: return -8'sd8;
      4'd15: return -8'sd12;
      default: return 8'(c);
    endcase
  endfunction
  // the weight of position i for a column that takes the high block (PAIR) or the high half
  function automatic logic [7:0] wsel(input logic [D*8-1:0] w, input int i, input logic hb,
                                      input logic [1:0] wf);
    if (wf == WF_W8) return w[i*8 +: 8];
    return dec4(w[(hb ? D*4 : 0) + 4*i +: 4], wf != 2'd1);
  endfunction

  // FIFO writes (the slot was reserved when the chunk was issued; see occ); the RAMs are
  // technology RAMs (rtl/tech)
  for (genvar g = 0; g < FG; g++) begin : g_fd
    localparam int LO = fg_lo(g);
    localparam int W = ((g == FG - 1) ? FW : fg_lo(g + 1)) - LO;
    (* keep_hierarchy = "yes" *)
    otpu_ram_1r1w #(.W(W), .N(DEPTH), .STYLE(FIFO_URAM ? "ultra" : "block")) u_fd (
      .clk, .we(b_rvalid), .wa(f_tl[g]), .wd(b_rdata[LO +: W]), .re(1'b1), .ra(f_rdl[g]),
      .rd(w0[LO +: W]));
  end
`ifndef SYNTHESIS
  // the groups' address copies are f_tail and f_rd (all reset together)
  bit fd_rst;                                         // (registers start arbitrary)
  initial fd_rst = 1'b0;
  always @(posedge clk) begin
    if (rst) fd_rst <= 1'b1;
    for (int g = 0; g < FG; g++)
      if (!rst && fd_rst && (f_tl[g] != f_tail || f_rdl[g] != f_rd))
        $fatal(1, "otpu_mxu: FIFO group %0d addresses %0d / %0d, not %0d / %0d", g, f_tl[g],
               f_rdl[g], f_tail, f_rd);
  end
`endif

  // S0: the popped chunk, its ACT RAM block and records, its scale entry
  always_ff @(posedge clk) begin
    m0 <= '0;
    if (pop) begin
      m0.v <= 1'b1;
      m0.last <= last_k;
      m0.first <= (ck == 16'd0);
      m0.h <= c_w4 && !c_pair && ck[0];
      m0.o <= c_pair && !(last_k && c_KB[0]);
    end
    cu0 <= c_unit;
    rs0 <= c_rsc;
    p4v0 <= {pop && p4_mode && p4_pr3, pop && p4_mode && p4_pr2};
    wf0 <= c_wf;
    pr0 <= c_pair;
    hi0 <= c_hi;
    M0 <= p_M;
  end

  // ---- the shifts: per block its eight groups' W - dw and m (S1), per column and group
  // B = sh >= 0 ? m << sh : 0 with sh = W - dw - da (S2), skewed to the column end
  typedef struct packed {
    logic [7:0][10:0] s;       // W - dw, signed
    logic [7:0][5:0]  m;
  } bdec_t;
  function automatic bdec_t bdec(input logic [63:0] b, input logic [1:0] wf, input logic u);
    bdec_t r;
    logic [10:0] w;
    w = (wf == WF_W8) ? 11'd16 : (wf == WF_NV) ? 11'd13 : 11'd11;
    for (int g = 0; g < 8; g++) begin
      logic [3:0] ex;
      ex = b[8*g + 3 +: 4];
      if (u) begin
        r.s[g] = w; r.m[g] = 6'd1;
      end else if (wf == WF_W8) begin
        r.s[g] = w - 11'(b[7:0]); r.m[g] = 6'd1;
      end else if (wf == WF_NV) begin
        // E4M3 s = {0, E, M}: m = E ? 8 + M : M, dw = 15 - max(E, 1): W - dw = max(E, 1) - 2
        r.m[g] = (ex != 4'd0) ? {3'b001, b[8*g +: 3]} : {3'b000, b[8*g +: 3]};
        r.s[g] = 11'((ex == 4'd0) ? 4'd1 : ex) - 11'd2;
      end else begin
        r.s[g] = w - 11'(b[7:0]); r.m[g] = b[8 + 6*(g/2) +: 6];
      end
    end
    return r;
  endfunction
  // the low block: the advance's half (4-bit without PAIR) or the entry's low block
  wire [63:0] blo0 = (w40 && !pr0 && m0.h) ? sr1 : sr0[63:0];
  bdec_t dlo1, dhi1, p2_dlo1, p2_dhi1, f3_dlo1, f3_dhi1, f4_dlo1, f4_dhi1;
  logic  vlo1, vhi1;
  logic [MCOLS-1:0][3:0][7:0] da1;
  logic [MCOLS-1:0] hi1;
  always_ff @(posedge clk) begin
    p2_dlo1 <= bdec(p2_sr0[63:0], wf0, cu0 || rs0);
    p2_dhi1 <= bdec(p2_sr1, wf0, cu0 || rs0);
    f3_dlo1 <= bdec(f3_sr0[63:0], wf0, cu0 || rs0);
    f3_dhi1 <= bdec(f3_sr1, wf0, cu0 || rs0);
    f4_dlo1 <= bdec(f4_sr0[63:0], wf0, cu0 || rs0);
    f4_dhi1 <= bdec(f4_sr1, wf0, cu0 || rs0);
    p4v1 <= p4v0;
    dlo1 <= bdec(blo0, wf0, cu0 || rs0);
    dhi1 <= bdec(sr1, wf0, cu0 || rs0);
    vlo1 <= m0.v;
    vhi1 <= m0.v && m0.o;
    for (int j = 0; j < MCOLS; j++) begin
      da1[j] <= as0[j*64 + 32 +: 32];
      hi1[j] <= hi0[j];
    end
  end
  logic [MCOLS-1:0][7:0][16:0] bm2;
  always_ff @(posedge clk)
    for (int j = 0; j < MCOLS; j++)
      for (int g = 0; g < 8; g++) begin
        logic [10:0] sh;
        logic [10:0] s;
        logic [5:0]  m;
        logic        v;
        s = hi1[j] ? dhi1.s[g] : dlo1.s[g];
        m = hi1[j] ? dhi1.m[g] : dlo1.m[g];
        if (P2 && p2_mode && j >= 2) begin
          s = hi1[j] ? p2_dhi1.s[g] : p2_dlo1.s[g];
          m = hi1[j] ? p2_dhi1.m[g] : p2_dlo1.m[g];
        end
        v = hi1[j] ? vhi1 : vlo1;
        // INT8 P4: columns 1 / 3 are slots 2 / 3 (their own scales, present or not)
        if (P4 && p4i8 && j % 2 == 1) begin
          s = (j == 1) ? f3_dlo1.s[g] : f4_dlo1.s[g];
          m = (j == 1) ? f3_dlo1.m[g] : f4_dlo1.m[g];
          v = vlo1 && ((j == 1) ? p4v1[0] : p4v1[1]);
        end
        sh = s - 11'(da1[j][g / 2]);
        bm2[j][g] <= (v && !sh[10]) ? 17'(17'(m) << sh[4:0]) : 17'd0;
      end
  // P4: the high field's B, per column from slot 2 (columns 0, 1) or 3 (2, 3); an absent slot's
  // B is 0, so its (stale) weights add nothing
  logic [MCOLS-1:0][7:0][16:0] bm2b;
  if (P4) begin : g_bm2b
    always_ff @(posedge clk)
      for (int j = 0; j < MCOLS; j++)
        for (int g = 0; g < 8; g++) begin
          logic [10:0] sh, s;
          logic [5:0]  m;
          logic        v;
          s = (j < 2) ? (hi1[j] ? f3_dhi1.s[g] : f3_dlo1.s[g]) : (hi1[j] ? f4_dhi1.s[g] : f4_dlo1.s[g]);
          m = (j < 2) ? (hi1[j] ? f3_dhi1.m[g] : f3_dlo1.m[g]) : (hi1[j] ? f4_dhi1.m[g] : f4_dlo1.m[g]);
          v = (hi1[j] ? vhi1 : vlo1) && ((j < 2) ? p4v1[0] : p4v1[1]) && !p4i8;
          sh = s - 11'(da1[j][g / 2]);
          bm2b[j][g] <= (v && !sh[10]) ? 17'(17'(m) << sh[4:0]) : 17'd0;
        end
  end else begin : g_no_bm2b
    assign bm2b = '0;
  end
  // the row's Sw (UNIT: 1) and each column's Sa * 2^-W, with every advance (the row's last
  // carries them to the result FIFO): fp_mul's flush and rounding at the bottom of the range
  wire [31:0] sw0 = cu0 ? F_ONE : sr0[95:64];
  wire [31:0] wpow = (wf0 == WF_W8) ? 32'h3780_0000 : (wf0 == WF_NV) ? 32'h3900_0000
                                                                     : 32'h3A00_0000;
  // x * 2^-k as fp_mul computes it (flushed operands and result, the canonical NaN), without a
  // multiplier: the exponent less k; a result under the normal range flushes to a signed zero,
  // except the one that rounds up to the smallest normal (exponent k, fraction all ones)
  function automatic f32_t fp_pow2m(input f32_t x, input logic [4:0] k);
    logic [8:0] e;
    if (x[30:23] == 8'd0) return {x[31], 31'd0};
    if (x[30:23] == 8'hFF) return (x[22:0] != 0) ? F_NAN : x;
    e = 9'(x[30:23]) - 9'(k);
    if (!e[8] && e != 0) return {x[31], e[7:0], x[22:0]};
    if (e == 0 && x[22:0] == 23'h7F_FFFF) return {x[31], 8'd1, 23'd0};
    return {x[31], 31'd0};
  endfunction
  wire [4:0] wk = (wf0 == WF_W8) ? 5'd16 : (wf0 == WF_NV) ? 5'd13 : 5'd11;
  logic [31:0] sw1, p2_sw1, f3_sw1, f4_sw1;
  logic [MCOLS-1:0][31:0] sap1;
  always_ff @(posedge clk) begin
    sw1 <= sw0;
    p2_sw1 <= cu0 ? F_ONE : p2_sr0[95:64];
    f3_sw1 <= cu0 ? F_ONE : f3_sr0[95:64];
    f4_sw1 <= cu0 ? F_ONE : f4_sr0[95:64];
    for (int j = 0; j < MCOLS; j++) sap1[j] <= fp_pow2m(as0[j*64 +: 32], wk);
  end
`ifndef SYNTHESIS
  always @(posedge clk)
    for (int j = 0; j < MCOLS; j++)
      if (fp_pow2m(as0[j*64 +: 32], wk) != fp_mul(as0[j*64 +: 32], wpow))
        $fatal(1, "otpu_mxu: Sa %h * 2^-%0d is not fp_mul's", as0[j*64 +: 32], wk);
`endif

  // ---- the systolic array (docs/mxu_systolic.md). The chunk is decoded once (S1), position i
  // is delayed by its chain stage k = i % CLS, and the weights then move one register hop per
  // column: column j sees them j cycles after column 0. Both streams flow: the low block (or the
  // 4-bit half of a non-PAIR advance) and PAIR's high block; each column takes one in its DSPs'
  // pre-adder (A = low, D = high, INMODE by its per-command hi0[j]). Column j's activation byte i
  // is delayed k + j (shift registers) into the DSP's B register. Along D: chains of CLS products,
  // one per DSP48 (otpu_pe: M register, P = PCIN + M); a chain's end (S0 + CLS + 2 + j, in the
  // column end's input registers) is one group's sum. Exact integers.
  logic [D-1:0][15:0] wd;                             // S1: {high block, low block / half}
  always_ff @(posedge clk)
    for (int i = 0; i < D; i++) wd[i] <= {wsel(w0, i, 1'b1, wf0), wsel(w0, i, m0.h, wf0)};
  logic [D-1:0][15:0] wc [MCOLS];                    // the streams at column j
  for (genvar i = 0; i < D; i++) begin : g_wsk
    otpu_skew #(.W(16), .N(i % CLS)) u_w (.clk, .en(1'b1), .d(wd[i]), .q(wc[0][i]));
  end
  logic [D-1:0][15:0] p2_wd, p2_root;
  if (P2) begin : g_second_root
    always_ff @(posedge clk)
      for (int i = 0; i < D; i++) p2_wd[i] <=
        {wsel(p2_w0, i, 1'b1, wf0), wsel(p2_w0, i, m0.h, wf0)};
    // Keep global j skew in *all* paths. The second root reaches column 2
    // through one explicit hop plus its PE WREG, aligned with legacy column 2.
    for (genvar i = 0; i < D; i++) begin : g_w
      otpu_skew #(.W(16), .N(i % CLS + 1)) u_w (.clk, .en(1'b1), .d(p2_wd[i]), .q(p2_root[i]));
    end
  end else assign p2_root = '0;
  always_ff @(posedge clk)
    for (int j = 1; j < MCOLS; j++)
      wc[j] <= (P2 && p2_mode && j == 2) ? p2_root : wc[j-1];
  // P4: the high field's weights, slot 2 from column 0 (as the accelerator's), slot 3 from column 2
  // (as P2's second root), hopping along beside wc
  logic [D-1:0][15:0] wc2 [MCOLS];
  logic [D-1:0][15:0] f3_wd, f4_wd, f4_root;
  if (P4) begin : g_p4_root
    always_ff @(posedge clk)
      for (int i = 0; i < D; i++) begin
        f3_wd[i] <= {wsel(f3_w0, i, 1'b1, wf0), wsel(f3_w0, i, m0.h, wf0)};
        f4_wd[i] <= {wsel(f4_w0, i, 1'b1, wf0), wsel(f4_w0, i, m0.h, wf0)};
      end
    for (genvar i = 0; i < D; i++) begin : g_w
      otpu_skew #(.W(16), .N(i % CLS)) u_w3 (.clk, .en(1'b1), .d(f3_wd[i]), .q(wc2[0][i]));
      otpu_skew #(.W(16), .N(i % CLS + 1)) u_w4 (.clk, .en(1'b1), .d(f4_wd[i]), .q(f4_root[i]));
    end
    always_ff @(posedge clk)
      for (int j = 1; j < MCOLS; j++) wc2[j] <= (j == 2) ? f4_root : wc2[j-1];
  end else begin : g_no_p4_root
    always_comb for (int j = 0; j < MCOLS; j++) wc2[j] = '0;
    assign f3_wd = '0; assign f4_wd = '0; assign f4_root = '0;
  end
  logic [7:0] as_k [MCOLS][D];
  logic signed [23:0] preg [MCOLS][D];                // running sums (the DSPs' P registers;
                                                      // a chain's last: its P, unregistered)
  logic [47:0] pc [MCOLS][D];                         // their cascade outputs
  logic signed [47:0] pw48 [MCOLS][D];                // P4: the sums, all 48 bits (chain ends)
`ifndef SYNTHESIS
  bit hi_v;                                           // hi0 and the PEs' selects are loaded
  initial hi_v = 1'b0;
  always @(posedge clk) hi_v <= 1'b1;
`endif
  for (genvar j = 0; j < MCOLS; j++) begin : g_ask
    for (genvar i = 0; i < D; i++) begin : g_p
      otpu_skew #(.W(8), .N(i % CLS + j)) u_a (.clk, .en(1'b1), .d(a0[(j*D + i)*8 +: 8]),
                                             .q(as_k[j][i]));
      // columns past the first register their weights in the DSP (WREG), from the previous
      // column's hop: a copy of wc[j]
      localparam int JW = (j == 0) ? 0 : j - 1;
      if (P4) begin : g_pe4
        otpu_pe4 #(.FIRST(i % CLS == 0), .LAST(i % CLS == CLS - 1), .WREG(j != 0)) u_pe (
          .clk, .en(1'b1), .act(as_k[j][i]), .wlo((P2 && p2_mode && j == 2) ? p2_root[i][7:0] : wc[JW][i][7:0]),
          .whi((P2 && p2_mode && j == 2) ? p2_root[i][15:8] : wc[JW][i][15:8]),
          .wlo2((j == 2) ? f4_root[i][7:0] : wc2[JW][i][7:0]),
          .whi2((j == 2) ? f4_root[i][15:8] : wc2[JW][i][15:8]),
          .sel(c_hi[j]), .pk(p4_mode && !p4i8), .d2(p4i8),
          .pcin((i % CLS == 0) ? 48'd0 : pc[j][(i % CLS == 0) ? i : i - 1]), .pcout(pc[j][i]),
          .p(preg[j][i]), .pw(pw48[j][i]));
`ifndef SYNTHESIS
`ifndef OTPU_HARD_DSP48E2
        // The generic PE exposes these registers. DSP48E2 keeps them inside the primitive.
        // the DSP's select register is hi0[j] (both are c_hi[j], loaded every cycle)
        always @(posedge clk) begin
          if (hi_v && u_pe.selr != hi0[j])
            $fatal(1, "otpu_mxu: PE %0d.%0d's select %0d is not hi0 %0d", j, i, u_pe.selr, hi0[j]);
          if (hi_v && j != 0 && {u_pe.whr, u_pe.wlr} != wc[j][i])
            $fatal(1, "otpu_mxu: PE %0d.%0d's weights are not wc", j, i);
        end
`endif
`endif
      end else begin : g_pe
        otpu_pe #(.FIRST(i % CLS == 0), .LAST(i % CLS == CLS - 1), .WREG(j != 0)) u_pe (
          .clk, .en(1'b1), .act(as_k[j][i]), .wlo((P2 && p2_mode && j == 2) ? p2_root[i][7:0] : wc[JW][i][7:0]),
          .whi((P2 && p2_mode && j == 2) ? p2_root[i][15:8] : wc[JW][i][15:8]),
          .sel(c_hi[j]),
          .pcin((i % CLS == 0) ? 48'd0 : pc[j][(i % CLS == 0) ? i : i - 1]), .pcout(pc[j][i]),
          .p(preg[j][i]));
        assign pw48[j][i] = 48'(preg[j][i]);
`ifndef SYNTHESIS
`ifndef OTPU_HARD_DSP48E2
        // The generic PE exposes these registers. DSP48E2 keeps them inside the primitive.
        // the DSP's select register is hi0[j] (both are c_hi[j], loaded every cycle)
        always @(posedge clk) begin
          if (hi_v && u_pe.selr != hi0[j])
            $fatal(1, "otpu_mxu: PE %0d.%0d's select %0d is not hi0 %0d", j, i, u_pe.selr, hi0[j]);
          if (hi_v && j != 0 && {u_pe.whr, u_pe.wlr} != wc[j][i])
            $fatal(1, "otpu_mxu: PE %0d.%0d's weights are not wc", j, i);
        end
`endif
`endif
      end

    end
  end

  // ---- column ends: group g's chain ends (CPG of them: the first on A, the second on D) with
  // their B (skewed from S2 to the column end's input registers, S0 + CLS + 2 + j), the row's
  // first block at the accumulator's OPMODE register (two cycles later), the row sum in the
  // accumulator CLS + 6 + j edges after S0, deskewed to S0 + LROW
  logic [MCOLS-1:0][47:0] acc_al, acc2_al;
  for (genvar j = 0; j < MCOLS; j++) begin : g_col_end
    logic [7:0][23:0] ca, cd;
    logic [7:0][16:0] bmd;
    logic             fst;
    logic [47:0]      acc;
    // P4: the chain end's low field sext(P[17:0]), else its 24-bit sum
    always_comb
      for (int g = 0; g < 8; g++) begin
        ca[g] = (P4 && p4_mode && !p4i8) ? 24'($signed(pw48[j][g * CPG * CLS + CLS - 1][17:0])) :
                                  preg[j][g * CPG * CLS + CLS - 1];
        cd[g] = (CPG == 2) ? preg[j][(g * CPG + 1) * CLS + CLS - 1] : 24'd0;
      end
    if (P4) begin : g_hi
      // the high field P[47:18] + P[17] (P = hi * 2^18 + lo, lo = sext(P[17:0])), its own B
      logic [7:0][23:0] ch;
      logic [7:0][16:0] bmd2;
      logic [47:0]      acc2;
      always_comb
        for (int g = 0; g < 8; g++)
          ch[g] = 24'($signed(pw48[j][g * CLS + CLS - 1][47:18]) +
                      30'(pw48[j][g * CLS + CLS - 1][17]));
      otpu_skew #(.W(8 * 17), .N(CLS - 1 + j)) u_bm2 (.clk, .en(1'b1), .d(bm2b[j]), .q(bmd2));
      otpu_mxce #(.CPG(1)) u_ce2 (.clk, .a(ch), .d('0), .bm(bmd2), .first(fst), .acc(acc2));
      otpu_skew #(.W(48), .N(MCOLS - 1 - j)) u_dsk2 (.clk, .en(1'b1), .d(acc2), .q(acc2_al[j]));
    end else begin : g_nhi
      assign acc2_al[j] = '0;
    end
    otpu_skew #(.W(8 * 17), .N(CLS - 1 + j)) u_bm (.clk, .en(1'b1), .d(bm2[j]), .q(bmd));
    otpu_skew #(.W(1), .N(CLS + 4 + j)) u_f (.clk, .en(1'b1), .d(m0.v && m0.first), .q(fst));
    otpu_mxce #(.CPG(CPG)) u_ce (.clk, .a(ca), .d(cd), .bm(bmd), .first(fst), .acc);
    otpu_skew #(.W(48), .N(MCOLS - 1 - j)) u_dsk (.clk, .en(1'b1), .d(acc), .q(acc_al[j]));
  end
  // the row's last block, PAIR and M at S0 + LROW; Sw and the Sa' from S1
  logic             tl_v, tl_pr;
  logic [7:0]       tl_M;
  logic [31:0]      tl_sw, p2_tl_sw, f3_tl_sw, f4_tl_sw;
  otpu_skew #(.W(32), .N(LROW - 1)) u_p2_ts (.clk, .en(1'b1), .d(p2_sw1), .q(p2_tl_sw));
  if (P4) begin : g_p4_ts
    otpu_skew #(.W(64), .N(LROW - 1)) u_ts34 (.clk, .en(1'b1), .d({f4_sw1, f3_sw1}),
                                             .q({f4_tl_sw, f3_tl_sw}));
  end else begin : g_no_p4_ts
    assign f3_tl_sw = '0; assign f4_tl_sw = '0;
  end
  logic [MCOLS-1:0][31:0] tl_sa;
  otpu_delay #(.W(1 + 1 + 8), .N(LROW)) u_tl (.clk, .en(1'b1), .d({m0.v && m0.last, pr0, M0}),
                                             .q({tl_v, tl_pr, tl_M}));
  otpu_skew #(.W(32 + MCOLS * 32), .N(LROW - 1)) u_ts (.clk, .en(1'b1), .d({sw1, sap1}),
                                                      .q({tl_sw, tl_sa}));
  // PAIR: row j (j < M <= MCOLS/2) adds its partner column j + M's integer; registered for the
  // result FIFO (rv: push)
  logic             rv;
  logic [MCOLS-1:0][47:0] rowi;
  logic [MCOLS-1:0][31:0] rsa;
  logic [31:0]      rsw, p2_rsw, f3_rsw, f4_rsw;
  always_ff @(posedge clk) begin
    rv <= !rst && tl_v;
    for (int j = 0; j < MCOLS; j++) begin
      logic [47:0] pb;
      pb = '0;
      for (int m = 1; m <= MCOLS / 2; m++)
        if (j < MCOLS / 2 && j + m < MCOLS && tl_M == 8'(m)) pb = acc_al[j + m];
      rowi[j] <= (tl_pr && j < MCOLS / 2) ? acc_al[j] + pb : acc_al[j];
    end
    rsa <= tl_sa;
    rsw <= tl_sw;
    p2_rsw <= p2_tl_sw;
    f3_rsw <= f3_tl_sw;
    f4_rsw <= f4_tl_sw;
    if (P2 && p2_mode) begin
      rowi[0] <= acc_al[0] + (tl_pr ? acc_al[1] : 48'd0);
      rowi[1] <= acc_al[2] + (tl_pr ? acc_al[3] : 48'd0);
      rsa[1] <= tl_sa[2];
    end
    if (P4 && p4_mode && !p4i8) begin
      rowi[2] <= acc2_al[0] + acc2_al[1];
      rowi[3] <= acc2_al[2] + acc2_al[3];
      rsa[2] <= tl_sa[0];
      rsa[3] <= tl_sa[2];
    end
    if (P4 && p4_mode && p4i8) begin           // INT8: a slot a column, no pairs
      rowi[0] <= acc_al[0];
      rowi[1] <= acc_al[2];
      rowi[2] <= acc_al[1];
      rowi[3] <= acc_al[3];
      rsa[2] <= tl_sa[1];
      rsa[3] <= tl_sa[3];
    end
  end

  // ================================================================== result FIFO
  // Rows in LUT RAM; the drain reads the head row from flip-flops. rf_q trails the head by the
  // last cycle's pop (rf_hs: the head is rf_q + rf_hs), so the rows are read at rf_q, rf_q + 1
  // and rf_q + 2 (a row written this cycle bypassed) with no grant on the address; each cycle the
  // head row and the row after it are registered (rh0, rh1) and the last pop picks the head
  // (rfh). One RAM copy per read address: a single read port each infers as LUT RAM.
  // A row: MCOLS integers, MCOLS Sa', Sw
  localparam int RW_ = MCOLS * 48 + MCOLS * 32 + 32 + (P2 ? 32 : 0) + (P4 ? 64 : 0);
  logic [RFW-1:0] rf_q, rf_t;
  logic [RFW:0]   rf_n;
  logic           rf_hs;                     // the last cycle popped a row
  wire            rf_push = rv;
  logic [RW_-1:0] rowp, rh0, rh1, rfh;
  logic [2:0][RW_-1:0] rq;                   // rows rf_q + c, as they are after this cycle
  logic [2:0][RFW-1:0] rf_qc;
  always_comb begin
    if (P4) rowp = {f4_rsw, f3_rsw, p2_rsw, rsw, rsa, rowi};
    else if (P2) rowp = {p2_rsw, rsw, rsa, rowi};
    else rowp = {rsw, rsa, rowi};
    for (int c = 0; c < 3; c++) rf_qc[c] = rf_q + RFW'(c);
  end
  // each copy has its own write enable and address (replicas of rv and rf_t): one register
  // driving the three copies' write ports was the worst slow-clock path of the MX experiment's
  // 4-column OOC (docs/mx_mxu.md section 5, +0.329 ns)
  for (genvar c = 0; c < 3; c++) begin : g_rfm
    (* ram_style = "distributed" *) logic [RW_-1:0] m [RF];
    (* keep *) logic           wv;
    (* keep *) logic [RFW-1:0] wt;
    always_ff @(posedge clk) begin
      wv <= !rst && tl_v;
      if (rst) wt <= '0;
      else if (wv) wt <= wt + 1'b1;
    end
    always_ff @(posedge clk) if (!rst && wv) m[wt] <= rowp;
    assign rq[c] = (wv && wt == rf_qc[c]) ? rowp : m[rf_qc[c]];
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && (wv != rf_push || wt != rf_t))
      $fatal(1, "otpu_mxu: result FIFO copy %0d's write is not rf_push / rf_t", c);
`endif
  end
  always_ff @(posedge clk) begin
    rh0 <= rf_hs ? rq[1] : rq[0];           // the head (rf_q + rf_hs) as it is after this cycle
    rh1 <= rf_hs ? rq[2] : rq[1];           // the row after it
  end
  assign rfh = rf_hs ? rh1 : rh0;
  wire [MCOLS-1:0][47:0] rfh_i  = rfh[0 +: MCOLS * 48];
  wire [MCOLS-1:0][31:0] rfh_sa = rfh[MCOLS * 48 +: MCOLS * 32];
  wire [31:0]            rfh_sw = rfh[MCOLS * 80 +: 32];

  wire [31:0] rfh_sw2 = P2 ? 32'(rfh >> (MCOLS * 80 + 32)) : rfh_sw;
  wire [31:0] rfh_sw3 = P4 ? 32'(rfh >> (MCOLS * 80 + 64)) : rfh_sw;
  wire [31:0] rfh_sw4 = P4 ? 32'(rfh >> (MCOLS * 80 + 96)) : rfh_sw;
  // ================================================================== drain
  // lanes this cycle: results dj .. dj+ncnt-1 of the head row, stopping at a bank conflict
  logic [31:0] drow [MCOLS];                 // replay: dad of the head row's group 0
  logic [31:0] dad [MCOLS];                  // head row's TMEM addresses: out + n + j * ors,
                                             // kept incrementally
  logic [MW-1:0] dj;
  logic [MW-1:0] ncnt;
  logic [7:0]    dg;                         // the group of the row being drained
  logic [7:0]    dg1;                        // dg + 1, kept alongside
  // The drain's step is registered, with its next value computed a cycle ahead (below, at the
  // head's entries): no compare or subtract between the head's entry and the pick. d_last: dg1
  // == c_G; ncnt = min(run, c_Mn - dj) and dln its lanes (k < ncnt); d_fin: the step drains the
  // group's last results (dj + ncnt == c_Mn). drain_go's counts are tested by registered flags
  // (rf_nz: rf_n != 0, rl_nz: rows_live != 0) for the same reason.
  logic          d_last, d_fin, rf_nz, rl_nz;
  logic [NL-1:0] dln;
  wire  [MW-1:0] c_Mn = d_last ? h.Ml : MW'(MCOLS);   // its results
  // The drain lanes' addresses, dad[dj + k], are registered (dal): set wherever dj or dad move
  logic [NL-1:0][31:0] dal;
  function automatic logic [NL-1:0][31:0] dlane_a(input logic [31:0] a [MCOLS],
                                                  input logic [MW-1:0] j);
    for (int k = 0; k < NL; k++) dlane_a[k] = (32'(j) + 32'(k) < MCOLS) ? a[MW'(j) + MW'(k)] : '0;
  endfunction
  logic [NL-1:0][47:0] dx_l;
  logic [NL-1:0][31:0] dsa_l;
  logic [NL-1:0][7:0]  dcol_l;
  // (the result FIFO's head row is the head command's while it has rows not yet drained)
  wire  drain_go = rf_nz && rl_nz && (!c_asc || al_st == 2'd2);
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst && drain_go && dg1 != dg + 8'd1) $fatal(1, "otpu_mxu: dg1 %0d, dg %0d", dg1, dg);
`endif
  // Results j and j' of a row sit ors * (j' - j) words apart: the same bank iff that is a multiple
  // of LANES. So consecutive results are conflict-free in runs of LANES / gcd(ors, LANES)
  // (capped at NL), a per-command constant: the lane count is min(run, M - dj).
  // A step of a group with `left` results still to drain: {drains them all, lanes}
  function automatic logic [MW:0] dstep(input logic [MW-1:0] left, input logic [MW-1:0] run);
    return {left <= run, (run < left) ? run : left};
  endfunction
  function automatic logic [NL-1:0] dlanes(input logic [MW-1:0] cnt);
    for (int k = 0; k < NL; k++) dlanes[k] = 32'(k) < 32'(cnt);
  endfunction
`ifndef SYNTHESIS
  // the registered step is its definition from the head's entry, dg1, dj and the counts
  always @(posedge clk) if (!rst && q_n != 0) begin
    logic [MW-1:0] mn, lf;
    mn = (dg1 == c_G) ? h.Ml : MW'(MCOLS);
    lf = mn - dj;
    if (d_last != (dg1 == c_G) || ncnt != ((c_run < lf) ? c_run : lf) || dln != dlanes(ncnt) ||
        d_fin != (MW'(dj + ncnt) == mn))
      $fatal(1, "otpu_mxu: drain step d_last %0d ncnt %0d d_fin %0d (dg1 %0d G %0d dj %0d M %0d run %0d)",
             d_last, ncnt, d_fin, dg1, c_G, dj, mn, c_run);
  end
  always @(posedge clk) if (!rst && q_n != 0 && dal != dlane_a(dad, dj))
    $fatal(1, "otpu_mxu: the drain lanes' addresses are not dad[dj + k] (dj %0d)", dj);
  always @(posedge clk) if (!rst && (rf_nz != (rf_n != 0) || rl_nz != (rows_live != 0)))
    $fatal(1, "otpu_mxu: rf_nz %0d (rf_n %0d), rl_nz %0d (rows_live %0d)", rf_nz, rf_n, rl_nz, rows_live);
`endif
  always_comb begin
    dx_l = '0; dsa_l = '0; dcol_l = '0;
    for (int k = 0; k < NL; k++)
      if (32'(dj) + 32'(k) < MCOLS) begin
        dx_l[k] = rfh_i[MW'(dj) + MW'(k)];
        dsa_l[k] = rfh_sa[MW'(dj) + MW'(k)];
        dcol_l[k] = p2_mode ? 8'd0 : 8'(dj) + 8'(k);
      end
  end
`ifndef SYNTHESIS
  // PAIR reads a block's data and its partner's in one line
  always @(posedge clk)
    if (a_req && i_pair && !i_sws && !i_rsc && scale_addr[2])
      $fatal(1, "otpu_mxu: PAIR scales must be 8-byte aligned");
  // the lane count is what a greedy pick that stops at the first bank conflict would take
  always @(posedge clk) if (drain_go) begin
    logic [LANES-1:0] used;
    int n;
    used = '0; n = 0;
    for (int k = 0; k < NL && 32'(dj) + 32'(k) < 32'(c_Mn); k++) begin
      if (used[dad[MW'(dj) + MW'(k)][BW-1:0]]) break;
      used[dad[MW'(dj) + MW'(k)][BW-1:0]] = 1'b1;
      n++;
    end
    if (n != 32'(ncnt)) $fatal(1, "otpu_mxu: drain lanes %0d, greedy pick %0d", ncnt, n);
  end
`endif
  wire drain_row_done = drain_go && d_fin;   // dj + ncnt == c_Mn
  // the next drain step's candidates, from registers (the grant only picks one): the rest of the
  // group, or (d_fin) the next group, the row's last (d_nl) or not; a new head's is its entry's
  wire [MW-1:0]    d_rest = c_Mn - dj - ncnt;
  wire             d_nl = d_last ? h.g1 : (dg1 + 8'd1 == c_G);
  wire [MW:0]      st_mid = dstep(d_rest, c_run);
  wire [MW:0]      st_grp = d_nl ? {h.dfl, h.dnl} : dstep(MW'(MCOLS), c_run);
  wire [NL-1:0]    ln_mid = dlanes(st_mid[MW-1:0]), ln_grp = dlanes(st_grp[MW-1:0]);
  assign           d_pop = t_gnt && drain_row_done;   // a row leaves the result FIFO
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst && rf_n != 0 && rfh != g_rfm[0].m[RFW'(rf_q + RFW'(rf_hs))])
    $fatal(1, "otpu_mxu: registered head row is not row %0d", rf_q + RFW'(rf_hs));
`endif

  // ---- the epilogue lanes: the pick registered (P1), i2f48, x Sw, x Sa' (otpu_mx_lane), the
  // pick's lanes, addresses and columns alongside; everything advances with the TMEM grant. The
  // lane output (lo_*) is the drain's TMEM request: a write, or ACC's read of the old values
  typedef struct packed {
    logic                   v;
    logic [NL-1:0]          m;
    logic [NL-1:0][31:0]    ad;
    logic [NL-1:0][7:0]     col;
  } lmeta_t;
  lmeta_t p1, lo;
  logic [NL-1:0][31:0] lo_ad;
  logic [NL-1:0][7:0]  lo_col;
  logic [NL-1:0][47:0] p1_x;
  logic [NL-1:0][31:0] p1_sa;
  logic [NL-1:0][31:0] p1_sw;
  f32_t                lo_y [NL];
  always_ff @(posedge clk)
    if (rst) p1 <= '0;
    else if (t_gnt) begin
      p1.v <= drain_go;
      p1.m <= drain_go ? dln : '0;
      if (P2 && p2_mode && !p4_mode && p2_di >= p2_lo)
        for (int k = 0; k < NL; k++) if (32'(dj) + k == 0) p1.m[k] <= 1'b0;
      // P4: slots 2 / 3 past their rows
      if (P4 && p4_mode)
        for (int k = 0; k < NL; k++)
          if ((32'(dj) + k == 2 && p2_di >= p4_c2) || (32'(dj) + k == 3 && p2_di >= p4_c3))
            p1.m[k] <= 1'b0;
      p1.ad <= dal;
      p1.col <= dcol_l;
    end
  always_ff @(posedge clk)
    if (t_gnt) begin
      p1_x <= dx_l; p1_sa <= dsa_l; for (int k = 0; k < NL; k++)
        p1_sw[k] <= (P2 && p2_mode && 32'(dj) + k == 1) ? rfh_sw2 :
                    (P4 && p4_mode && 32'(dj) + k == 2) ? rfh_sw3 :
                    (P4 && p4_mode && 32'(dj) + k == 3) ? rfh_sw4 : rfh_sw;
    end
  for (genvar k = 0; k < NL; k++) begin : g_lane
    otpu_mx_lane #(.LM(LM)) u_l (.clk, .en(t_gnt), .x(p1_x[k]), .sw(p1_sw[k]), .sa(p1_sa[k]),
                                 .y(lo_y[k]));
  end
  // the picks' addresses and columns in a delay line; their valid and lane bits in reset
  // registers (a run stopped in the middle of a drain leaves no write to come out after rst)
  lmeta_t lo_p;
  otpu_delay #(.W($bits(lmeta_t)), .N(LLAT - 2)) u_lm (.clk, .en(t_gnt), .d(p1), .q(lo_p));
  logic [LLAT-2:0][NL:0] lvm;
  always_ff @(posedge clk)
    if (rst) lvm <= '0;
    else if (t_gnt) begin
      lvm[0] <= {p1.v, p1.m};
      for (int s = 1; s <= LLAT - 2; s++) lvm[s] <= lvm[s-1];
    end
  always_ff @(posedge clk)
    if (t_gnt) begin
      lo_ad <= lo_p.ad;
      lo_col <= lo_p.col;
    end
  always_comb begin
    {lo.v, lo.m} = lvm[LLAT-2];
    lo.ad = lo_ad;
    lo.col = lo_col;
  end
  logic [3:0] ln_n;                          // picks in the lanes (any nonzero = busy)

  // read-modify-write pipeline for ACC: request now, read from the request register next cycle
  // (rA, TMEM's input stage), data the cycle after (r0), (old*alpha)+new, write
  typedef struct packed {
    logic                   v;
    logic [NL-1:0]          m;
    logic [NL-1:0][31:0]    ad, nv;
    logic [NL-1:0][7:0]     col;
  } rmw_t;
  rmw_t r0, rw;                               // r0: data arriving now; rw: at the write stage
  rmw_t rA;                                   // the read in the request register (t_ren)
  rmw_t rx;                                   // RMAX (no ACC): written lanes, compared next cycle
  f32_t ry [NL];
  // r1: r0 one granted cycle later, with the old values registered (xo): no path from the TMEM
  // block RAMs into the fmadd's DSP inputs in one cycle. The ASCALE factor (alr) is selected from
  // r0 as it moves into r1, so the fmadd's b operand is a flop too (no mux in front of the DSP);
  // c_asc and alpha cannot change while a valid entry sits in r0/r1 (the head changes only once
  // drained, alpha loads only before an ASCALE command drains)
  rmw_t r1;
  f32_t xo [NL], alr [NL];
  always_ff @(posedge clk)
    if (rst) r1 <= '0;
    else if (t_gnt) begin
      r1 <= r0;
      for (int k = 0; k < NL; k++) begin
        xo[k]  <= t_rdata[k];
        alr[k] <= c_asc ? alpha[r0.col[k][MW-2:0]] : F_ONE;
      end
    end
  for (genvar k = 0; k < NL; k++) begin : g_rmw
    otpu_fmadd #(.LM(LM), .LA(LA)) u_y (.clk, .en(t_gnt), .a(xo[k]), .b(alr[k]), .c(r1.nv[k]),
                                        .y(ry[k]));
  end
  otpu_delay #(.W($bits(rmw_t)), .N(LM + LA)) u_rw (.clk, .en(t_gnt), .d(r1), .q(rw));
  logic [3:0] rmw_n;                          // rows' lanes in flight (any nonzero = busy)

  // RMAX: the running max is kept as its sort key (mk = fkey(max); the max is always stored
  // ftz'd, so fkey(max) is the key it is compared by); written out through unkey.
  logic [31:0] mk [MCOLS];
  logic [MCOLS-1:0] mx_have;
  logic mx_done;
  function automatic f32_t unkey(input logic [31:0] k);
    return k[31] ? {1'b0, k[30:0]} : ~k;
  endfunction
  // rw's column hits, one-hot, computed from r1 and carried alongside u_rw (same length and
  // enable); the last stage is a reset flop, not an SRL tap. c_rmax is fixed while entries are
  // in flight (the head changes only once drained)
  logic [NL-1:0][MCOLS-1:0] rh, rh_p, rwh, rxh;
  always_comb
    for (int k = 0; k < NL; k++)
      for (int j = 0; j < MCOLS; j++) begin
        rh[k][j]  = r1.v && c_rmax && r1.m[k] && (r1.col[k][MW-2:0] == (MW-1)'(j));
        rxh[k][j] = rx.v && rx.m[k] && (rx.col[k][MW-2:0] == (MW-1)'(j));
      end
  otpu_delay #(.W(NL * MCOLS), .N(LM + LA - 1)) u_rwh (.clk, .en(t_gnt), .d(rh), .q(rh_p));
  always_ff @(posedge clk) if (rst) rwh <= '0; else if (t_gnt) rwh <= rh_p;
  // per column: the candidate key is selected by the hits alone, the compare only makes the
  // enable. At most one lane hits a column per cycle (lanes drain distinct columns) and rx / rw
  // are exclusive (rx only for !c_acc commands, rw only for c_acc ones)
  logic [MCOLS-1:0] mx_hit, mx_upd;
  logic [31:0] mx_cand [MCOLS];
  always_comb
    for (int j = 0; j < MCOLS; j++) begin
      mx_hit[j] = 1'b0; mx_upd[j] = 1'b0; mx_cand[j] = '0;
      for (int k = 0; k < NL; k++) begin
        if (rxh[k][j]) begin
          mx_hit[j] = 1'b1;
          mx_cand[j] = mx_cand[j] | fkey(rx.nv[k]);
          mx_upd[j] = mx_upd[j] | !mx_have[j] | (fkey(rx.nv[k]) > mk[j]);
        end
        if (rwh[k][j]) begin
          mx_hit[j] = 1'b1;
          mx_cand[j] = mx_cand[j] | fkey(ry[k]);
          mx_upd[j] = mx_upd[j] | !mx_have[j] | (fkey(ry[k]) > mk[j]);
        end
      end
    end
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && t_gnt)
      for (int j = 0; j < MCOLS; j++) begin
        int n;
        n = 0;
        for (int k = 0; k < NL; k++) n = n + int'(rxh[k][j]) + int'(rwh[k][j]);
        if (n > 1) $fatal(1, "otpu_mxu: several RMAX updates of column %0d in one cycle", j);
      end
`endif

  wire c_drained = c_act && !cl_ld && (pn || c_left == 0) && (rows_live == 0) && (rmw_n == 0) &&
                   (ln_n == 0) && !rA.v && !r0.v && !r1.v && !rx.v;
  // RMAX writes start a cycle after the head has drained: mx_q registers the test, so the
  // drained compares (c_left == 0, rows_live, rmw_n, ...) are off the TMEM write request and the
  // grant it feeds. The test holds while drained (nothing new enters the head until it
  // completes, which needs mx_done), and it is false in the completing cycle (mx_done), so a new
  // head never sees a stale mx_q.
  logic mx_q;
  // mx_go (mx_q && !mx_done) is a register of its own (mx_gq, r2.1): it starts the MXU's TMEM
  // write request (the RMAX lanes), which the slice's write-bank arbiter turns into the grant;
  // from mx_done through the request, the arbiter, the grant's read enables and the TMEM's
  // replay logic was r2.1's m8 163ab46d's one failing path (-0.003 ns, 14 levels)
  logic mx_gq;
  wire mx_go     = mx_gq;
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst && mx_gq != (mx_q && !mx_done))
    $fatal(1, "otpu_mxu: mx_gq %0d, mx_q %0d, mx_done %0d", mx_gq, mx_q, mx_done);
`endif
  wire c_fin     = c_drained && (!c_rmax || mx_done || c_tz);
  // the head completes (while the pop head may pop the next command's chunks)
  wire c_done    = c_fin;
  wire al_go     = c_act && c_asc && al_st == 2'd0;

  // RMAX lanes (mx_i + k < c_M), registered as the drain's; next: mx_i + LANES. Their TMEM
  // addresses h.mxo + mx_i + k are registered too (mxl, loaded from h.mxo while no RMAX write
  // runs: mx_go is never set in a head's first cycle), so no adder precedes the write request
  logic [LANES-1:0] mxm, mxm_nx;
  logic [LANES-1:0][31:0] mxl;
  always_comb for (int k = 0; k < LANES; k++) mxm_nx[k] = 32'(mx_i) + LANES + 32'(k) < 32'(c_M);
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst && q_n != 0)
    for (int k = 0; k < LANES; k++)
      if (mxm[k] != (32'(mx_i) + 32'(k) < 32'(c_M)))
        $fatal(1, "otpu_mxu: RMAX lane %0d: mxm %0d, mx_i %0d, M %0d", k, mxm[k], mx_i, c_M);
  always @(posedge clk) if (!rst && mx_go)
    for (int k = 0; k < LANES; k++)
      if (mxl[k] != h.mxo + 32'(mx_i) + 32'(k))
        $fatal(1, "otpu_mxu: RMAX lane %0d address %0h, mxo %0h, mx_i %0d", k, mxl[k], h.mxo, mx_i);
`endif

  // TMEM's input stage (release r2, docs/tmem_nocopy.md 7): the read request is a register, a
  // stage of the grant's pipeline (it advances with t_gnt), so no unit logic (the ASCALE
  // addresses' adder and compare, the drain's lane mux) precedes TMEM's lane routing, ranks and
  // block RAM pins; the word arrives a cycle later (rA, al_st 3)
  logic [LANES-1:0]       t_ren_c;
  logic [LANES-1:0][31:0] t_raddr_c;
  always_ff @(posedge clk)
    if (rst) t_ren <= '0;
    else if (t_gnt) begin t_ren <= t_ren_c; t_raddr <= t_raddr_c; end
  always_comb begin
    t_ren_c = '0; t_raddr_c = '0; t_wen = '0; t_waddr = '0; t_wdata = '0;
    if (lo.v) begin
      for (int k = 0; k < NL; k++) begin
        if (c_acc) begin
          t_ren_c[k] = lo.m[k];
          t_raddr_c[k] = lo.ad[k];
        end else begin
          t_wen[k] = lo.m[k];
          t_waddr[k] = lo.ad[k];
          t_wdata[k] = lo_y[k];
        end
      end
    end
    if (rw.v) begin
      for (int k = 0; k < NL; k++) begin
        if (rw.m[k]) begin
          t_wen[k] = 1'b1;
          t_waddr[k] = rw.ad[k];
          t_wdata[k] = ry[k];
        end
      end
    end
    // ASCALE factors and RMAX values move LANES words per cycle (consecutive words: distinct
    // banks)
    if (al_go) begin
      for (int k = 0; k < LANES; k++) begin
        if (32'(al_i) + 32'(k) < (p2_mode ? 32'd1 : 32'(c_M))) begin
          t_ren_c[k] = 1'b1;
          t_raddr_c[k] = c_asa + 32'(al_i) + 32'(k);
        end
      end
    end
    if (mx_go) begin
      for (int k = 0; k < LANES; k++) begin
        if (mxm[k]) begin
          t_wen[k] = 1'b1;
          t_waddr[k] = mxl[k];
          t_wdata[k] = unkey(mk[MW'(32'(mx_i) + 32'(k))]);
        end
      end
    end
  end

  // ---- statistics for the profiler (per completed command): cycles the stream was starved
  // (work, no chunk), backpressured (chunks, no consumption), the drain frozen by the TMEM grant,
  // the issuer denied a DRAM port. The conditions are registered (st_c) and summed a cycle
  // late, off the grant paths: a command's count is st + g, g the last cycle's pending bit (none
  // after a command's end: that cycle's conditions belong to no command).
  logic [31:0] st_starve, st_bp, st_frz, st_deny;
  logic [3:0]  st_c, st_g;                  // {deny, frz, bp, starve}
  logic        st_f;                        // the last cycle ended a command
  assign st_g = st_f ? 4'd0 : st_c;

  // the issuer's next line compares (on the next addresses, registered)
  function automatic logic same_line(input logic [31:0] a, input logic [31:0] b);
    return a[31:5] == b[31:5];
  endfunction

  always_ff @(posedge clk) begin
    done <= 1'b0;
    pf_u <= 1'b0;
    if (rst) begin
      i_act <= 1'b0; i_ini <= 1'b0;
      q_n <= '0; pn <= 1'b0; rows_p <= '0;
      occ <= '0; tg_n <= '0; tg_t <= '0; tg_h <= '0;
      f_head <= '0; f_tail <= '0; f_count <= '0; f_rd <= '0; f_tl <= '0; f_rdl <= '0;
      s_head <= '0; s_tail <= '0; s_count <= '0; s_rd <= '0;
      ck <= '0; cg <= '0; dg <= '0; dg1 <= 8'd1; c_left <= '0; cl_ld <= 1'b0; rows_live <= '0;
      rf_q <= '0; rf_hs <= 1'b0; rf_t <= '0; rf_n <= '0; rf_nz <= 1'b0; rl_nz <= 1'b0;
      dj <= '0; mx_done <= 1'b0; mx_have <= '0;
      d_last <= 1'b0; d_fin <= 1'b0; ncnt <= '0; dln <= '0; mxm <= '0;
      al_st <= 2'd0; al_i <= '0; mx_i <= '0;
      r0 <= '0; rA <= '0; rx <= '0; rmw_n <= '0; ln_n <= '0;
      st_starve <= '0; st_bp <= '0; st_frz <= '0; st_deny <= '0;
      st_c <= '0; st_f <= 1'b0; mx_q <= 1'b0; mx_gq <= 1'b0;
    end else begin
      logic [1:0] qn;
      logic [RFW:0] rn;
      logic [RFW:0] rl, rp;
      qent_t hn, nn;                            // the entries' next values (before a swap)
      qent_t hp, np;                            // the same without this cycle's accept (pop_q's:
                                                // a command accepted this cycle is not popped
                                                // before cl_ld, which reloads pop_q)
      logic pnx;
      qn = q_n;
      rn = rf_n;
      rl = rows_live;
      rp = rows_p;
      hn = h;
      nn = n;
      hp = h;
      np = n;
      pnx = pn;
      cl_ld <= 1'b0;
      if (cl_ld) c_left <= h.total;
      // ---- accept a command (the head if the queue is empty, else the next entry); the issuer
      // loads its addresses in the next cycle (i_ini)
      if (start) begin
        if (q_n == 0) begin
          hn = cmd_e;                             // becomes the head now
          cl_ld <= 1'b1;
        end else nn = cmd_e;
        qn = qn + 1;
        if (!cmd_tz) begin
          i_ini  <= 1'b1;
          i_left <= (use_p2 && !use_p4) ? 32'(cmd.w4[15:0] >> 1) * 32'(cmd_KBa) : cmd_total;
          i_KB   <= cmd_KBa;
          i_rs   <= icmd.w5;
          i_srs  <= icmd.w7;
          i_unit <= icmd.flags[0];
          i_rsc  <= icmd.flags[7] && !icmd.flags[0];
          i_wf   <= icmd.flags[5:4];
          i_w4   <= (icmd.flags[5:4] != WF_W8);
          i_pair <= cmd_pair;
          i_k0   <= icmd.w4[31:24];
          row_addr <= icmd.w1; chunk_addr <= icmd.w1;
          srow_addr <= icmd.w2;
        end
      end
      if (i_ini) begin
        logic [31:0] so, sa, sn;
        logic [4:0]  ss;
        case (i_wf)
          WF_W8: begin so = 32'd4 + 32'(i_k0); ss = 5'd1; end
          WF_NV: begin so = 32'd16 + {21'd0, i_k0, 3'd0}; ss = i_pair ? 5'd16 : 5'd8; end
          default: begin so = 32'd8 + {22'd0, i_k0, 2'd0}; ss = i_pair ? 5'd8 : 5'd4; end
        endcase
        sa = srow_addr + so;
        sn = srow_addr + i_srs;
        i_ini <= 1'b0;
        i_act <= 1'b1;
        i_k <= '0;
        i_klast <= (i_KB == 16'd1);
        i_l1 <= (i_left == 32'd1);
        i_soff <= so;
        i_sstep <= ss;
        scale_addr <= sa;
        srow_next <= sn;
        i_swd <= 1'b0;
        i_swh <= same_line(srow_addr, sa);
        i_swn <= same_line(sa, sn);
        i_sws <= !i_unit && !i_rsc && !same_line(srow_addr, sa);
      end
      // ---- release (in order): the head if not yet released, else the second entry
      if (go) begin
        if (q_n != 0 && !h.go) begin
          hn.go = 1'b1; hp.go = 1'b1;
        end else begin
          nn.go = 1'b1; np.go = 1'b1;
        end
      end
      // ---- issue: the row's Sw line alone, or one advance (a chunk and its line)
      if (go_iss) begin
        if (i_sws) begin
          i_swd <= 1'b1;
          i_sws <= 1'b0;
        end else begin
          i_left <= i_left - 1;
          i_l1 <= (i_left == 32'd2);
          if (i_left == 1) i_act <= 1'b0;
          if (i_klast) begin
            logic [31:0] sa, sn;
            sa = srow_next + i_soff;
            sn = srow_next + i_srs;
            i_k <= '0;
            i_klast <= (i_KB == 16'd1);
            row_addr <= row_addr + i_rs;
            chunk_addr <= row_addr + i_rs;
            srow_addr <= srow_next;
            srow_next <= sn;
            scale_addr <= sa;
            // the next row's Sw came with this line, or is in its first advance's, or needs a
            // request of its own
            i_swd <= a_tag.swr;
            i_swh <= same_line(srow_next, sa);
            i_swn <= same_line(sa, sn);
            i_sws <= !i_unit && !i_rsc && !a_tag.swr && !same_line(srow_next, sa);
          end else begin
            logic [31:0] sa;
            sa = scale_addr + 32'(i_sstep);
            i_k <= i_k + 1;
            i_klast <= (i_k + 16'd2 == i_KB);
            // 4-bit: two blocks per chunk (PAIR: both in one advance)
            if (!i_w4 || i_pair || i_k[0]) chunk_addr <= chunk_addr + D;
            scale_addr <= sa;
            i_swn <= same_line(sa, srow_next);
          end
        end
      end
      // ---- FIFO pushes
      if (b_rvalid) begin
        f_tail <= f_tail + 1;
        for (int g = 0; g < FG; g++) f_tl[g] <= f_tl[g] + 1;
      end
      if (a_req) tg_t <= tg_t + 1'b1;
      if (a_rvalid) tg_h <= tg_h + 1'b1;
      tg_n <= tg_n + (a_req ? 1'b1 : 1'b0) - (rv1 ? 1'b1 : 1'b0);
      if (r_cpl) s_tail <= s_tail + 1'b1;
      f_count <= f_count + (b_rvalid ? 1 : 0) - (fpop ? 1 : 0);
      occ <= occ + (b_req ? 1'b1 : 1'b0) - (fpop ? 1'b1 : 1'b0);
      s_count <= s_count + (r_cpl ? 1 : 0) - ((fpop && !c_unit) ? 1 : 0);
      // ---- pop one advance (the row's last group frees its chunk and scale entry)
      if (fpop) begin
        f_head <= f_head + 1;
        if (!c_unit) s_head <= s_head + 1;
      end
      if (pop) begin
        if (last_g) c_left <= c_left - 1;
        // the next read: the next entry, or back to the head for the row's next group
        if (last_k && !last_g) begin
          f_rd <= f_head;
          f_rdl <= {FG{f_head}};
          if (!c_unit) s_rd <= s_head;
        end else if (cdone && p2_present) begin
          f_rd <= f_rd + 1;
          for (int g = 0; g < FG; g++) f_rdl[g] <= f_rdl[g] + 1;
          if (!c_unit) s_rd <= s_rd + 1;
        end
        if (ck == 0) begin
          if (!pn) rl = rl + 1;
          else rp = rp + 1;
        end
        ck <= last_k ? '0 : ck + 1;
        if (last_k) cg <= last_g ? '0 : cg + 1;
      end
      // ---- a finished row enters the result FIFO
      if (rf_push) begin
        rf_t <= rf_t + 1;
        rn = rn + 1;
      end
      // ---- drain (holds while the TMEM grant is withheld)
      if (t_gnt) begin
        r0 <= rA;
        rA <= '0;
        rx <= '0;
        if (lo.v) begin
          if (c_acc) begin
            rA.v <= 1'b1;
            rA.m <= lo.m;
            rA.ad <= lo.ad;
            for (int k = 0; k < NL; k++) rA.nv[k] <= lo_y[k];
            rA.col <= lo.col;
          end
          if (c_rmax && !c_acc) begin
            rx.v <= 1'b1;
            rx.m <= lo.m;
            for (int k = 0; k < NL; k++) rx.nv[k] <= lo_y[k];
            rx.col <= lo.col;
          end
        end
        if (drain_go) begin
          if (drain_row_done) begin
            dj <= '0;
            if (d_last) begin                       // the next weight row, group 0
              dg <= '0; dg1 <= 8'd1;
              for (int j = 0; j < MCOLS; j++) begin
                logic [31:0] a;
                a = drow[j] + 32'd1;
                dad[j] <= a;
                drow[j] <= a;
                if (j < NL) dal[j] <= a;
              end
            end else begin                          // the next group of this row
              dg <= dg + 8'd1; dg1 <= dg1 + 8'd1;
              for (int j = 0; j < MCOLS; j++) begin
                logic [31:0] a;
                a = dad[j] + h.gs;
                dad[j] <= a;
                if (j < NL) dal[j] <= a;
              end
            end
            rn = rn - 1;
            rl = rl - 1;
          end else begin
            dj <= dj + ncnt;
            dal <= dlane_a(dad, dj + ncnt);
          end
        end
        // RMAX (rx: registered so the lane selection and the max compare are in different cycles)
        for (int j = 0; j < MCOLS; j++) begin
          if (mx_upd[j]) mk[j] <= mx_cand[j];
          if (mx_hit[j]) mx_have[j] <= 1'b1;
        end
        rmw_n <= rmw_n + ((lo.v && c_acc) ? 4'd1 : 4'd0) - (rw.v ? 4'd1 : 4'd0);
        ln_n <= ln_n + (drain_go ? 4'd1 : 4'd0) - (lo.v ? 4'd1 : 4'd0);
        if (mx_go) begin
          if (32'(mx_i) + LANES >= 32'(c_M)) mx_done <= 1'b1;
          else mx_i <= mx_i + 8'(LANES);
        end
        if (al_go) al_st <= 2'd1;
        if (al_st == 2'd1) al_st <= 2'd3;     // the read leaves the request register
        if (al_st == 2'd3) begin
          // one write per entry (a constant index): a variable-index write of several lanes makes
          // Vivado try, and crash while dissolving, a RAM for these MCOLS registers
          for (int j = 0; j < MCOLS; j++)
            if (32'(j) >= 32'(al_i) && 32'(j) < 32'(al_i) + LANES)
              alpha[j] <= t_rdata[$clog2(LANES)'(32'(j) - 32'(al_i))];
          if (32'(al_i) + LANES >= (p2_mode ? 32'd1 : 32'(c_M))) al_st <= 2'd2;
          else begin
            al_i <= al_i + 8'(LANES);
            al_st <= 2'd0;
          end
        end
      end
      rf_n <= rn;
      rf_q <= rf_q + RFW'(rf_hs);
      rf_hs <= d_pop;
      // RMAX lane addresses: they advance with mx_i while the writes run, else h.mxo + k
      for (int k = 0; k < LANES; k++)
        if (!mx_go) mxl[k] <= h.mxo + 32'(k);
        else if (t_gnt && 32'(mx_i) + LANES < 32'(c_M)) mxl[k] <= mxl[k] + 32'(LANES);
      rows_live <= rl;
      rows_p <= rp;
      // rn != 0, rl != 0 from the counts' own zero / one tests: the grant enters last
      rf_nz <= rf_push || (rf_nz && !(rf_n == 1 && d_pop));
      rl_nz <= (pop && ck == 0 && !pn) || (rl_nz && !(rows_live == 1 && d_pop));
      // the pop head moves to the next command once the head's chunks have all popped, if the
      // pipeline treats both alike (PAIR, and M under PAIR: pr0, hi0 and M0 are read late)
      if (!P2 && !pn && !cl_ld && c_left == 0 && q_n == 2'd2 && n.go && !c_done &&
          n.pair == h.pair && (!h.pair || n.M == h.M)) begin
        pnx = 1'b1;
        c_left <= n.total;
      end
      // ---- statistics
      st_c <= {want_iss && !go_iss, !t_gnt && (drain_go || lo.v || rw.v || mx_go || al_go),
               more && f_count != 0 && !pop, more && f_count == 0};
      st_f <= c_done;
      mx_q <= c_drained && c_rmax && !mx_done && !c_tz;
      // mx_q's next value and mx_done's (set by the last RMAX lanes' grant; a completing head
      // clears it, and then mx_q's next is low: it completes only with mx_done or c_tz)
      mx_gq <= c_drained && c_rmax && !mx_done && !c_tz &&
               !(t_gnt && mx_go && 32'(mx_i) + LANES >= 32'(c_M));
      st_starve <= st_starve + 32'(st_g[0]);
      st_bp <= st_bp + 32'(st_g[1]);
      st_frz <= st_frz + 32'(st_g[2]);
      st_deny <= st_deny + 32'(st_g[3]);
      // ---- the consumer's command is complete
      if (c_done) begin
        done <= 1'b1;
        qn = qn - 1;
        dg <= '0; dg1 <= 8'd1;
        if (!pn) begin                            // the pop head moves along
          ck <= '0; cg <= '0;
          // the next head's chunk count: the queued entry's, or (cl_ld) the total of a command
          // accepted this cycle, a cycle later
          c_left <= (q_n == 2'd2) ? n.total : '0;
          if (start && q_n == 2'd1) cl_ld <= 1'b1;
        end else begin                            // it already runs the next command: its rows
          rows_live <= rp;
          rl_nz <= (rp != 0);
          rows_p <= '0;
        end
        pnx = 1'b0;                               // the next command is both heads now
        dj <= '0;
        for (int j = 0; j < MCOLS; j++) begin
          logic [31:0] a;
          a = (start && q_n == 2'd1) ? icmd.w3 + 32'(j) * 32'(icmd.w6[15:0]) : n.out + n.jo[j];
          dad[j] <= a;
          drow[j] <= a;
          if (j < NL) dal[j] <= a;
        end
        mx_done <= 1'b0; mx_have <= '0;
        al_st <= 2'd0; al_i <= '0; mx_i <= '0;
        pf_u <= 1'b1;
        pf_uv <= {st_deny + 32'(st_g[3]), st_frz + 32'(st_g[2]), st_bp + 32'(st_g[1]),
                  st_starve + 32'(st_g[0])};
        st_starve <= '0; st_bp <= '0; st_frz <= '0; st_deny <= '0;
      end
      // the head's output base (set when a command becomes head)
      if (start && q_n == 0) begin
        for (int j = 0; j < MCOLS; j++) begin
          logic [31:0] a;
          a = icmd.w3 + 32'(j) * 32'(icmd.w6[15:0]);
          dad[j] <= a;
          drow[j] <= a;
          if (j < NL) dal[j] <= a;
        end
      end
      // the entries: completing the head swaps them (the next entry, or the command accepted
      // this cycle, becomes the head; the old head stays in n)
      begin
        qent_t hx, nx, hpx, npx;
        if (c_done) begin
          hx = nn; nx = hn; hpx = np; npx = hp;
        end else begin
          hx = hn; nx = nn; hpx = hp; npx = np;
        end
        h <= hx; n <= nx;
        // the drain's next step: a new head starts at its first row's group 0 (all of it if the
        // row is one group); a drain step moves on in the group, or to the next group / row
        if (c_done || (start && q_n == 0)) begin
          logic [MW:0] st;
          st = hx.g1 ? {hx.dfl, hx.dnl} : dstep(MW'(MCOLS), hx.run);
          d_last <= hx.g1;
          {d_fin, ncnt} <= st;
          dln <= dlanes(st[MW-1:0]);
          for (int k = 0; k < LANES; k++) mxm[k] <= 32'(k) < 32'(hx.M);
        end else begin
          if (t_gnt && drain_go) begin
            if (!d_fin) begin
              {d_fin, ncnt} <= st_mid;
              dln <= ln_mid;
            end else begin
              d_last <= d_nl;
              {d_fin, ncnt} <= st_grp;
              dln <= ln_grp;
            end
          end
          if (t_gnt && mx_go && 32'(mx_i) + LANES < 32'(c_M)) mxm <= mxm_nx;
        end
        // the pop head's entry, from the entries, not from the command being accepted: a
        // command that becomes the head as it is accepted gets its entry a cycle later (cl_ld;
        // the pipeline is empty then, and nothing pops before c_left loads)
        pop_q <= pnx ? npx : hpx;
      end
      pn <= pnx;
      q_n <= qn;
    end
  end
`ifndef SYNTHESIS
  // the head / next mapping relies on the rdy contract (start only with a free entry); the tags
  // in flight never exceed TD (the issuer waits), nor the scale entries the chunk slots
  always @(posedge clk) if (!rst) begin
    if (start && q_n >= 2'd2) $fatal(1, "otpu_mxu: start with %0d commands queued", q_n);
    if (start && (i_act || i_ini)) $fatal(1, "otpu_mxu: start while the issuer streams");
    if (q_n != 0 && !cl_ld && pop_q != (pn ? n : h))
      $fatal(1, "otpu_mxu: pop_q is not the pop head's entry");
    if (32'(tg_n) > TD) $fatal(1, "otpu_mxu: %0d port A requests in flight", tg_n);
    if (32'(s_count) > DEPTH) $fatal(1, "otpu_mxu: scale FIFO overflow (%0d)", s_count);
    if (rv1 && tg_n == 0) $fatal(1, "otpu_mxu: a port A response without a request");
  end
`endif

endmodule

// A shared epilogue lane (docs/mx_mxu.md 4): one result a cycle, once per output:
//   v  = i2f48(x)            round to nearest even (|x| < 2^47: normal or zero, no overflow)
//   y  = (v * sw) * sa       two otpu_fmul (sa: Sa * 2^-W, already scaled)
// Latency 4 + 2 LM: |x| | leading zeros | normalize | round | x sw (LM) | x sa (LM). Every
// register advances with en (the MXU's TMEM grant).
module otpu_mx_lane
  import otpu_fp::*;
#(parameter int LM = 2) (
  input  logic         clk,
  input  logic         en,
  input  logic [47:0]  x,
  input  f32_t         sw,
  input  f32_t         sa,
  output f32_t         y
);
  function automatic logic [5:0] lzc48(input logic [47:0] m);
    if (m[47:16] != 0) return lzc32(m[47:16]);
    return 6'd32 + 6'(lzc32({m[15:0], 16'd0}));
  endfunction
  logic        s1, z1, s2, z2, s3, z3;
  logic [47:0] g1, g2, g3;
  logic [5:0]  lz2, lz3;
  f32_t        fv;
  always_ff @(posedge clk) if (en) begin
    // L1: sign, magnitude
    s1 <= x[47];
    z1 <= (x == 0);
    g1 <= x[47] ? (~x + 48'd1) : x;
    // L2: leading zeros
    s2 <= s1; z2 <= z1; g2 <= g1;
    lz2 <= lzc48(g1);
    // L3: normalize (the leading one at bit 47)
    s3 <= s2; z3 <= z2; lz3 <= lz2;
    g3 <= g2 << lz2;
    // L4: round to 24 bits, nearest even
    begin
      logic [23:0] mm;
      logic [24:0] mr;
      logic g, st;
      logic [8:0] e;
      e = 9'd174 - 9'(lz3);                     // 127 + 47 - lz
      mm = g3[47:24];
      g = g3[23];
      st = |g3[22:0];
      mr = {1'b0, mm} + ((g && (st || mm[0])) ? 25'd1 : 25'd0);
      if (mr[24]) e = e + 9'd1;                 // mr == 2^24: its fraction bits are 0
      fv <= z3 ? F_ZERO : {s3, e[7:0], mr[22:0]};
    end
  end
  f32_t swd, sad, y1;
  otpu_delay #(.W(32), .N(4)) u_sw (.clk, .en, .d(sw), .q(swd));
  otpu_delay #(.W(32), .N(4 + LM)) u_sa (.clk, .en, .d(sa), .q(sad));
  otpu_fmul #(.LAT(LM)) u_m1 (.clk, .en, .a(fv), .b(swd), .y(y1));
  otpu_fmul #(.LAT(LM)) u_m2 (.clk, .en, .a(y1), .b(sad), .y);
endmodule

// Simple dual-port block RAM, registered read with enable (read-first: a read of the word
// written at the same edge returns the old word).
module otpu_ram_sdp #(parameter int W = 32, parameter int N = 1024) (
  input  logic                 clk,
  input  logic                 we,
  input  logic [$clog2(N)-1:0] wa,
  input  logic [W-1:0]         wd,
  input  logic                 re,
  input  logic [$clog2(N)-1:0] ra,
  output logic [W-1:0]         rd
);
  (* ram_style = "block" *) logic [W-1:0] mem [N];
  always_ff @(posedge clk) if (we) mem[wa] <= wd;
  always_ff @(posedge clk) if (re) rd <= mem[ra];
endmodule

// N-cycle delay line with an enable: no reset and no forced last flip-flop (unlike otpu_delay), so
// a long one maps to shift-register LUTs and its last stage may move into a DSP48's input register
// (the systolic MXU's operand skews)
module otpu_skew #(parameter int W = 8, parameter int N = 1) (
  input  logic         clk,
  input  logic         en,
  input  logic [W-1:0] d,
  output logic [W-1:0] q
);
  if (N == 0) begin : g_wire
    assign q = d;
  end else begin : g_regs
    logic [W-1:0] r [N];
    always_ff @(posedge clk) if (en) begin
      r[0] <= d;
      for (int k = 1; k < N; k++) r[k] <= r[k-1];
    end
    assign q = r[N-1];
  end
endmodule

// Ordered second prefetch context for P2 (FP4 PAIR or INT8). Each FIFO has
// DEPTH reserved slots; port A has 128 in-flight tags. K progression belongs
// to the common consumer, not to this independently backpressured issuer.
module otpu_mxu_p2_feed
  import otpu_pkg::*;
#(parameter int D = 128, DEPTH = 1024, parameter bit FIFO_URAM = 1'b0) (
  input logic clk, rst, start,
  input cmd_t cmd,
  // P4: the slot's first row and rows (ovr), instead of P2's [N/2, N); no rows: not started
  input logic ovr,
  input logic [15:0] o_lo, o_nr,
  input logic pop,
  output logic ready,
  output logic [D*8-1:0] w0,
  output logic [95:0] sr0,
  output logic [63:0] sr1,
  output logic a_req, output logic [31:0] a_addr,
  input logic a_gnt, a_rvalid, input logic [255:0] a_rdata,
  output logic b_req, output logic [31:0] b_addr,
  input logic b_gnt, b_rvalid, input logic [D*8-1:0] b_rdata
);
  localparam int PW = $clog2(DEPTH), TD = 128;
  logic unit_w, w4;
  logic [15:0] adv, bk, sk, sn, bn, nr;
  logic [7:0] k0;
  logic [31:0] br, ba, sa, rs, srs;
  logic b_active, s_active, sw_phase;
  logic [PW:0] f_count, s_count, b_res, s_res;
  logic [PW-1:0] ft, fh, st, sh;
  typedef struct packed { logic sw, w4; logic [4:0] off; } tag_t;
  tag_t tags[TD], tag;
  logic [6:0] th, tt;
  logic [7:0] nt;
  logic [31:0] sw;
  logic [159:0] sd, sq;
  logic scpl;
  // The old offset was bias + sk * step, evaluated on the request path.
  // Keep that value beside sk; neither the request nor the RAM latency changes.
  logic [31:0] scale_bias, scale_offset;
  wire [31:0] data_addr = sa + scale_offset;
  assign b_req = !rst && b_active && b_res < DEPTH && b_gnt;
  assign b_addr = ba >> 2;
  assign a_req = !rst && s_active && nt < TD &&
                  (sw_phase || s_res < DEPTH) && a_gnt;
  assign a_addr = (sw_phase ? sa : data_addr) >> 2;
  assign tag = tags[th];
  assign scpl = a_rvalid && !tag.sw;
  always_comb begin
    sd = '0;
    sd[95:64] = sw;
    if (tag.w4) begin
      sd[63:0] = {32'd0, a_rdata[tag.off*8 +: 32]};
      sd[159:96] = {32'd0, a_rdata[(tag.off+4)*8 +: 32]};
    end else sd[7:0] = a_rdata[tag.off*8 +: 8];
  end
  otpu_ram_1r1w #(.W(D*8), .N(DEPTH), .STYLE(FIFO_URAM ? "ultra" : "block")) u_weights (
    .clk, .we(b_rvalid && !rst), .wa(ft), .wd(b_rdata), .re(1'b1), .ra(fh), .rd(w0));
  otpu_ram_1r1w #(.W(160), .N(DEPTH), .STYLE(FIFO_URAM ? "ultra" : "block")) u_scales (
    .clk, .we(scpl && !rst), .wa(st), .wd(sd), .re(1'b1), .ra(sh), .rd(sq));
  assign sr0 = sq[95:0];
  assign sr1 = sq[159:96];
  assign ready = f_count >= adv && (unit_w || s_count >= adv);
  always_ff @(posedge clk) begin
    if (rst) begin
      b_active <= 0; s_active <= 0;
      ft <= 0; fh <= 0; st <= 0; sh <= 0;
      f_count <= 0; s_count <= 0; b_res <= 0; s_res <= 0;
      th <= 0; tt <= 0; nt <= 0;
      adv <= 0; unit_w <= 0; w4 <= 0;
    end else begin
      if (start && !(ovr && o_nr == 0)) begin
        logic [31:0] lo;
        lo = ovr ? 32'(o_lo) : 32'(cmd.w4[15:0] >> 1);
        unit_w <= cmd.flags[0]; w4 <= cmd.flags[5:4] != 0;
        adv <= cmd.flags[5:4] != 0 ? (16'(cmd.w4[23:16])+1)/2 : 16'(cmd.w4[23:16]);
        nr <= ovr ? o_nr : cmd.w4[15:0] - 16'(lo);
        k0 <= cmd.w4[31:24];
        scale_bias <= cmd.flags[5:4] != 0 ? 32'd8 + 32'(cmd.w4[31:24])*4 :
                                                        32'd4 + 32'(cmd.w4[31:24]);
        scale_offset <= cmd.flags[5:4] != 0 ? 32'd8 + 32'(cmd.w4[31:24])*4 :
                                                          32'd4 + 32'(cmd.w4[31:24]);
        rs <= cmd.w5; srs <= cmd.w7;
        br <= cmd.w1 + lo*cmd.w5; ba <= cmd.w1 + lo*cmd.w5;
        sa <= cmd.w2 + lo*cmd.w7;
        bk <= 0; sk <= 0; bn <= 0; sn <= 0;
        b_active <= 1; s_active <= !cmd.flags[0]; sw_phase <= 1;
      end
      if (b_req) begin
        if (bk + 1 == adv) begin
          bk <= 0; bn <= bn + 1;
          br <= br + rs; ba <= br + rs;
          if (bn + 1 == nr) b_active <= 0;
        end else begin bk <= bk + 1; ba <= ba + D; end
      end
      if (a_req) begin
        tags[tt] <= {sw_phase, w4, sw_phase ? sa[4:0] : data_addr[4:0]};
        tt <= tt + 1;
        if (sw_phase) sw_phase <= 0;
        else if (sk + 1 == adv) begin
          sk <= 0; scale_offset <= scale_bias;
          sn <= sn + 1; sa <= sa + srs; sw_phase <= 1;
          if (sn + 1 == nr) s_active <= 0;
        end else begin
          sk <= sk + 1;
          scale_offset <= sk == 16'hffff ? scale_bias :
                          scale_offset + (w4 ? 32'd8 : 32'd1);
        end
      end
      if (a_rvalid) begin
        th <= th + 1;
        if (tag.sw) sw <= a_rdata[tag.off*8 +: 32];
      end
      nt <= nt + 8'(a_req) - 8'(a_rvalid);
      if (b_rvalid) ft <= ft + 1;
      if (scpl) st <= st + 1;
      if (pop) begin fh <= fh + 1; if (!unit_w) sh <= sh + 1; end
      f_count <= f_count + (b_rvalid ? 1 : 0) - (pop ? 1 : 0);
      s_count <= s_count + (scpl ? 1 : 0) - ((pop && !unit_w) ? 1 : 0);
      b_res <= b_res + (b_req ? 1 : 0) - (pop ? 1 : 0);
      s_res <= s_res + ((a_req && !sw_phase) ? 1 : 0) - ((pop && !unit_w) ? 1 : 0);
    end
  end
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst) begin
    if (pop && (f_count == 0 || (!unit_w && s_count == 0))) $fatal(1, "P2 FIFO underflow");
    if (f_count > DEPTH || s_count > DEPTH || b_res > DEPTH || s_res > DEPTH || nt > TD)
      $fatal(1, "P2 FIFO overflow");
    if (start && (b_active || s_active || b_res != 0 || s_res != 0 || nt != 0))
      $fatal(1, "P2 start before feed drained");
  end
`endif
endmodule

// P4's feeds 3 / 4 straight on the channels' native read ports: otpu_mxu_p2_feed's issuer and
// consumer side (the same rows, chunks, scale entries, start / pop / ready) without the general
// otpu_native_dram frontend, whose return reorder buffer this stream does not need. The address
// map is otpu_native_dram's (CHASH: logical beat b = addr / 64 on channel (b % 2) ^ parity(b / 2),
// at channel beat b / 2). A chunk (D = 128 bytes, chunk m) is one beat on each channel at
// channel beat m: the chunk generator queues m to both channels, each issues its half on its own
// (a scale fetch on one channel delays only that channel's half); each channel issues and returns
// its reads in order, so channel c's k-th weight return is its half of chunk k: it is written
// straight into slot k of the channel's RAM.
// Chunk k is in when both channels have returned k + 1 weight beats; its low half is the beat of
// channel parity(m) (kept a slot). Scale lines (32 bytes, port A's): in order; a line in the beat
// of the previous line reuses it, any other fetches its beat (up to NA beats in flight, their
// data in a small FIFO a channel); scale fetches wait for the accelerator's writes to be out
// (write_idle) and aflush drops the reused beat, as otpu_native_dram_p2's A side.
module otpu_mxu_stream_feed
  import otpu_pkg::*;
#(parameter int D = 128, DEPTH = 512, parameter bit CHASH = 1'b1, parameter int NA = 16) (
  input logic clk, rst, start,
  input cmd_t cmd,
  input logic ovr,
  input logic [15:0] o_lo, o_nr,
  input logic pop,
  output logic ready,
  output logic [D*8-1:0] w0,
  output logic [95:0] sr0,
  output logic [63:0] sr1,
  input  logic write_idle,                   // the accelerator's writes are out (scale reads wait)
  input  logic aflush,                       // drop the reused scale beat
  output logic rd_idle,                      // no read of this feed in flight
  output logic [1:0]        n_cvalid,
  input  logic [1:0]        n_cready,
  output logic [1:0][24:0]  n_caddr,
  input  logic [1:0]        n_rvalid,
  input  logic [1:0][511:0] n_rdata
);
  initial if (D != 128) $fatal(1, "otpu_mxu_stream_feed: D 128");
  localparam int PW = $clog2(DEPTH), TD = 128, NAW = $clog2(NA);
  localparam int TQ = 2 ** $clog2(DEPTH + NA + 4);  // a channel's reads in flight (tags)
  function automatic logic chan_of(input logic [31:0] w);   // word address -> channel
    return w[4] ^ (CHASH && ^w[31:5]);
  endfunction
  // ---------------------------------------------------------------- issuer state (as p2_feed)
  logic unit_w, w4;
  logic [15:0] adv, bk, sk, sn, bn, nr;
  logic [31:0] br, ba, sa, rs, srs;
  logic b_active, s_active, sw_phase;
  logic [PW:0] s_count, b_res, s_res;
  logic [PW-1:0] st, sh;
  typedef struct packed { logic sw, w4; logic [4:0] off; } tag_t;
  tag_t tags[TD], tag;
  logic [6:0] th, tt;
  logic [7:0] nt;
  logic [31:0] sw;
  logic [159:0] sd, sq;
  logic scpl;
  logic [31:0] scale_bias, scale_offset;
  wire [31:0] data_addr = sa + scale_offset;
  // ---------------------------------------------------------------- the A (scale line) side
  // a_req / a_rvalid / a_rdata as p2_feed's port A: the line holding word a_addr, in order
  logic a_req, a_take, a_rvalid;
  logic [31:0] a_addr;
  logic [255:0] a_rdata;
  logic [31:0] lb;                           // the last line's beat (word address >> 4)
  logic lb_v;
  logic [NAW:0] a_infl;                      // scale beats fetched, not yet taken
  wire  a_hit  = lb_v && (a_addr >> 4) == lb;
  wire  a_ch   = chan_of(a_addr);
  // the scale queue: per line {fetch, half}; the fetch order: the channel of each fetched beat
  logic [1:0] aq_d, aq_q;
  logic aq_wv, aq_wr, aq_rv, aq_rr;
  logic ao_wv, ao_wr, ao_rv, ao_rr, ao_q;
  otpu_mxu_sq #(.W(2), .DEPTH(64)) u_aq (.clk, .rst(rst || start), .wvalid(aq_wv), .wready(aq_wr),
    .wdata(aq_d), .rvalid(aq_rv), .rready(aq_rr), .rdata(aq_q));
  otpu_mxu_sq #(.W(1), .DEPTH(NA)) u_ao (.clk, .rst(rst || start), .wvalid(ao_wv), .wready(ao_wr),
    .wdata(a_ch), .rvalid(ao_rv), .rready(ao_rr), .rdata(ao_q));
  // a line is taken: a hit at once, a miss when its channel takes the fetch (A first, then B)
  wire a_fetch_ok = write_idle && !aflush && n_cready[a_ch] && a_infl < (NAW + 1)'(NA) && ao_wr;
  assign a_take = a_req && aq_wr && (a_hit || a_fetch_ok);
  assign aq_wv = a_take;
  assign aq_d  = {!a_hit, a_addr[3]};
  assign ao_wv = a_take && !a_hit;
  // ---------------------------------------------------------------- native issue
  wire a_iss = a_take && !a_hit;
  // the chunk generator: chunk m (channel beat) into both channels' queues
  logic [1:0] cq_wr, cq_rv, cq_rr;
  logic [1:0][24:0] cq_q;
  wire b_iss = !rst && b_active && b_res < (PW + 1)'(DEPTH) && &cq_wr;
  wire [24:0] bm = ba[31:7];                 // the chunk: channel beat
  for (genvar c = 0; c < 2; c++) begin : g_cq
    otpu_mxu_sq #(.W(25), .DEPTH(4)) u_cq (.clk, .rst(rst || start), .wvalid(b_iss),
      .wready(cq_wr[c]), .wdata(bm), .rvalid(cq_rv[c]), .rready(cq_rr[c]), .rdata(cq_q[c]));
  end
  // per channel: a scale fetch first, else the queued weight half
  always_comb begin
    n_cvalid = '0;
    n_caddr = '0;
    cq_rr = '0;
    for (int c = 0; c < 2; c++)
      if (a_iss && a_ch == c[0]) begin
        n_cvalid[c] = 1'b1;
        n_caddr[c] = a_addr[29:5];
      end else if (cq_rv[c] && n_cready[c]) begin
        n_cvalid[c] = 1'b1;
        n_caddr[c] = cq_q[c];
        cq_rr[c] = 1'b1;
      end
  end
  // per channel: the read tags (1: scale), the returned weight halves (RAM a channel, slot =
  // the chunk's order), the scale beats
  logic [1:0] tg_rv, tg_q;
  logic [1:0][PW-1:0] wb;                    // next slot a channel's weight return writes
  logic [1:0][PW:0]   nb;                    // weight beats returned (mod 2 DEPTH)
  logic [1:0] ad_rv, ad_rr;
  logic [1:0][511:0] ad_q;
  logic [1:0][511:0] rq;                     // the RAMs' registered reads
  logic [PW-1:0] ft, fh;                     // chunks issued (slot of the next), the head
  logic lowc [DEPTH];                        // a slot's low-half channel
  logic lowc_r;
  for (genvar c = 0; c < 2; c++) begin : g_ch
    otpu_mxu_sq #(.W(1), .DEPTH(TQ)) u_tg (.clk, .rst(rst || start),
      .wvalid(n_cvalid[c] && n_cready[c]), .wready(), .wdata(a_iss && a_ch == c[0]), .rvalid(tg_rv[c]),
      .rready(n_rvalid[c]), .rdata(tg_q[c]));
    otpu_mxu_sq #(.W(512), .DEPTH(NA)) u_ad (.clk, .rst(rst || start),
      .wvalid(n_rvalid[c] && tg_q[c]), .wready(), .wdata(n_rdata[c]), .rvalid(ad_rv[c]),
      .rready(ad_rr[c]), .rdata(ad_q[c]));
    otpu_ram_1r1w #(.W(512), .N(DEPTH), .STYLE("block")) u_w (
      .clk, .we(n_rvalid[c] && !tg_q[c] && !rst), .wa(wb[c]), .wd(n_rdata[c]), .re(1'b1), .ra(fh),
      .rd(rq[c]));
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && n_rvalid[c] && !tg_rv[c]) $fatal(1, "stream feed: return without a tag");
`endif
  end
  always_ff @(posedge clk) begin
    if (b_iss) lowc[ft] <= CHASH && ^ba[31:7];
    lowc_r <= lowc[fh];
  end
  // the chunk at fh: low half from channel lowc
  assign w0 = lowc_r ? {rq[0], rq[1]} : {rq[1], rq[0]};
  // ---------------------------------------------------------------- scale lines out, in order
  logic [511:0] cur;                         // the beat of the lines being given
  wire  need_f = aq_rv && aq_q[1];
  assign ao_rr  = aq_rv && need_f && ao_rv && ad_rv[ao_q];
  assign ad_rr  = ao_rr ? (2'b01 << ao_q) : 2'b00;
  assign aq_rr  = aq_rv && (!need_f || ao_rr);
  always_ff @(posedge clk) begin
    a_rvalid <= !rst && aq_rr;
    if (ao_rr) cur <= ad_q[ao_q];
  end
  // a fetched beat enters cur at the edge its line leaves (a_rvalid), a reused one is cur already
  logic a_half;
  always_ff @(posedge clk) if (aq_rr) a_half <= aq_q[0];
  assign a_rdata = a_half ? cur[511:256] : cur[255:0];
  // ---------------------------------------------------------------- the scale entries (p2_feed)
  assign a_req = !rst && s_active && nt < TD && (sw_phase || s_res < (PW + 1)'(DEPTH));
  assign a_addr = (sw_phase ? sa : data_addr) >> 2;
  assign tag = tags[th];
  assign scpl = a_rvalid && !tag.sw;
  always_comb begin
    sd = '0;
    sd[95:64] = sw;
    if (tag.w4) begin
      sd[63:0] = {32'd0, a_rdata[tag.off*8 +: 32]};
      sd[159:96] = {32'd0, a_rdata[(tag.off+4)*8 +: 32]};
    end else sd[7:0] = a_rdata[tag.off*8 +: 8];
  end
  otpu_ram_1r1w #(.W(160), .N(DEPTH), .STYLE("block")) u_scales (
    .clk, .we(scpl && !rst), .wa(st), .wd(sd), .re(1'b1), .ra(sh), .rd(sq));
  assign sr0 = sq[95:0];
  assign sr1 = sq[159:96];
  // chunks in: both channels' weight returns past the head
  logic [PW:0] f_count;
  wire  [PW:0] dn = nb[0] - nb[1];           // (the channels are within DEPTH of each other)
  wire  [PW:0] nmin = dn[PW] ? nb[0] : nb[1];
  assign ready = f_count >= (PW + 1)'(adv) && (unit_w || s_count >= (PW + 1)'(adv));
  logic [PW:0] popped;
  always_comb f_count = nmin - popped;
  always_ff @(posedge clk) begin
    if (rst) begin
      b_active <= 0; s_active <= 0;
      st <= 0; sh <= 0; ft <= 0; fh <= 0; wb <= '0; nb <= '0; popped <= 0;
      s_count <= 0; b_res <= 0; s_res <= 0;
      th <= 0; tt <= 0; nt <= 0;
      adv <= 0; unit_w <= 0; w4 <= 0; lb_v <= 0; a_infl <= 0;
    end else begin
      if (start && !(ovr && o_nr == 0)) begin
        logic [31:0] lo;
        lo = ovr ? 32'(o_lo) : 32'(cmd.w4[15:0] >> 1);
        unit_w <= cmd.flags[0]; w4 <= cmd.flags[5:4] != 0;
        adv <= cmd.flags[5:4] != 0 ? (16'(cmd.w4[23:16])+1)/2 : 16'(cmd.w4[23:16]);
        nr <= ovr ? o_nr : cmd.w4[15:0] - 16'(lo);
        scale_bias <= cmd.flags[5:4] != 0 ? 32'd8 + 32'(cmd.w4[31:24])*4 :
                                            32'd4 + 32'(cmd.w4[31:24]);
        scale_offset <= cmd.flags[5:4] != 0 ? 32'd8 + 32'(cmd.w4[31:24])*4 :
                                              32'd4 + 32'(cmd.w4[31:24]);
        rs <= cmd.w5; srs <= cmd.w7;
        br <= cmd.w1 + lo*cmd.w5; ba <= cmd.w1 + lo*cmd.w5;
        sa <= cmd.w2 + lo*cmd.w7;
        bk <= 0; sk <= 0; bn <= 0; sn <= 0;
        b_active <= 1; s_active <= !cmd.flags[0]; sw_phase <= 1;
      end
      if (b_iss) begin
        ft <= ft + 1'b1;
        if (bk + 1 == adv) begin
          bk <= 0; bn <= bn + 1;
          br <= br + rs; ba <= br + rs;
          if (bn + 1 == nr) b_active <= 0;
        end else begin bk <= bk + 1; ba <= ba + D; end
      end
      if (a_take) begin
        tags[tt] <= {sw_phase, w4, sw_phase ? sa[4:0] : data_addr[4:0]};
        tt <= tt + 1;
        if (sw_phase) sw_phase <= 0;
        else if (sk + 1 == adv) begin
          sk <= 0; scale_offset <= scale_bias;
          sn <= sn + 1; sa <= sa + srs; sw_phase <= 1;
          if (sn + 1 == nr) s_active <= 0;
        end else begin
          sk <= sk + 1;
          scale_offset <= sk == 16'hffff ? scale_bias : scale_offset + (w4 ? 32'd8 : 32'd1);
        end
      end
      // the reused beat: a line's beat once taken; dropped by aflush or while writes are out
      if (aflush || !write_idle) lb_v <= 1'b0;
      else if (a_take) begin lb <= a_addr >> 4; lb_v <= 1'b1; end
      a_infl <= a_infl + (NAW + 1)'(a_iss) - (NAW + 1)'(ao_rr);
      if (a_rvalid) begin
        th <= th + 1;
        if (tag.sw) sw <= a_rdata[tag.off*8 +: 32];
      end
      nt <= nt + 8'(a_take) - 8'(a_rvalid);
      for (int c = 0; c < 2; c++)
        if (n_rvalid[c] && !tg_q[c]) begin wb[c] <= wb[c] + 1'b1; nb[c] <= nb[c] + 1'b1; end
      if (scpl) st <= st + 1;
      if (pop) begin fh <= fh + 1; popped <= popped + 1'b1; if (!unit_w) sh <= sh + 1; end
      s_count <= s_count + (scpl ? 1 : 0) - ((pop && !unit_w) ? 1 : 0);
      b_res <= b_res + (b_iss ? 1 : 0) - (pop ? 1 : 0);
      s_res <= s_res + ((a_take && !sw_phase) ? 1 : 0) - ((pop && !unit_w) ? 1 : 0);
    end
  end
  assign rd_idle = !b_active && !s_active && !cq_rv[0] && !cq_rv[1] && !tg_rv[0] && !tg_rv[1] &&
                   !aq_rv && nt == 0;
`ifndef SYNTHESIS
  always @(posedge clk) if (!rst) begin
    if (pop && (f_count == 0 || (!unit_w && s_count == 0))) $fatal(1, "stream feed: FIFO underflow");
    if (start && (b_active || s_active || b_res != 0 || s_res != 0 || nt != 0))
      $fatal(1, "stream feed: start before drained");
  end
`endif
endmodule

// Synchronous FIFO, first-word fall-through, distributed RAM (otpu_mxu_stream_feed's queues; the
// MXU's own copy of the shell's otpu_sfifo, RO = 0, so the MXU's file list needs no shell file)
module otpu_mxu_sq #(
  parameter int W = 8,
  parameter int DEPTH = 16
) (
  input  logic         clk,
  input  logic         rst,
  input  logic         wvalid,
  output logic         wready,
  input  logic [W-1:0] wdata,
  output logic         rvalid,
  input  logic         rready,
  output logic [W-1:0] rdata
);
  localparam int AW = $clog2(DEPTH);
  (* ram_style = "distributed" *) logic [W-1:0] mem [DEPTH];
  logic [AW:0] wp, rp;
  always_ff @(posedge clk) begin
    if (rst) begin wp <= '0; rp <= '0; end
    else begin
      if (wvalid && wready) wp <= wp + 1'b1;
      if (rvalid && rready) rp <= rp + 1'b1;
    end
  end
  always_ff @(posedge clk) if (wvalid && wready) mem[wp[AW-1:0]] <= wdata;
  assign wready = (wp - rp) != (AW + 1)'(DEPTH);
  assign rvalid = wp != rp;
  assign rdata  = mem[rp[AW-1:0]];
endmodule
