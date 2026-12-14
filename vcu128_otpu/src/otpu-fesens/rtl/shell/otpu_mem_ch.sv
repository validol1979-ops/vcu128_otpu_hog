// One DDR3 channel's user side: the accelerator's native master (otpu_native_dram, core clock,
// one 64-byte beat per command) and XDMA's AXI master (host loads and reads, axi_aclk, 128-bit)
// onto the two native ports of the channel's controller (uclk: LiteDRAM's sys). With
// otpu_axi_split2 it replaced the MIG builds' SmartConnect and the MIG's AXI front end.
//
// Each master's commands cross into uclk through its own asynchronous FIFOs (commands, write
// data) and its read data comes back through another; an arbiter in uclk takes up to RUN commands
// from one master before it lets the other in, one command per cycle, and each master's commands
// in its order (XDMA's writes held back into batches while the accelerator streams: XT, XB, below).
// The accelerator's write data comes in write-command order, before or after its command: a write
// goes when both are at the heads of their FIFOs. The controller returns a port's read data in
// that port's command order and cannot hold it back, so one tag per read (its master, its slot)
// routes the data back, and a master's read is issued only when its read-data FIFO has
// room for it and for every read not yet through (credits). The accelerator's read data leaves
// without backpressure too (its master reserves room for its reads), from a register.
//
// Two ports: LiteDRAM's crossbar lets a master have commands in one bank at a time (the next
// bank's command waits until the previous bank's last column command), which idles the channel
// at every bank change (docs/litedram.md section 11). So each command goes to the port of its
// beat's bank parity (beat bit 7: ROW_BANK_COLUMN, 8 KiB rows), through that port's own output
// command queue (OQ entries, then a register), write-data FIFO and read tags, and a port whose
// bank waits holds back only its own commands. A beat is always on the same port and each port
// keeps its commands in order, so the ordering below holds per beat; the two ports' commands are
// not ordered against each other. They share the channel's data bus: read data comes back from
// one port at a time, each port's in its order. Each read takes the next slot of its master's
// read-data FIFO when it issues (the credits keep it free); its data is written there when its
// port returns it, and the FIFO lets it through once every earlier slot is written (otpu_afifo
// OOO), so a master sees its read data in command order.
//
// The controller port has LiteDRAM's native-port semantics: commands (we, beat), write data taken
// (wdata ready) some cycles after its command, in write-command order, and read data in command
// order. LiteDRAM's crossbar takes the write data when the bank asks for it without looking at
// wdata valid, so a write's data enters its port's output data FIFO (only the controller's reset
// clears it) in the cycle its command enters the port's output command queue (the arbiter sees
// only registered state): the data is there before the controller can take the command, and the
// per-master holds cannot take either back. (LiteDRAMNativePortECC puts a one-beat register
// in front of the crossbar that takes the head as soon as it is empty; it is loaded well before
// the bank asks, which is at least 4 cycles after the command. Its rdata ready must be tied high.)
//
// Partial beats (any byte not written): LiteDRAM's ECC port rejects partial writes, and the board
// has no DM pins, so the read-modify-write is done here. The arbiter issues a read of the beat and
// stops; the write's command and data stay at the heads of their master's FIFOs; when the read's
// data comes back (its tag), the old bytes fill the lanes not written and the whole beat is
// written, and only then does the arbiter go on. So nothing reaches the controller between the
// read and the write: the read comes after every command issued before it, the write before every
// command issued after it (both on the beat's port), and the controller keeps one port's commands
// in order (LiteDRAM locks a port to one bank until that bank's queue has drained; each bank
// machine is a FIFO). A partial beat costs about one read latency of the whole channel.
//
// n_wdone counts the accelerator's write beats the controller has taken on either port (the
// command handshake; the data is then already in the output FIFO), gray-coded across into the
// core clock. Every command to the same beat issued after that, from either master, reaches the
// controller behind the write (on the same port), so the write is visible to both masters. An
// XDMA write burst gets its B the same way, once all of its 64-byte beats are taken (and its
// WLAST is in). XDMA's 16-byte beats are packed into 64-byte beats per burst (a partial beat at
// either end is a partial write). The counts cross per port and per master: the two ports can
// each take a write in the same cycle, and a count of both then stepped by two, two bits of its
// gray code, so a sample caught between them read one beat ahead (from an even count) or one back
// (from an odd one). Each port's count moves at most one a cycle, one bit; the master's side adds
// its ports' counts as synchronized, each a value its count had, so the sum never runs ahead.
//
// Addresses: n_caddr and bits 30:6 of XDMA's byte address select the 64-byte beat in the channel
// (2 GiB; XDMA's bit 31, the channel, is dropped by otpu_axi_split2). XDMA's bursts are INCR of
// 16-byte beats (AxSIZE 4) and may start anywhere in a 64-byte beat; narrow bursts are not
// supported (XDMA issues none). Its reads return in order (legal for any IDs); responses are OKAY.
//
// n_err: the controller broke its side of the port contract -- read data from both ports in one
// cycle, or on a port with no read outstanding. Sticky until the controller's reset, in the core
// clock (otpu_board: STATUS AXI_ERR), so the card shows it too; the simulation stops on it.
//
// Resets: each master's path has a hold in uclk -- the controller's reset, or the master's own
// reset (synchronized, and kept up until the hold is seen in the master's clock, so that a reset
// of a cycle gets a whole hold too), then 16 cycles, and on until its reads in flight have come
// back (their data is dropped), a read-modify-write of its own is done and no command of its own
// is left in the output command queues (a write counted after the hold would count one the
// master issued before its reset: its write count restarts from n_wdone's reset value, 0) -- and
// the same hold, synchronized, in the master's clock. The clock-crossing FIFOs reset only on the
// hold, in both clocks, so neither side ever sees the other's pointers reset under it; the
// master's side of the bridge resets on its reset or the hold. What the arbiter has issued is
// finished regardless (a merged write whose master is held is dropped: its data went with the
// FIFO). So a PCIe link reset (XDMA's axi_aresetn) while the accelerator runs costs neither the
// other master nor the memory.
//
// Clock-domain crossings: every synchronizer carries ASYNC_REG; their constraints (max delay
// without skew, bus skew for the gray counts) are in boards/ypcb-00338/constraints/otpu_mem_ch.tcl.
module otpu_mem_ch #(
  parameter int XIDW = 4,         // XDMA M_AXI ID width
  parameter int ARD  = 64,        // accelerator read-data FIFO (read credits), beats
  parameter int XRD  = 16,        // XDMA read-data FIFO, beats
  parameter int RUN  = 32,        // commands from one master before the arbiter may switch
  parameter int OQ   = 32,        // output command queue per port (and one register)
  parameter int OD   = 32,        // output write-data FIFO per port: writes issued, data not taken
  parameter int XQD  = 32,        // XDMA's command and write-data FIFOs, beats (a batch's room)
  parameter int XT   = 256,       // XDMA's batches: uclk cycles a ready X waits for one (0: none)
  parameter int XB   = 24,        // ... or until XB of its commands are queued (0: the wait alone)
  parameter bit PAYLOAD_BRAM = 1'b0 // opt-in synchronous lookahead payload FIFOs
) (
  // accelerator (otpu_native_dram), core clock
  input  logic            clk,
  input  logic            rst,
  input  logic            n_cvalid,
  output logic            n_cready,
  input  logic            n_cwe,
  input  logic [24:0]     n_caddr,    // 64-byte beat in the channel
  input  logic            n_wvalid,   // one beat per write command, in write-command order
  output logic            n_wready,
  input  logic [511:0]    n_wdata,
  input  logic [63:0]     n_wmask,    // 1 = write the byte
  output logic            n_rvalid,   // in read-command order, no backpressure
  output logic [511:0]    n_rdata,
  output logic [15:0]     n_wdone,    // write beats taken by the controller, mod 2^16
  output logic            n_err,      // the controller broke the port contract (sticky)
  // XDMA, axi_aclk
  input  logic            xclk,
  input  logic            xrst,
  input  logic            x_awvalid,
  output logic            x_awready,
  input  logic [XIDW-1:0] x_awid,
  input  logic [31:0]     x_awaddr,
  input  logic [7:0]      x_awlen,
  input  logic            x_wvalid,
  output logic            x_wready,
  input  logic [127:0]    x_wdata,
  input  logic [15:0]     x_wstrb,
  input  logic            x_wlast,
  output logic            x_bvalid,
  input  logic            x_bready,
  output logic [XIDW-1:0] x_bid,
  output logic [1:0]      x_bresp,
  input  logic            x_arvalid,
  output logic            x_arready,
  input  logic [XIDW-1:0] x_arid,
  input  logic [31:0]     x_araddr,
  input  logic [7:0]      x_arlen,
  output logic            x_rvalid,
  input  logic            x_rready,
  output logic [XIDW-1:0] x_rid,
  output logic [127:0]    x_rdata,
  output logic [1:0]      x_rresp,
  output logic            x_rlast,
  // the controller's two native ports, uclk: port p takes the beats of the banks of parity p
  input  logic            uclk,
  input  logic            urst,
  output logic [1:0]      c_cmd_valid,
  input  logic [1:0]      c_cmd_ready,
  output logic [1:0]      c_cmd_we,
  output logic [1:0][24:0] c_cmd_addr,
  output logic [1:0]      c_wdata_valid,
  input  logic [1:0]      c_wdata_ready,
  output logic [1:0][511:0] c_wdata_data,
  output logic [1:0][63:0] c_wdata_we,    // 1 = write the byte (all ones: whole beats)
  input  logic [1:0]      c_rdata_valid,  // each port's in its command order, no backpressure;
                                          //   one port at a time
  input  logic [1:0][511:0] c_rdata_data  // one bus: port 1's is port 0's (only port 0's is read)
);
  localparam int QW = 26;                  // command: {write, beat[24:0]}
  localparam int DW = 577;                 // write data: {partial, byte enables[63:0], data[511:0]}
  localparam int CW = 16;                  // write-accept counters (beats, modulo 2^16)
  localparam int AOW = $clog2(ARD) + 1;
  localparam int XOW = $clog2(XRD) + 1;
  localparam int ASW = $clog2(ARD);        // read slots
  localparam int XSW = $clog2(XRD);
  localparam int TW  = 2 + ASW;            // read tag: {read-modify-write, xdma, slot}
  // the read tags' FIFO per port: every read in flight (ARD + XRD and a read-modify-write's), a
  // power of two (128 at the board's ARD 64, XRD 16)
  localparam int TGD = 2 ** $clog2(ARD + XRD + 1);
  initial if (XRD > ARD) $fatal(1, "otpu_mem_ch: XRD > ARD (the tag's slot)");

  function automatic logic [CW-1:0] b2g(input logic [CW-1:0] b);
    return b ^ (b >> 1);
  endfunction
  function automatic logic [CW-1:0] g2b(input logic [CW-1:0] g);
    logic [CW-1:0] b;
    b[CW-1] = g[CW-1];
    for (int i = CW - 2; i >= 0; i--) b[i] = b[i + 1] ^ g[i];
    return b;
  endfunction

  // ================================================================ resets
  // The controller's reset (urst: the core's sys reset register, which drives both channels'
  // bridges and the core's own loads) registered once here (keep), by this channel's bridge; the
  // bridge's controller side takes it (urq), a cycle after the controller. In the fused c2830d6
  // build at 133.33 MHz, crg_rst1 -> u_ch0 g_port[*].u_oq wp / rp R (fanout 500, 0 levels,
  // 6.6 ns of route, +0.059) was the worst path. The cycle in which the controller is out of
  // reset and the bridge not: every master is held (the holds last 15 cycles past urq), so no
  // command enters the queues, and the controller, reset with no reads, returns no data (checked
  // below); on the way in, the bridge runs a cycle into the controller's reset, and what it
  // queues then goes with its own reset a cycle later.
  (* keep = "true" *) logic urq = 1'b1;
  always_ff @(posedge uclk) urq <= urst;
  (* ASYNC_REG = "TRUE" *) logic a_rs1, a_rs2, x_rs1, x_rs2;    // master resets in uclk
  (* ASYNC_REG = "TRUE" *) logic a_hs1 = 1'b1, a_hs2 = 1'b1;     // holds in the masters' clocks
  (* ASYNC_REG = "TRUE" *) logic x_hs1 = 1'b1, x_hs2 = 1'b1;
  logic a_hold = 1'b1, x_hold = 1'b1;
  logic [3:0] a_hcnt, x_hcnt;
  logic a_crst = 1'b1, x_crst = 1'b1;      // the masters' sides of the bridge
  logic a_req = 1'b0, x_req = 1'b0;        // a master's reset, held until its hold is seen back
  logic [AOW-1:0] a_out;                   // reads in flight (issued, data not yet in the FIFO)
  logic [XOW-1:0] x_out;
  logic rm_busy, rm_x;                     // a read-modify-write in progress, and its master
  logic a_oc, x_oc;                        // a command of the master's in the output queues
  always_ff @(posedge uclk) begin
    a_rs1 <= a_req; a_rs2 <= a_rs1;
    x_rs1 <= x_req; x_rs2 <= x_rs1;
    a_hcnt <= (urq || a_rs2) ? 4'hF : (a_hcnt != 0) ? a_hcnt - 1'b1 : a_hcnt;
    x_hcnt <= (urq || x_rs2) ? 4'hF : (x_hcnt != 0) ? x_hcnt - 1'b1 : x_hcnt;
    a_hold <= urq || a_rs2 ||
              (a_hold && (a_hcnt != 0 || a_out != 0 || (rm_busy && !rm_x) || a_oc));
    x_hold <= urq || x_rs2 ||
              (x_hold && (x_hcnt != 0 || x_out != 0 || (rm_busy && rm_x) || x_oc));
  end
  // A reset shorter than the round trip through the synchronizers would otherwise release the
  // master's side before its hold arrives, with the old read data still in its FIFO: the request
  // stays up until the hold is seen here, and the side stays in reset until the hold is over.
  always_ff @(posedge clk) begin
    a_req <= rst || (a_req && !a_hs2);
    a_hs1 <= a_hold; a_hs2 <= a_hs1;
    a_crst <= rst || a_req || a_hs2;
  end
  always_ff @(posedge xclk) begin
    x_req <= xrst || (x_req && !x_hs2);
    x_hs1 <= x_hold; x_hs2 <= x_hs1;
    x_crst <= xrst || x_req || x_hs2;
  end

  // ================================================================ clock crossings
  logic          aq_wv, aq_wr, aq_rv, aq_rr;  logic [QW-1:0] aq_wd, aq_rd;
  logic          ad_wv, ad_wr, ad_rv, ad_rr;  logic [DW-1:0] ad_wd, ad_rd;
  logic          ar_wv, ar_wr, ar_rv, ar_rr;  logic [511:0]  ar_wd, ar_rd;
  logic          xq_wv, xq_wr, xq_rv, xq_rr;  logic [QW-1:0] xq_wd, xq_rd;
  logic          xd_wv, xd_wr, xd_rv, xd_rr;  logic [DW-1:0] xd_wd, xd_rd;
  logic          xr_wv, xr_wr, xr_rv, xr_rr;  logic [511:0]  xr_wd, xr_rd;
  logic [AOW-1:0] ar_used;
  logic [XOW-1:0] xr_used;
  logic [5:0] unused_aq, unused_ad;
  logic [$clog2(XQD):0] unused_xq, unused_xd, xq_used;
  logic [$clog2(ARD)-1:0] ar_slot;         // the read-data FIFOs' slots (out-of-order writes)
  logic [$clog2(XRD)-1:0] xr_slot;
  logic ar_cmt, xr_cmt;

  otpu_afifo #(.W(QW), .DEPTH(32)) u_aq (.wclk(clk), .wrst(a_hs2), .wvalid(aq_wv), .wready(aq_wr),
    .wdata(aq_wd), .wslot('0), .wcommit(), .wused(unused_aq), .rclk(uclk), .rrst(a_hold),
    .rvalid(aq_rv), .rready(aq_rr), .rdata(aq_rd), .rused());
  otpu_afifo #(.W(DW), .DEPTH(32), .BRAM(PAYLOAD_BRAM)) u_ad (.wclk(clk), .wrst(a_hs2), .wvalid(ad_wv), .wready(ad_wr),
    .wdata(ad_wd), .wslot('0), .wcommit(), .wused(unused_ad), .rclk(uclk), .rrst(a_hold),
    .rvalid(ad_rv), .rready(ad_rr), .rdata(ad_rd), .rused());
  // the read data, written out of order at each read's slot (the two ports return independently)
  otpu_afifo #(.W(512), .DEPTH(ARD), .OOO(1'b1), .BRAM(PAYLOAD_BRAM)) u_ar (.wclk(uclk), .wrst(a_hold), .wvalid(ar_wv),
    .wready(ar_wr), .wdata(ar_wd), .wslot(ar_slot), .wcommit(ar_cmt), .wused(ar_used), .rclk(clk),
    .rrst(a_hs2), .rvalid(ar_rv), .rready(ar_rr), .rdata(ar_rd), .rused());
  // the XDMA side's write enables start from flip-flops (RWR: a registered wready)
  otpu_afifo #(.W(QW), .DEPTH(XQD), .RWR(1'b1)) u_xq (.wclk(xclk), .wrst(x_hs2), .wvalid(xq_wv),
    .wready(xq_wr), .wdata(xq_wd), .wslot('0), .wcommit(), .wused(unused_xq), .rclk(uclk),
    .rrst(x_hold), .rvalid(xq_rv), .rready(xq_rr), .rdata(xq_rd), .rused(xq_used));
  otpu_afifo #(.W(DW), .DEPTH(XQD), .RWR(1'b1), .BRAM(PAYLOAD_BRAM)) u_xd (.wclk(xclk), .wrst(x_hs2), .wvalid(xd_wv),
    .wready(xd_wr), .wdata(xd_wd), .wslot('0), .wcommit(), .wused(unused_xd), .rclk(uclk),
    .rrst(x_hold), .rvalid(xd_rv), .rready(xd_rr), .rdata(xd_rd), .rused());
  otpu_afifo #(.W(512), .DEPTH(XRD), .OOO(1'b1), .BRAM(PAYLOAD_BRAM)) u_xr (.wclk(uclk), .wrst(x_hold), .wvalid(xr_wv),
    .wready(xr_wr), .wdata(xr_wd), .wslot(xr_slot), .wcommit(xr_cmt), .wused(xr_used), .rclk(xclk),
    .rrst(x_hs2), .rvalid(xr_rv), .rready(xr_rr), .rdata(xr_rd), .rused());

  // write beats taken by the controller, per master: the ports' counts (gray counters from uclk,
  // g_port) as synchronized and decoded in the master's clock, summed
  logic [CW-1:0] x_wacc_c;

`ifndef SYNTHESIS
  // +cdc_skew=P (tb_memch): a model of the skew set_bus_skew allows between the bits of a gray
  // count (up to a source period). In P percent of the first stage's samples each bit is the
  // count's bit a source cycle earlier or now, at random: a count that moved one bit is seen old
  // or new, one that moved two bits mixed. A bit once seen new stays new (`seen`, the stage's
  // last sample: a wire's change arrives once, so a faster destination does not see it undone).
  // A sample ahead of the count (a mix of a two-bit step) is an error
  int cdc_skew = 0;
  initial void'($value$plusargs("cdc_skew=%d", cdc_skew));
  function automatic logic [CW-1:0] cdc_smp(input string nm, input logic [CW-1:0] now,
                                            input logic [CW-1:0] was, input logic [CW-1:0] seen);
    logic [CW-1:0] m, r;
    m = (cdc_skew != 0 && int'($urandom % 100) < cdc_skew) ? CW'($urandom) & (seen ^ now) : '0;
    r = (now & ~m) | (was & m);
    if (CW'(g2b(now) - g2b(r)) >= CW'(1 << (CW - 1)))
      $error("otpu_mem_ch: %s's sample %0d ahead of the count, %0d", nm, g2b(r), g2b(now));
    return r;
  endfunction
`endif

  // ================================================================ accelerator side (clk)
  assign n_cready = !a_crst && aq_wr;
  assign aq_wv    = n_cvalid && n_cready;
  assign aq_wd    = {n_cwe, n_caddr};
  assign n_wready = !a_crst && ad_wr;
  assign ad_wv    = n_wvalid && n_wready;
  assign ad_wd    = {~&n_wmask, n_wmask, n_wdata};
  assign ar_rr    = 1'b1;
  always_ff @(posedge clk) begin
    n_rvalid <= ar_rv && !a_crst;
    n_rdata  <= ar_rd;
  end
  // the ports' counts as synchronized (g_port), summed: a cycle after their decode
  always_ff @(posedge clk)
    if (a_crst) n_wdone <= '0;
    else n_wdone <= g_port[0].a_wb + g_port[1].a_wb;

  // ================================================================ XDMA side (xclk)
  // Read bursts: one command per 64-byte beat touched; the R channel hands out the 16-byte lanes
  // from the burst's first lane. Write bursts: 16-byte beats packed into 64-byte beats.
  localparam int XRQ = XIDW + 10;
  logic       xai_wv, xai_wr, xai_rv, xai_rr;  logic [31:0] xai_rd;      // {n - 1, beat}
  logic       xwi_wv, xwi_wr, xwi_rv, xwi_rr;  logic [26:0] xwi_rd;      // {lane, beat}
  logic       xrq_wv, xrq_wr, xrq_rv, xrq_rr;  logic [XRQ-1:0] xrq_rd;   // {id, len, lane}
  logic       xbq_wv, xbq_wr, xbq_rv, xbq_rr;  logic [XIDW+6:0] xbq_rd;  // {id, n - 1}
  logic [6:0] x_arn, x_awn;                // 64-byte beats of the burst, minus one
  assign x_arn = 7'(({1'b0, x_arlen} + {7'b0, x_araddr[5:4]}) >> 2);
  assign x_awn = 7'(({1'b0, x_awlen} + {7'b0, x_awaddr[5:4]}) >> 2);
  // their heads from registers (RO): the R, B and write-packing logic starts from flip-flops
  otpu_sfifo #(.W(32), .DEPTH(4), .RO(1'b1)) u_xai (.clk(xclk), .rst(x_crst), .wvalid(xai_wv),
    .wready(xai_wr), .wdata({x_arn, x_araddr[30:6]}), .rvalid(xai_rv), .rready(xai_rr),
    .rdata(xai_rd));
  otpu_sfifo #(.W(27), .DEPTH(4), .RO(1'b1)) u_xwi (.clk(xclk), .rst(x_crst), .wvalid(xwi_wv),
    .wready(xwi_wr), .wdata({x_awaddr[5:4], x_awaddr[30:6]}), .rvalid(xwi_rv), .rready(xwi_rr),
    .rdata(xwi_rd));
  otpu_sfifo #(.W(XRQ), .DEPTH(16), .RO(1'b1)) u_xrq (.clk(xclk), .rst(x_crst), .wvalid(xrq_wv),
    .wready(xrq_wr), .wdata({x_arid, x_arlen, x_araddr[5:4]}), .rvalid(xrq_rv), .rready(xrq_rr),
    .rdata(xrq_rd));
  otpu_sfifo #(.W(XIDW + 7), .DEPTH(16), .RO(1'b1)) u_xbq (.clk(xclk), .rst(x_crst),
    .wvalid(xbq_wv), .wready(xbq_wr), .wdata({x_awid, x_awn}), .rvalid(xbq_rv), .rready(xbq_rr),
    .rdata(xbq_rd));
  assign x_arready = !x_crst && xai_wr && xrq_wr;
  assign xai_wv    = x_arvalid && x_arready;
  assign xrq_wv    = xai_wv;
  assign x_awready = !x_crst && xwi_wr && xbq_wr;
  assign xwi_wv    = x_awvalid && x_awready;
  assign xbq_wv    = xwi_wv;

  // write packing: the burst's current 64-byte beat collects its lanes; it goes out with its
  // last lane or the burst's last beat. A completed write beat goes first, else a read beat.
  logic [6:0]   x_roff, x_woff;
  logic [1:0]   x_wlane_r, x_wlane;
  logic         x_wfirst, x_wpush, x_selw, x_rlastb;
  logic [511:0] x_wbuf, x_wdata_full;
  logic [63:0]  x_wstb, x_wstb_full;
  logic [3:0]   x_wsfull;                // the lanes of x_wstb with every strobe set
  logic         x_wfull;                 // x_wstb_full all set (no AND over its 64 bits)
  assign x_wlane  = x_wfirst ? xwi_rd[26:25] : x_wlane_r;
  assign x_wpush  = x_wlane == 2'd3 || x_wlast;
  assign x_selw   = xwi_rv && x_wvalid && x_wpush;
  assign x_rlastb = x_roff == xai_rd[31:25];
  always_comb begin
    x_wdata_full = x_wbuf;
    x_wstb_full  = x_wstb;
    x_wdata_full[x_wlane * 128 +: 128] = x_wdata;
    x_wstb_full[x_wlane * 16 +: 16]    = x_wstrb;
  end
  assign xq_wv    = !x_crst && xq_wr && (x_selw ? xd_wr : xai_rv);
  assign xq_wd    = x_selw ? {1'b1, 25'(xwi_rd[24:0] + x_woff)} : {1'b0, 25'(xai_rd[24:0] + x_roff)};
  assign x_wready = !x_crst && xwi_rv && (!x_wpush || (xq_wr && xd_wr));
  assign xd_wv    = x_wvalid && x_wready && x_wpush;
  assign x_wfull  = &x_wstrb && &(x_wsfull | (4'b1 << x_wlane));
  assign xd_wd    = {~x_wfull, x_wstb_full, x_wdata_full};
  assign xai_rr   = xq_wv && !x_selw && x_rlastb;
  assign xwi_rr   = x_wvalid && x_wready && x_wlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin
      x_roff <= '0; x_woff <= '0; x_wlane_r <= '0; x_wfirst <= 1'b1; x_wbuf <= '0; x_wstb <= '0;
      x_wsfull <= '0;
    end else begin
      if (xq_wv && !x_selw) x_roff <= x_rlastb ? '0 : x_roff + 1'b1;
      if (x_wvalid && x_wready) begin
        x_wfirst  <= x_wlast;
        x_wlane_r <= x_wlane + 1'b1;
        if (x_wpush) begin
          x_woff <= x_wlast ? '0 : x_woff + 1'b1;
          x_wbuf <= '0; x_wstb <= '0; x_wsfull <= '0;
        end else begin
          x_wbuf <= x_wdata_full; x_wstb <= x_wstb_full;
          x_wsfull[x_wlane] <= &x_wstrb;
        end
      end
    end
  end

  // R: lanes of the returned 64-byte beats
  logic [7:0] x_rcnt;
  logic [1:0] x_rlane_r, x_rlane;
  logic       x_rfirst;
  assign x_rlane  = x_rfirst ? xrq_rd[1:0] : x_rlane_r;
  assign x_rvalid = xr_rv && xrq_rv;
  assign x_rdata  = xr_rd[x_rlane * 128 +: 128];
  assign x_rid    = xrq_rd[XRQ-1 -: XIDW];
  assign x_rlast  = x_rcnt == xrq_rd[9:2];
  assign x_rresp  = 2'b00;
  assign xr_rr    = x_rvalid && x_rready && (x_rlane == 2'd3 || x_rlast);
  assign xrq_rr   = x_rvalid && x_rready && x_rlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_rcnt <= '0; x_rlane_r <= '0; x_rfirst <= 1'b1; end
    else if (x_rvalid && x_rready) begin
      x_rcnt    <= x_rlast ? '0 : x_rcnt + 1'b1;
      x_rlane_r <= x_rlane + 1'b1;
      x_rfirst  <= x_rlast;
    end
  end

  // B: a burst's response once its last W beat is in and the controller has taken all its beats.
  // x_wd: the beats taken (x_wacc_c, the ports' counts as synchronized, summed) past those of the
  // bursts answered (x_wdone). Each synchronized count is a value its count had, so x_wd is never
  // negative; compared as signed all the same, so that a count read ahead (which made x_wd -1, and
  // every burst queued behind it answered at once) gives no B. x_wlb: the bursts whose WLAST was
  // taken and that have no B yet (W follows AW, so the head burst's WLAST is in when x_wlb != 0)
  logic [CW-1:0] x_wdone, x_wd;
  logic [4:0]    x_wlb;
  always_ff @(posedge xclk)
    if (x_crst) x_wacc_c <= '0;
    else x_wacc_c <= g_port[0].x_wb + g_port[1].x_wb;
  assign x_wd     = x_wacc_c - x_wdone;
  assign x_bvalid = xbq_rv && x_wlb != 0 && !x_wd[CW-1] && (x_wd[CW-2:0] > (CW - 1)'(xbq_rd[6:0]));
  assign x_bid    = xbq_rd[XIDW+6 -: XIDW];
  assign x_bresp  = 2'b00;
  assign xbq_rr   = x_bvalid && x_bready;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_wdone <= '0; x_wlb <= '0; end
    else begin
      if (x_bvalid && x_bready) x_wdone <= x_wdone + CW'(xbq_rd[6:0]) + 1'b1;
      x_wlb <= x_wlb + 5'(xwi_rr) - 5'(xbq_rr);
    end
  end

  // ================================================================ controller side (uclk)
  // Read credits (registered, one beat of margin: at most one read issues per cycle): a master
  // may issue a read while its reads not yet in its read-data FIFO (a_pend: issued, not yet
  // passed by the FIFO's write pointer) plus the FIFO's entries leave room for one more. Each read
  // takes the next slot of its master's FIFO (a_seq), which the credits keep free, and its data is
  // written there when its port returns it.
  logic a_rok, x_rok;
  logic [AOW-1:0] a_pend;
  logic [XOW-1:0] x_pend;
  logic [ASW-1:0] a_seq;
  logic [XSW-1:0] x_seq;
  always_ff @(posedge uclk) begin
    a_rok <= (a_pend + ar_used) <= AOW'(ARD - 2);
    x_rok <= (x_pend + xr_used) <= XOW'(XRD - 2);
  end

  // the arbiter: the chosen master's head command (a write with its data) goes when its port's
  // output command queue has room and, for a write, the port's output data FIFO too. Each master's
  // room (its head's port) is found alongside the pick, so go and the counts of the head that goes
  // (a_rgo: an accelerator read issued) follow the pick by a mux, not by the heads' mux (sel_x).
  logic          a_ok, x_ok, pick_x, cur_x, sel_x, go, we, part, rmw, tp;
  logic          a_room, x_room, a_rgo, x_rgo;
  logic [5:0]    run;
  logic [24:0]   addr;
  logic [DW-1:0] wd;
  logic [1:0]    oq_wv, oq_wr, of_wv, of_wr, tg_wr, tg_rv;
  logic [511:0]  of_wd;
  logic [1:0][TW-1:0] tg_rd;
  logic          rm_ret, rm_ok;
  assign a_ok = aq_rv && (aq_rd[QW-1] ? ad_rv : a_rok);
  assign x_ok = xq_rv && (xq_rd[QW-1] ? xd_rv : x_rok);
  // XDMA's batches (XT > 0). Once the accelerator has had its RUN, a ready X goes only when it has
  // waited XT cycles since its last command or has XB commands queued (x_ripe), so its FIFOs (XQD)
  // fill and its turn carries a batch: the controller turns its bus from the accelerator's reads
  // and changes rows once a batch instead of every burst. Host writes streaming during a run then
  // cost the accelerator a quarter to a half less (co-simulated layer runs: 0.20 -> 0.10 s a GB
  // written at 1 GB/s, 0.13 -> 0.08 at 2, 0.10 -> 0.075 at 3; docs/offload.md 13.19). XB lets a
  // fast stream go once its batch is in, so the batches never hold XDMA under the link's rate (the
  // wait alone gives it at most RUN commands per XT + RUN cycles: 2.8 of 3 GB/s beside a layer
  // run); 24 leaves room for what arrives at that rate while the accelerator ends its RUN. A ready
  // X still goes at once when the accelerator has nothing to issue (the card waiting on a miss),
  // and with XDMA idle the arbiter is the one without batches (XT 0).
  logic x_ripe;
  if (XT > 0) begin : g_xt
    localparam int XAW = $clog2(XT + 1);
    logic [XAW-1:0] x_age;               // cycles X has been ready since its last command
    always_ff @(posedge uclk)
      if (urq || (go && pick_x) || !x_ok) begin
        x_age  <= '0;
        x_ripe <= 1'b0;
      end else begin
        if (x_age != XAW'(XT)) x_age <= x_age + 1'b1;
        x_ripe <= x_age >= XAW'(XT - 1) || (XB > 0 && xq_used >= ($clog2(XQD) + 1)'(XB));
      end
  end else begin : g_nxt
    assign x_ripe = 1'b1;
  end
  always_comb begin
    if (!cur_x) pick_x = x_ok && (!a_ok || (run >= 6'(RUN) && x_ripe));
    else        pick_x = !a_ok || (x_ok && run < 6'(RUN));
  end
  assign sel_x = rm_busy ? rm_x : pick_x;  // a read-modify-write: its master's heads
  assign we    = sel_x ? xq_rd[QW-1] : aq_rd[QW-1];
  assign addr  = sel_x ? xq_rd[24:0] : aq_rd[24:0];
  assign wd    = sel_x ? xd_rd : ad_rd;
  assign tp    = addr[7];                  // the port: the beat's bank parity
  assign part  = we && wd[DW-1];
  assign rmw   = part;
  assign a_room = oq_wr[aq_rd[7]] && (!aq_rd[QW-1] || of_wr[aq_rd[7]]);
  assign x_room = oq_wr[xq_rd[7]] && (!xq_rd[QW-1] || of_wr[xq_rd[7]]);
  assign go    = !rm_busy && (pick_x ? x_ok && x_room : a_ok && a_room);
  assign a_rgo = !rm_busy && !pick_x && a_ok && a_room && !aq_rd[QW-1];
  assign x_rgo = !rm_busy && pick_x && x_ok && x_room && !xq_rd[QW-1];

  // read data: at most one port returns a beat in a cycle (they share the channel's data bus);
  // its tag, at the head of that port's tag FIFO, says where it goes. The core's ports carry one
  // read bus (tools/litedram/ecc_ports.py: one decoder, and each port's register behind it loads
  // every cycle, their rdata ready being tied high), so the beat is on port 0's data whichever
  // port returns it: no port mux on the valids.
  logic          rv, rp;
  logic [511:0]  rdat;
  logic [TW-1:0] rtag;
  assign rv   = |c_rdata_valid;
  assign rp   = c_rdata_valid[1];
  assign rdat = c_rdata_data[0];
  assign rtag = tg_rd[rp];

  // read-modify-write: the read goes with an RMW tag, the write's command and data stay at the
  // heads; its data merges the returning beat into the lanes not written (the same beat: the same
  // port)
  assign rm_ret = rv && rtag[TW-1];
  assign rm_ok  = rm_ret && (rm_x ? !x_hold : !a_hold);
  always_ff @(posedge uclk) begin
    if (urq) rm_busy <= 1'b0;
    else if (go && rmw) rm_busy <= 1'b1;
    else if (rm_ret) rm_busy <= 1'b0;
    if (go && rmw) rm_x <= pick_x;
  end

  assign aq_rr = (go && !pick_x && !rmw) || (rm_ret && !rm_x);
  assign xq_rr = (go && pick_x && !rmw) || (rm_ret && rm_x);
  assign ad_rr = (go && !pick_x && we && !rmw) || (rm_ret && !rm_x);
  assign xd_rr = (go && pick_x && we && !rmw) || (rm_ret && rm_x);

  // output write data: whole beats, a merged one with the read's data in the lanes not written.
  // While an RMW is in progress only its merged write enters the queues (go waits), so the merge
  // follows rm_busy, a flip-flop, rather than the returning beat's tag.
  always_comb
    for (int k = 0; k < 64; k++)
      of_wd[8 * k +: 8] = (rm_busy && !wd[512 + k]) ? rdat[8 * k +: 8] : wd[8 * k +: 8];

  // per port: the output command queue (a FIFO behind a register: the crossbar's inputs come from
  // flip-flops; a command bypasses the empty FIFO), the output write-data FIFO (pushed with the
  // write's command) and the read tags ({read-modify-write, xdma, slot}, in the port's order)
  logic [26:0]   ocn;
  logic [1:0]    opop, opw_a, opw_x, opc_a, opc_x;
  assign ocn = {rm_busy || (we && !rmw), sel_x, addr};
  for (genvar p = 0; p < 2; p++) begin : g_port
    logic        oq_rv, oq_rr, byp, oc_v;
    logic [26:0] oq_rd, oc;
    assign oq_wv[p] = (go || rm_ok) && tp == 1'(p);
    assign byp      = oq_wv[p] && !oq_rv && (!oc_v || c_cmd_ready[p]);
    assign oq_rr    = oq_rv && (!oc_v || c_cmd_ready[p]);
    otpu_sfifo #(.W(27), .DEPTH(OQ)) u_oq (.clk(uclk), .rst(urq), .wvalid(oq_wv[p] && !byp),
      .wready(oq_wr[p]), .wdata(ocn), .rvalid(oq_rv), .rready(oq_rr), .rdata(oq_rd));
    always_ff @(posedge uclk) begin
      if (urq) oc_v <= 1'b0;
      else if (!oc_v || c_cmd_ready[p]) oc_v <= oq_rv || byp;
      if (!oc_v || c_cmd_ready[p]) oc <= oq_rv ? oq_rd : ocn;
    end
    assign c_cmd_valid[p] = oc_v;
    assign c_cmd_we[p]    = oc[26];
    assign c_cmd_addr[p]  = oc[24:0];
    assign opop[p]  = oc_v && c_cmd_ready[p];
    assign opw_a[p] = opop[p] && oc[26] && !oc[25];      // a write taken, per master (n_wdone, B)
    assign opw_x[p] = opop[p] && oc[26] && oc[25];
    assign opc_a[p] = opop[p] && !oc[25];                // a command taken, per master
    assign opc_x[p] = opop[p] && oc[25];

    // the port's write beats taken, per master (n_wdone, B): at most one a cycle, so the gray
    // code (registered) moves one bit per uclk cycle; synchronized and decoded in the master's
    // clock (a_wb, x_wb; summed over the ports above). Restarted with the master's hold
    logic [CW-1:0] a_wacc, a_wacc_g, x_wacc, x_wacc_g, a_wb, x_wb;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] a_wacc_s1, a_wacc_s2;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] x_wacc_s1, x_wacc_s2;
    always_ff @(posedge uclk) begin
      if (a_hold) a_wacc <= '0; else a_wacc <= a_wacc + CW'(opw_a[p]);
      if (x_hold) x_wacc <= '0; else x_wacc <= x_wacc + CW'(opw_x[p]);
      a_wacc_g <= b2g(a_wacc);
      x_wacc_g <= b2g(x_wacc);
    end
`ifndef SYNTHESIS
    logic [CW-1:0] a_wacc_gq, x_wacc_gq;                 // (cdc_smp: the counts a cycle earlier)
    always_ff @(posedge uclk) begin a_wacc_gq <= a_wacc_g; x_wacc_gq <= x_wacc_g; end
`endif
    always_ff @(posedge clk)
      if (a_crst) begin a_wacc_s1 <= '0; a_wacc_s2 <= '0; a_wb <= '0; end
      else begin
`ifdef SYNTHESIS
        a_wacc_s1 <= a_wacc_g;
`else
        a_wacc_s1 <= cdc_smp("a_wacc", a_wacc_g, a_wacc_gq, a_wacc_s1);
`endif
        a_wacc_s2 <= a_wacc_s1; a_wb <= g2b(a_wacc_s2);
      end
    always_ff @(posedge xclk)
      if (x_crst) begin x_wacc_s1 <= '0; x_wacc_s2 <= '0; x_wb <= '0; end
      else begin
`ifdef SYNTHESIS
        x_wacc_s1 <= x_wacc_g;
`else
        x_wacc_s1 <= cdc_smp("x_wacc", x_wacc_g, x_wacc_gq, x_wacc_s1);
`endif
        x_wacc_s2 <= x_wacc_s1; x_wb <= g2b(x_wacc_s2);
      end

    assign of_wv[p] = ((go && we && !rmw) || rm_ok) && tp == 1'(p);
    otpu_sfifo #(.W(512), .DEPTH(OD)) u_of (.clk(uclk), .rst(urq), .wvalid(of_wv[p]),
      .wready(of_wr[p]), .wdata(of_wd), .rvalid(c_wdata_valid[p]), .rready(c_wdata_ready[p]),
      .rdata(c_wdata_data[p]));
    assign c_wdata_we[p] = '1;

    otpu_sfifo #(.W(TW), .DEPTH(TGD)) u_tag (.clk(uclk), .rst(urq),
      .wvalid(go && (!we || rmw) && tp == 1'(p)), .wready(tg_wr[p]),
      .wdata({rmw, pick_x, pick_x ? ASW'(x_seq) : a_seq}), .rvalid(tg_rv[p]),
      .rready(c_rdata_valid[p]), .rdata(tg_rd[p]));
  end
  // each master's commands in the output queues (a hold waits for its own to leave)
  logic [5:0] a_nq, x_nq;
  assign a_oc = a_nq != 0;
  assign x_oc = x_nq != 0;

  // a read's data to its master's slot (dropped under its hold) or to the merge
  assign ar_wv   = rv && rtag[TW-1 -: 2] == 2'b00 && !a_hold;
  assign xr_wv   = rv && rtag[TW-1 -: 2] == 2'b01 && !x_hold;
  assign ar_slot = rtag[ASW-1:0];
  assign xr_slot = rtag[XSW-1:0];
  assign ar_wd   = rdat;
  assign xr_wd   = rdat;

  always_ff @(posedge uclk) begin
    if (urq) begin
      cur_x <= 1'b0; run <= '0; a_out <= '0; x_out <= '0; a_nq <= '0; x_nq <= '0;
    end else begin
      if (go) begin
        run   <= (pick_x != cur_x) ? 6'd1 : (run == 6'd63) ? run : run + 1'b1;
        cur_x <= pick_x;
      end
      // reads in flight (issued, data not yet back), for the holds
      a_out <= a_out + AOW'(a_rgo) - AOW'(rv && rtag[TW-1 -: 2] == 2'b00);
      x_out <= x_out + XOW'(x_rgo) - XOW'(rv && rtag[TW-1 -: 2] == 2'b01);
      a_nq  <= a_nq + 6'((go || rm_ok) && !sel_x) - 6'(opc_a[0]) - 6'(opc_a[1]);
      x_nq  <= x_nq + 6'((go || rm_ok) && sel_x) - 6'(opc_x[0]) - 6'(opc_x[1]);
    end
    // reads not yet in their FIFO, and the next slot (the FIFO restarts at slot 0 on its hold)
    if (a_hold) begin a_pend <= '0; a_seq <= '0; end
    else begin
      a_pend <= a_pend + AOW'(a_rgo) - AOW'(ar_cmt);
      if (a_rgo) a_seq <= a_seq + 1'b1;
    end
    if (x_hold) begin x_pend <= '0; x_seq <= '0; end
    else begin
      x_pend <= x_pend + XOW'(x_rgo) - XOW'(xr_cmt);
      if (x_rgo) x_seq <= x_seq + 1'b1;
    end
  end

  // the controller's side of the contract, checked in the build too (STATUS AXI_ERR): read data
  // from one port at a time, each beat on a port with a read outstanding. Sticky until the
  // controller's reset; into the core clock through two flip-flops.
  logic c_err = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic e_s1 = 1'b0, e_s2 = 1'b0;
  always_ff @(posedge uclk)
    if (urq) c_err <= 1'b0;
    else if (&c_rdata_valid || |(c_rdata_valid & ~tg_rv)) c_err <= 1'b1;
  always_ff @(posedge clk) begin
    e_s1 <= c_err; e_s2 <= e_s1;
  end
  assign n_err = e_s2;

`ifndef SYNTHESIS
  // read data comes from one port at a time and always finds a tag and a free slot (the credits);
  // the merged write finds room (the arbiter has stopped since the read, whose own command has
  // left the queue)
  // the cycle the bridge's controller side is still in reset and the controller is not (urq
  // after urst): no command enters the queues, and the controller returns no read data
  always_ff @(posedge uclk)
    if (urq && !urst && (go || rm_ok || |oq_wv || |of_wv || |c_rdata_valid))
      $fatal(1, "otpu_mem_ch: a queue write or read data in the bridge's last reset cycle");
  always_ff @(posedge uclk) if (!urq) begin
    if (&c_rdata_valid) $error("otpu_mem_ch: read data from both ports in one cycle");
    if (go != (!rm_busy && (pick_x ? x_ok : a_ok) && oq_wr[tp] && (!we || of_wr[tp])))
      $error("otpu_mem_ch: go is not the chosen head's");
    if (a_rgo != (go && !we && !pick_x) || x_rgo != (go && !we && pick_x))
      $error("otpu_mem_ch: a read's issue is not go's");
    if (c_rdata_valid[1] && c_rdata_data[1] != c_rdata_data[0])
      $error("otpu_mem_ch: port 1's read data is not on port 0's bus");
    for (int p = 0; p < 2; p++)
      if (c_rdata_valid[p] && !tg_rv[p]) $error("otpu_mem_ch: port %0d read data without a tag", p);
    if (rm_ret && !rm_busy) $error("otpu_mem_ch: read-modify-write data without its read");
    if (rm_ok && (!oq_wr[tp] || !of_wr[tp])) $error("otpu_mem_ch: no room for the merged write");
    if (go && (!we || rmw) && !tg_wr[tp]) $error("otpu_mem_ch: tag FIFO full");
    if (a_pend + ar_used > AOW'(ARD)) $error("otpu_mem_ch: accelerator read slots overrun");
    if (x_pend + xr_used > XOW'(XRD)) $error("otpu_mem_ch: XDMA read slots overrun");
  end
  // a hold ends with none of its master's commands left to count (n_wdone / B restart from 0)
  logic a_hold_q, x_hold_q;
  always_ff @(posedge uclk) begin
    a_hold_q <= a_hold;
    x_hold_q <= x_hold;
    if (a_hold_q && !a_hold && a_oc) $error("otpu_mem_ch: accelerator hold over, command pending");
    if (x_hold_q && !x_hold && x_oc) $error("otpu_mem_ch: XDMA hold over, command pending");
  end
  // the synchronized counts never run ahead: XDMA's beats taken never behind its answered bursts'
  always_ff @(posedge xclk)
    if (!x_crst && x_wd[CW-1])
      $error("otpu_mem_ch: XDMA's beats taken (%0d) behind its answered bursts' (%0d)", x_wacc_c,
             x_wdone);
`endif
endmodule

// Synchronous FIFO, first-word fall-through, distributed RAM (the channel bridge's queues).
// RO = 1: rvalid, wready and the head entry from registers (their next values), so no path from
// them starts at the pointers or goes through the RAM; the same cycles (rdata differs only while
// rvalid is low).
module otpu_sfifo #(
  parameter int W = 8,
  parameter int DEPTH = 16,
  parameter bit RO = 1'b0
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

  logic [AW:0] wp, rp;
  always_ff @(posedge clk) begin
    if (rst) begin wp <= '0; rp <= '0; end
    else begin
      if (wvalid && wready) wp <= wp + 1'b1;
      if (rvalid && rready) rp <= rp + 1'b1;
    end
  end
  wire [AW-1:0] read_address = rp[AW-1:0] + AW'(RO);
  wire [W-1:0] stored_word;
`ifdef OTPU_XILINX_XPM
  xpm_memory_sdpram #(.MEMORY_SIZE(DEPTH*W), .MEMORY_PRIMITIVE("distributed"),
    .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(W), .BYTE_WRITE_WIDTH_A(W),
    .READ_DATA_WIDTH_B(W), .ADDR_WIDTH_A(AW), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(0), .WRITE_MODE_B("read_first")) u_data (
    .clka(clk), .ena(wvalid && wready), .wea(1'b1), .addra(wp[AW-1:0]), .dina(wdata),
    .clkb(clk), .enb(1'b1), .addrb(read_address), .doutb(stored_word), .regceb(1'b1),
    .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0));
`else
  (* ram_style = "distributed" *) logic [W-1:0] mem [DEPTH];
  always_ff @(posedge clk) if (wvalid && wready) mem[wp[AW-1:0]] <= wdata;
  assign stored_word = mem[read_address];
`endif
  if (RO) begin : g_ro
    // the next head: on a pop the entry after it (this cycle's write if there is none), into an
    // empty FIFO this cycle's write; the flags from the pointers after this cycle's push and pop
    logic [W-1:0]  head;
    logic [AW:0]   wp_n, rp_n;
    logic          one, rv = 1'b0, wr = 1'b1;
    assign one  = (wp - rp) == (AW + 1)'(1);
    assign wp_n = wp + (AW + 1)'(wvalid && wready);
    assign rp_n = rp + (AW + 1)'(rvalid && rready);
    always_ff @(posedge clk) begin
      if (rvalid && rready) head <= one ? wdata : stored_word;
      else if (!rvalid)     head <= wdata;
      if (rst) begin rv <= 1'b0; wr <= 1'b1; end
      else begin rv <= wp_n != rp_n; wr <= (wp_n - rp_n) != (AW + 1)'(DEPTH); end
    end
    assign rvalid = rv;
    assign wready = wr;
    assign rdata  = head;
  end else begin : g_ra
    assign wready = (wp - rp) != (AW + 1)'(DEPTH);
    assign rvalid = wp != rp;
    assign rdata  = stored_word;
  end
endmodule


// Experimental P2 channel. Two accelerator contexts (second read-only), one host,
// two physical issue/return slots. Payload is banked by physical controller port;
// a narrow issue-order FIFO per master restores OOO across ports without a
// multi-bit Gray step or a two-writer RAM. Every physical beat retains one owner
// port (PORT_BIT) for host, DMA, and both streams. Default legacy module above
// is intentionally retained unchanged for the disabled path.
// Context0 and XDMA retain the legacy command/data batching and RMW arbiter.
// Context1 can issue alongside it to the other physical port; same-port conflicts
// use round robin. A RMW freezes new issue until its merged write can be queued.
// Per-port return tags identify context0/host/context1 and RMW. Each reader owns
// a route-order FIFO reserved at issue and two BRAM payload banks, one per port.
// Up to two returns enter different banks in one uclk. One ordered return per
// context leaves on its own clock. Reset holds include both contexts' in-flight
// reads and queued physical commands; late data is discarded while held.
// The same PORT_BIT must be selected by the HBM adapter. P2 bit0 stripes adjacent
// beats; this changes ownership only, not the logical/physical HBM address map.
module otpu_mem_ch_p2 #(
  parameter int XIDW = 4,         // XDMA M_AXI ID width
  parameter int ARD  = 256,        // accelerator read-data FIFO (read credits), beats
  parameter int XRD  = 16,        // XDMA read-data FIFO, beats
  parameter int RUN  = 32,        // commands from one master before the arbiter may switch
  parameter int OQ   = 32,        // output command queue per port (and one register)
  parameter int OD   = 32,        // output write-data FIFO per port: writes issued, data not taken
  parameter int XQD  = 32,        // XDMA's command and write-data FIFOs, beats (a batch's room)
  parameter int XT   = 256,       // XDMA's batches: uclk cycles a ready X waits for one (0: none)
  parameter int XB   = 24,        // ... or until XB of its commands are queued (0: the wait alone)
  parameter bit PAYLOAD_BRAM = 1'b1,
  parameter int PORT_BIT = 0      // same beat always belongs to one native/AXI domain
) (
  // accelerator (otpu_native_dram), core clock
  input  logic            clk,
  input  logic            rst,
  input  logic            n_cvalid,
  output logic            n_cready,
  input  logic            n_cwe,
  input  logic [24:0]     n_caddr,    // 64-byte beat in the channel
  input  logic            n_wvalid,   // one beat per write command, in write-command order
  output logic            n_wready,
  input  logic [511:0]    n_wdata,
  input  logic [63:0]     n_wmask,    // 1 = write the byte
  output logic            n_rvalid,   // in read-command order, no backpressure
  output logic [511:0]    n_rdata,
  output logic [15:0]     n_wdone,    // write beats taken by the controller, mod 2^16
  output logic            n_err,      // the controller broke the port contract (sticky)
  // Second accelerator context: reads only, one ordered 64-byte beat per cycle.
  input logic n2_cvalid,
  output logic n2_cready,
  input logic [24:0] n2_caddr,
  output logic n2_rvalid,
  output logic [511:0] n2_rdata,
  // XDMA, axi_aclk
  input  logic            xclk,
  input  logic            xrst,
  input  logic            x_awvalid,
  output logic            x_awready,
  input  logic [XIDW-1:0] x_awid,
  input  logic [31:0]     x_awaddr,
  input  logic [7:0]      x_awlen,
  input  logic            x_wvalid,
  output logic            x_wready,
  input  logic [127:0]    x_wdata,
  input  logic [15:0]     x_wstrb,
  input  logic            x_wlast,
  output logic            x_bvalid,
  input  logic            x_bready,
  output logic [XIDW-1:0] x_bid,
  output logic [1:0]      x_bresp,
  input  logic            x_arvalid,
  output logic            x_arready,
  input  logic [XIDW-1:0] x_arid,
  input  logic [31:0]     x_araddr,
  input  logic [7:0]      x_arlen,
  output logic            x_rvalid,
  input  logic            x_rready,
  output logic [XIDW-1:0] x_rid,
  output logic [127:0]    x_rdata,
  output logic [1:0]      x_rresp,
  output logic            x_rlast,
  // the controller's two native ports, uclk: port p takes the beats of the banks of parity p
  input  logic            uclk,
  input  logic            urst,
  output logic [1:0]      c_cmd_valid,
  input  logic [1:0]      c_cmd_ready,
  output logic [1:0]      c_cmd_we,
  output logic [1:0][24:0] c_cmd_addr,
  output logic [1:0]      c_wdata_valid,
  input  logic [1:0]      c_wdata_ready,
  output logic [1:0][511:0] c_wdata_data,
  output logic [1:0][63:0] c_wdata_we,    // 1 = write the byte (all ones: whole beats)
  input  logic [1:0]      c_rdata_valid,  // both may be valid; each port in command order
  input  logic [1:0][511:0] c_rdata_data  // independent physical payload buses
);
  localparam int QW = 26;                  // command: {write, beat[24:0]}
  localparam int DW = 577;                 // write data: {partial, byte enables[63:0], data[511:0]}
  localparam int CW = 16;                  // write-accept counters (beats, modulo 2^16)
  localparam int AOW = $clog2(ARD) + 1;
  localparam int XOW = $clog2(XRD) + 1;
  localparam int ASW = $clog2(ARD);        // read slots
  localparam int XSW = $clog2(XRD);
  localparam int TW  = 3 + ASW;            // read tag: {read-modify-write, xdma, slot}
  // the read tags' FIFO per port: every read in flight (ARD + XRD and a read-modify-write's), a
  // power of two (128 at the board's ARD 64, XRD 16)
  localparam int TGD = 2 ** $clog2(2 * ARD + XRD + 1);
  initial if (PORT_BIT < 0 || PORT_BIT > 24) $fatal(1,"otpu_mem_ch_p2: PORT_BIT");
  initial if (XRD > ARD) $fatal(1, "otpu_mem_ch: XRD > ARD (the tag's slot)");

  function automatic logic [CW-1:0] b2g(input logic [CW-1:0] b);
    return b ^ (b >> 1);
  endfunction
  function automatic logic [CW-1:0] g2b(input logic [CW-1:0] g);
    logic [CW-1:0] b;
    b[CW-1] = g[CW-1];
    for (int i = CW - 2; i >= 0; i--) b[i] = b[i + 1] ^ g[i];
    return b;
  endfunction

  // ================================================================ resets
  // The controller's reset (urst: the core's sys reset register, which drives both channels'
  // bridges and the core's own loads) registered once here (keep), by this channel's bridge; the
  // bridge's controller side takes it (urq), a cycle after the controller. In the fused c2830d6
  // build at 133.33 MHz, crg_rst1 -> u_ch0 g_port[*].u_oq wp / rp R (fanout 500, 0 levels,
  // 6.6 ns of route, +0.059) was the worst path. The cycle in which the controller is out of
  // reset and the bridge not: every master is held (the holds last 15 cycles past urq), so no
  // command enters the queues, and the controller, reset with no reads, returns no data (checked
  // below); on the way in, the bridge runs a cycle into the controller's reset, and what it
  // queues then goes with its own reset a cycle later.
  (* keep = "true" *) logic urq = 1'b1;
  always_ff @(posedge uclk) urq <= urst;
  (* ASYNC_REG = "TRUE" *) logic a_rs1, a_rs2, x_rs1, x_rs2;    // master resets in uclk
  (* ASYNC_REG = "TRUE" *) logic a_hs1 = 1'b1, a_hs2 = 1'b1;     // holds in the masters' clocks
  (* ASYNC_REG = "TRUE" *) logic x_hs1 = 1'b1, x_hs2 = 1'b1;
  logic a_hold = 1'b1, x_hold = 1'b1;
  logic [3:0] a_hcnt, x_hcnt;
  logic a_crst = 1'b1, x_crst = 1'b1;      // the masters' sides of the bridge
  logic a_req = 1'b0, x_req = 1'b0;        // a master's reset, held until its hold is seen back
  logic [AOW-1:0] a_out;                   // reads in flight (issued, data not yet in the FIFO)
  logic [AOW-1:0] a2_out;
  logic [XOW-1:0] x_out;
  logic rm_busy, rm_x;                     // a read-modify-write in progress, and its master
  logic a_oc, x_oc;                        // a command of the master's in the output queues
  always_ff @(posedge uclk) begin
    a_rs1 <= a_req; a_rs2 <= a_rs1;
    x_rs1 <= x_req; x_rs2 <= x_rs1;
    a_hcnt <= (urq || a_rs2) ? 4'hF : (a_hcnt != 0) ? a_hcnt - 1'b1 : a_hcnt;
    x_hcnt <= (urq || x_rs2) ? 4'hF : (x_hcnt != 0) ? x_hcnt - 1'b1 : x_hcnt;
    a_hold <= urq || a_rs2 ||
              (a_hold && (a_hcnt != 0 || a_out != 0 || a2_out != 0 || (rm_busy && !rm_x) || a_oc));
    x_hold <= urq || x_rs2 ||
              (x_hold && (x_hcnt != 0 || x_out != 0 || (rm_busy && rm_x) || x_oc));
  end
  // A reset shorter than the round trip through the synchronizers would otherwise release the
  // master's side before its hold arrives, with the old read data still in its FIFO: the request
  // stays up until the hold is seen here, and the side stays in reset until the hold is over.
  always_ff @(posedge clk) begin
    a_req <= rst || (a_req && !a_hs2);
    a_hs1 <= a_hold; a_hs2 <= a_hs1;
    a_crst <= rst || a_req || a_hs2;
  end
  always_ff @(posedge xclk) begin
    x_req <= xrst || (x_req && !x_hs2);
    x_hs1 <= x_hold; x_hs2 <= x_hs1;
    x_crst <= xrst || x_req || x_hs2;
  end

  // ================================================================ clock crossings
  logic          aq_wv, aq_wr, aq_rv, aq_rr;  logic [QW-1:0] aq_wd, aq_rd;
  logic          ad_wv, ad_wr, ad_rv, ad_rr;  logic [DW-1:0] ad_wd, ad_rd;
  logic          ar_wv, ar_wr, ar_rv, ar_rr;  logic [511:0]  ar_wd, ar_rd;
  logic          xq_wv, xq_wr, xq_rv, xq_rr;  logic [QW-1:0] xq_wd, xq_rd;
  logic          xd_wv, xd_wr, xd_rv, xd_rr;  logic [DW-1:0] xd_wd, xd_rd;
  logic          xr_wv, xr_wr, xr_rv, xr_rr;  logic [511:0]  xr_wd, xr_rd;
  logic [AOW-1:0] ar_used;
  logic [XOW-1:0] xr_used;
  logic [$clog2(XQD):0] xq_used;
  logic [$clog2(ARD)-1:0] ar_slot;         // the read-data FIFOs' slots (out-of-order writes)
  logic [$clog2(XRD)-1:0] xr_slot;
  logic ar_cmt, xr_cmt;

  otpu_p2_request_fifo #(.W(QW), .DEPTH(32)) u_aq (.wclk(clk), .wrst(a_hs2), .wvalid(aq_wv), .wready(aq_wr),
    .wdata(aq_wd), .rclk(uclk), .rrst(a_hold),
    .rvalid(aq_rv), .rready(aq_rr), .rdata(aq_rd), .rused());
  otpu_p2_request_fifo #(.W(DW), .DEPTH(32), .BRAM(PAYLOAD_BRAM)) u_ad (.wclk(clk), .wrst(a_hs2), .wvalid(ad_wv), .wready(ad_wr),
    .wdata(ad_wd), .rclk(uclk), .rrst(a_hold),
    .rvalid(ad_rv), .rready(ad_rr), .rdata(ad_rd), .rused());
  // the read data, written out of order at each read's slot (the two ports return independently)
  logic [1:0] ret_a, ret_x, ret_a2;
  logic a2_rok, a2_rv, a2_go, a2_wr;
  logic [24:0] a2_addr;
  logic [AOW-1:0] a2_used;
  logic [1:0] last2;
  logic tp2, a2_want, legacy_want;
  otpu_p2_request_fifo #(.W(25),.DEPTH(32)) u_a2q (
    .wclk(clk),.wrst(a_hs2),.wvalid(n2_cvalid && n2_cready),.wready(a2_wr),
    .wdata(n2_caddr),.rclk(uclk),.rrst(a_hold),
    .rvalid(a2_rv),.rready(a2_go),.rdata(a2_addr),.rused());
  assign n2_cready = !a_crst && a2_wr;
  otpu_mem_return #(.DEPTH(ARD),.BRAM(PAYLOAD_BRAM),.XPM_PAYLOAD(1)) u_ar (
    .wclk(uclk),.wrst(a_hold),.issue(a_rgo),.port_(tp),.ready(ar_wr),.used(ar_used),
    .valid(ret_a),.data(c_rdata_data),.rclk(clk),.rrst(a_hs2),.rready(ar_rr),
    .rvalid(ar_rv),.rdata(ar_rd),.bpop());
  otpu_mem_return #(.DEPTH(ARD),.BRAM(PAYLOAD_BRAM),.XPM_PAYLOAD(1)) u_a2r (
    .wclk(uclk),.wrst(a_hold),.issue(a2_go),.port_(tp2),.ready(a2_rok),.used(a2_used),
    .valid(ret_a2),.data(c_rdata_data),.rclk(clk),.rrst(a_hs2),.rready(1'b1),
    .rvalid(a2_rvalid),.rdata(a2_rdata),.bpop());
  logic a2_rvalid;
  logic [511:0] a2_rdata;
  always_ff @(posedge clk) begin
    n2_rvalid <= a2_rvalid && !a_crst;
    n2_rdata <= a2_rdata;
  end
  // the XDMA side's write enables start from flip-flops (RWR: a registered wready)
  otpu_p2_request_fifo #(.W(QW), .DEPTH(XQD), .RWR(1'b1)) u_xq (.wclk(xclk), .wrst(x_hs2), .wvalid(xq_wv),
    .wready(xq_wr), .wdata(xq_wd), .rclk(uclk),
    .rrst(x_hold), .rvalid(xq_rv), .rready(xq_rr), .rdata(xq_rd), .rused(xq_used));
  otpu_p2_request_fifo #(.W(DW), .DEPTH(XQD), .RWR(1'b1), .BRAM(PAYLOAD_BRAM)) u_xd (.wclk(xclk), .wrst(x_hs2), .wvalid(xd_wv),
    .wready(xd_wr), .wdata(xd_wd), .rclk(uclk),
    .rrst(x_hold), .rvalid(xd_rv), .rready(xd_rr), .rdata(xd_rd), .rused());
  otpu_mem_return #(.DEPTH(XRD),.BRAM(PAYLOAD_BRAM),.XPM_PAYLOAD(1)) u_xr (
    .wclk(uclk),.wrst(x_hold),.issue(x_rgo),.port_(tp),.ready(xr_wr),.used(xr_used),
    .valid(ret_x),.data(c_rdata_data),.rclk(xclk),.rrst(x_hs2),.rready(xr_rr),
    .rvalid(xr_rv),.rdata(xr_rd),.bpop());

  // write beats taken by the controller, per master: the ports' counts (gray counters from uclk,
  // g_port) as synchronized and decoded in the master's clock, summed
  logic [CW-1:0] x_wacc_c;

`ifndef SYNTHESIS
  // +cdc_skew=P (tb_memch): a model of the skew set_bus_skew allows between the bits of a gray
  // count (up to a source period). In P percent of the first stage's samples each bit is the
  // count's bit a source cycle earlier or now, at random: a count that moved one bit is seen old
  // or new, one that moved two bits mixed. A bit once seen new stays new (`seen`, the stage's
  // last sample: a wire's change arrives once, so a faster destination does not see it undone).
  // A sample ahead of the count (a mix of a two-bit step) is an error
  int cdc_skew = 0;
  initial void'($value$plusargs("cdc_skew=%d", cdc_skew));
  function automatic logic [CW-1:0] cdc_smp(input string nm, input logic [CW-1:0] now,
                                            input logic [CW-1:0] was, input logic [CW-1:0] seen);
    logic [CW-1:0] m, r;
    m = (cdc_skew != 0 && int'($urandom % 100) < cdc_skew) ? CW'($urandom) & (seen ^ now) : '0;
    r = (now & ~m) | (was & m);
    if (CW'(g2b(now) - g2b(r)) >= CW'(1 << (CW - 1)))
      $error("otpu_mem_ch: %s's sample %0d ahead of the count, %0d", nm, g2b(r), g2b(now));
    return r;
  endfunction
`endif

  // ================================================================ accelerator side (clk)
  assign n_cready = !a_crst && aq_wr;
  assign aq_wv    = n_cvalid && n_cready;
  assign aq_wd    = {n_cwe, n_caddr};
  assign n_wready = !a_crst && ad_wr;
  assign ad_wv    = n_wvalid && n_wready;
  assign ad_wd    = {~&n_wmask, n_wmask, n_wdata};
  assign ar_rr    = 1'b1;
  always_ff @(posedge clk) begin
    n_rvalid <= ar_rv && !a_crst;
    n_rdata  <= ar_rd;
  end
  // the ports' counts as synchronized (g_port), summed: a cycle after their decode
  always_ff @(posedge clk)
    if (a_crst) n_wdone <= '0;
    else n_wdone <= g_port[0].a_wb + g_port[1].a_wb;

  // ================================================================ XDMA side (xclk)
  // Read bursts: one command per 64-byte beat touched; the R channel hands out the 16-byte lanes
  // from the burst's first lane. Write bursts: 16-byte beats packed into 64-byte beats.
  localparam int XRQ = XIDW + 10;
  logic       xai_wv, xai_wr, xai_rv, xai_rr;  logic [31:0] xai_rd;      // {n - 1, beat}
  logic       xwi_wv, xwi_wr, xwi_rv, xwi_rr;  logic [26:0] xwi_rd;      // {lane, beat}
  logic       xrq_wv, xrq_wr, xrq_rv, xrq_rr;  logic [XRQ-1:0] xrq_rd;   // {id, len, lane}
  logic       xbq_wv, xbq_wr, xbq_rv, xbq_rr;  logic [XIDW+6:0] xbq_rd;  // {id, n - 1}
  logic [6:0] x_arn, x_awn;                // 64-byte beats of the burst, minus one
  assign x_arn = 7'(({1'b0, x_arlen} + {7'b0, x_araddr[5:4]}) >> 2);
  assign x_awn = 7'(({1'b0, x_awlen} + {7'b0, x_awaddr[5:4]}) >> 2);
  // their heads from registers (RO): the R, B and write-packing logic starts from flip-flops
  otpu_sfifo #(.W(32), .DEPTH(4), .RO(1'b1)) u_xai (.clk(xclk), .rst(x_crst), .wvalid(xai_wv),
    .wready(xai_wr), .wdata({x_arn, x_araddr[30:6]}), .rvalid(xai_rv), .rready(xai_rr),
    .rdata(xai_rd));
  otpu_sfifo #(.W(27), .DEPTH(4), .RO(1'b1)) u_xwi (.clk(xclk), .rst(x_crst), .wvalid(xwi_wv),
    .wready(xwi_wr), .wdata({x_awaddr[5:4], x_awaddr[30:6]}), .rvalid(xwi_rv), .rready(xwi_rr),
    .rdata(xwi_rd));
  otpu_sfifo #(.W(XRQ), .DEPTH(16), .RO(1'b1)) u_xrq (.clk(xclk), .rst(x_crst), .wvalid(xrq_wv),
    .wready(xrq_wr), .wdata({x_arid, x_arlen, x_araddr[5:4]}), .rvalid(xrq_rv), .rready(xrq_rr),
    .rdata(xrq_rd));
  otpu_sfifo #(.W(XIDW + 7), .DEPTH(16), .RO(1'b1)) u_xbq (.clk(xclk), .rst(x_crst),
    .wvalid(xbq_wv), .wready(xbq_wr), .wdata({x_awid, x_awn}), .rvalid(xbq_rv), .rready(xbq_rr),
    .rdata(xbq_rd));
  assign x_arready = !x_crst && xai_wr && xrq_wr;
  assign xai_wv    = x_arvalid && x_arready;
  assign xrq_wv    = xai_wv;
  assign x_awready = !x_crst && xwi_wr && xbq_wr;
  assign xwi_wv    = x_awvalid && x_awready;
  assign xbq_wv    = xwi_wv;

  // write packing: the burst's current 64-byte beat collects its lanes; it goes out with its
  // last lane or the burst's last beat. A completed write beat goes first, else a read beat.
  logic [6:0]   x_roff, x_woff;
  logic [1:0]   x_wlane_r, x_wlane;
  logic         x_wfirst, x_wpush, x_selw, x_rlastb;
  logic [511:0] x_wbuf, x_wdata_full;
  logic [63:0]  x_wstb, x_wstb_full;
  logic [3:0]   x_wsfull;                // the lanes of x_wstb with every strobe set
  logic         x_wfull;                 // x_wstb_full all set (no AND over its 64 bits)
  assign x_wlane  = x_wfirst ? xwi_rd[26:25] : x_wlane_r;
  assign x_wpush  = x_wlane == 2'd3 || x_wlast;
  assign x_selw   = xwi_rv && x_wvalid && x_wpush;
  assign x_rlastb = x_roff == xai_rd[31:25];
  always_comb begin
    x_wdata_full = x_wbuf;
    x_wstb_full  = x_wstb;
    x_wdata_full[x_wlane * 128 +: 128] = x_wdata;
    x_wstb_full[x_wlane * 16 +: 16]    = x_wstrb;
  end
  assign xq_wv    = !x_crst && xq_wr && (x_selw ? xd_wr : xai_rv);
  assign xq_wd    = x_selw ? {1'b1, 25'(xwi_rd[24:0] + x_woff)} : {1'b0, 25'(xai_rd[24:0] + x_roff)};
  assign x_wready = !x_crst && xwi_rv && (!x_wpush || (xq_wr && xd_wr));
  assign xd_wv    = x_wvalid && x_wready && x_wpush;
  assign x_wfull  = &x_wstrb && &(x_wsfull | (4'b1 << x_wlane));
  assign xd_wd    = {~x_wfull, x_wstb_full, x_wdata_full};
  assign xai_rr   = xq_wv && !x_selw && x_rlastb;
  assign xwi_rr   = x_wvalid && x_wready && x_wlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin
      x_roff <= '0; x_woff <= '0; x_wlane_r <= '0; x_wfirst <= 1'b1; x_wbuf <= '0; x_wstb <= '0;
      x_wsfull <= '0;
    end else begin
      if (xq_wv && !x_selw) x_roff <= x_rlastb ? '0 : x_roff + 1'b1;
      if (x_wvalid && x_wready) begin
        x_wfirst  <= x_wlast;
        x_wlane_r <= x_wlane + 1'b1;
        if (x_wpush) begin
          x_woff <= x_wlast ? '0 : x_woff + 1'b1;
          x_wbuf <= '0; x_wstb <= '0; x_wsfull <= '0;
        end else begin
          x_wbuf <= x_wdata_full; x_wstb <= x_wstb_full;
          x_wsfull[x_wlane] <= &x_wstrb;
        end
      end
    end
  end

  // R: lanes of the returned 64-byte beats
  logic [7:0] x_rcnt;
  logic [1:0] x_rlane_r, x_rlane;
  logic       x_rfirst;
  assign x_rlane  = x_rfirst ? xrq_rd[1:0] : x_rlane_r;
  assign x_rvalid = xr_rv && xrq_rv;
  assign x_rdata  = xr_rd[x_rlane * 128 +: 128];
  assign x_rid    = xrq_rd[XRQ-1 -: XIDW];
  assign x_rlast  = x_rcnt == xrq_rd[9:2];
  assign x_rresp  = 2'b00;
  assign xr_rr    = x_rvalid && x_rready && (x_rlane == 2'd3 || x_rlast);
  assign xrq_rr   = x_rvalid && x_rready && x_rlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_rcnt <= '0; x_rlane_r <= '0; x_rfirst <= 1'b1; end
    else if (x_rvalid && x_rready) begin
      x_rcnt    <= x_rlast ? '0 : x_rcnt + 1'b1;
      x_rlane_r <= x_rlane + 1'b1;
      x_rfirst  <= x_rlast;
    end
  end

  // B: a burst's response once its last W beat is in and the controller has taken all its beats.
  // x_wd: the beats taken (x_wacc_c, the ports' counts as synchronized, summed) past those of the
  // bursts answered (x_wdone). Each synchronized count is a value its count had, so x_wd is never
  // negative; compared as signed all the same, so that a count read ahead (which made x_wd -1, and
  // every burst queued behind it answered at once) gives no B. x_wlb: the bursts whose WLAST was
  // taken and that have no B yet (W follows AW, so the head burst's WLAST is in when x_wlb != 0)
  logic [CW-1:0] x_wdone, x_wd;
  logic [4:0]    x_wlb;
  always_ff @(posedge xclk)
    if (x_crst) x_wacc_c <= '0;
    else x_wacc_c <= g_port[0].x_wb + g_port[1].x_wb;
  assign x_wd     = x_wacc_c - x_wdone;
  assign x_bvalid = xbq_rv && x_wlb != 0 && !x_wd[CW-1] && (x_wd[CW-2:0] > (CW - 1)'(xbq_rd[6:0]));
  assign x_bid    = xbq_rd[XIDW+6 -: XIDW];
  assign x_bresp  = 2'b00;
  assign xbq_rr   = x_bvalid && x_bready;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_wdone <= '0; x_wlb <= '0; end
    else begin
      if (x_bvalid && x_bready) x_wdone <= x_wdone + CW'(xbq_rd[6:0]) + 1'b1;
      x_wlb <= x_wlb + 5'(xwi_rr) - 5'(xbq_rr);
    end
  end

  // ================================================================ controller side (uclk)
  // Read credits (registered, one beat of margin: at most one read issues per cycle): a master
  // may issue a read while its reads not yet in its read-data FIFO (a_pend: issued, not yet
  // passed by the FIFO's write pointer) plus the FIFO's entries leave room for one more. Each read
  // takes the next slot of its master's FIFO (a_seq), which the credits keep free, and its data is
  // written there when its port returns it.
  logic a_rok, x_rok;
  logic [AOW-1:0] a_pend;
  logic [XOW-1:0] x_pend;
  logic [ASW-1:0] a_seq;
  logic [XSW-1:0] x_seq;
  always_ff @(posedge uclk) begin
    a_rok <= (a_pend + ar_used) <= AOW'(ARD - 2);
    x_rok <= (x_pend + xr_used) <= XOW'(XRD - 2);
  end

  // the arbiter: the chosen master's head command (a write with its data) goes when its port's
  // output command queue has room and, for a write, the port's output data FIFO too. Each master's
  // room (its head's port) is found alongside the pick, so go and the counts of the head that goes
  // (a_rgo: an accelerator read issued) follow the pick by a mux, not by the heads' mux (sel_x).
  logic          a_ok, x_ok, pick_x, cur_x, sel_x, go, we, part, rmw, tp;
  logic          a_room, x_room, a_rgo, x_rgo;
  logic [5:0]    run;
  logic [24:0]   addr;
  logic [DW-1:0] wd;
  logic [1:0]    oq_wv, oq_wr, of_wv, of_wr, tg_wr, tg_rv;
  logic [511:0]  of_wd;
  logic [1:0][TW-1:0] tg_rd;
  logic          rm_ret, rm_ok;
  assign a_ok = aq_rv && (aq_rd[QW-1] ? ad_rv : a_rok);
  assign x_ok = xq_rv && (xq_rd[QW-1] ? xd_rv : x_rok);
  // XDMA's batches (XT > 0). Once the accelerator has had its RUN, a ready X goes only when it has
  // waited XT cycles since its last command or has XB commands queued (x_ripe), so its FIFOs (XQD)
  // fill and its turn carries a batch: the controller turns its bus from the accelerator's reads
  // and changes rows once a batch instead of every burst. Host writes streaming during a run then
  // cost the accelerator a quarter to a half less (co-simulated layer runs: 0.20 -> 0.10 s a GB
  // written at 1 GB/s, 0.13 -> 0.08 at 2, 0.10 -> 0.075 at 3; docs/offload.md 13.19). XB lets a
  // fast stream go once its batch is in, so the batches never hold XDMA under the link's rate (the
  // wait alone gives it at most RUN commands per XT + RUN cycles: 2.8 of 3 GB/s beside a layer
  // run); 24 leaves room for what arrives at that rate while the accelerator ends its RUN. A ready
  // X still goes at once when the accelerator has nothing to issue (the card waiting on a miss),
  // and with XDMA idle the arbiter is the one without batches (XT 0).
  logic x_ripe;
  if (XT > 0) begin : g_xt
    localparam int XAW = $clog2(XT + 1);
    logic [XAW-1:0] x_age;               // cycles X has been ready since its last command
    always_ff @(posedge uclk)
      if (urq || (go && pick_x) || !x_ok) begin
        x_age  <= '0;
        x_ripe <= 1'b0;
      end else begin
        if (x_age != XAW'(XT)) x_age <= x_age + 1'b1;
        x_ripe <= x_age >= XAW'(XT - 1) || (XB > 0 && xq_used >= ($clog2(XQD) + 1)'(XB));
      end
  end else begin : g_nxt
    assign x_ripe = 1'b1;
  end
  always_comb begin
    if (!cur_x) pick_x = x_ok && (!a_ok || (run >= 6'(RUN) && x_ripe));
    else        pick_x = !a_ok || (x_ok && run < 6'(RUN));
  end
  assign sel_x = rm_busy ? rm_x : pick_x;  // a read-modify-write: its master's heads
  assign we    = sel_x ? xq_rd[QW-1] : aq_rd[QW-1];
  assign addr  = sel_x ? xq_rd[24:0] : aq_rd[24:0];
  assign wd    = sel_x ? xd_rd : ad_rd;
  assign tp    = addr[PORT_BIT];                  // the port: the beat's bank parity
  assign part  = we && wd[DW-1];
  assign rmw   = part;
  assign a_room = oq_wr[aq_rd[PORT_BIT]] && (!aq_rd[QW-1] || of_wr[aq_rd[PORT_BIT]]);
  assign x_room = oq_wr[xq_rd[PORT_BIT]] && (!xq_rd[QW-1] || of_wr[xq_rd[PORT_BIT]]);
  assign tp2 = a2_addr[PORT_BIT];
  assign a2_want = !rm_busy && !a_hold && a2_rv && a2_rok && oq_wr[tp2] && tg_wr[tp2];
  assign legacy_want = !rm_busy && (pick_x ? x_ok && x_room : a_ok && a_room);
  // Per physical port round robin at a conflict; otherwise two issue slots/cycle.
  assign go = legacy_want && !(a2_want && tp2 == tp && !last2[tp]);
  assign a2_go = a2_want && !(go && tp2 == tp);
  assign a_rgo = go && !we && !pick_x;
  assign x_rgo = go && !we && pick_x;
  always_ff @(posedge uclk)
    if (urq) last2 <= '0;
    else begin
      if (go || rm_ok) last2[tp] <= 1'b0;
      if (a2_go) last2[tp2] <= 1'b1;
    end

  // RMW return chooses its tagged physical port even alongside another context's
  // normal response on the other port. Normal returns enter their bank directly.
  logic          rv, rp;
  logic [511:0]  rdat;
  logic [TW-1:0] rtag;
  assign rv   = |c_rdata_valid;
  assign rp   = c_rdata_valid[1] && tg_rd[1][TW-1];
  assign rdat = c_rdata_data[rp];
  assign rtag = tg_rd[rp];

  // read-modify-write: the read goes with an RMW tag, the write's command and data stay at the
  // heads; its data merges the returning beat into the lanes not written (the same beat: the same
  // port)
  assign rm_ret = (c_rdata_valid[0] && tg_rd[0][TW-1]) ||
                  (c_rdata_valid[1] && tg_rd[1][TW-1]);
  assign rm_ok  = rm_ret && (rm_x ? !x_hold : !a_hold);
  always_ff @(posedge uclk) begin
    if (urq) rm_busy <= 1'b0;
    else if (go && rmw) rm_busy <= 1'b1;
    else if (rm_ret) rm_busy <= 1'b0;
    if (go && rmw) rm_x <= pick_x;
  end

  assign aq_rr = (go && !pick_x && !rmw) || (rm_ret && !rm_x);
  assign xq_rr = (go && pick_x && !rmw) || (rm_ret && rm_x);
  assign ad_rr = (go && !pick_x && we && !rmw) || (rm_ret && !rm_x);
  assign xd_rr = (go && pick_x && we && !rmw) || (rm_ret && rm_x);

  // output write data: whole beats, a merged one with the read's data in the lanes not written.
  // While an RMW is in progress only its merged write enters the queues (go waits), so the merge
  // follows rm_busy, a flip-flop, rather than the returning beat's tag.
  always_comb
    for (int k = 0; k < 64; k++)
      of_wd[8 * k +: 8] = (rm_busy && !wd[512 + k]) ? rdat[8 * k +: 8] : wd[8 * k +: 8];

  // per port: the output command queue (a FIFO behind a register: the crossbar's inputs come from
  // flip-flops; a command bypasses the empty FIFO), the output write-data FIFO (pushed with the
  // write's command) and the read tags ({read-modify-write, xdma, slot}, in the port's order)
  logic [27:0]   ocn [2];
  logic [1:0]    opop, opw_a, opw_x, opc_a, opc_x, opc_a2;
  always_comb for (int p = 0; p < 2; p++)
    ocn[p] = (a2_go && tp2 == 1'(p)) ? {1'b0,2'b10,a2_addr} :
                                      {rm_busy || (we && !rmw),1'b0,sel_x,addr};
  for (genvar p = 0; p < 2; p++) begin : g_port
    logic        oq_rv, oq_rr, byp, oc_v;
    logic [27:0] oq_rd, oc;
    assign oq_wv[p] = ((go || rm_ok) && tp == 1'(p)) || (a2_go && tp2 == 1'(p));
    assign byp      = oq_wv[p] && !oq_rv && (!oc_v || c_cmd_ready[p]);
    assign oq_rr    = oq_rv && (!oc_v || c_cmd_ready[p]);
    otpu_sfifo #(.W(28), .DEPTH(OQ)) u_oq (.clk(uclk), .rst(urq), .wvalid(oq_wv[p] && !byp),
      .wready(oq_wr[p]), .wdata(ocn[p]), .rvalid(oq_rv), .rready(oq_rr), .rdata(oq_rd));
    always_ff @(posedge uclk) begin
      if (urq) oc_v <= 1'b0;
      else if (!oc_v || c_cmd_ready[p]) oc_v <= oq_rv || byp;
      if (!oc_v || c_cmd_ready[p]) oc <= oq_rv ? oq_rd : ocn[p];
    end
    assign c_cmd_valid[p] = oc_v;
    assign c_cmd_we[p]    = oc[27];
    assign c_cmd_addr[p]  = oc[24:0];
    assign opop[p]  = oc_v && c_cmd_ready[p];
    assign opw_a[p] = opop[p] && oc[27] && !oc[25];      // a write taken, per master (n_wdone, B)
    assign opw_x[p] = opop[p] && oc[27] && oc[25];
    assign opc_a[p] = opop[p] && !oc[25] && !oc[26];                // a command taken, per master
    assign opc_x[p] = opop[p] && oc[25];
    assign opc_a2[p] = opop[p] && oc[26];

    // the port's write beats taken, per master (n_wdone, B): at most one a cycle, so the gray
    // code (registered) moves one bit per uclk cycle; synchronized and decoded in the master's
    // clock (a_wb, x_wb; summed over the ports above). Restarted with the master's hold
    logic [CW-1:0] a_wacc, a_wacc_g, x_wacc, x_wacc_g, a_wb, x_wb;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] a_wacc_s1, a_wacc_s2;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] x_wacc_s1, x_wacc_s2;
    always_ff @(posedge uclk) begin
      if (a_hold) a_wacc <= '0; else a_wacc <= a_wacc + CW'(opw_a[p]);
      if (x_hold) x_wacc <= '0; else x_wacc <= x_wacc + CW'(opw_x[p]);
      a_wacc_g <= b2g(a_wacc);
      x_wacc_g <= b2g(x_wacc);
    end
`ifndef SYNTHESIS
    logic [CW-1:0] a_wacc_gq, x_wacc_gq;                 // (cdc_smp: the counts a cycle earlier)
    always_ff @(posedge uclk) begin a_wacc_gq <= a_wacc_g; x_wacc_gq <= x_wacc_g; end
`endif
    always_ff @(posedge clk)
      if (a_crst) begin a_wacc_s1 <= '0; a_wacc_s2 <= '0; a_wb <= '0; end
      else begin
`ifdef SYNTHESIS
        a_wacc_s1 <= a_wacc_g;
`else
        a_wacc_s1 <= cdc_smp("a_wacc", a_wacc_g, a_wacc_gq, a_wacc_s1);
`endif
        a_wacc_s2 <= a_wacc_s1; a_wb <= g2b(a_wacc_s2);
      end
    always_ff @(posedge xclk)
      if (x_crst) begin x_wacc_s1 <= '0; x_wacc_s2 <= '0; x_wb <= '0; end
      else begin
`ifdef SYNTHESIS
        x_wacc_s1 <= x_wacc_g;
`else
        x_wacc_s1 <= cdc_smp("x_wacc", x_wacc_g, x_wacc_gq, x_wacc_s1);
`endif
        x_wacc_s2 <= x_wacc_s1; x_wb <= g2b(x_wacc_s2);
      end

    assign of_wv[p] = ((go && we && !rmw) || rm_ok) && tp == 1'(p);
    otpu_sfifo #(.W(512), .DEPTH(OD)) u_of (.clk(uclk), .rst(urq), .wvalid(of_wv[p]),
      .wready(of_wr[p]), .wdata(of_wd), .rvalid(c_wdata_valid[p]), .rready(c_wdata_ready[p]),
      .rdata(c_wdata_data[p]));
    assign c_wdata_we[p] = '1;

    otpu_sfifo #(.W(TW), .DEPTH(TGD)) u_tag (.clk(uclk), .rst(urq),
      .wvalid((go && (!we || rmw) && tp == 1'(p)) || (a2_go && tp2 == 1'(p))), .wready(tg_wr[p]),
      .wdata((a2_go && tp2 == 1'(p)) ? {1'b0,2'b10,{ASW{1'b0}}} :
              {rmw,1'b0,pick_x,pick_x ? ASW'(x_seq) : a_seq}), .rvalid(tg_rv[p]),
      .rready(c_rdata_valid[p]), .rdata(tg_rd[p]));
  end
  // each master's commands in the output queues (a hold waits for its own to leave)
  localparam int NQW=$clog2(2*(OQ+1)+1);
  logic [NQW-1:0] a_nq, x_nq, a2_nq;
  assign a_oc = a_nq != 0 || a2_nq != 0;
  assign x_oc = x_nq != 0;

  for (genvar p = 0; p < 2; p++) begin : g_return
    assign ret_a[p] = c_rdata_valid[p] && !tg_rd[p][TW-1] && tg_rd[p][TW-2 -: 2] == 2'b00 && !a_hold;
    assign ret_x[p] = c_rdata_valid[p] && !tg_rd[p][TW-1] && tg_rd[p][TW-2 -: 2] == 2'b01 && !x_hold;
    assign ret_a2[p]= c_rdata_valid[p] && !tg_rd[p][TW-1] && tg_rd[p][TW-2 -: 2] == 2'b10 && !a_hold;
  end
  // Reservation/retirement is the route FIFO's Gray-pointer occupancy.
  assign ar_cmt = a_rgo;
  assign xr_cmt = x_rgo;

  always_ff @(posedge uclk) begin
    if (urq) begin
      cur_x <= 1'b0; run <= '0; a_out <= '0; a2_out <= '0; x_out <= '0; a_nq <= '0; x_nq <= '0; a2_nq <= '0;
    end else begin
      if (go) begin
        run   <= (pick_x != cur_x) ? 6'd1 : (run == 6'd63) ? run : run + 1'b1;
        cur_x <= pick_x;
      end
      a2_out <= a2_out + AOW'(a2_go)
        - AOW'(c_rdata_valid[0] && !tg_rd[0][TW-1] && tg_rd[0][TW-2 -: 2] == 2'b10)
        - AOW'(c_rdata_valid[1] && !tg_rd[1][TW-1] && tg_rd[1][TW-2 -: 2] == 2'b10);
      a2_nq <= a2_nq + NQW'(a2_go) - NQW'(opc_a2[0]) - NQW'(opc_a2[1]);
      // reads in flight (issued, data not yet back), for the holds
      a_out <= a_out + AOW'(a_rgo) - AOW'(c_rdata_valid[0] && !tg_rd[0][TW-1] && tg_rd[0][TW-2 -: 2] == 2'b00) - AOW'(c_rdata_valid[1] && !tg_rd[1][TW-1] && tg_rd[1][TW-2 -: 2] == 2'b00);
      x_out <= x_out + XOW'(x_rgo) - XOW'(c_rdata_valid[0] && !tg_rd[0][TW-1] && tg_rd[0][TW-2 -: 2] == 2'b01) - XOW'(c_rdata_valid[1] && !tg_rd[1][TW-1] && tg_rd[1][TW-2 -: 2] == 2'b01);
      a_nq  <= a_nq + NQW'((go || rm_ok) && !sel_x) - NQW'(opc_a[0]) - NQW'(opc_a[1]);
      x_nq  <= x_nq + NQW'((go || rm_ok) && sel_x) - NQW'(opc_x[0]) - NQW'(opc_x[1]);
    end
    // reads not yet in their FIFO, and the next slot (the FIFO restarts at slot 0 on its hold)
    if (a_hold) begin a_pend <= '0; a_seq <= '0; end
    else begin
      a_pend <= a_pend + AOW'(a_rgo) - AOW'(ar_cmt);
      if (a_rgo) a_seq <= a_seq + 1'b1;
    end
    if (x_hold) begin x_pend <= '0; x_seq <= '0; end
    else begin
      x_pend <= x_pend + XOW'(x_rgo) - XOW'(xr_cmt);
      if (x_rgo) x_seq <= x_seq + 1'b1;
    end
  end

  // Controller contract (STATUS AXI_ERR): every returned port has a tag. Sticky until the
  // controller's reset; into the core clock through two flip-flops.
  logic c_err = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic e_s1 = 1'b0, e_s2 = 1'b0;
  always_ff @(posedge uclk)
    if (urq) c_err <= 1'b0;
    else if (|(c_rdata_valid & ~tg_rv)) c_err <= 1'b1;
  always_ff @(posedge clk) begin
    e_s1 <= c_err; e_s2 <= e_s1;
  end
  assign n_err = e_s2;

`ifndef SYNTHESIS
  // Each return finds a tag and its own bank/credit; both physical ports may return;
  // the merged write finds room (the arbiter has stopped since the read, whose own command has
  // left the queue)
  // the cycle the bridge's controller side is still in reset and the controller is not (urq
  // after urst): no command enters the queues, and the controller returns no read data
  always_ff @(posedge uclk)
    if (urq && !urst && (go || rm_ok || |oq_wv || |of_wv || |c_rdata_valid))
      $fatal(1, "otpu_mem_ch: a queue write or read data in the bridge's last reset cycle");
  always_ff @(posedge uclk) if (!urq) begin

    if (a_rgo != (go && !we && !pick_x) || x_rgo != (go && !we && pick_x))
      $error("otpu_mem_ch: a read's issue is not go's");
    for (int p = 0; p < 2; p++)
      if (c_rdata_valid[p] && !tg_rv[p]) $error("otpu_mem_ch: port %0d read data without a tag", p);
    if (rm_ret && !rm_busy) $error("otpu_mem_ch: read-modify-write data without its read");
    if (rm_ok && (!oq_wr[tp] || !of_wr[tp])) $error("otpu_mem_ch: no room for the merged write");
    if (go && (!we || rmw) && !tg_wr[tp]) $error("otpu_mem_ch: tag FIFO full");
    if (a_pend + ar_used > AOW'(ARD)) $error("otpu_mem_ch: accelerator read slots overrun");
    if (x_pend + xr_used > XOW'(XRD)) $error("otpu_mem_ch: XDMA read slots overrun");
  end
  // a hold ends with none of its master's commands left to count (n_wdone / B restart from 0)
  logic a_hold_q, x_hold_q;
  always_ff @(posedge uclk) begin
    a_hold_q <= a_hold;
    x_hold_q <= x_hold;
    if (a_hold_q && !a_hold && a_oc) $error("otpu_mem_ch: accelerator hold over, command pending");
    if (x_hold_q && !x_hold && x_oc) $error("otpu_mem_ch: XDMA hold over, command pending");
  end
  // the synchronized counts never run ahead: XDMA's beats taken never behind its answered bursts'
  always_ff @(posedge xclk)
    if (!x_crst && x_wd[CW-1])
      $error("otpu_mem_ch: XDMA's beats taken (%0d) behind its answered bursts' (%0d)", x_wacc_c,
             x_wdone);
`endif
endmodule

module otpu_mem_ch_p4 #(
  parameter int XIDW = 4,         // XDMA M_AXI ID width
  parameter int ARD  = 256,       // read credits (beats) of the accelerator and of each context
  parameter int XRD  = 16,        // XDMA read-data FIFO, beats
  parameter int RUN  = 32,        // commands from one master before the arbiter may switch
  parameter int OQ   = 32,        // output command queue per lane (and one register)
  parameter int OD   = 32,        // output write-data FIFO per lane
  parameter int XQD  = 32,        // XDMA's command and write-data FIFOs, beats
  parameter int XT   = 256,       // XDMA's batches (as otpu_mem_ch)
  parameter int XB   = 24,
  parameter bit PAYLOAD_BRAM = 1'b1,
  parameter int NRC  = 3,         // read-only contexts beside the accelerator's (n2[i])
  // the lane of a beat: its pseudo-channel's high bits, as otpu_hbm_port LANES (lane_of) with the
  // same PCB / PC_GRAN / PC_XOR; NL lanes, one AXI port each
  parameter int PCB = 2,
  parameter int PC_GRAN = 0,
  parameter bit PC_XOR = 1'b1,
  parameter int NL = 4,
  // EXT_RET: the accelerator's and the contexts' ordered returns (their otpu_mem_return) outside,
  // in the slices' SLR (otpu_mem_ret4): out go the lanes' returns tagged with their master (er_*,
  // with c_rdata_data) and the issues with their lane (ei_*), uclk, and the holds; back come the
  // returns' pop counts (ep_g, gray, clk). Credits from issues minus pops (late pops: fewer
  // credits). XDMA's return and the read-modify-write stay here.
  parameter bit EXT_RET = 1'b0,
  localparam int LW = $clog2(NL),
  localparam int KDWP = $clog2(NRC + 2)
) (
  // S4 P4 (stage 2: HBM AXI at 450 MHz, otpu_hbm_port LANES). As otpu_mem_ch_p2 -- the accelerator
  // context n (reads, writes, read-modify-writes) and XDMA beside it, unchanged -- with NRC
  // read-only contexts (one ordered 64-byte beat a cycle each) and NL controller lanes instead of
  // two native ports. A beat always goes to the lane of its pseudo-channel (lane_of), so its
  // order and hazards stay in one lane of the adapter. Each lane takes one command a uclk cycle:
  // per lane a round robin among the masters whose head targets it, up to NL commands a cycle.
  input  logic            clk,
  input  logic            rst,
  input  logic            n_cvalid,
  output logic            n_cready,
  input  logic            n_cwe,
  input  logic [24:0]     n_caddr,
  input  logic            n_wvalid,
  output logic            n_wready,
  input  logic [511:0]    n_wdata,
  input  logic [63:0]     n_wmask,
  output logic            n_rvalid,
  output logic [511:0]    n_rdata,
  output logic [15:0]     n_wdone,
  output logic            n_err,
  input  logic [NRC-1:0]  n2_cvalid,
  output logic [NRC-1:0]  n2_cready,
  input  logic [NRC-1:0][24:0] n2_caddr,
  output logic [NRC-1:0]  n2_rvalid,
  output logic [NRC-1:0][511:0] n2_rdata,
  input  logic            xclk,
  input  logic            xrst,
  input  logic            x_awvalid,
  output logic            x_awready,
  input  logic [XIDW-1:0] x_awid,
  input  logic [31:0]     x_awaddr,
  input  logic [7:0]      x_awlen,
  input  logic            x_wvalid,
  output logic            x_wready,
  input  logic [127:0]    x_wdata,
  input  logic [15:0]     x_wstrb,
  input  logic            x_wlast,
  output logic            x_bvalid,
  input  logic            x_bready,
  output logic [XIDW-1:0] x_bid,
  output logic [1:0]      x_bresp,
  input  logic            x_arvalid,
  output logic            x_arready,
  input  logic [XIDW-1:0] x_arid,
  input  logic [31:0]     x_araddr,
  input  logic [7:0]      x_arlen,
  output logic            x_rvalid,
  input  logic            x_rready,
  output logic [XIDW-1:0] x_rid,
  output logic [127:0]    x_rdata,
  output logic [1:0]      x_rresp,
  output logic            x_rlast,
  input  logic            uclk,
  input  logic            urst,
  output logic [NL-1:0]   c_cmd_valid,
  input  logic [NL-1:0]   c_cmd_ready,
  output logic [NL-1:0]   c_cmd_we,
  output logic [NL-1:0][24:0] c_cmd_addr,
  output logic [NL-1:0]   c_wdata_valid,
  input  logic [NL-1:0]   c_wdata_ready,
  output logic [NL-1:0][511:0] c_wdata_data,
  output logic [NL-1:0][63:0] c_wdata_we,
  input  logic [NL-1:0]   c_rdata_valid,  // every lane independent, each in its command order
  input  logic [NL-1:0][511:0] c_rdata_data,
  // EXT_RET (unused otherwise)
  output logic [NL-1:0]            er_v,       // lane l returns master er_k's beat (uclk)
  output logic [NL-1:0][KDWP-1:0]  er_k,       //   0 the accelerator, 2 + i context i
  output logic [NRC:0]             ei_v,       // master m (0 accelerator, 1 + i context i) issued
  output logic [NRC:0][LW-1:0]     ei_lane,    //   on lane ei_lane[m] (uclk)
  output logic                     e_hold,     // the accelerator side's hold (uclk)
  output logic                     e_hs,       // ... as seen in clk (the returns' read reset)
  output logic                     e_crst,     // the accelerator side's reset (clk)
  input  logic [NRC:0][NL-1:0][6:0] ep_g      // pops of master m's lane-l bank, gray (clk)
);
  localparam int QW = 26;                  // command: {write, beat[24:0]}
  localparam int DW = 577;                 // write data: {partial, byte enables[63:0], data[511:0]}
  localparam int CW = 16;                  // write-accept counters (beats, modulo 2^16)
  localparam int AOW = $clog2(ARD) + 1;
  localparam int XOW = $clog2(XRD) + 1;
  localparam int ASW = $clog2(ARD);        // read slots
  localparam int XSW = $clog2(XRD);
  localparam int KDW = $clog2(NRC + 2);    // read tag's master: 0 accelerator, 1 XDMA, 2 + i context i
  localparam int TW  = 1 + KDW + ASW;      // read tag: {read-modify-write, master, slot}
  // the read tags' FIFO per port: every read in flight (ARD + XRD and a read-modify-write's), a
  // power of two (128 at the board's ARD 64, XRD 16)
  localparam int TGD = 2 ** $clog2(2 * ARD + XRD + 1);
    initial if (XRD > ARD) $fatal(1, "otpu_mem_ch: XRD > ARD (the tag's slot)");

  function automatic logic [CW-1:0] b2g(input logic [CW-1:0] b);
    return b ^ (b >> 1);
  endfunction
  function automatic logic [CW-1:0] g2b(input logic [CW-1:0] g);
    logic [CW-1:0] b;
    b[CW-1] = g[CW-1];
    for (int i = CW - 2; i >= 0; i--) b[i] = b[i + 1] ^ g[i];
    return b;
  endfunction

  // ================================================================ resets
  // The controller's reset (urst: the core's sys reset register, which drives both channels'
  // bridges and the core's own loads) registered once here (keep), by this channel's bridge; the
  // bridge's controller side takes it (urq), a cycle after the controller. In the fused c2830d6
  // build at 133.33 MHz, crg_rst1 -> u_ch0 g_port[*].u_oq wp / rp R (fanout 500, 0 levels,
  // 6.6 ns of route, +0.059) was the worst path. The cycle in which the controller is out of
  // reset and the bridge not: every master is held (the holds last 15 cycles past urq), so no
  // command enters the queues, and the controller, reset with no reads, returns no data (checked
  // below); on the way in, the bridge runs a cycle into the controller's reset, and what it
  // queues then goes with its own reset a cycle later.
  (* keep = "true" *) logic urq = 1'b1;
  always_ff @(posedge uclk) urq <= urst;
  (* ASYNC_REG = "TRUE" *) logic a_rs1, a_rs2, x_rs1, x_rs2;    // master resets in uclk
  (* ASYNC_REG = "TRUE" *) logic a_hs1 = 1'b1, a_hs2 = 1'b1;     // holds in the masters' clocks
  (* ASYNC_REG = "TRUE" *) logic x_hs1 = 1'b1, x_hs2 = 1'b1;
  logic a_hold = 1'b1, x_hold = 1'b1;
  logic [3:0] a_hcnt, x_hcnt;
  logic a_crst = 1'b1, x_crst = 1'b1;      // the masters' sides of the bridge
  logic a_req = 1'b0, x_req = 1'b0;        // a master's reset, held until its hold is seen back
  logic [AOW-1:0] a_out;                   // reads in flight (issued, data not yet in the FIFO)
  logic [AOW+2:0] a2_out;                  // the contexts' reads in flight, summed
  logic [XOW-1:0] x_out;
  logic rm_busy, rm_x;                     // a read-modify-write in progress, and its master
  logic a_oc, x_oc;                        // a command of the master's in the output queues
  always_ff @(posedge uclk) begin
    a_rs1 <= a_req; a_rs2 <= a_rs1;
    x_rs1 <= x_req; x_rs2 <= x_rs1;
    a_hcnt <= (urq || a_rs2) ? 4'hF : (a_hcnt != 0) ? a_hcnt - 1'b1 : a_hcnt;
    x_hcnt <= (urq || x_rs2) ? 4'hF : (x_hcnt != 0) ? x_hcnt - 1'b1 : x_hcnt;
    a_hold <= urq || a_rs2 ||
              (a_hold && (a_hcnt != 0 || a_out != 0 || a2_out != 0 || (rm_busy && !rm_x) || a_oc));
    x_hold <= urq || x_rs2 ||
              (x_hold && (x_hcnt != 0 || x_out != 0 || (rm_busy && rm_x) || x_oc));
  end
  // A reset shorter than the round trip through the synchronizers would otherwise release the
  // master's side before its hold arrives, with the old read data still in its FIFO: the request
  // stays up until the hold is seen here, and the side stays in reset until the hold is over.
  always_ff @(posedge clk) begin
    a_req <= rst || (a_req && !a_hs2);
    a_hs1 <= a_hold; a_hs2 <= a_hs1;
    a_crst <= rst || a_req || a_hs2;
  end
  always_ff @(posedge xclk) begin
    x_req <= xrst || (x_req && !x_hs2);
    x_hs1 <= x_hold; x_hs2 <= x_hs1;
    x_crst <= xrst || x_req || x_hs2;
  end

  initial if (NL != 2 ** LW || NL < 2 || NL > (1 << PCB)) $fatal(1, "otpu_mem_ch_p4: NL");
  initial if (NRC < 1) $fatal(1, "otpu_mem_ch_p4: NRC");

  function automatic logic [LW-1:0] lane_of(input logic [24:0] b);
    logic [PCB-1:0] pc;
    pc = b[PC_GRAN +: PCB] ^ (PC_XOR ? b[PC_GRAN + PCB +: PCB] : PCB'(0));
    return LW'(pc >> (PCB - LW));
  endfunction
  function automatic int unsigned popc(input logic [NL-1:0] v);
    int unsigned n = 0;
    for (int i = 0; i < NL; i++) n += v[i];
    return n;
  endfunction

  // ================================================================ clock crossings
  logic          aq_wv, aq_wr, aq_rv, aq_rr;  logic [QW-1:0] aq_wd, aq_rd;
  logic          ad_wv, ad_wr, ad_rv, ad_rr;  logic [DW-1:0] ad_wd, ad_rd;
  logic          ar_wr, ar_rv, ar_rr;         logic [511:0]  ar_rd;
  logic          xq_wv, xq_wr, xq_rv, xq_rr;  logic [QW-1:0] xq_wd, xq_rd;
  logic          xd_wv, xd_wr, xd_rv, xd_rr;  logic [DW-1:0] xd_wd, xd_rd;
  logic          xr_wr, xr_rv, xr_rr;         logic [511:0]  xr_rd;
  logic [AOW-1:0] ar_used;
  logic [XOW-1:0] xr_used;
  logic [5:0] unused_aq, unused_ad;
  logic [$clog2(XQD):0] unused_xq, unused_xd, xq_used;
  logic [CW-1:0] x_wacc_c, x_wb_sum;
  logic [NL-1:0] ret_a, ret_x;
  logic [NRC-1:0][NL-1:0] ret_c;
  logic [LW-1:0] tp;
  logic a_rgo, x_rgo;

  otpu_afifo #(.W(QW), .DEPTH(32)) u_aq (.wclk(clk), .wrst(a_hs2), .wvalid(aq_wv), .wready(aq_wr),
    .wdata(aq_wd), .wslot('0), .wcommit(), .wused(unused_aq), .rclk(uclk), .rrst(a_hold),
    .rvalid(aq_rv), .rready(aq_rr), .rdata(aq_rd), .rused());
  otpu_afifo #(.W(DW), .DEPTH(32), .BRAM(PAYLOAD_BRAM)) u_ad (.wclk(clk), .wrst(a_hs2), .wvalid(ad_wv), .wready(ad_wr),
    .wdata(ad_wd), .wslot('0), .wcommit(), .wused(unused_ad), .rclk(uclk), .rrst(a_hold),
    .rvalid(ad_rv), .rready(ad_rr), .rdata(ad_rd), .rused());
  if (!EXT_RET) begin : g_ar
    otpu_mem_return #(.DEPTH(ARD),.BRAM(PAYLOAD_BRAM),.NB(NL)) u_ar (
      .wclk(uclk),.wrst(a_hold),.issue(a_rgo),.port_(tp),.ready(ar_wr),.used(ar_used),
      .valid(ret_a),.data(c_rdata_data),.rclk(clk),.rrst(a_hs2),.rready(ar_rr),
      .rvalid(ar_rv),.rdata(ar_rd),.bpop());
  end else begin : g_ar_ext
    assign ar_wr = 1'b1; assign ar_used = '0; assign ar_rv = 1'b0; assign ar_rd = '0;
  end
  otpu_afifo #(.W(QW), .DEPTH(XQD), .RWR(1'b1)) u_xq (.wclk(xclk), .wrst(x_hs2), .wvalid(xq_wv),
    .wready(xq_wr), .wdata(xq_wd), .wslot('0), .wcommit(), .wused(unused_xq), .rclk(uclk),
    .rrst(x_hold), .rvalid(xq_rv), .rready(xq_rr), .rdata(xq_rd), .rused(xq_used));
  otpu_afifo #(.W(DW), .DEPTH(XQD), .RWR(1'b1), .BRAM(PAYLOAD_BRAM)) u_xd (.wclk(xclk), .wrst(x_hs2), .wvalid(xd_wv),
    .wready(xd_wr), .wdata(xd_wd), .wslot('0), .wcommit(), .wused(unused_xd), .rclk(uclk),
    .rrst(x_hold), .rvalid(xd_rv), .rready(xd_rr), .rdata(xd_rd), .rused());
  // XDMA's return: XRD (16) deep, NL banks 512 bits wide: distributed RAM (block RAM would take
  // eight RAMB36 a bank for its width alone)
  otpu_mem_return #(.DEPTH(XRD),.BRAM(1'b0),.NB(NL)) u_xr (
    .wclk(uclk),.wrst(x_hold),.issue(x_rgo),.port_(tp),.ready(xr_wr),.used(xr_used),
    .valid(ret_x),.data(c_rdata_data),.rclk(xclk),.rrst(x_hs2),.rready(xr_rr),
    .rvalid(xr_rv),.rdata(xr_rd),.bpop());

  // the read-only contexts: command FIFO clk -> uclk; in uclk each command is dispatched to a
  // small queue of its lane, and its lane enters the return's order FIFO then (the reservation),
  // so the lanes issue independently (no head-of-line wait on a busy lane) and the return still
  // gives the beats in command order; ordered return uclk -> clk (as n2 of p2)
  localparam int LQ = 4;                   // per context and lane: commands dispatched, not issued
  logic [NRC-1:0]        c_rok, c_rv, c_disp;
  logic [NRC-1:0][24:0]  c_addr;
  logic [NRC-1:0][LW-1:0] c_lane;
  logic [NRC-1:0][NL-1:0] lq_v, lq_wr, c_gol;   // lane queue: head valid, room, issued now
  logic [NRC-1:0][NL-1:0][24:0] lq_d;
  for (genvar i = 0; i < NRC; i++) begin : g_ctx
    logic a2_wr, rv_c;
    logic [511:0] rd_c;
    otpu_afifo #(.W(25),.DEPTH(32)) u_a2q (
      .wclk(clk),.wrst(a_hs2),.wvalid(n2_cvalid[i] && n2_cready[i]),.wready(a2_wr),
      .wdata(n2_caddr[i]),.wslot('0),.wcommit(),.wused(),.rclk(uclk),.rrst(a_hold),
      .rvalid(c_rv[i]),.rready(c_disp[i]),.rdata(c_addr[i]),.rused());
    assign n2_cready[i] = !a_crst && a2_wr;
    assign c_lane[i] = lane_of(c_addr[i]);
    assign c_disp[i] = !a_hold && c_rv[i] && c_rok[i] && lq_wr[i][c_lane[i]] &&
                       (!EXT_RET || lane_ok[1 + i][c_lane[i]]);
    for (genvar l = 0; l < NL; l++) begin : g_lq
      otpu_sfifo #(.W(25), .DEPTH(LQ)) u_lq (.clk(uclk), .rst(a_hold),
        .wvalid(c_disp[i] && c_lane[i] == LW'(l)), .wready(lq_wr[i][l]), .wdata(c_addr[i]),
        .rvalid(lq_v[i][l]), .rready(c_gol[i][l]), .rdata(lq_d[i][l]));
    end
    if (!EXT_RET) begin : g_a2r
      otpu_mem_return #(.DEPTH(ARD),.BRAM(PAYLOAD_BRAM),.NB(NL)) u_a2r (
        .wclk(uclk),.wrst(a_hold),.issue(c_disp[i]),.port_(c_lane[i]),.ready(c_rok[i]),.used(),
        .valid(ret_c[i]),.data(c_rdata_data),.rclk(clk),.rrst(a_hs2),.rready(1'b1),
        .rvalid(rv_c),.rdata(rd_c),.bpop());
    end else begin : g_a2r_ext
      assign c_rok[i] = 1'b1;                // EXT_RET: lane_ok at the dispatch
      assign rv_c = 1'b0; assign rd_c = '0;
    end
    always_ff @(posedge clk) begin
      n2_rvalid[i] <= rv_c && !a_crst;
      n2_rdata[i]  <= rd_c;
    end
  end

  // EXT_RET: credits per master and lane (the remote return's bank of master m for lane l, ERD
  // deep): this side's issues on the lane minus the bank's pops (gray, synchronized here: late, so
  // never more credit than room). A count restarts with the hold; a stale pop count (ahead of the
  // issues across a hold) reads negative: no credit until it restarts.
  localparam int ERD = 32;
  logic [NRC:0][NL-1:0] lane_ok;
  logic [NRC:0] ext_ok;
  if (EXT_RET) begin : g_ext
    logic [NRC:0][NL-1:0][6:0] icnt, pcnt, used;
    (* ASYNC_REG = "TRUE" *) logic [NRC:0][NL-1:0][6:0] ep_s1, ep_s2;
    logic [NRC:0] iv;
    logic [NRC:0][LW-1:0] il;
    function automatic logic [6:0] g2b7(input logic [6:0] g);
      logic [6:0] b;
      b[6] = g[6];
      for (int i = 5; i >= 0; i--) b[i] = b[i + 1] ^ g[i];
      return b;
    endfunction
    assign iv = {c_disp, a_rgo};
    assign il = {c_lane, tp};
    always_ff @(posedge uclk) begin
      ep_s1 <= ep_g; ep_s2 <= ep_s1;
      for (int m = 0; m <= NRC; m++)
        for (int l = 0; l < NL; l++) begin
          pcnt[m][l] <= g2b7(ep_s2[m][l]);
          if (a_hold) icnt[m][l] <= '0;
          else icnt[m][l] <= icnt[m][l] + 7'(iv[m] && il[m] == LW'(l));
          lane_ok[m][l] <= !used[m][l][6] && used[m][l] <= 7'(ERD - 3);
        end
    end
    for (genvar m = 0; m <= NRC; m++) begin : g_u
      for (genvar l = 0; l < NL; l++) begin : g_l
        assign used[m][l] = icnt[m][l] - pcnt[m][l];
      end
    end
    for (genvar l = 0; l < NL; l++) begin : g_er
      logic any_c;
      always_comb begin
        any_c = 1'b0;
        for (int i = 0; i < NRC; i++) any_c |= ret_c[i][l];
      end
      assign er_v[l] = ret_a[l] || any_c;
      assign er_k[l] = tg_rd[l][TW-2 -: KDW];
    end
    assign ei_v = iv;
    assign ei_lane = il;
    assign ext_ok = '1;
  end else begin : g_no_ext
    assign lane_ok = '1; assign ext_ok = '0;
    assign er_v = '0; assign er_k = '0; assign ei_v = '0; assign ei_lane = '0;
  end
  assign e_hold = a_hold;
  assign e_hs   = a_hs2;
  assign e_crst = a_crst;

  // ================================================================ accelerator side (clk)
  assign n_cready = !a_crst && aq_wr;
  assign aq_wv    = n_cvalid && n_cready;
  assign aq_wd    = {n_cwe, n_caddr};
  assign n_wready = !a_crst && ad_wr;
  assign ad_wv    = n_wvalid && n_wready;
  assign ad_wd    = {~&n_wmask, n_wmask, n_wdata};
  assign ar_rr    = 1'b1;
  always_ff @(posedge clk) begin
    n_rvalid <= ar_rv && !a_crst;
    n_rdata  <= ar_rd;
  end
  logic [CW-1:0] a_wb_sum;
  always_ff @(posedge clk)
    if (a_crst) n_wdone <= '0;
    else n_wdone <= a_wb_sum;

  // ================================================================ XDMA side (xclk)
  // Read bursts: one command per 64-byte beat touched; the R channel hands out the 16-byte lanes
  // from the burst's first lane. Write bursts: 16-byte beats packed into 64-byte beats.
  localparam int XRQ = XIDW + 10;
  logic       xai_wv, xai_wr, xai_rv, xai_rr;  logic [31:0] xai_rd;      // {n - 1, beat}
  logic       xwi_wv, xwi_wr, xwi_rv, xwi_rr;  logic [26:0] xwi_rd;      // {lane, beat}
  logic       xrq_wv, xrq_wr, xrq_rv, xrq_rr;  logic [XRQ-1:0] xrq_rd;   // {id, len, lane}
  logic       xbq_wv, xbq_wr, xbq_rv, xbq_rr;  logic [XIDW+6:0] xbq_rd;  // {id, n - 1}
  logic [6:0] x_arn, x_awn;                // 64-byte beats of the burst, minus one
  assign x_arn = 7'(({1'b0, x_arlen} + {7'b0, x_araddr[5:4]}) >> 2);
  assign x_awn = 7'(({1'b0, x_awlen} + {7'b0, x_awaddr[5:4]}) >> 2);
  // their heads from registers (RO): the R, B and write-packing logic starts from flip-flops
  otpu_sfifo #(.W(32), .DEPTH(4), .RO(1'b1)) u_xai (.clk(xclk), .rst(x_crst), .wvalid(xai_wv),
    .wready(xai_wr), .wdata({x_arn, x_araddr[30:6]}), .rvalid(xai_rv), .rready(xai_rr),
    .rdata(xai_rd));
  otpu_sfifo #(.W(27), .DEPTH(4), .RO(1'b1)) u_xwi (.clk(xclk), .rst(x_crst), .wvalid(xwi_wv),
    .wready(xwi_wr), .wdata({x_awaddr[5:4], x_awaddr[30:6]}), .rvalid(xwi_rv), .rready(xwi_rr),
    .rdata(xwi_rd));
  otpu_sfifo #(.W(XRQ), .DEPTH(16), .RO(1'b1)) u_xrq (.clk(xclk), .rst(x_crst), .wvalid(xrq_wv),
    .wready(xrq_wr), .wdata({x_arid, x_arlen, x_araddr[5:4]}), .rvalid(xrq_rv), .rready(xrq_rr),
    .rdata(xrq_rd));
  otpu_sfifo #(.W(XIDW + 7), .DEPTH(16), .RO(1'b1)) u_xbq (.clk(xclk), .rst(x_crst),
    .wvalid(xbq_wv), .wready(xbq_wr), .wdata({x_awid, x_awn}), .rvalid(xbq_rv), .rready(xbq_rr),
    .rdata(xbq_rd));
  assign x_arready = !x_crst && xai_wr && xrq_wr;
  assign xai_wv    = x_arvalid && x_arready;
  assign xrq_wv    = xai_wv;
  assign x_awready = !x_crst && xwi_wr && xbq_wr;
  assign xwi_wv    = x_awvalid && x_awready;
  assign xbq_wv    = xwi_wv;

  // write packing: the burst's current 64-byte beat collects its lanes; it goes out with its
  // last lane or the burst's last beat. A completed write beat goes first, else a read beat.
  logic [6:0]   x_roff, x_woff;
  logic [1:0]   x_wlane_r, x_wlane;
  logic         x_wfirst, x_wpush, x_selw, x_rlastb;
  logic [511:0] x_wbuf, x_wdata_full;
  logic [63:0]  x_wstb, x_wstb_full;
  logic [3:0]   x_wsfull;                // the lanes of x_wstb with every strobe set
  logic         x_wfull;                 // x_wstb_full all set (no AND over its 64 bits)
  assign x_wlane  = x_wfirst ? xwi_rd[26:25] : x_wlane_r;
  assign x_wpush  = x_wlane == 2'd3 || x_wlast;
  assign x_selw   = xwi_rv && x_wvalid && x_wpush;
  assign x_rlastb = x_roff == xai_rd[31:25];
  always_comb begin
    x_wdata_full = x_wbuf;
    x_wstb_full  = x_wstb;
    x_wdata_full[x_wlane * 128 +: 128] = x_wdata;
    x_wstb_full[x_wlane * 16 +: 16]    = x_wstrb;
  end
  assign xq_wv    = !x_crst && xq_wr && (x_selw ? xd_wr : xai_rv);
  assign xq_wd    = x_selw ? {1'b1, 25'(xwi_rd[24:0] + x_woff)} : {1'b0, 25'(xai_rd[24:0] + x_roff)};
  assign x_wready = !x_crst && xwi_rv && (!x_wpush || (xq_wr && xd_wr));
  assign xd_wv    = x_wvalid && x_wready && x_wpush;
  assign x_wfull  = &x_wstrb && &(x_wsfull | (4'b1 << x_wlane));
  assign xd_wd    = {~x_wfull, x_wstb_full, x_wdata_full};
  assign xai_rr   = xq_wv && !x_selw && x_rlastb;
  assign xwi_rr   = x_wvalid && x_wready && x_wlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin
      x_roff <= '0; x_woff <= '0; x_wlane_r <= '0; x_wfirst <= 1'b1; x_wbuf <= '0; x_wstb <= '0;
      x_wsfull <= '0;
    end else begin
      if (xq_wv && !x_selw) x_roff <= x_rlastb ? '0 : x_roff + 1'b1;
      if (x_wvalid && x_wready) begin
        x_wfirst  <= x_wlast;
        x_wlane_r <= x_wlane + 1'b1;
        if (x_wpush) begin
          x_woff <= x_wlast ? '0 : x_woff + 1'b1;
          x_wbuf <= '0; x_wstb <= '0; x_wsfull <= '0;
        end else begin
          x_wbuf <= x_wdata_full; x_wstb <= x_wstb_full;
          x_wsfull[x_wlane] <= &x_wstrb;
        end
      end
    end
  end

  // R: lanes of the returned 64-byte beats
  logic [7:0] x_rcnt;
  logic [1:0] x_rlane_r, x_rlane;
  logic       x_rfirst;
  assign x_rlane  = x_rfirst ? xrq_rd[1:0] : x_rlane_r;
  assign x_rvalid = xr_rv && xrq_rv;
  assign x_rdata  = xr_rd[x_rlane * 128 +: 128];
  assign x_rid    = xrq_rd[XRQ-1 -: XIDW];
  assign x_rlast  = x_rcnt == xrq_rd[9:2];
  assign x_rresp  = 2'b00;
  assign xr_rr    = x_rvalid && x_rready && (x_rlane == 2'd3 || x_rlast);
  assign xrq_rr   = x_rvalid && x_rready && x_rlast;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_rcnt <= '0; x_rlane_r <= '0; x_rfirst <= 1'b1; end
    else if (x_rvalid && x_rready) begin
      x_rcnt    <= x_rlast ? '0 : x_rcnt + 1'b1;
      x_rlane_r <= x_rlane + 1'b1;
      x_rfirst  <= x_rlast;
    end
  end

  // B: a burst's response once its last W beat is in and the controller has taken all its beats.
  // x_wd: the beats taken (x_wacc_c, the ports' counts as synchronized, summed) past those of the
  // bursts answered (x_wdone). Each synchronized count is a value its count had, so x_wd is never
  // negative; compared as signed all the same, so that a count read ahead (which made x_wd -1, and
  // every burst queued behind it answered at once) gives no B. x_wlb: the bursts whose WLAST was
  // taken and that have no B yet (W follows AW, so the head burst's WLAST is in when x_wlb != 0)
  logic [CW-1:0] x_wdone, x_wd;
  logic [4:0]    x_wlb;
  always_ff @(posedge xclk)
    if (x_crst) x_wacc_c <= '0;
    else x_wacc_c <= x_wb_sum;
  assign x_wd     = x_wacc_c - x_wdone;
  assign x_bvalid = xbq_rv && x_wlb != 0 && !x_wd[CW-1] && (x_wd[CW-2:0] > (CW - 1)'(xbq_rd[6:0]));
  assign x_bid    = xbq_rd[XIDW+6 -: XIDW];
  assign x_bresp  = 2'b00;
  assign xbq_rr   = x_bvalid && x_bready;
  always_ff @(posedge xclk) begin
    if (x_crst) begin x_wdone <= '0; x_wlb <= '0; end
    else begin
      if (x_bvalid && x_bready) x_wdone <= x_wdone + CW'(xbq_rd[6:0]) + 1'b1;
      x_wlb <= x_wlb + 5'(xwi_rr) - 5'(xbq_rr);
    end
  end

  // ================================================================ controller side (uclk)
  // read credits of the accelerator and XDMA (as otpu_mem_ch_p2); a context's are its return's
  // order FIFO (a reservation from issue to pop)
  logic a_rok, x_rok;
  logic [AOW-1:0] a_pend;
  logic [XOW-1:0] x_pend;
  logic [ASW-1:0] a_seq;
  logic [XSW-1:0] x_seq;
  always_ff @(posedge uclk) begin
    a_rok <= EXT_RET ? ext_ok[0] : (a_pend + ar_used) <= AOW'(ARD - 2);
    x_rok <= (x_pend + xr_used) <= XOW'(XRD - 2);
  end

  logic          a_ok, x_ok, pick_x, cur_x, sel_x, go, we, part, rmw;
  logic          a_room, x_room, legacy_want;
  logic [5:0]    run;
  logic [24:0]   addr;
  logic [DW-1:0] wd;
  logic [NL-1:0] oq_wv, oq_wr, of_wv, of_wr, tg_wr, tg_rv;
  logic [511:0]  of_wd;
  logic [NL-1:0][TW-1:0] tg_rd;
  logic          rm_ret, rm_ok;
  logic [LW-1:0] a_lane, x_lane;
  assign a_ok = aq_rv && (aq_rd[QW-1] ? ad_rv : a_rok);
  assign x_ok = xq_rv && (xq_rd[QW-1] ? xd_rv : x_rok);
  logic x_ripe;
  if (XT > 0) begin : g_xt
    localparam int XAW = $clog2(XT + 1);
    logic [XAW-1:0] x_age;
    always_ff @(posedge uclk)
      if (urq || (go && pick_x) || !x_ok) begin
        x_age  <= '0;
        x_ripe <= 1'b0;
      end else begin
        if (x_age != XAW'(XT)) x_age <= x_age + 1'b1;
        x_ripe <= x_age >= XAW'(XT - 1) || (XB > 0 && xq_used >= ($clog2(XQD) + 1)'(XB));
      end
  end else begin : g_nxt
    assign x_ripe = 1'b1;
  end
  always_comb begin
    if (!cur_x) pick_x = x_ok && (!a_ok || (run >= 6'(RUN) && x_ripe));
    else        pick_x = !a_ok || (x_ok && run < 6'(RUN));
  end
  assign sel_x  = rm_busy ? rm_x : pick_x;
  assign we     = sel_x ? xq_rd[QW-1] : aq_rd[QW-1];
  assign addr   = sel_x ? xq_rd[24:0] : aq_rd[24:0];
  assign wd     = sel_x ? xd_rd : ad_rd;
  assign tp     = lane_of(addr);
  assign part   = we && wd[DW-1];
  assign rmw    = part;
  assign a_lane = lane_of(aq_rd[24:0]);
  assign x_lane = lane_of(xq_rd[24:0]);
  assign a_room = oq_wr[a_lane] && (!aq_rd[QW-1] || of_wr[a_lane]) && tg_wr[a_lane] &&
                  (!EXT_RET || aq_rd[QW-1] || lane_ok[0][a_lane]);   // EXT_RET: a read's bank
  assign x_room = oq_wr[x_lane] && (!xq_rd[QW-1] || of_wr[x_lane]) && tg_wr[x_lane];
  assign legacy_want = !rm_busy && (pick_x ? x_ok && x_room : a_ok && a_room);

  // per lane: requesters 0 (the accelerator / XDMA head) and 1 + i (context i)
  localparam int NR = NRC + 1;
  logic [NL-1:0][NR-1:0] req, gnt;
  logic [NL-1:0][$clog2(NR)-1:0] last;
  always_comb begin
    for (int l = 0; l < NL; l++) begin
      req[l] = '0;
      req[l][0] = legacy_want && tp == LW'(l);
      for (int i = 0; i < NRC; i++)
        req[l][1 + i] = !rm_busy && !a_hold && lq_v[i][l] && oq_wr[l] && tg_wr[l];
      // the accelerator / XDMA head first (one queue for every lane: a wait would block it),
      // the contexts (a queue per lane) in a round robin
      gnt[l] = '0;
      if (req[l][0]) gnt[l][0] = 1'b1;
      else
        for (int d = 1; d <= NR; d++)
          if (req[l][(int'(last[l]) + d) % NR] && gnt[l] == '0) gnt[l][(int'(last[l]) + d) % NR] = 1'b1;
    end
  end
  assign go = legacy_want && gnt[tp][0];
  for (genvar i = 0; i < NRC; i++) begin : g_cg
    for (genvar l = 0; l < NL; l++) begin : g_l
      assign c_gol[i][l] = req[l][1 + i] && gnt[l][1 + i];
    end
  end
  assign a_rgo = go && !we && !pick_x;
  assign x_rgo = go && !we && pick_x;
  always_ff @(posedge uclk)
    for (int l = 0; l < NL; l++)
      if (urq) last[l] <= '0;
      else for (int r = 0; r < NR; r++) if (gnt[l][r]) last[l] <= $clog2(NR)'(r);

  // read-modify-write (one at a time, as otpu_mem_ch_p2): its read returns on its own lane
  logic [511:0]  rdat;
  logic [NL-1:0] rm_v;
  for (genvar l = 0; l < NL; l++) begin : g_rmv
    assign rm_v[l] = c_rdata_valid[l] && tg_rd[l][TW-1];
  end
  always_comb begin
    rdat = c_rdata_data[0];
    for (int l = NL - 1; l >= 0; l--) if (rm_v[l]) rdat = c_rdata_data[l];
  end
  assign rm_ret = |rm_v;
  assign rm_ok  = rm_ret && (rm_x ? !x_hold : !a_hold);
  always_ff @(posedge uclk) begin
    if (urq) rm_busy <= 1'b0;
    else if (go && rmw) rm_busy <= 1'b1;
    else if (rm_ret) rm_busy <= 1'b0;
    if (go && rmw) rm_x <= pick_x;
  end

  assign aq_rr = (go && !pick_x && !rmw) || (rm_ret && !rm_x);
  assign xq_rr = (go && pick_x && !rmw) || (rm_ret && rm_x);
  assign ad_rr = (go && !pick_x && we && !rmw) || (rm_ret && !rm_x);
  assign xd_rr = (go && pick_x && we && !rmw) || (rm_ret && rm_x);

  always_comb
    for (int k = 0; k < 64; k++)
      of_wd[8 * k +: 8] = (rm_busy && !wd[512 + k]) ? rdat[8 * k +: 8] : wd[8 * k +: 8];

  // per lane: output command queue, write-data FIFO, read tags {rmw, master, slot}
  logic [NL-1:0] opop, opw_a, opw_x, opc_a, opc_x, opc_c;
  logic [NL-1:0][CW-1:0] a_wb_l, x_wb_l;
  for (genvar l = 0; l < NL; l++) begin : g_port
    logic        oq_rv, oq_rr, byp, oc_v, cg;
    logic [27:0] oq_rd, oc, ocn;
    logic [KDW-1:0] cgk;
    always_comb begin
      cg  = 1'b0;
      cgk = '0;
      ocn = {rm_busy || (we && !rmw), 1'b0, sel_x, addr};
      for (int i = 0; i < NRC; i++)
        if (c_gol[i][l]) begin
          cg  = 1'b1;
          cgk = KDW'(2 + i);
          ocn = {1'b0, 2'b10, lq_d[i][l]};
        end
    end
    assign oq_wv[l] = ((go || rm_ok) && tp == LW'(l)) || cg;
    assign byp      = oq_wv[l] && !oq_rv && (!oc_v || c_cmd_ready[l]);
    assign oq_rr    = oq_rv && (!oc_v || c_cmd_ready[l]);
    otpu_sfifo #(.W(28), .DEPTH(OQ)) u_oq (.clk(uclk), .rst(urq), .wvalid(oq_wv[l] && !byp),
      .wready(oq_wr[l]), .wdata(ocn), .rvalid(oq_rv), .rready(oq_rr), .rdata(oq_rd));
    always_ff @(posedge uclk) begin
      if (urq) oc_v <= 1'b0;
      else if (!oc_v || c_cmd_ready[l]) oc_v <= oq_rv || byp;
      if (!oc_v || c_cmd_ready[l]) oc <= oq_rv ? oq_rd : ocn;
    end
    assign c_cmd_valid[l] = oc_v;
    assign c_cmd_we[l]    = oc[27];
    assign c_cmd_addr[l]  = oc[24:0];
    assign opop[l]  = oc_v && c_cmd_ready[l];
    assign opw_a[l] = opop[l] && oc[27] && !oc[25];
    assign opw_x[l] = opop[l] && oc[27] && oc[25];
    assign opc_a[l] = opop[l] && !oc[25] && !oc[26];
    assign opc_x[l] = opop[l] && oc[25];
    assign opc_c[l] = opop[l] && oc[26];

    logic [CW-1:0] a_wacc, a_wacc_g, x_wacc, x_wacc_g;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] a_wacc_s1, a_wacc_s2;
    (* ASYNC_REG = "TRUE" *) logic [CW-1:0] x_wacc_s1, x_wacc_s2;
    always_ff @(posedge uclk) begin
      if (a_hold) a_wacc <= '0; else a_wacc <= a_wacc + CW'(opw_a[l]);
      if (x_hold) x_wacc <= '0; else x_wacc <= x_wacc + CW'(opw_x[l]);
      a_wacc_g <= b2g(a_wacc);
      x_wacc_g <= b2g(x_wacc);
    end
    always_ff @(posedge clk)
      if (a_crst) begin a_wacc_s1 <= '0; a_wacc_s2 <= '0; a_wb_l[l] <= '0; end
      else begin a_wacc_s1 <= a_wacc_g; a_wacc_s2 <= a_wacc_s1; a_wb_l[l] <= g2b(a_wacc_s2); end
    always_ff @(posedge xclk)
      if (x_crst) begin x_wacc_s1 <= '0; x_wacc_s2 <= '0; x_wb_l[l] <= '0; end
      else begin x_wacc_s1 <= x_wacc_g; x_wacc_s2 <= x_wacc_s1; x_wb_l[l] <= g2b(x_wacc_s2); end

    assign of_wv[l] = ((go && we && !rmw) || rm_ok) && tp == LW'(l);
    otpu_sfifo #(.W(512), .DEPTH(OD)) u_of (.clk(uclk), .rst(urq), .wvalid(of_wv[l]),
      .wready(of_wr[l]), .wdata(of_wd), .rvalid(c_wdata_valid[l]), .rready(c_wdata_ready[l]),
      .rdata(c_wdata_data[l]));
    assign c_wdata_we[l] = '1;

    otpu_sfifo #(.W(TW), .DEPTH(TGD)) u_tag (.clk(uclk), .rst(urq),
      .wvalid((go && (!we || rmw) && tp == LW'(l)) || cg), .wready(tg_wr[l]),
      .wdata(cg ? {1'b0, cgk, {ASW{1'b0}}} :
              {rmw, KDW'(pick_x), pick_x ? ASW'(x_seq) : a_seq}), .rvalid(tg_rv[l]),
      .rready(c_rdata_valid[l]), .rdata(tg_rd[l]));

    assign ret_a[l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] == KDW'(0) && !a_hold;
    assign ret_x[l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] == KDW'(1) && !x_hold;
    for (genvar i = 0; i < NRC; i++) begin : g_rc
      assign ret_c[i][l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] == KDW'(2 + i) && !a_hold;
    end
  end
  always_comb begin
    a_wb_sum = '0;
    x_wb_sum = '0;
    for (int l = 0; l < NL; l++) begin
      a_wb_sum = a_wb_sum + a_wb_l[l];
      x_wb_sum = x_wb_sum + x_wb_l[l];
    end
  end

  // returns per master, independent of the holds (for the in-flight counts)
  logic [NL-1:0] rv_a, rv_x, rv_c;
  for (genvar l = 0; l < NL; l++) begin : g_rv
    assign rv_a[l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] == KDW'(0);
    assign rv_x[l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] == KDW'(1);
    assign rv_c[l] = c_rdata_valid[l] && !tg_rd[l][TW-1] && tg_rd[l][TW-2 -: KDW] >= KDW'(2);
  end
  localparam int NQW = $clog2(NL * (OQ + 1) + 1);
  logic [NQW-1:0] a_nq, x_nq, a2_nq;
  assign a_oc = a_nq != 0 || a2_nq != 0;
  assign x_oc = x_nq != 0;
  int unsigned n_cgo;
  always_comb begin
    n_cgo = 0;
    for (int i = 0; i < NRC; i++) n_cgo += popc(c_gol[i]);
  end

  always_ff @(posedge uclk) begin
    if (urq) begin
      cur_x <= 1'b0; run <= '0; a_out <= '0; a2_out <= '0; x_out <= '0; a_nq <= '0; x_nq <= '0; a2_nq <= '0;
    end else begin
      if (go) begin
        run   <= (pick_x != cur_x) ? 6'd1 : (run == 6'd63) ? run : run + 1'b1;
        cur_x <= pick_x;
      end
      a2_out <= a2_out + ($bits(a2_out))'(n_cgo) - ($bits(a2_out))'(popc(rv_c));
      a2_nq  <= a2_nq + NQW'(n_cgo) - NQW'(popc(opc_c));
      a_out  <= a_out + AOW'(a_rgo) - AOW'(popc(rv_a));
      x_out  <= x_out + XOW'(x_rgo) - XOW'(popc(rv_x));
      a_nq   <= a_nq + NQW'((go || rm_ok) && !sel_x) - NQW'(popc(opc_a));
      x_nq   <= x_nq + NQW'((go || rm_ok) && sel_x) - NQW'(popc(opc_x));
    end
    if (a_hold) begin a_pend <= '0; a_seq <= '0; end
    else begin
      a_pend <= a_pend + AOW'(a_rgo) - AOW'(a_rgo);
      if (a_rgo) a_seq <= a_seq + 1'b1;
    end
    if (x_hold) begin x_pend <= '0; x_seq <= '0; end
    else begin
      x_pend <= x_pend + XOW'(x_rgo) - XOW'(x_rgo);
      if (x_rgo) x_seq <= x_seq + 1'b1;
    end
  end

  logic c_err = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic e_s1 = 1'b0, e_s2 = 1'b0;
  always_ff @(posedge uclk)
    if (urq) c_err <= 1'b0;
    else if (|(c_rdata_valid & ~tg_rv)) c_err <= 1'b1;
  always_ff @(posedge clk) begin
    e_s1 <= c_err; e_s2 <= e_s1;
  end
  assign n_err = e_s2;

`ifndef SYNTHESIS
  always_ff @(posedge uclk)
    if (urq && !urst && (go || rm_ok || |oq_wv || |of_wv || |c_rdata_valid))
      $fatal(1, "otpu_mem_ch_p4: a queue write or read data in the bridge's last reset cycle");
  always_ff @(posedge uclk) if (!urq) begin
    for (int l = 0; l < NL; l++) begin
      if (c_rdata_valid[l] && !tg_rv[l]) $error("otpu_mem_ch_p4: lane %0d read data without a tag", l);
      if ($countones(gnt[l]) > 1) $error("otpu_mem_ch_p4: lane %0d: two grants", l);
    end
    if (rm_ret && !rm_busy) $error("otpu_mem_ch_p4: read-modify-write data without its read");
    if ($countones(rm_v) > 1) $error("otpu_mem_ch_p4: two read-modify-write returns");
    if (rm_ok && (!oq_wr[tp] || !of_wr[tp])) $error("otpu_mem_ch_p4: no room for the merged write");
    if (a_pend + ar_used > AOW'(ARD)) $error("otpu_mem_ch_p4: accelerator read slots overrun");
    if (x_pend + xr_used > XOW'(XRD)) $error("otpu_mem_ch_p4: XDMA read slots overrun");
  end
  logic a_hold_q, x_hold_q;
  always_ff @(posedge uclk) begin
    a_hold_q <= a_hold;
    x_hold_q <= x_hold;
    if (a_hold_q && !a_hold && a_oc) $error("otpu_mem_ch_p4: accelerator hold over, command pending");
    if (x_hold_q && !x_hold && x_oc) $error("otpu_mem_ch_p4: XDMA hold over, command pending");
  end
`endif
endmodule

// One master's ordered return: NB independent physical-port (lane) payload banks and
// one narrow FIFO of issue-order bank IDs. A reservation lasts until read pop.
module otpu_mem_return #(parameter int DEPTH=256, parameter bit BRAM=1, parameter int NB=2,
                         parameter int BDEPTH=DEPTH,   // a bank's depth (default: the order's)
                         parameter bit XPM_PAYLOAD=0,
                         localparam int BW = (NB > 1) ? $clog2(NB) : 1) (
  input logic wclk,wrst,issue,
  input logic [BW-1:0] port_,
  output logic ready,
  output logic [$clog2(DEPTH):0] used,
  input logic [NB-1:0] valid,
  input logic [NB-1:0][511:0] data,
  input logic rclk,rrst,rready,
  output logic rvalid,
  output logic [511:0] rdata,
  output logic [NB-1:0] bpop          // (rclk) bank p's head left this cycle
);
  logic route_v,pop;
  logic [BW-1:0] route_d;
  logic [NB-1:0] bank_v,bank_ready,bank_pop;
  logic [NB-1:0][511:0] bank_d;
  otpu_afifo #(.W(BW),.DEPTH(DEPTH)) u_order(
    .wclk,.wrst,.wvalid(issue),.wready(ready),.wdata(port_),.wslot('0),.wcommit(),.wused(used),
    .rclk,.rrst,.rvalid(route_v),.rready(pop),.rdata(route_d),.rused());
  for(genvar p=0;p<NB;p++) begin:g_bank
    otpu_afifo #(.W(512),.DEPTH(BDEPTH),.BRAM(BRAM),.XPM_PAYLOAD(XPM_PAYLOAD)) u_data(
      .wclk,.wrst,.wvalid(valid[p]),.wready(bank_ready[p]),.wdata(data[p]),.wslot('0),.wcommit(),.wused(),
      .rclk,.rrst,.rvalid(bank_v[p]),.rready(bank_pop[p]),.rdata(bank_d[p]),.rused());
    assign bank_pop[p]=pop && route_d==BW'(p);
`ifndef SYNTHESIS
    always @(posedge wclk) if(!wrst && valid[p] && !bank_ready[p]) $fatal(1,"P2 return bank overflow");
`endif
  end
  assign rvalid=route_v && bank_v[route_d];
  assign rdata=bank_d[route_d];
  assign pop=rvalid && rready;
  assign bpop=bank_pop;
`ifndef SYNTHESIS
  always @(posedge wclk) if(!wrst && issue && !ready) $fatal(1,"P2 read credits exhausted");
`endif
endmodule

// otpu_mem_ch_p4 EXT_RET's ordered returns, placed beside the slice (across the SLRs from the
// channel): one otpu_mem_return a master (0 the accelerator, 1 + i context i), written in uclk from
// the lanes' tagged returns and the masters' issues (both carried over by the platform's SLR
// crossing, issues ahead of their data by the memory's latency), read in clk. A master's bank for
// lane l is ERD (32) beats of distributed RAM -- a beat's 512 bits would take eight RAMB36 a bank
// for the width alone -- and its order FIFO NL * ERD; the channel issues on lane l only while the
// bank has room: the banks' pops are counted (gray, per master and lane) back to its credits.
// hold / hs / crst: the channel's e_hold / e_hs / e_crst carried over.
module otpu_mem_ret4 #(
  parameter int NRC = 3, parameter int NL = 4, parameter int ARD = 256, parameter bit BRAM = 1'b1,
  localparam int KW = $clog2(NRC + 2), localparam int LW = $clog2(NL), localparam int ERD = 32
) (
  input  logic                    uclk,
  input  logic                    hold,
  input  logic [NRC:0]            iv,
  input  logic [NRC:0][LW-1:0]    il,
  input  logic [NL-1:0]           rv,
  input  logic [NL-1:0][KW-1:0]   rk,
  input  logic [NL-1:0][511:0]    rd,
  input  logic                    clk,
  input  logic                    hs,
  input  logic                    crst,
  output logic                    n_rvalid,
  output logic [511:0]            n_rdata,
  output logic [NRC-1:0]          n2_rvalid,
  output logic [NRC-1:0][511:0]   n2_rdata,
  output logic [NRC:0][NL-1:0][6:0] pop_g
);
  for (genvar m = 0; m <= NRC; m++) begin : g_m
    localparam logic [KW-1:0] K = (m == 0) ? KW'(0) : KW'(m + 1);
    logic [NL-1:0] vm, bp;
    logic          v, ready;
    logic [511:0]  d;
    logic [NL-1:0][6:0] cnt;
    for (genvar l = 0; l < NL; l++) begin : g_l
      assign vm[l] = rv[l] && rk[l] == K && !hold;
    end
    otpu_mem_return #(.DEPTH(NL * ERD),.BDEPTH(ERD),.BRAM(1'b0),.NB(NL)) u_r (
      .wclk(uclk),.wrst(hold),.issue(iv[m]),.port_(il[m]),.ready(ready),.used(),
      .valid(vm),.data(rd),.rclk(clk),.rrst(hs),.rready(1'b1),.rvalid(v),.rdata(d),.bpop(bp));
    always_ff @(posedge clk)
      for (int l = 0; l < NL; l++) begin
        if (hs) cnt[l] <= '0; else cnt[l] <= cnt[l] + 7'(bp[l]);
        pop_g[m][l] <= cnt[l] ^ (cnt[l] >> 1);
      end
    if (m == 0) begin : g_a
      always_ff @(posedge clk) begin n_rvalid <= v && !crst; n_rdata <= d; end
    end else begin : g_c
      always_ff @(posedge clk) begin n2_rvalid[m-1] <= v && !crst; n2_rdata[m-1] <= d; end
    end
  end
endmodule

// Ordered P2 requests accept a word only on ready/valid. The read count is
// used solely to start a batch of host requests; return-bank credits are separate.
module otpu_p2_request_fifo #(
  parameter int W=32, DEPTH=32,
  parameter bit BRAM=0, RWR=0
) (
  input logic wclk, wrst, wvalid,
  input logic [W-1:0] wdata,
  output logic wready,
  input logic rclk, rrst, rready,
  output logic rvalid,
  output logic [W-1:0] rdata,
  output logic [$clog2(DEPTH):0] rused
);
`ifdef OTPU_XILINX_XPM
  if (DEPTH >= 16) begin : g_xpm
    logic full, empty, wr_busy, rd_busy;
    logic enqueue;
    logic [W-1:0] fifo_data;
    if (RWR) begin : g_input_skid
      logic holding;
      logic [W-1:0] held;
      assign wready = !wrst && !wr_busy && !holding;
      assign enqueue = !wrst && !wr_busy && !full && (holding || wvalid);
      assign fifo_data = holding ? held : wdata;
      always_ff @(posedge wclk) begin
        if (wrst) holding <= 1'b0;
        else if (holding && enqueue) holding <= 1'b0;
        else if (wready && wvalid && full) begin
          holding <= 1'b1;
          held <= wdata;
        end
      end
    end else begin : g_ready
      assign wready = !wrst && !wr_busy && !full;
      assign enqueue = wready && wvalid;
      assign fifo_data = wdata;
    end
    assign rvalid = !rrst && !rd_busy && !empty;
    xpm_fifo_async #(
      .FIFO_MEMORY_TYPE(BRAM ? "block" : "distributed"),
      .FIFO_WRITE_DEPTH(DEPTH), .READ_DATA_WIDTH(W), .WRITE_DATA_WIDTH(W),
      .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2),
      .FULL_RESET_VALUE(1), .USE_ADV_FEATURES("0400"),
      .RD_DATA_COUNT_WIDTH($clog2(DEPTH)+1), .PROG_FULL_THRESH(5), .PROG_EMPTY_THRESH(5)
    ) u_fifo (
      .rst(wrst), .wr_clk(wclk), .wr_en(enqueue), .din(fifo_data),
      .full(full), .wr_rst_busy(wr_busy), .rd_clk(rclk),
      .rd_en(rvalid && rready), .dout(rdata), .empty(empty),
      .rd_rst_busy(rd_busy), .rd_data_count(rused),
      .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0)
    );
  end else
`endif
  begin : g_rtl
    otpu_afifo #(.W(W), .DEPTH(DEPTH), .BRAM(BRAM), .RWR(RWR)) u_fifo (
      .wclk, .wrst, .wvalid, .wready, .wdata, .wslot('0), .wcommit(), .wused(),
      .rclk, .rrst, .rvalid, .rready, .rdata, .rused
    );
  end
endmodule
