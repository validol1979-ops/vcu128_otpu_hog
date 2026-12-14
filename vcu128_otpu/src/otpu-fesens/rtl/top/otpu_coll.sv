// Collective unit: BAR and GATHER across S slices. When every slice is waiting on the same
// collective, GATHER streams each slice's segment, up to LANES consecutive words per cycle, and
// broadcasts it into the TMEM of all slices at dst + s*seg + r*drs + c; then all slices are
// released together. `gnt` is the AND of every slice's TMEM grant; without it the unit holds.
// RQ (TMEM's input stage, release r2, docs/tmem_nocopy.md 7): the reads go to the slices from a
// request register (stage a), a cycle after they form, as every unit's do, and a read's data is
// taken one granted cycle later than without it. For the slices' TMEMs on the unit's own ports
// (otpu_top; otpu_board at S = 1); otpu_board's hub at S > 1 takes RQ 0 (the ports present).
module otpu_coll
  import otpu_pkg::*;
#(
  parameter int S     = 1,
  parameter int LANES = 8,
  parameter bit RQ    = 1'b1
) (
  input  logic                            clk,
  input  logic                            rst,
  input  logic [S-1:0]                    req,
  input  cmd_t                            cmds [S],
  input  logic                            gnt,
  output logic                            ack,
  output logic [S-1:0][LANES-1:0]         r_en,
  output logic [S-1:0][LANES-1:0][31:0]   r_addr,
  input  logic [S-1:0][LANES-1:0][31:0]   r_data,
  output logic [LANES-1:0]                w_en,
  output logic [LANES-1:0][31:0]          w_addr,
  output logic [LANES-1:0][31:0]          w_data
);
  typedef enum logic [1:0] {C_IDLE, C_RUN, C_ACK, C_COOL} st_t;
  st_t st;
  logic [31:0] dst, drs, seg;
  logic [15:0] rows, cols;
  logic [31:0] s, r, c, ps, pr, pcl;
  logic        pv, issuing;
  // row base addresses kept by adding the strides (no multipliers):
  // rrow = w1[s] + r*w4[s], wrow = dst + s*seg + r*drs, wseg = dst + s*seg
  logic [31:0] rrow, wrow, wseg;
  // the read stage's address (rrow + c) and lane mask (c + l < cols), registered with c and
  // rrow: the TMEM read address pins take a flip-flop, not an adder (c -> TMEM block RAM
  // address was a 0.24 ns path at 125.49 MHz)
  logic [31:0]      ra;
  logic [LANES-1:0] rm;
  // the read requests from flip-flops: rd_on is st == C_RUN && issuing, ssel the one-hot of s
  // (a 32-bit compare of s and the enable gating were in front of the TMEM read address: the
  // build's u_coll s -> TMEM block RAM address path)
  logic             rd_on;
  logic [S-1:0]     ssel;
  // the write stage's address base and lane mask, registered with pcl (they feed the TMEM
  // arbiter, so no adder or compare sits in front of it)
  logic [31:0]      pwa;
  logic [LANES-1:0] pm;
  // write stage q: stage p's address, mask and TMEM read data, registered (no path from the
  // TMEM block RAMs to their write port in one cycle); qlast: it holds the command's last write.
  // The lanes' addresses are registered each (qwl[l] = pwa + l): the arbiter's bank masks start
  // at flip-flops, not at a carry chain (133.33 MHz, e698dcd: qwa -> qwa + l -> the collective's
  // bank mask -> every lower unit's grant -> the MXU's / VPU's enables and TMEM's pw_*, 8-10
  // levels, +0.03 ns)
  logic                   qv, qlast;
  logic [LANES-1:0][31:0] qwl;
  logic [LANES-1:0]       qm;
  logic [LANES-1:0][31:0] qd;
  // RQ: the request register (stage a): the read's slice, lanes and per-lane addresses, and its
  // position (as, ar, acl) and write base (awa) for stage p
  logic                   av;
  logic [S-1:0]           asel;
  logic [LANES-1:0]       am;
  logic [LANES-1:0][31:0] aal;
  logic [31:0]            as_, ar, acl, awa;

  always_comb begin
    ack = (st == C_ACK);
    r_en = '0; r_addr = '0;
    w_en = '0; w_addr = '0; w_data = '0;
    for (int k = 0; k < S; k++)
      for (int l = 0; l < LANES; l++)
        if (RQ ? av && asel[k] && am[l] : rd_on && ssel[k] && rm[l]) begin
          r_en[k][l] = 1'b1;
          r_addr[k][l] = RQ ? aal[l] : ra + 32'(l);
        end
    if (st == C_RUN && qv) begin
      for (int l = 0; l < LANES; l++)
        if (qm[l]) begin
          w_en[l] = 1'b1;
          w_addr[l] = qwl[l];
          w_data[l] = qd[l];
        end
    end
  end

`ifndef SYNTHESIS
  // every slice names the same collective, and a GATHER the same dst (R[rb] + w2, resolved),
  // rows, cols, drs and seg (docs/isa.md): the unit takes slice 0's
  always @(posedge clk)
    if (!rst && st == C_IDLE && &req)
      for (int k = 1; k < S; k++)
        if (cmds[k].op != cmds[0].op ||
            (cmds[0].op == OP_GATHER && (cmds[k].w2 != cmds[0].w2 || cmds[k].w3 != cmds[0].w3 ||
                                         cmds[k].w5 != cmds[0].w5 || cmds[k].w6 != cmds[0].w6)))
          $fatal(1, "otpu_coll: slices 0 and %0d disagree on the collective", k);
`endif

  always_ff @(posedge clk) begin
    if (rst) begin
      st <= C_IDLE;
      pv <= 1'b0;
      qv <= 1'b0;
      rd_on <= 1'b0;
      av <= 1'b0;
    end else begin
      case (st)
        C_IDLE: if (&req) begin
          if (cmds[0].op == OP_BAR || cmds[0].w3[15:0] == 0 || cmds[0].w3[31:16] == 0) begin
            st <= C_ACK;
          end else begin
            dst  <= cmds[0].w2;
            rows <= cmds[0].w3[15:0];
            cols <= cmds[0].w3[31:16];
            drs  <= cmds[0].w5;
            seg  <= cmds[0].w6;
            s <= '0; r <= '0; c <= '0;
            ssel <= S'(1);
            rrow <= cmds[0].w1;
            ra <= cmds[0].w1;
            for (int l = 0; l < LANES; l++) rm[l] <= (l < int'(cmds[0].w3[31:16]));
            wrow <= cmds[0].w2; wseg <= cmds[0].w2;
            pv <= 1'b0;
            qv <= 1'b0;
            av <= 1'b0;
            issuing <= 1'b1;
            rd_on <= 1'b1;
            st <= C_RUN;
          end
        end
        C_RUN: if (gnt) begin
          qv <= pv;
          for (int l = 0; l < LANES; l++) qwl[l] <= pwa + 32'(l);
          qm <= pm;
          for (int l = 0; l < LANES; l++)
            for (int k = 0; k < S; k++) if (k == int'(ps)) qd[l] <= r_data[k][l];
          qlast <= pv && ps + 1 == S && pr + 1 == 32'(rows) && pcl + LANES >= 32'(cols);
          if (RQ) begin                                 // the read granted is stage a's
            av <= issuing;
            asel <= ssel; am <= rm;
            for (int l = 0; l < LANES; l++) aal[l] <= ra + 32'(l);
            as_ <= s; ar <= r; acl <= c;
            awa <= wrow + c;
            pv <= av;
            ps <= as_; pr <= ar; pcl <= acl;
            pwa <= awa;
            pm <= am;                                   // (rm[l] is c + l < cols)
          end else begin
            pv <= issuing;
            ps <= s; pr <= r; pcl <= c;
            pwa <= wrow + c;
            for (int l = 0; l < LANES; l++) pm[l] <= (c + 32'(l) < 32'(cols));
          end
          if (issuing) begin
            logic [31:0] nc, nrrow;
            nc = c; nrrow = rrow;
            if (c + LANES >= 32'(cols)) begin
              nc = '0;
              if (r + 1 == 32'(rows)) begin
                r <= '0;
                if (s + 1 == S) begin
                  issuing <= 1'b0;
                  rd_on <= 1'b0;
                end else begin
                  s <= s + 1;
                  ssel <= ssel << 1;
                  for (int k = 0; k < S; k++) if (k == int'(s) + 1) nrrow = cmds[k].w1;
                  wseg <= wseg + seg;
                  wrow <= wseg + seg;
                end
              end else begin
                r <= r + 1;
                for (int k = 0; k < S; k++) if (k == int'(s)) nrrow = rrow + cmds[k].w4;
                wrow <= wrow + drs;
              end
            end else begin
              nc = c + LANES;
            end
            c <= nc; rrow <= nrrow;
            ra <= nrrow + nc;
            for (int l = 0; l < LANES; l++) rm[l] <= (nc + 32'(l) < 32'(cols));
          end
          if (pv && ps + 1 == S && pr + 1 == 32'(rows) && pcl + LANES >= 32'(cols))
            pv <= 1'b0;                                 // the last read's data moves to q
          if (qv && qlast) begin                         // the last write is taken this cycle
            qv <= 1'b0;
            st <= C_ACK;
          end
        end
        C_ACK:  st <= C_COOL;
        C_COOL: st <= C_IDLE;
        default: st <= C_IDLE;
      endcase
    end
  end
`ifndef SYNTHESIS
  always @(posedge clk)
    if (!rst && (rd_on != (st == C_RUN && issuing) || (rd_on && ssel != S'(1) << s)))
      $fatal(1, "otpu_coll: rd_on %0d / ssel %b do not match st %0d issuing %0d s %0d",
             rd_on, ssel, st, issuing, s);
  // qwl[l] is the registered pwa + l (qwa: the one address it replaced)
  logic [31:0] qwa;
  bit rst_seen;                                 // (registers start arbitrary)
  initial rst_seen = 1'b0;
  always @(posedge clk) begin
    if (rst) rst_seen <= 1'b1;
    else if (st == C_RUN && gnt) qwa <= pwa;
    if (!rst && rst_seen && st == C_RUN && qv)
      for (int l = 0; l < LANES; l++)
        if (qwl[l] != qwa + 32'(l))
          $fatal(1, "otpu_coll: lane %0d's write address %0d is not %0d", l, qwl[l], qwa + 32'(l));
  end
`endif
endmodule

// The collective unit without GATHER (otpu_board COLL_GATHER = 0, one slice only;
// docs/infra_hunt.md 5): BAR as otpu_coll runs it (acknowledged two cycles after the request,
// then a cycle cool-down), no TMEM access (its read and write ports tied off, so synthesis drops
// the TMEM's collective write port). A GATHER is not run: it is acknowledged like a BAR, moves no
// data, and raises gerr until reset (STATUS ERROR through otpu_board). The compiler never emits
// GATHER at S = 1 (opentpu.language.all_gather), and the host refuses to load a program with one
// on such a bitstream (CAPS2 bit0 = 0: opentpu/host/board.py). Ports as otpu_coll's, plus gerr.
module otpu_coll_bar
  import otpu_pkg::*;
#(
  parameter int S     = 1,
  parameter int LANES = 8
) (
  input  logic                            clk,
  input  logic                            rst,
  input  logic [S-1:0]                    req,
  input  cmd_t                            cmds [S],
  input  logic                            gnt,
  output logic                            ack,
  output logic [S-1:0][LANES-1:0]         r_en,
  output logic [S-1:0][LANES-1:0][31:0]   r_addr,
  input  logic [S-1:0][LANES-1:0][31:0]   r_data,
  output logic [LANES-1:0]                w_en,
  output logic [LANES-1:0][31:0]          w_addr,
  output logic [LANES-1:0][31:0]          w_data,
  output logic                            gerr      // a GATHER came (sticky until rst)
);
  initial if (S != 1) $fatal(1, "otpu_coll_bar: one slice only (GATHER across slices needs otpu_coll)");
  typedef enum logic [1:0] {C_IDLE, C_ACK, C_COOL} st_t;
  st_t st;
  assign ack    = (st == C_ACK);
  assign r_en   = '0;
  assign r_addr = '0;
  assign w_en   = '0;
  assign w_addr = '0;
  assign w_data = '0;
  always_ff @(posedge clk) begin
    if (rst) begin
      st <= C_IDLE;
      gerr <= 1'b0;
    end else begin
      case (st)
        C_IDLE: if (&req) begin
          st <= C_ACK;
          if (cmds[0].op == OP_GATHER) gerr <= 1'b1;
        end
        C_ACK:  st <= C_COOL;
        default: st <= C_IDLE;
      endcase
    end
  end
`ifndef SYNTHESIS
  always @(posedge clk)
    if (!rst && st == C_IDLE && &req && cmds[0].op == OP_GATHER && !$test$plusargs("coll_gerr_ok"))
      $fatal(1, "otpu_coll_bar: GATHER on a collective unit without it (COLL_GATHER = 0)");
`endif
endmodule

// The collective unit's side of the SLR crossings (otpu_board at S > 1, every slice a few
// register stages away). otpu_coll runs unchanged against it, but its `gnt` is this hub's, from
// the hub's own registers: no slice's TMEM grant in the cycle (at S = 1 the grant is the AND of
// the slices' grants in the same cycle, a path through every SLR). Each slice's otpu_coll_port
// takes the unit's reads and writes and has them granted in its own TMEM, later. At P = 1 a
// read holds the unit until its data is back. At P > 1 the hub predicts the ISA-defined read
// stream and reserves P slots from physical issue through virtual consumption. Data enters hd
// when the matching virtual read is granted; the unit takes it at its next granted cycle.
// Only one source has outstanding physical reads, preserving response order without tags.
// Writes go to every slice's port, at most F not yet written per port (each port's pops come
// back as credits). The unit's ack goes to the slices once every port has written
// everything, and a slice's request counts again only after it dropped (the unit is idle two
// cycles after its ack; the slices see the ack later). The ISA's rule that a GATHER's source and
// destination do not overlap makes the order of a slice's reads and writes free.
module otpu_coll_hub
  import otpu_pkg::*;
#(
  parameter int S     = 2,
  parameter int LANES = 8,
  parameter int F     = 8,              // writes a port holds
  parameter int P     = 4               // reserved prefetch reads (power of two)
) (
  input  logic                            clk,
  input  logic                            rst,
  // otpu_coll's ports
  output logic [S-1:0]                    u_req,
  output cmd_t                            u_cmds [S],
  output logic                            u_gnt,
  input  logic                            u_ack,
  input  logic [S-1:0][LANES-1:0]         u_ren,
  input  logic [S-1:0][LANES-1:0][31:0]   u_raddr,
  output logic [S-1:0][LANES-1:0][31:0]   u_rdata,
  input  logic [LANES-1:0]                u_wen,
  input  logic [LANES-1:0][31:0]          u_waddr,
  input  logic [LANES-1:0][31:0]          u_wdata,
  // the slices' ports, through the crossing registers
  input  logic [S-1:0]                    x_req,
  input  cmd_t                            x_cmds [S],
  output logic                            x_ack,     // to every slice (pulse)
  output logic [S-1:0]                    x_rv,      // a read for slice s (pulse)
  output logic [LANES-1:0]                x_rm,
  output logic [LANES-1:0][31:0]          x_ra,
  input  logic [S-1:0]                    x_dv,      // its data (pulse)
  input  logic [S-1:0][LANES-1:0][31:0]   x_dd,
  output logic                            x_wv,      // a write for every slice (pulse)
  output logic [LANES-1:0]                x_wm,
  output logic [LANES-1:0][31:0]          x_wa,
  output logic [LANES-1:0][31:0]          x_wd,
  input  logic [S-1:0]                    x_pop      // a port wrote one (pulse)
);
  initial if (P < 1 || (P & (P - 1)) != 0)
    $fatal(1, "otpu_coll_hub: P must be a positive power of two");
  generate if (P == 1) begin : g_serial
  localparam int CW = $clog2(F + 2);
  logic                   rd_wait, pend;
  logic [S-1:0]           blk;            // the slice's request was acknowledged, not yet dropped
  logic [S-1:0][CW-1:0]   o;              // writes sent to a port and not popped (as seen here)
  logic [LANES-1:0][31:0] hd;
  logic                   room, drained;

  always_comb begin
    room = 1'b1;
    drained = 1'b1;
    for (int k = 0; k < S; k++) begin
      if (o[k] >= CW'(F)) room = 1'b0;
      if (o[k] != '0) drained = 1'b0;
    end
  end
  assign u_gnt = !rd_wait && room;
  assign u_req = rst ? '0 : x_req & ~blk;   // (a request still crossing when the run stops)
  for (genvar k = 0; k < S; k++) begin : g_k
    assign u_cmds[k] = x_cmds[k];
    assign u_rdata[k] = hd;
  end
  always_comb begin
    x_rv = '0;
    x_rm = '0;
    x_ra = '0;
    for (int k = 0; k < S; k++) begin   // the unit reads one slice at a time (the others' '0)
      x_rv[k] = u_gnt && |u_ren[k];
      x_rm |= u_ren[k];
      x_ra |= u_raddr[k];
    end
    x_wv = u_gnt && |u_wen;
    x_wm = u_wen;
    x_wa = u_waddr;
    x_wd = u_wdata;
    x_ack = pend && drained;
  end

  always_ff @(posedge clk) begin
    for (int k = 0; k < S; k++) if (x_dv[k]) hd <= x_dd[k];
    if (rst) begin
      rd_wait <= 1'b0;
      pend <= 1'b0;
      blk <= '0;
      o <= '0;
    end else begin
      if (|x_rv) rd_wait <= 1'b1;
      else if (|x_dv) rd_wait <= 1'b0;
      if (u_ack) pend <= 1'b1;
      else if (x_ack) pend <= 1'b0;
      for (int k = 0; k < S; k++) begin
        if (u_ack) blk[k] <= 1'b1;
        else if (!x_req[k]) blk[k] <= 1'b0;
        o[k] <= o[k] + CW'(x_wv) - CW'(x_pop[k]);
      end
    end
  end
`ifndef SYNTHESIS
  always @(posedge clk)
    if (!rst && ((|x_rv && rd_wait) || (|x_dv && !rd_wait) || $countones(x_rv) > 1))
      $fatal(1, "otpu_coll_hub: read %b while waiting %0d, data %b", x_rv, rd_wait, x_dv);
`endif
  end else begin : g_prefetch
    localparam int CW = $clog2(F + 2);
    localparam int PW = $clog2(P);
    localparam int NW = $clog2(P + 1);
    logic [S-1:0] blk;
    logic [S-1:0][CW-1:0] o;
    logic pend, active, room, drained;
    logic [LANES-1:0][31:0] hd;
    // A reservation lives from physical issue until virtual consumption. Returned entries
    // occupy the same ring: no response can arrive without its data slot already allocated.
    logic [LANES-1:0][31:0] data_q [P];
    logic [PW-1:0] ip, dp, cp;
    logic [NW-1:0] reserved, returned;
    // The ISA-defined stream, predicted independently of otpu_coll's virtual progress. Only
    // one source has outstanding reads, so responses need no tag and remain globally ordered.
    logic gen_on, switch_wait;
    logic [31:0] gs, gr, gc, grow;
    logic [15:0] rows, cols;
    logic [31:0] src [S], srs [S];
    logic [S-1:0] gsel;
    logic [LANES-1:0] gm;
    logic [LANES-1:0][31:0] ga;
    wire virtual_read = |u_ren;
    wire consume = u_gnt && virtual_read;
    wire response = |x_dv;
    wire issue = active && gen_on && !switch_wait && reserved < NW'(P);
    wire start = !active && (&u_req);

    always_comb begin
      room = 1'b1;
      drained = 1'b1;
      for (int k = 0; k < S; k++) begin
        if (o[k] >= CW'(F)) room = 1'b0;
        if (o[k] != '0) drained = 1'b0;
      end
    end
    // A virtual read takes an already returned slot into hd. otpu_coll consumes that hd on
    // its NEXT granted cycle, just as with the serial hub. Its drain cycles ask no new read.
    assign u_gnt = !rst && room && (!virtual_read || returned != '0);
    assign u_req = rst ? '0 : x_req & ~blk;
    for (genvar k = 0; k < S; k++) begin : g_k
      assign u_cmds[k] = x_cmds[k];
      assign u_rdata[k] = hd;
    end
    assign x_rv = issue && !rst ? gsel : '0;
    assign x_rm = gm;
    assign x_ra = ga;
    assign x_wv = u_gnt && |u_wen;
    assign x_wm = u_wen;
    assign x_wa = u_waddr;
    assign x_wd = u_wdata;
    assign x_ack = !rst && pend && drained;

    always_ff @(posedge clk) begin
      if (response)
        for (int k = 0; k < S; k++) if (x_dv[k]) data_q[dp] <= x_dd[k];
      if (consume) hd <= data_q[cp];
      if (rst) begin
        blk <= '0; o <= '0; pend <= 1'b0; active <= 1'b0;
        gen_on <= 1'b0; switch_wait <= 1'b0;
        ip <= '0; dp <= '0; cp <= '0;
        reserved <= '0; returned <= '0;
      end else begin
        if (u_ack) pend <= 1'b1;
        else if (x_ack) pend <= 1'b0;
        for (int k = 0; k < S; k++) begin
          if (u_ack) blk[k] <= 1'b1;
          else if (!x_req[k]) blk[k] <= 1'b0;
          o[k] <= o[k] + CW'(x_wv) - CW'(x_pop[k]);
        end
        if (x_ack) active <= 1'b0;
        if (start) begin
          active <= 1'b1;
          gen_on <= x_cmds[0].op == OP_GATHER && x_cmds[0].w3[15:0] != 0 &&
                    x_cmds[0].w3[31:16] != 0;
          switch_wait <= 1'b0;
          rows <= x_cmds[0].w3[15:0]; cols <= x_cmds[0].w3[31:16];
          gs <= '0; gr <= '0; gc <= '0; grow <= x_cmds[0].w1;
          gsel <= S'(1);
          for (int k = 0; k < S; k++) begin
            src[k] <= x_cmds[k].w1;
            srs[k] <= x_cmds[k].w4;
          end
          for (int l = 0; l < LANES; l++) begin
            gm[l] <= l < int'(x_cmds[0].w3[31:16]);
            ga[l] <= x_cmds[0].w1 + 32'(l);
          end
        end
        if (issue) begin
          logic [31:0] nc, nr;
          ip <= ip + 1'b1;
          nc = gc + LANES; nr = grow;
          if (gc + LANES >= 32'(cols)) begin
            nc = '0;
            if (gr + 1 == 32'(rows)) begin
              if (gs + 1 == S) gen_on <= 1'b0;
              else switch_wait <= 1'b1;
            end else begin
              gr <= gr + 1;
              for (int k = 0; k < S; k++) if (gs == 32'(k)) nr = grow + srs[k];
            end
          end
          gc <= nc; grow <= nr;
          for (int l = 0; l < LANES; l++) begin
            gm[l] <= nc + 32'(l) < 32'(cols);
            ga[l] <= nr + nc + 32'(l);
          end
        end
        // All replies from the old source have crossed back before another source can send
        // one. Returned-but-unconsumed slots may remain; their reservations are still live.
        if (switch_wait && reserved == returned) begin
          logic [31:0] nr;
          nr = '0;
          for (int k = 0; k < S; k++) if (gs + 1 == 32'(k)) nr = src[k];
          gs <= gs + 1; gr <= '0; gc <= '0; grow <= nr;
          gsel <= gsel << 1;
          switch_wait <= 1'b0;
          for (int l = 0; l < LANES; l++) begin
            gm[l] <= l < int'(cols);
            ga[l] <= nr + 32'(l);
          end
        end
        if (response) dp <= dp + 1'b1;
        if (consume) cp <= cp + 1'b1;
        reserved <= reserved + NW'(issue) - NW'(consume);
        returned <= returned + NW'(response) - NW'(consume);
      end
    end
`ifndef SYNTHESIS
    // Metadata is only a proof aid. Hardware responses have no tags: one source at a time.
    logic [S-1:0] ms [P];
    logic [LANES-1:0] mm [P];
    logic [LANES-1:0][31:0] ma [P];
    always @(posedge clk) if (!rst) begin
      if (issue) begin ms[ip] <= gsel; mm[ip] <= gm; ma[ip] <= ga; end
      if (reserved > NW'(P) || returned > reserved ||
          (response && (reserved == returned || $countones(x_dv) != 1 || x_dv != ms[dp])))
        $fatal(1, "otpu_coll_hub: invalid prefetch counts/read response");
      if (start && (reserved != 0 || returned != 0 || gen_on || switch_wait))
        $fatal(1, "otpu_coll_hub: start before previous prefetch drained");
      if (consume) begin
        if (returned == 0 || $countones(u_ren) != $countones(mm[cp]))
          $fatal(1, "otpu_coll_hub: invalid virtual read");
        for (int k = 0; k < S; k++) begin
          if (u_ren[k] != (ms[cp][k] ? mm[cp] : LANES'(0)))
            $fatal(1, "otpu_coll_hub: virtual source/mask differs from prefetch");
          for (int l = 0; l < LANES; l++)
            if (u_ren[k][l] && u_raddr[k][l] != ma[cp][l])
              $fatal(1, "otpu_coll_hub: virtual address differs from prefetch");
        end
      end
      if (u_ack && (reserved != 0 || returned != 0 || gen_on || switch_wait))
        $fatal(1, "otpu_coll_hub: ack before prefetch drained");
      for (int k = 0; k < S; k++)
        if (o[k] > CW'(F) || (x_pop[k] && o[k] == 0))
          $fatal(1, "otpu_coll_hub: invalid write credit");
    end
`endif
  end endgenerate
endmodule

// A slice's collective port at S > 1 (otpu_board): the hub's reads (up to R reserved globally)
// and writes (a FIFO of F) presented on the slice's collective TMEM port and granted by its TMEM
// arbiter (gnt = gnt_local: the collective group's grant, reads and writes together), the read
// data returned the cycle after it is fresh, each written entry returned as a pop. R = 1 keeps
// the serial port unchanged. R > 1 queues reads behind the held front request; every new front
// retains the TMEM input-stage delay, and no held request is replayed after its grant.
module otpu_coll_port #(
  parameter int LANES = 8,
  parameter int F     = 8,
  parameter int R     = 4               // read reservations (power of two)
) (
  input  logic                    clk,
  input  logic                    rst,
  // from the hub, through the crossing registers
  input  logic                    rv,
  input  logic [LANES-1:0]        rm,
  input  logic [LANES-1:0][31:0]  ra,
  input  logic                    wv,
  input  logic [LANES-1:0]        wm,
  input  logic [LANES-1:0][31:0]  wa,
  input  logic [LANES-1:0][31:0]  wd,
  // to the hub
  output logic                    dv,
  output logic [LANES-1:0][31:0]  dd,
  output logic                    pop,
  // the slice's collective port (otpu_slice coll_*)
  output logic [LANES-1:0]        coll_ren,
  output logic [LANES-1:0][31:0]  coll_raddr,
  input  logic [LANES-1:0][31:0]  coll_rdata,
  output logic [LANES-1:0]        coll_wen,
  output logic [LANES-1:0][31:0]  coll_waddr,
  output logic [LANES-1:0][31:0]  coll_wdata,
  input  logic                    gnt_local,
  output logic                    gnt
);
  initial if (R < 1 || (R & (R - 1)) != 0)
    $fatal(1, "otpu_coll_port: R must be a positive power of two");
  generate if (R == 1) begin : g_serial
  localparam int PW = $clog2(F);         // F a power of two: the pointers wrap
  // hq: hv's second cycle. The held read is asked from it (TMEM's input stage, release r2,
  // docs/tmem_nocopy.md 7: every unit's read goes to TMEM a cycle after it forms, the writes a
  // cycle after their grant), and held there until granted, with no replay
  logic                   hv, hq, got;
  logic [LANES-1:0]       hm;
  logic [LANES-1:0][31:0] ha;
  logic [LANES-1:0]       fm [F];
  logic [LANES-1:0][31:0] fa [F];
  logic [LANES-1:0][31:0] fd [F];
  logic [PW-1:0]          wp, rp;
  logic [PW:0]            n;
  wire                    wtake = n != '0 && gnt_local;

  assign gnt = gnt_local;
  assign coll_ren = (hv && hq) ? hm : '0;
  assign coll_raddr = ha;
  assign coll_wen = n != '0 ? fm[rp] : '0;
  assign coll_waddr = fa[rp];
  assign coll_wdata = fd[rp];

  always_ff @(posedge clk) begin
    if (got) dd <= coll_rdata;          // fresh the cycle after the granted read
    if (rv) begin
      hm <= rm;
      ha <= ra;
    end
    if (wv) begin
      fm[wp] <= wm;
      fa[wp] <= wa;
      fd[wp] <= wd;
    end
    if (rst) begin
      hv <= 1'b0;
      hq <= 1'b0;
      got <= 1'b0;
      dv <= 1'b0;
      pop <= 1'b0;
      wp <= '0;
      rp <= '0;
      n <= '0;
    end else begin
      got <= hv && hq && gnt_local;
      dv <= got;
      pop <= wtake;
      if (rv) hv <= 1'b1;
      else if (hv && hq && gnt_local) hv <= 1'b0;
      hq <= hv && !(hq && gnt_local);
      if (wv) wp <= wp + 1'b1;
      if (wtake) rp <= rp + 1'b1;
      n <= n + (PW+1)'(wv) - (PW+1)'(wtake);
    end
  end
`ifndef SYNTHESIS
  always @(posedge clk)
    if (!rst && ((rv && hv) || (wv && n == (PW+1)'(F) && !wtake)))
      $fatal(1, "otpu_coll_port: a read while one is held (%0d) or a write into a full FIFO", hv);
`endif
  end else begin : g_prefetch
    localparam int PW = $clog2(F);
    localparam int QW = $clog2(R);
    localparam int NW = $clog2(R + 1);
    logic hv, hq, got;
    logic [LANES-1:0] hm;
    logic [LANES-1:0][31:0] ha;
    logic [LANES-1:0] rmq [R];
    logic [LANES-1:0][31:0] raq [R];
    logic [QW-1:0] qr, qw;
    logic [NW-1:0] qn;
    logic [LANES-1:0] fm [F];
    logic [LANES-1:0][31:0] fa [F], fd [F];
    logic [PW-1:0] wp, rp;
    logic [PW:0] n;
    wire rtake = hv && hq && gnt_local;
    wire wtake = n != '0 && gnt_local;
    wire load = (!hv || rtake) && qn != '0;
    wire direct = (!hv || rtake) && qn == '0 && rv;
    wire push = rv && !direct;

    assign gnt = gnt_local;
    assign coll_ren = hv && hq ? hm : '0;
    assign coll_raddr = ha;
    assign coll_wen = n != '0 ? fm[rp] : '0;
    assign coll_waddr = fa[rp];
    assign coll_wdata = fd[rp];

    always_ff @(posedge clk) begin
      if (got) dd <= coll_rdata;
      if (push) begin rmq[qw] <= rm; raq[qw] <= ra; end
      if (load) begin hm <= rmq[qr]; ha <= raq[qr]; end
      else if (direct) begin hm <= rm; ha <= ra; end
      if (wv) begin fm[wp] <= wm; fa[wp] <= wa; fd[wp] <= wd; end
      if (rst) begin
        hv <= 1'b0; hq <= 1'b0; got <= 1'b0; dv <= 1'b0; pop <= 1'b0;
        qr <= '0; qw <= '0; qn <= '0;
        wp <= '0; rp <= '0; n <= '0;
      end else begin
        got <= rtake;
        dv <= got;
        pop <= wtake;
        if (load || direct) begin hv <= 1'b1; hq <= 1'b0; end
        else if (rtake) begin hv <= 1'b0; hq <= 1'b0; end
        else if (hv) hq <= 1'b1;
        if (push) qw <= qw + 1'b1;
        if (load) qr <= qr + 1'b1;
        qn <= qn + NW'(push) - NW'(load);
        if (wv) wp <= wp + 1'b1;
        if (wtake) rp <= rp + 1'b1;
        n <= n + (PW+1)'(wv) - (PW+1)'(wtake);
      end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst) begin
      if (qn > NW'(R) || qn + NW'(hv) > NW'(R) ||
          (push && qn + NW'(hv) == NW'(R) && !rtake))
        $fatal(1, "otpu_coll_port: read reservation overflow");
      if (n > (PW+1)'(F) || (wv && n == (PW+1)'(F) && !wtake))
        $fatal(1, "otpu_coll_port: write FIFO overflow");
    end
`endif
  end endgenerate
endmodule
