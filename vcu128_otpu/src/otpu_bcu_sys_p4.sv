// VCU128 S4 P4 (project file, not upstream; stage 2, HBM AXI 450 MHz): otpu_bcu_sys_p2 with the
// board's read contexts 2..4 per channel (otpu_board MXU_P2 + MXU_P4: the packed FP4 MXU's feeds),
// otpu_mem_ch_p4 (NL = 4 controller lanes, one per HBM AXI port: otpu_hbm_port LANES) instead of
// otpu_mem_ch_p2. Contexts 3 and 4 cross the SLRs through the same otpu_native_reg stages as n2.
// The returns (all four masters' read data) do not cross on otpu_native_reg: otpu_mem_ch_p4 runs
// with EXT_RET, its lanes' tagged returns cross on otpu_slr_x2 (2:1 at aclk 450 MHz, half the
// wires) into otpu_mem_ret4 beside the slice, the issues / holds / resets / pop counts on
// otpu_slr_pipe; otpu_native_reg carries the commands and the accelerator's writes only.
// aclk comes in on clk_f (otpu_vcu128_top P4: hclk; TMEM_PMP 0, so the board does not use it).
// The P2 description follows:
// VCU128 S4 wide P2 (project file, not upstream): otpu_bcu_sys with the board's second native read
// context per channel (otpu_board MXU_P2) and otpu_mem_ch_p2 (two ordered returns, BRAM payload
// FIFOs). Derived from upstream rtl/boards/bcu1525/otpu_bcu_sys.sv (library 0c514b46+58ce1412):
// the same SLL / SLL2 register stages, now also on the read-only port n2 (otpu_native_reg with its
// write side tied off). Wiring of n2 and otpu_mem_ch_p2 as in sim/hbm/tb_board_s4_wide.sv and
// tb_memch_hbm_p2.sv (S4 wide step 4).
// The module keeps the name otpu_bcu_sys (hierarchy u_sys/... unchanged for constraints and the
// floorplan): Top/otpu_s4_p4* lists this file instead of the upstream one; the top sets P2 = P4 = 1
// (its controller lanes NLC = 4).
module otpu_bcu_sys #(
  parameter int S          = 2,
  parameter int D          = 128,
  parameter int MCOLS      = 4,
  parameter int ACT_ROWS   = MCOLS,
  parameter int ACT_BLOCKS = 128,
  parameter int TMEM_WORDS = 1 << 16,
  parameter int IMEM_WORDS = 1 << 15,
  parameter int FIFO_DEPTH = 1024,
  parameter int LANES      = 8,
  parameter int WIN        = 16,
  parameter int RPB        = 8 * LANES,
  parameter int WPB        = 1,
  parameter int TMEM_IMPL  = 0,           // TMEM: 0 a copy per read port, 3 one copy (otpu_board)
  parameter bit TMEM_RQ    = 1'b0,
  parameter int TMEM_NSB   = 8,             // TMEM_IMPL 3 (one copy, docs/tmem_nocopy.md; otpu_board):
  parameter int TMEM_SBP   = 3,             //   RAMs a bank, the sub-bank's address bit, its hash,
  parameter int TMEM_SBH   = 0,             //   replays, true dual-port RAMs, QUANT 3 and COLL the
  parameter bit TMEM_RPL   = 1'b0,          //   DMA's guests, the RAMs pumped at 2x on clk_f (1),
  parameter bit TMEM_TDP   = 1'b0,          //   the read ports' ranks and RAM sides
  parameter bit TMEM_GST   = 1'b0,
  parameter int TMEM_PMP   = 0,
  parameter int TMEM_PRK   = 0,
  parameter int TMEM_SDM   = -1,
  parameter int MXU_IMPL   = 2,
  parameter int MXU_CL     = 16,
  parameter int MXU_E      = 0,             // MXU epilogue lanes (otpu_board; 0: MCOLS / 2)
  parameter int VPU_CL     = 2,
  parameter int ULANES     = 8,
  parameter int TRACE_DEPTH = 16384,
  parameter int PQ_WIN     = 1024,
  parameter bit CHASH      = 1'b1,
  parameter bit DSTEP      = 1'b1,
  parameter int CORE_KHZ   = 100000,
  parameter logic [31:0] BUILD_ID = 32'h0,
  parameter int DDR_MTS    = 1600,
  parameter bit SEQ_WC     = 1'b0,    // EXPERIMENTAL: otpu_seq's wait entries (WAITC, docs/seq_vpu.md; CFG_UARCH bit24)
  parameter int PLATFORM   = 2,
  parameter logic [31:0] ARCH_HASH = 32'h0,
  // bit j: board channel j's native port crosses an SLR (slice 0 in SLR0 on DIMM C1 in SLR1,
  // slice 1 in SLR2 on C2 in SLR1: channels 1 and 3; constraints/bcu1525_floorplan.xdc): two
  // otpu_native_reg, u_tx with the slice and u_rx with the channel, flip-flop to flip-flop across
  // (2 * S bits: one per channel)
  parameter logic [2*S-1:0] SLL = (2 * S)'(4'b1010),
  // bit j (with SLL[j]): channel j's native port crosses two SLRs (a slice in the SLR beyond the
  // next): a third otpu_native_reg, u_mid, in the SLR between, so that no path spans two crossings
  parameter logic [2*S-1:0] SLL2 = '0,
  parameter int CH_LOG2    = 31,            // log2 bytes per channel a slice addresses (otpu_board)
  // otpu_mem_ch's accelerator read credits (beats in flight per channel): the read stream's rate is
  // at most ARD beats per round trip through the controller, so a memory of a longer latency (HBM)
  // needs more than the DDR4 cores' 64. Not a target parameter: the core does not see it.
  parameter int ARD        = 256,
  parameter bit MXU_FIFO_URAM = 1'b1,
  parameter int NC         = 2 * S,         // memory channels (two per slice)
  localparam int NLC       = 4,             // controller lanes per channel (otpu_hbm_port LANES)
  localparam int PCB       = CH_LOG2 - 28   // log2 pseudo-channels a channel (lane_of, as the top)
) (
  // core clock and reset (synchronous, high), XDMA's clock and reset
  input  logic                    clk,
  input  logic                    clk_f,        // TMEM_PMP 1: 2 x clk, rising with it (otpu_board)
  input  logic                    rst,
  input  logic                    ctl_mrst,     // the control master's reset, in clk (otpu_board)
  input  logic                    xclk,
  input  logic                    xrst,
  // board status and pins (otpu_board)
  input  logic [NC-1:0]           calib,
  input  logic [NC-1:0]           ded,
  input  logic [11:0]             temp,
  output logic [2:0]              led,
  output logic [3:0]              i2c_lo,
  input  logic [4:0]              i2c_pin,
  // control registers: AXI4-Lite slave, clk (BAR0 0x0)
  input  logic [11:0]             s_ctl_awaddr,
  input  logic                    s_ctl_awvalid,
  output logic                    s_ctl_awready,
  input  logic [31:0]             s_ctl_wdata,
  input  logic [3:0]              s_ctl_wstrb,
  input  logic                    s_ctl_wvalid,
  output logic                    s_ctl_wready,
  output logic [1:0]              s_ctl_bresp,
  output logic                    s_ctl_bvalid,
  input  logic                    s_ctl_bready,
  input  logic [11:0]             s_ctl_araddr,
  input  logic                    s_ctl_arvalid,
  output logic                    s_ctl_arready,
  output logic [31:0]             s_ctl_rdata,
  output logic [1:0]              s_ctl_rresp,
  output logic                    s_ctl_rvalid,
  input  logic                    s_ctl_rready,
  // XDMA's DMA, one AXI4 master per channel: 128 bits, xclk, no IDs (answered in order), INCR
  // bursts of full-width beats; the channel's 2 GiB in address bits 30:0
  input  logic [NC-1:0]           x_awvalid,
  output logic [NC-1:0]           x_awready,
  input  logic [NC-1:0][30:0]     x_awaddr,
  input  logic [NC-1:0][7:0]      x_awlen,
  input  logic [NC-1:0]           x_wvalid,
  output logic [NC-1:0]           x_wready,
  input  logic [NC-1:0][127:0]    x_wdata,
  input  logic [NC-1:0][15:0]     x_wstrb,
  input  logic [NC-1:0]           x_wlast,
  output logic [NC-1:0]           x_bvalid,
  input  logic [NC-1:0]           x_bready,
  output logic [NC-1:0][1:0]      x_bresp,
  input  logic [NC-1:0]           x_arvalid,
  output logic [NC-1:0]           x_arready,
  input  logic [NC-1:0][30:0]     x_araddr,
  input  logic [NC-1:0][7:0]      x_arlen,
  output logic [NC-1:0]           x_rvalid,
  input  logic [NC-1:0]           x_rready,
  output logic [NC-1:0][127:0]    x_rdata,
  output logic [NC-1:0][1:0]      x_rresp,
  output logic [NC-1:0]           x_rlast,
  // the channels' controller ports, channel j in uclk[j], two ports each ([channel][port];
  // otpu_mem_ch's c_*: port p takes the banks of parity p; the beat within the 2 GiB a slice
  // addresses, 25 bits: the top gives the DDR4 core's 28)
  input  logic [NC-1:0]           uclk,
  input  logic [NC-1:0]           urst,
  output logic [NC-1:0][NLC-1:0]      c_cmd_valid,
  input  logic [NC-1:0][NLC-1:0]      c_cmd_ready,
  output logic [NC-1:0][NLC-1:0]      c_cmd_we,
  output logic [NC-1:0][NLC-1:0][24:0] c_cmd_addr,
  output logic [NC-1:0][NLC-1:0]      c_wdata_valid,
  input  logic [NC-1:0][NLC-1:0]      c_wdata_ready,
  output logic [NC-1:0][NLC-1:0][511:0] c_wdata_data,
  output logic [NC-1:0][NLC-1:0][63:0] c_wdata_we,
  input  logic [NC-1:0][NLC-1:0]      c_rdata_valid,
  input  logic [NC-1:0][NLC-1:0][511:0] c_rdata_data
);
  wire aclk = clk_f;                         // HBM AXI 450 MHz (= 2 x uclk, one MMCM)
  initial if (TMEM_PMP != 0) $fatal(1, "otpu_bcu_sys_p4: clk_f is aclk, TMEM_PMP must be 0");
  localparam int KWP = $clog2(3 + 2), LWP = $clog2(NLC);
  // the returns, beside the slices (otpu_mem_ret4): replace otpu_native_reg's read data
  logic [NC-1:0]              r_n_rvalid;
  logic [NC-1:0][511:0]       r_n_rdata;
  logic [NC-1:0][2:0]         r_c_rvalid;   // contexts 2, 3, 4
  logic [NC-1:0][2:0][511:0]  r_c_rdata;
  // the accelerator's native masters, per channel (the board's side: b_*; the bridge's: n_*)
  logic [NC-1:0]        b_cvalid, b_cready, b_cwe, b_wvalid, b_wready, b_rvalid, b_err;
  logic [NC-1:0][24:0]  b_caddr;
  logic [NC-1:0][511:0] b_wdata, b_rdata;
  logic [NC-1:0][63:0]  b_wmask;
  logic [NC-1:0][15:0]  b_wdone;
  logic [NC-1:0]        n_cvalid, n_cready, n_cwe, n_wvalid, n_wready, n_rvalid, n_err;
  logic [NC-1:0][24:0]  n_caddr;
  logic [NC-1:0][511:0] n_wdata, n_rdata;
  logic [NC-1:0][63:0]  n_wmask;
  logic [NC-1:0][15:0]  n_wdone;
  logic [NC-1:0]        b2_cvalid, b2_cready, b2_rvalid, n2_cvalid, n2_cready, n2_rvalid;
  logic [NC-1:0][24:0]  b2_caddr, n2_caddr;
  logic [NC-1:0][511:0] b2_rdata, n2_rdata;
  // contexts 3 and 4 ([k][channel])
  logic [1:0][NC-1:0]        b34_cvalid, b34_cready, b34_rvalid, n34_cvalid, n34_cready, n34_rvalid;
  logic [1:0][NC-1:0][24:0]  b34_caddr, n34_caddr;
  logic [1:0][NC-1:0][511:0] b34_rdata, n34_rdata;

  for (genvar j = 0; j < NC; j++) begin : g_ch
    if (SLL[j]) begin : g_sll
      logic cv, cr, cwe, wv, wr, rv, err;
      logic [24:0] ca;
      logic [511:0] wd, rd;
      logic [63:0] wm;
      logic [15:0] wdone;
      otpu_native_reg u_tx (.clk, .rst,
        .s_cvalid(b_cvalid[j]), .s_cready(b_cready[j]), .s_cwe(b_cwe[j]), .s_caddr(b_caddr[j]),
        .s_wvalid(b_wvalid[j]), .s_wready(b_wready[j]), .s_wdata(b_wdata[j]),
        .s_wmask(b_wmask[j]), .s_rvalid(), .s_rdata(),
        .s_wdone(b_wdone[j]), .s_err(b_err[j]),
        .m_cvalid(cv), .m_cready(cr), .m_cwe(cwe), .m_caddr(ca), .m_wvalid(wv), .m_wready(wr),
        .m_wdata(wd), .m_wmask(wm), .m_rvalid(rv), .m_rdata(rd), .m_wdone(wdone), .m_err(err));
      logic mcv, mcr, mcwe, mwv, mwr, mrv, merr;
      logic [24:0] mca;
      logic [511:0] mwd, mrd;
      logic [63:0] mwm;
      logic [15:0] mwdone;
      if (SLL2[j]) begin : g_mid
        otpu_native_reg u_mid (.clk, .rst,
          .s_cvalid(cv), .s_cready(cr), .s_cwe(cwe), .s_caddr(ca), .s_wvalid(wv), .s_wready(wr),
          .s_wdata(wd), .s_wmask(wm), .s_rvalid(rv), .s_rdata(rd), .s_wdone(wdone), .s_err(err),
          .m_cvalid(mcv), .m_cready(mcr), .m_cwe(mcwe), .m_caddr(mca), .m_wvalid(mwv),
          .m_wready(mwr), .m_wdata(mwd), .m_wmask(mwm), .m_rvalid(mrv), .m_rdata(mrd),
          .m_wdone(mwdone), .m_err(merr));
      end else begin : g_one
        assign mcv = cv; assign cr = mcr; assign mcwe = cwe; assign mca = ca;
        assign mwv = wv; assign wr = mwr; assign mwd = wd; assign mwm = wm;
        assign rv = mrv; assign rd = mrd; assign wdone = mwdone; assign err = merr;
      end
      otpu_native_reg u_rx (.clk, .rst,
        .s_cvalid(mcv), .s_cready(mcr), .s_cwe(mcwe), .s_caddr(mca), .s_wvalid(mwv),
        .s_wready(mwr), .s_wdata(mwd), .s_wmask(mwm), .s_rvalid(mrv), .s_rdata(mrd),
        .s_wdone(mwdone), .s_err(merr),
        .m_cvalid(n_cvalid[j]), .m_cready(n_cready[j]), .m_cwe(n_cwe[j]), .m_caddr(n_caddr[j]),
        .m_wvalid(n_wvalid[j]), .m_wready(n_wready[j]), .m_wdata(n_wdata[j]),
        .m_wmask(n_wmask[j]), .m_rvalid(n_rvalid[j]), .m_rdata(n_rdata[j]),
        .m_wdone(n_wdone[j]), .m_err(n_err[j]));
      // the second (read-only) context: the same stages, write side unused
      logic c2v, c2r, r2v, m2cv, m2cr, m2rv;
      logic [24:0] c2a, m2ca;
      logic [511:0] r2d, m2rd;
      otpu_native_reg u_tx2 (.clk, .rst,
        .s_cvalid(b2_cvalid[j]), .s_cready(b2_cready[j]), .s_cwe(1'b0), .s_caddr(b2_caddr[j]),
        .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
        .s_rvalid(), .s_rdata(), .s_wdone(), .s_err(),
        .m_cvalid(c2v), .m_cready(c2r), .m_cwe(), .m_caddr(c2a), .m_wvalid(), .m_wready(1'b1),
        .m_wdata(), .m_wmask(), .m_rvalid(r2v), .m_rdata(r2d), .m_wdone('0), .m_err(1'b0));
      if (SLL2[j]) begin : g_mid2
        otpu_native_reg u_mid2 (.clk, .rst,
          .s_cvalid(c2v), .s_cready(c2r), .s_cwe(1'b0), .s_caddr(c2a),
          .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
          .s_rvalid(r2v), .s_rdata(r2d), .s_wdone(), .s_err(),
          .m_cvalid(m2cv), .m_cready(m2cr), .m_cwe(), .m_caddr(m2ca), .m_wvalid(), .m_wready(1'b1),
          .m_wdata(), .m_wmask(), .m_rvalid(m2rv), .m_rdata(m2rd), .m_wdone('0), .m_err(1'b0));
      end else begin : g_one2
        assign m2cv = c2v; assign c2r = m2cr; assign m2ca = c2a;
        assign r2v = m2rv; assign r2d = m2rd;
      end
      otpu_native_reg u_rx2 (.clk, .rst,
        .s_cvalid(m2cv), .s_cready(m2cr), .s_cwe(1'b0), .s_caddr(m2ca),
        .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
        .s_rvalid(m2rv), .s_rdata(m2rd), .s_wdone(), .s_err(),
        .m_cvalid(n2_cvalid[j]), .m_cready(n2_cready[j]), .m_cwe(), .m_caddr(n2_caddr[j]),
        .m_wvalid(), .m_wready(1'b1), .m_wdata(), .m_wmask(),
        .m_rvalid(n2_rvalid[j]), .m_rdata(n2_rdata[j]), .m_wdone('0), .m_err(1'b0));
      // contexts 3 and 4: the same stages as n2
      for (genvar k = 0; k < 2; k++) begin : g_c34
        logic cv, cr, rv, mcv, mcr, mrv;
        logic [24:0] ca, mca;
        logic [511:0] rd, mrd;
        otpu_native_reg u_tx (.clk, .rst,
          .s_cvalid(b34_cvalid[k][j]), .s_cready(b34_cready[k][j]), .s_cwe(1'b0), .s_caddr(b34_caddr[k][j]),
          .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
          .s_rvalid(), .s_rdata(), .s_wdone(), .s_err(),
          .m_cvalid(cv), .m_cready(cr), .m_cwe(), .m_caddr(ca), .m_wvalid(), .m_wready(1'b1),
          .m_wdata(), .m_wmask(), .m_rvalid(rv), .m_rdata(rd), .m_wdone('0), .m_err(1'b0));
        if (SLL2[j]) begin : g_mid
          otpu_native_reg u_mid (.clk, .rst,
            .s_cvalid(cv), .s_cready(cr), .s_cwe(1'b0), .s_caddr(ca),
            .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
            .s_rvalid(rv), .s_rdata(rd), .s_wdone(), .s_err(),
            .m_cvalid(mcv), .m_cready(mcr), .m_cwe(), .m_caddr(mca), .m_wvalid(), .m_wready(1'b1),
            .m_wdata(), .m_wmask(), .m_rvalid(mrv), .m_rdata(mrd), .m_wdone('0), .m_err(1'b0));
        end else begin : g_one
          assign mcv = cv; assign cr = mcr; assign mca = ca;
          assign rv = mrv; assign rd = mrd;
        end
        otpu_native_reg u_rx (.clk, .rst,
          .s_cvalid(mcv), .s_cready(mcr), .s_cwe(1'b0), .s_caddr(mca),
          .s_wvalid(1'b0), .s_wready(), .s_wdata('0), .s_wmask('0),
          .s_rvalid(mrv), .s_rdata(mrd), .s_wdone(), .s_err(),
          .m_cvalid(n34_cvalid[k][j]), .m_cready(n34_cready[k][j]), .m_cwe(), .m_caddr(n34_caddr[k][j]),
          .m_wvalid(), .m_wready(1'b1), .m_wdata(), .m_wmask(),
          .m_rvalid(n34_rvalid[k][j]), .m_rdata(n34_rdata[k][j]), .m_wdone('0), .m_err(1'b0));
      end
    end else begin : g_wire
      assign n_cvalid[j] = b_cvalid[j]; assign b_cready[j] = n_cready[j];
      assign n_cwe[j] = b_cwe[j];       assign n_caddr[j] = b_caddr[j];
      assign n_wvalid[j] = b_wvalid[j]; assign b_wready[j] = n_wready[j];
      assign n_wdata[j] = b_wdata[j];   assign n_wmask[j] = b_wmask[j];

      assign b_wdone[j] = n_wdone[j];   assign b_err[j] = n_err[j];
      assign n2_cvalid[j] = b2_cvalid[j]; assign b2_cready[j] = n2_cready[j];
      assign n2_caddr[j] = b2_caddr[j];
      for (genvar k = 0; k < 2; k++) begin : g_c34w
        assign n34_cvalid[k][j] = b34_cvalid[k][j]; assign b34_cready[k][j] = n34_cready[k][j];
        assign n34_caddr[k][j] = b34_caddr[k][j];
      end
    end
    logic bid, rid;                   // (XIDW 1: XDMA's IDs stay in the SmartConnect)
    logic [NLC-1:0] er_v; logic [NLC-1:0][KWP-1:0] er_k;
    logic [3:0] ei_v; logic [3:0][LWP-1:0] ei_lane;
    logic e_hold, e_hs, e_crst;
    logic [3:0][NLC-1:0][6:0] ep_g;
    otpu_mem_ch_p4 #(.XIDW(1), .ARD(ARD), .PAYLOAD_BRAM(1'b1), .NRC(3), .PCB(PCB), .NL(NLC),
                     .EXT_RET(1'b1)) u_ch (
      .clk, .rst,
      .n_cvalid(n_cvalid[j]), .n_cready(n_cready[j]), .n_cwe(n_cwe[j]), .n_caddr(n_caddr[j]),
      .n_wvalid(n_wvalid[j]), .n_wready(n_wready[j]), .n_wdata(n_wdata[j]),
      .n_wmask(n_wmask[j]), .n_rvalid(n_rvalid[j]), .n_rdata(n_rdata[j]),
      .n_wdone(n_wdone[j]), .n_err(n_err[j]),
      // contexts in the MXU's feed order: 2 (n2), 3, 4
      .n2_cvalid({n34_cvalid[1][j], n34_cvalid[0][j], n2_cvalid[j]}),
      .n2_cready({n34_cready[1][j], n34_cready[0][j], n2_cready[j]}),
      .n2_caddr({n34_caddr[1][j], n34_caddr[0][j], n2_caddr[j]}),
      .n2_rvalid({n34_rvalid[1][j], n34_rvalid[0][j], n2_rvalid[j]}),
      .n2_rdata({n34_rdata[1][j], n34_rdata[0][j], n2_rdata[j]}),
      .xclk, .xrst,
      .x_awvalid(x_awvalid[j]), .x_awready(x_awready[j]), .x_awid(1'b0),
      .x_awaddr({1'b0, x_awaddr[j]}), .x_awlen(x_awlen[j]),
      .x_wvalid(x_wvalid[j]), .x_wready(x_wready[j]), .x_wdata(x_wdata[j]),
      .x_wstrb(x_wstrb[j]), .x_wlast(x_wlast[j]),
      .x_bvalid(x_bvalid[j]), .x_bready(x_bready[j]), .x_bid(bid), .x_bresp(x_bresp[j]),
      .x_arvalid(x_arvalid[j]), .x_arready(x_arready[j]), .x_arid(1'b0),
      .x_araddr({1'b0, x_araddr[j]}), .x_arlen(x_arlen[j]),
      .x_rvalid(x_rvalid[j]), .x_rready(x_rready[j]), .x_rid(rid), .x_rdata(x_rdata[j]),
      .x_rresp(x_rresp[j]), .x_rlast(x_rlast[j]),
      .uclk(uclk[j]), .urst(urst[j]),
      .c_cmd_valid(c_cmd_valid[j]), .c_cmd_ready(c_cmd_ready[j]), .c_cmd_we(c_cmd_we[j]),
      .c_cmd_addr(c_cmd_addr[j]),
      .c_wdata_valid(c_wdata_valid[j]), .c_wdata_ready(c_wdata_ready[j]),
      .c_wdata_data(c_wdata_data[j]), .c_wdata_we(c_wdata_we[j]),
      .c_rdata_valid(c_rdata_valid[j]), .c_rdata_data(c_rdata_data[j]),
      .er_v, .er_k, .ei_v, .ei_lane, .e_hold, .e_hs, .e_crst, .ep_g);
    // the returns across the SLRs (vcu128_floorplan.tcl: the stages' first flip-flops beside the
    // channel in SLR0, the last beside the slice; two crossings: four, the middle two in SLR1)
    // two crossings: stages 0 | 1, 2, 3 | 4 -- Laguna pairs (0, 1) and (3, 4), stage 2 a plain
    // flip-flop in SLR1 (Vivado drops USER_SLL_REG on more than two consecutive registers)
    localparam int XS = SLL2[j] ? 5 : 2;
    logic [NLC-1:0] fv; logic [NLC-1:0][KWP-1:0] fk; logic [NLC-1:0][511:0] fd;
    logic [3:0] fiv; logic [3:0][LWP-1:0] fil; logic fhold, fhs, fcrst;
    logic [3:0][NLC-1:0][6:0] pop_g;
    otpu_slr_x2 #(.NL(NLC), .KW(KWP), .NS(XS)) u_rl (.uclk(uclk[j]), .aclk, .iv(er_v), .ik(er_k),
      .id(c_rdata_data[j]), .ov(fv), .ok(fk), .od(fd));
    otpu_slr_pipe #(.W(1 + 4 * (1 + LWP)), .N(XS)) u_rpu (.clk(uclk[j]),
      .d({e_hold, ei_v, ei_lane}), .q({fhold, fiv, fil}));
    otpu_slr_pipe #(.W(2), .N(XS)) u_rpc (.clk, .d({e_hs, e_crst}), .q({fhs, fcrst}));
    otpu_slr_pipe #(.W(4 * NLC * 7), .N(XS)) u_rpp (.clk, .d(pop_g), .q(ep_g));
    otpu_mem_ret4 #(.NRC(3), .NL(NLC), .ARD(ARD), .BRAM(1'b1)) u_ret (.uclk(uclk[j]), .hold(fhold),
      .iv(fiv), .il(fil), .rv(fv), .rk(fk), .rd(fd), .clk, .hs(fhs), .crst(fcrst),
      .n_rvalid(r_n_rvalid[j]), .n_rdata(r_n_rdata[j]), .n2_rvalid(r_c_rvalid[j]),
      .n2_rdata(r_c_rdata[j]), .pop_g);
    assign b_rvalid[j] = r_n_rvalid[j];    assign b_rdata[j] = r_n_rdata[j];
    assign b2_rvalid[j] = r_c_rvalid[j][0]; assign b2_rdata[j] = r_c_rdata[j][0];
    for (genvar k = 0; k < 2; k++) begin : g_r34
      assign b34_rvalid[k][j] = r_c_rvalid[j][1 + k]; assign b34_rdata[k][j] = r_c_rdata[j][1 + k];
    end
  end

  // HAS_I2C 0: the board's I2C bus (through its mux) is wired to bus 0's pins, but CAPS bit2 stays
  // clear (the host's I2C tools expect the YPCB's LM73 and PCIe SMBus there)
  otpu_board #(.S(S), .D(D), .MCOLS(MCOLS), .ACT_ROWS(ACT_ROWS), .ACT_BLOCKS(ACT_BLOCKS),
               .TMEM_WORDS(TMEM_WORDS), .IMEM_WORDS(IMEM_WORDS), .FIFO_DEPTH(FIFO_DEPTH),
               .LANES(LANES), .WIN(WIN), .RPB(RPB), .WPB(WPB), .MXU_IMPL(MXU_IMPL),
               .MXU_CL(MXU_CL), .MXU_E(MXU_E), .VPU_CL(VPU_CL), .ULANES(ULANES), .CORE_KHZ(CORE_KHZ),
               .BUILD_ID(BUILD_ID), .DDR_MTS(DDR_MTS), .TRACE_DEPTH(TRACE_DEPTH),
               .PQ_WIN(PQ_WIN), .HAS_I2C(1'b0), .CHASH(CHASH), .DSTEP(DSTEP),
               .HOSTCAL(1'b0), .SEQ_WC(SEQ_WC), .PLATFORM(PLATFORM), .ARCH_HASH(ARCH_HASH),
               .CH_LOG2(CH_LOG2), .MXU_P2(1'b1), .MXU_P4(1'b1), .MXU_FIFO_URAM(MXU_FIFO_URAM),
               .TMEM_IMPL(TMEM_IMPL), .TMEM_RQ(TMEM_RQ),
               .TMEM_NSB(TMEM_NSB), .TMEM_SBP(TMEM_SBP), .TMEM_SBH(TMEM_SBH), .TMEM_RPL(TMEM_RPL), .TMEM_TDP(TMEM_TDP),
               .TMEM_GST(TMEM_GST), .TMEM_PMP(TMEM_PMP), .TMEM_PRK(TMEM_PRK), .TMEM_SDM(TMEM_SDM)) u_board (
    .clk, .clk_f(clk), .rst, .ctl_mrst, .calib, .ded, .temp, .led, .i2c_lo, .i2c_pin,
    .s_ctl_awaddr, .s_ctl_awvalid, .s_ctl_awready, .s_ctl_wdata, .s_ctl_wstrb, .s_ctl_wvalid,
    .s_ctl_wready, .s_ctl_bresp, .s_ctl_bvalid, .s_ctl_bready, .s_ctl_araddr, .s_ctl_arvalid,
    .s_ctl_arready, .s_ctl_rdata, .s_ctl_rresp, .s_ctl_rvalid, .s_ctl_rready,
    .n_cvalid(b_cvalid), .n_cready(b_cready), .n_cwe(b_cwe), .n_caddr(b_caddr),
    .n_wvalid(b_wvalid), .n_wready(b_wready), .n_wdata(b_wdata), .n_wmask(b_wmask),
    .n_rvalid(b_rvalid), .n_rdata(b_rdata), .n_wdone(b_wdone), .n_err(b_err),
    .n2_cvalid(b2_cvalid), .n2_cready(b2_cready), .n2_caddr(b2_caddr),
    .n2_rvalid(b2_rvalid), .n2_rdata(b2_rdata),
    .n34_cvalid(b34_cvalid), .n34_cready(b34_cready), .n34_caddr(b34_caddr),
    .n34_rvalid(b34_rvalid), .n34_rdata(b34_rdata), .stream_bytes(), .dma_read_bytes());
endmodule
