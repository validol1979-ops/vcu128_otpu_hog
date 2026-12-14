// VCU128 top: openTPU (FeSens) with its memory channels on HBM2 and the host link over
// 1G Ethernet (RJ45: DP83867 SGMII over LVDS), Ethernet register access. doc/design.md.
// Board profile otpu1g_s4: F450, P2, four slices. Ethernet is the only register master.
//   QDR4_CLK_100MHZ -> MMCM: 200 MHz core/registers and memory controller,
//   400 MHz HBM AXI. clk100 drives SYSMON and HBM APB. DDR4_CLK_100MHZ -> HBM_REF_CLK.
//   RJ45 -> vcu128_eth1g (eth1g_sgmii PCS/PMA + eth_mac_1g_fifo, 256-bit AXIS) -> otpu_eth_bridge in
//   eth_clk = 125 MHz from its own MMCM on clk100: DMA (x_*, eth_clk = xclk of otpu_mem_ch) and
//   AXI-Lite (eth_clk; window 0x50000 eth40_regs there, the rest through the AXI Clock Converter into core_clk).
//   core_clk AXI-Lite: vcu128_control_xbar, Ethernet master; slaves 0x00000 otpu_board s_ctl,
//   0x40000 vcu128_platform_regs (with the thermal monitor), 0x60000 vcu128_mdio (PHY start-up
//   and MDIO access); s_ctl through vcu128_ctl_guard (thermal hold).
//   vcu128_sysmon: SYSMONE4 of every SLR, DRP in clk100.
//   otpu_bcu_sys (upstream + patch 0001: ARD): otpu_board + otpu_mem_ch per channel; each channel's
//   otpu_hbm_port drives four HBM AXI ports (NS = 2 per controller port, vcu128_hbm). S = 2:
//   four channels, all 16 ports; placement by SLR in constr/vcu128_floorplan.tcl (slice 0 and the
//   shell with HBM in SLR0, slice 1 in SLR1).
//
// LEDs: 0 core heartbeat, 1 MMCMs locked, 2 HBM calibrated (both stacks), 3 1G link (PCS),
//       4..6 otpu_board led[2:0], 7 HBM AXI error.
//
// Parameters: the target's (target/vcu128.toml through opentpu.target rtl_params; defaults are
// its values) and Hog's version parameters.

module otpu_vcu128_top #(
    // Hog version parameters (hog_tools/templates/top_version_params.v)
    // GLOBAL_SHA: the newest commit of every project list (sources, constraints, IP; no Vitis
    // application here, so software never moves it) -- the board's BUILD_ID. TOP_SHA misses a
    // constraints-only change (6817049 reported Top's d3cadc3).
    parameter [31:0] GLOBAL_SHA = 32'h00000000,
    parameter [31:0] TOP_VER    = 32'h00000000,
    parameter [31:0] TOP_SHA    = 32'h00000000,
    parameter [31:0] HOG_VER    = 32'h00000000,
    parameter [31:0] HOG_SHA    = 32'h00000000,
    parameter [31:0] CON_VER    = 32'h00000000,
    parameter [31:0] CON_SHA    = 32'h00000000,
    parameter [31:0] OTHERS_VER = 32'h00000000,
    parameter [31:0] OTHERS_SHA = 32'h00000000,
    parameter [31:0] IPS_VER    = 32'h00000000,
    parameter [31:0] IPS_SHA    = 32'h00000000,
    // target vcu128 (stage 2: two slices)
    parameter int S          = 2,           // Top/otpu; S = 4: Top/otpu_s4 [generics]
    parameter int D          = 128,
    parameter int MCOLS      = 4,
    parameter int ACT_ROWS   = 4,
    parameter int ACT_BLOCKS = 128,
    parameter int TMEM_WORDS = 1 << 16,
    parameter int IMEM_WORDS = 1 << 15,
    parameter int FIFO_DEPTH = 1024,
    parameter int LANES      = 8,
    parameter int WIN        = 16,
    parameter int RPB        = 64,
    parameter int WPB        = 1,
    parameter int TMEM_IMPL  = 0,
    parameter int MXU_IMPL   = 2,
    parameter int MXU_CL     = 16,
    parameter int VPU_CL     = 2,
    parameter int ULANES     = 8,
    parameter int PQ_WIN     = 1024,
    parameter bit CHASH      = 1'b1,
    parameter bit DSTEP      = 1'b1,
    parameter int CORE_KHZ   = 200000,
    // core_clk = VCO / (CORE_DIV8 / 8) (CLKOUT0's fractional divider, steps of 1/8): 36 -> 200
    // MHz, 39 -> 184.615, 40 -> 180 with the legacy 900 MHz VCO; 48 -> 200 at 1200 MHz.
    parameter int CORE_DIV8  = 36,
    parameter int DDR_MTS    = 1800,
    parameter bit SEQ_WC     = 1'b0,
    parameter int PLATFORM   = 3,
    parameter logic [31:0] ARCH_HASH = 32'hc6166c02, // target/vcu128.toml; S = 4: f83fc219
    // S4 wide P2 (Top/otpu_s4_p2): two native read contexts per channel (otpu_bcu_sys_p2,
    // otpu_mem_ch_p2), otpu_hbm_port with two returns (RD 128, URAM payload), every slice outside
    // SLR0 (slices 0, 1 in SLR1, 2, 3 in SLR2: vcu128_floorplan.tcl layout P2)
    parameter bit P2 = 1'b0,
    // Fast HBM adapter (AXI_FAST): hclk drives the IP's 32 AXI ports and otpu_hbm_port's AXI side.
    // The memory controller uses uclk at half the AXI frequency, with coincident edges.
    parameter bit F450 = 1'b0,
    // S4 P4 (Top/otpu_s4_p4*, needs P2 and F450): the packed FP4 MXU's four streams a slice, three
    // read contexts a channel and four controller lanes (otpu_bcu_sys_p4: otpu_mem_ch_p4,
    // otpu_hbm_port LANES: AXI port a of channel j on its local pseudo-channel 4j + a)
    parameter bit P4 = 1'b0,
    // Both stacks in ip_f450/hbm_0 use a 400 MHz AXI input with this profile.
    parameter bit HBM_400 = 1'b0,
    parameter bit HBM_LOCAL_AXI_RESET = 1'b0,
    parameter bit HBM_WQ_SKID = 1'b0,
    parameter bit HBM_STACK_AXI_RESET = 1'b0,
    parameter bit HBM_W_OUTPUT_FIFO = 1'b0,
    parameter bit HBM_LOCAL_UCLK_RESET = 1'b0
)(
    input  wire        QDR4_CLK_100MHZ_P,
    input  wire        QDR4_CLK_100MHZ_N,
    input  wire        DDR4_CLK_100MHZ_P,
    input  wire        DDR4_CLK_100MHZ_N,
    input  wire        CPU_RESET,
    output wire [7:0]  GPIO_LED,

    // 1G PHY U62 (bank 67, UG1302 table 27): SGMII_IN = FPGA TX, SGMII_OUT = FPGA RX
    output wire        ENET_SGMII_IN_P,
    output wire        ENET_SGMII_IN_N,
    input  wire        ENET_SGMII_OUT_P,
    input  wire        ENET_SGMII_OUT_N,
    input  wire        ENET_SGMII_CLK_P,       // 625 MHz from the PHY (6-wire SGMII)
    input  wire        ENET_SGMII_CLK_N,
    output wire        ENET_MDC,
    inout  wire        ENET_MDIO,
    input  wire        ENET_PDWN_B_I_INT_B_O,  // PHY INT_N / PWDN_N: not driven, PULLUP in the XDC (vcu128_opentpu_hog)
    input  wire        ENET_DUMMY_NC           // BL23, T3L_N0: the PCS's RX-nibble bitslice 0 (no net)
);

    localparam int NC = 2 * S;
    // otpu_bcu_sys SLL: channel j's native port crosses an SLR (two otpu_native_reg, flip-flop to
    // flip-flop); SLL2 (patch 0004): it crosses two (a third, u_mid, in the SLR between).
    // constr/vcu128_floorplan.tcl. HBM and every otpu_mem_ch sit in SLR0.
    //   S = 2: slice 0 in SLR0, slice 1 in SLR1 (its channels 2, 3 cross).
    //   S = 4 (layout L2): slice 0 in SLR0, slices 1, 2 in SLR1 (channels 2..5 cross), slice 3 in
    //          SLR2 (channels 6, 7 cross two SLRs). L1 (slices 0, 1 in SLR1, 2, 3 in SLR2; 8'hFF /
    //          8'hF0) congested SLR1's long lines (build B, 22.10).
    localparam logic [2*S-1:0] SLL  = (2 * S)'((S == 4) ? (P2 ? 8'hFF : 8'hFC) : (S == 2) ? 8'h0C : 8'h00);
    localparam logic [2*S-1:0] SLL2 = (2 * S)'((S == 4) ? (P2 ? 8'hF0 : 8'hC0) : 8'h00);
    // HBM per channel: 2 GiB (8 pseudo-channels) at S <= 2, 1 GiB (4, one mini-switch) at S = 4
    // (eight channels in 8 GB); otpu_board reports it (CFG_DRAM, patch 0004), DRAM_BYTES 2 x that
    localparam int CH_LOG2 = (S == 4) ? 30 : 31;
    localparam int PCB     = CH_LOG2 - 28;      // otpu_hbm_port: log2 pseudo-channels a channel
    // register-slice stages between the 40G bridge and the channels (vcu128_xreg). P2 puts the
    // last stage in SLR0 next to its channel, far from the SLR1->SLR0 crossing: build 6712d8d
    // (09.11.2026) failed eth_clk by -0.200 ns on g_st[1] -> g_st[0] (one LUT, ~2.5 ns of route).
    // P2 adds an unconstrained middle stage (vcu128_floorplan.tcl pins the first and the last).
    localparam int XREG = P2 ? 3 : 2;

    // ------------------------------------------------------------------ clocks
    wire clk_in, clk_fb, core_mmcm, uclk_mmcm, clk100_mmcm, core_clk, uclk, clk100, locked;
    wire hclk_mmcm, hclk;
    localparam int VCO_MULT = HBM_400 ? 12 : 9;
    localparam int HCLK_DIV = HBM_400 ? 3 : 2;
    initial if ((HBM_400 && !F450) || CORE_DIV8 < 36 || CORE_DIV8 > 64 ||
                CORE_KHZ != 800000 * VCO_MULT / CORE_DIV8)
        $fatal(1, "Invalid clock profile: HBM_400=%0d F450=%0d CORE_DIV8=%0d CORE_KHZ=%0d",
               HBM_400, F450, CORE_DIV8, CORE_KHZ);

    IBUFDS u_ibuf_sys (.I(QDR4_CLK_100MHZ_P), .IB(QDR4_CLK_100MHZ_N), .O(clk_in));

    // A common VCO gives the fast AXI and controller clocks coincident edges at 2:1.
    // The APB/SYSMON clock is always 100 MHz and feeds the Ethernet MMCM.
    MMCME4_BASE #(
        .CLKIN1_PERIOD    (10.0),
        .DIVCLK_DIVIDE    (1),
        .CLKFBOUT_MULT_F  (real'(VCO_MULT)),
        .CLKOUT0_DIVIDE_F (CORE_DIV8 / 8.0),
        .CLKOUT1_DIVIDE   (2 * HCLK_DIV),
        .CLKOUT2_DIVIDE   (VCO_MULT),
        .CLKOUT3_DIVIDE   (F450 ? HCLK_DIV : 1)
    ) u_mmcm (
        .CLKIN1   (clk_in),
        .CLKFBIN  (clk_fb),
        .CLKFBOUT (clk_fb),
        .CLKOUT0  (core_mmcm),
        .CLKOUT1  (uclk_mmcm),
        .CLKOUT2  (clk100_mmcm),
        .CLKOUT3  (hclk_mmcm),
        .LOCKED   (locked),
        .RST      (CPU_RESET),
        .PWRDWN   (1'b0)
    );
    BUFG u_bufg_core (.I(core_mmcm), .O(core_clk));
    BUFG u_bufg_100  (.I(clk100_mmcm), .O(clk100));
    if (HBM_400) begin : g_hbm_400_clocks
        // A common output removes MMCM phase error from synchronous HBM paths.
        // Clear both dividers while CPU_RESET holds the MMCM in reset.
        BUFGCE_DIV #(.BUFGCE_DIVIDE(1)) u_bufg_h
            (.I(hclk_mmcm), .CE(1'b1), .CLR(CPU_RESET), .O(hclk));
        BUFGCE_DIV #(.BUFGCE_DIVIDE(2)) u_bufg_u
            (.I(hclk_mmcm), .CE(1'b1), .CLR(CPU_RESET), .O(uclk));
    end else begin : g_independent_hbm_clocks
        BUFG u_bufg_u (.I(uclk_mmcm), .O(uclk));
        if (F450) begin : g_hclk
            BUFG u_bufg_h (.I(hclk_mmcm), .O(hclk));
        end else begin : g_nohclk
            assign hclk = uclk;
        end
    end

    wire hbm_ref;
    IBUFDS u_ibuf_hbm (.I(DDR4_CLK_100MHZ_P), .IB(DDR4_CLK_100MHZ_N), .O(hbm_ref));

    // Resets: asserted asynchronously with the MMCM unlocked, released synchronously.
    wire core_rst;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_core_rst_sync (
        .src_arst(!locked), .dest_clk(core_clk), .dest_arst(core_rst));

    wire u_rst_mmcm;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_u_rst_sync (
        .src_arst(!locked), .dest_clk(uclk), .dest_arst(u_rst_mmcm));

    // HBM AXI reset in hclk (at F450 its own synchronizer; else the uclk one)
    wire h_rst_mmcm;
    if (F450) begin : g_hrst
        xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_h_rst_sync (
            .src_arst(!locked), .dest_clk(hclk), .dest_arst(h_rst_mmcm));
    end else begin : g_nohrst
        assign h_rst_mmcm = u_rst_mmcm;
    end

    // Both switches release on the same hclk edge from the common
    // synchronizer. The extra registers keep async assertion even if hclk stops.
    wire [1:0] stack_aresetn;
    if (HBM_STACK_AXI_RESET) begin : g_stack_axi_reset
        for (genvar stack = 0; stack < 2; stack++) begin : g_stack
            (* DONT_TOUCH = "TRUE" *)
            FDCE #(.INIT(1'b0)) u_release (
                .C(hclk), .CE(1'b1), .CLR(h_rst_mmcm), .D(1'b1), .Q(stack_aresetn[stack]));
        end
    end else begin : g_common_axi_reset
        assign stack_aresetn = {2{!h_rst_mmcm}};
    end

    wire rst100;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_r100_rst_sync (
        .src_arst(!locked), .dest_clk(clk100), .dest_arst(rst100));          // HBM APB

    // ------------------------------------------------------------------ HBM
    // Channel j: otpu_hbm_port with NS = 2 AXI ports per controller port, its port a = p + 2k
    // (controller port p, sub-port k) on the IP's AXI_(hp(j, a)) (vcu128_hbm: h_*[i] = AXI_i).
    // Sub-port k only addresses pseudo-channels of its own mini-switch (no lateral path):
    //   2 GiB (S <= 2): pseudo-channels 8j .. 8j + 7, sub-port k 8j + 4k .. + 3: AXI 8j + 4k + p;
    //   1 GiB (S = 4):  pseudo-channels 4j .. 4j + 3 = mini-switch j, all four: AXI 4j + a.
    // AXI ports no channel uses are tied off below.
    localparam int HNS = 2;             // otpu_hbm_port NS
    localparam int HRD = 32;            // otpu_hbm_port RD: read slots per AXI port (64: full
                                        //   stream at 200 MHz up to 200 uclk, sim/hbm)
    // otpu_mem_ch read credits per channel (otpu_bcu_sys ARD, patch 0001): upstream's 64 caps the
    // read stream at 7.7 GB/s at an HBM latency of 100 uclk cycles; 256 holds 12.8 GB/s (200 MHz
    // core) to 150 cycles with HRD 64, 12.5 at 80 with HRD 32 (sim/hbm test_system_ard)
    localparam int ARD = 256;
    localparam int NP  = 32;            // vcu128_hbm's AXI ports
    function automatic int hp(input int j, input int a);
        return (PCB == 2) ? 4 * j + a : 8 * j + 4 * (a / 2) + a % 2;
    endfunction
    function automatic logic [NP-1:0] hp_used();
        logic [NP-1:0] u = '0;
        for (int j = 0; j < NC; j++)
            for (int a = 0; a < 2 * HNS; a++) u[hp(j, a)] = 1'b1;
        return u;
    endfunction
    localparam logic [NP-1:0] HP_USED = hp_used();
    wire [1:0] hbm_calib;
    wire [1:0] hbm_cattrip;
    wire [6:0] hbm_temp0, hbm_temp1;

    // calibration done in uclk: the HBM ports' reset is held until both stacks are up
    wire [1:0] calib_u2;
    xpm_cdc_array_single #(.WIDTH(2), .DEST_SYNC_FF(2), .SRC_INPUT_REG(0)) u_calib_u2 (
        .src_clk(1'b0), .src_in(hbm_calib), .dest_clk(uclk), .dest_out(calib_u2));
    wire u_rst = u_rst_mmcm || !(&calib_u2);
    wire [NC-1:0] channel_urst;
    if (HBM_LOCAL_UCLK_RESET) begin : g_channel_urst
        for (genvar channel = 0; channel < NC; channel++) begin : g_reset
            // The controller and its adapter use the same local reset.
            // The common request asserts immediately and releases on uclk.
            (* DONT_TOUCH = "TRUE" *)
            FDPE #(.INIT(1'b1)) u_reset (
                .C(uclk), .CE(1'b1), .PRE(u_rst), .D(1'b0), .Q(channel_urst[channel]));
        end
    end else begin : g_global_urst
        assign channel_urst = {NC{u_rst}};
    end

    logic [NP-1:0][32:0]  h_awaddr, h_araddr;
    logic [NP-1:0][5:0]   h_awid, h_arid, h_bid, h_rid;
    logic [NP-1:0][3:0]   h_awlen, h_arlen;
    logic [NP-1:0][2:0]   h_awsize, h_arsize;
    logic [NP-1:0][1:0]   h_awburst, h_arburst, h_bresp, h_rresp;
    logic [NP-1:0]        h_awvalid, h_awready, h_wvalid, h_wready, h_wlast;
    logic [NP-1:0]        h_bvalid, h_bready, h_arvalid, h_arready;
    logic [NP-1:0]        h_rvalid, h_rready, h_rlast;
    logic [NP-1:0][255:0] h_wdata, h_rdata;
    logic [NP-1:0][31:0]  h_wstrb, h_wpar;

    // write data parity from otpu_hbm_port (per byte; the IP's parity check is off)

    vcu128_hbm u_hbm (
        .hbm_ref (hbm_ref), .aclk (hclk), .aresetn (stack_aresetn), .pclk (clk100), .presetn (!rst100),
        .h_awaddr, .h_awburst, .h_awid, .h_awlen, .h_awsize, .h_awvalid, .h_awready,
        .h_wdata, .h_wlast, .h_wstrb, .h_wpar, .h_wvalid, .h_wready,
        .h_bready, .h_bid, .h_bresp, .h_bvalid,
        .h_araddr, .h_arburst, .h_arid, .h_arlen, .h_arsize, .h_arvalid, .h_arready,
        .h_rready, .h_rdata, .h_rid, .h_rlast, .h_rresp, .h_rvalid,
        .calib (hbm_calib), .cattrip (hbm_cattrip), .temp0 (hbm_temp0), .temp1 (hbm_temp1)
    );

    // ------------------------------------------------------------------ 1G Ethernet
    // eth_clk 125 MHz from its own MMCM on clk100, not from the PHY: the bridge, vcu128_xreg and the
    // registers keep running without a link (the 40G build's eth_clk was the GT's tx_clk_out).
    wire eth_clk_mmcm, eth_fb, eth_locked, eth_clk;
    MMCME4_BASE #(
        .CLKIN1_PERIOD (10.0), .DIVCLK_DIVIDE (1), .CLKFBOUT_MULT_F (10.0), .CLKOUT0_DIVIDE_F (8.0)
    ) u_mmcm_eth (
        .CLKIN1 (clk100), .CLKFBIN (eth_fb), .CLKFBOUT (eth_fb), .CLKOUT0 (eth_clk_mmcm),
        .LOCKED (eth_locked), .RST (!locked), .PWRDWN (1'b0)
    );
    BUFG u_bufg_eth (.I (eth_clk_mmcm), .O (eth_clk));

    wire [255:0] rx_tdata, tx_tdata;
    wire [31:0]  rx_tkeep, tx_tkeep;
    wire         rx_tvalid, rx_tlast, rx_tuser, tx_tvalid, tx_tlast, tx_tuser, tx_tready;

    wire        eth_pcs_reset;          // vcu128_mdio (core_clk): until the PHY gives 625 MHz
    wire        eth_link;               // PCS link, synchronized into core_clk
    wire        eth_full_reset_req;     // platform register: rerun the PHY start-up
    wire [15:0] pcs_status;
    wire        pcs_locked, an_complete;
    wire        eth_rst;

    vcu128_eth1g u_eth1g (
        .clk100 (clk100), .rst100 (rst100), .pcs_reset_in (eth_pcs_reset),
        .logic_clk (eth_clk), .logic_locked (eth_locked), .logic_rst (eth_rst),
        .refclk625_p (ENET_SGMII_CLK_P), .refclk625_n (ENET_SGMII_CLK_N),
        .rxp (ENET_SGMII_OUT_P), .rxn (ENET_SGMII_OUT_N), .dummy_in (ENET_DUMMY_NC),
        .txp (ENET_SGMII_IN_P), .txn (ENET_SGMII_IN_N),
        .tx_tdata (tx_tdata), .tx_tkeep (tx_tkeep), .tx_tvalid (tx_tvalid), .tx_tlast (tx_tlast),
        .tx_tuser (tx_tuser), .tx_tready (tx_tready),
        .rx_tdata (rx_tdata), .rx_tkeep (rx_tkeep), .rx_tvalid (rx_tvalid), .rx_tlast (rx_tlast),
        .rx_tuser (rx_tuser),
        .pcs_status (pcs_status), .pcs_locked (pcs_locked), .an_complete (an_complete),
        .tx_error_underflow (), .tx_fifo_overflow (), .tx_fifo_bad_frame (), .tx_fifo_good_frame (),
        .rx_error_bad_frame (), .rx_error_bad_fcs (),
        .rx_fifo_overflow (), .rx_fifo_bad_frame (), .rx_fifo_good_frame ()
    );

    // ------------------------------------------------------------------ bridge
    wire [47:0] local_mac;
    wire [31:0] local_ip;
    wire [15:0] local_port;
    wire [16:0] bridge_ev;
    wire [31:0] bridge_status;

    // x_*: otpu_bcu_sys's DMA slaves (otpu_mem_ch xclk sides); xb_*: the bridge's masters;
    // vcu128_xreg between them (register slices, eth_clk)
    logic [NC-1:0]        x_awvalid, x_awready, x_wvalid, x_wready, x_wlast, x_bvalid, x_bready;
    logic [NC-1:0]        x_arvalid, x_arready, x_rvalid, x_rready, x_rlast;
    logic [NC-1:0][30:0]  x_awaddr, x_araddr;
    logic [NC-1:0][7:0]   x_awlen, x_arlen;
    logic [NC-1:0][127:0] x_wdata, x_rdata;
    logic [NC-1:0][15:0]  x_wstrb;
    logic [NC-1:0][1:0]   x_bresp, x_rresp;
    logic [NC-1:0]        xb_awvalid, xb_awready, xb_wvalid, xb_wready, xb_wlast, xb_bvalid, xb_bready;
    logic [NC-1:0]        xb_arvalid, xb_arready, xb_rvalid, xb_rready, xb_rlast;
    logic [NC-1:0][30:0]  xb_awaddr, xb_araddr;
    logic [NC-1:0][7:0]   xb_awlen, xb_arlen;
    logic [NC-1:0][127:0] xb_wdata, xb_rdata;
    logic [NC-1:0][15:0]  xb_wstrb;
    logic [NC-1:0][1:0]   xb_bresp, xb_rresp;

    // eth_clk AXI-Lite from the bridge
    wire [19:0] e_awaddr, e_araddr;
    wire [31:0] e_wdata, e_rdata;
    wire [3:0]  e_wstrb;
    wire [1:0]  e_bresp, e_rresp;
    wire        e_awvalid, e_awready, e_wvalid, e_wready, e_bvalid, e_bready;
    wire        e_arvalid, e_arready, e_rvalid, e_rready;

    otpu_eth_bridge #(.NC(NC)) u_bridge (
        .clk (eth_clk), .rst (eth_rst),
        .local_mac (local_mac), .local_ip (local_ip), .local_port (local_port),
        .rx_tdata (rx_tdata), .rx_tkeep (rx_tkeep), .rx_tvalid (rx_tvalid),
        .rx_tlast (rx_tlast), .rx_tuser (rx_tuser),
        .tx_tdata (tx_tdata), .tx_tkeep (tx_tkeep), .tx_tvalid (tx_tvalid),
        .tx_tlast (tx_tlast), .tx_tuser (tx_tuser), .tx_tready (tx_tready),
        .x_awvalid (xb_awvalid), .x_awready (xb_awready), .x_awaddr (xb_awaddr),
        .x_awlen (xb_awlen), .x_wvalid (xb_wvalid), .x_wready (xb_wready), .x_wdata (xb_wdata),
        .x_wstrb (xb_wstrb), .x_wlast (xb_wlast), .x_bvalid (xb_bvalid), .x_bready (xb_bready),
        .x_bresp (xb_bresp), .x_arvalid (xb_arvalid), .x_arready (xb_arready),
        .x_araddr (xb_araddr), .x_arlen (xb_arlen), .x_rvalid (xb_rvalid), .x_rready (xb_rready),
        .x_rdata (xb_rdata), .x_rresp (xb_rresp), .x_rlast (xb_rlast),
        .m_axil_awaddr (e_awaddr), .m_axil_awvalid (e_awvalid), .m_axil_awready (e_awready),
        .m_axil_wdata (e_wdata), .m_axil_wstrb (e_wstrb), .m_axil_wvalid (e_wvalid),
        .m_axil_wready (e_wready), .m_axil_bresp (e_bresp), .m_axil_bvalid (e_bvalid),
        .m_axil_bready (e_bready), .m_axil_araddr (e_araddr), .m_axil_arvalid (e_arvalid),
        .m_axil_arready (e_arready), .m_axil_rdata (e_rdata), .m_axil_rresp (e_rresp),
        .m_axil_rvalid (e_rvalid), .m_axil_rready (e_rready),
        .ev (bridge_ev), .status (bridge_status)
    );

    // The DMA masters through two register-slice stages into otpu_bcu_sys (S = 2: the channels'
    // otpu_mem_ch sit along HBM, from AXI port 00 to 19; the 312.5 MHz eth_clk paths did not
    // close with the bridge on them directly, 88f6cb5)
    vcu128_xreg #(.NC (NC), .STAGES (XREG)) u_xreg (
        .clk (eth_clk), .rst (eth_rst),
        .s_awvalid (xb_awvalid), .s_awready (xb_awready), .s_awaddr (xb_awaddr), .s_awlen (xb_awlen),
        .s_wvalid (xb_wvalid), .s_wready (xb_wready), .s_wdata (xb_wdata), .s_wstrb (xb_wstrb),
        .s_wlast (xb_wlast), .s_bvalid (xb_bvalid), .s_bready (xb_bready), .s_bresp (xb_bresp),
        .s_arvalid (xb_arvalid), .s_arready (xb_arready), .s_araddr (xb_araddr), .s_arlen (xb_arlen),
        .s_rvalid (xb_rvalid), .s_rready (xb_rready), .s_rdata (xb_rdata), .s_rresp (xb_rresp),
        .s_rlast (xb_rlast),
        .m_awvalid (x_awvalid), .m_awready (x_awready), .m_awaddr (x_awaddr), .m_awlen (x_awlen),
        .m_wvalid (x_wvalid), .m_wready (x_wready), .m_wdata (x_wdata), .m_wstrb (x_wstrb),
        .m_wlast (x_wlast), .m_bvalid (x_bvalid), .m_bready (x_bready), .m_bresp (x_bresp),
        .m_arvalid (x_arvalid), .m_arready (x_arready), .m_araddr (x_araddr), .m_arlen (x_arlen),
        .m_rvalid (x_rvalid), .m_rready (x_rready), .m_rdata (x_rdata), .m_rresp (x_rresp),
        .m_rlast (x_rlast)
    );

    // Window 0x50000 -> eth40_regs (eth_clk); the bridge keeps one transaction in flight
    // with a stable address, so the decode may be combinational.
    wire w_loc = e_awaddr[19:16] == 4'h5;
    wire r_loc = e_araddr[19:16] == 4'h5;

    wire [31:0] er_rdata;
    wire [1:0]  er_bresp, er_rresp;
    wire        er_awready, er_wready, er_bvalid, er_arready, er_rvalid;
    wire [19:0] c_awaddr, c_araddr;
    wire [31:0] c_rdata;
    wire [1:0]  c_bresp, c_rresp;
    wire        c_awready, c_wready, c_bvalid, c_arready, c_rvalid;

    // link status into eth_clk for eth40_regs (link_s3: a plain stage after the synchronizer)
    wire [31:0] link_s2;
    logic [31:0] link_s3;
    xpm_cdc_array_single #(.WIDTH(32), .DEST_SYNC_FF(2), .SRC_INPUT_REG(0), .INIT_SYNC_FF(0)) u_link_status (
        .src_clk(1'b0), .src_in({pcs_status, 6'd0, 1'b0, pcs_status[0], 3'd0, pcs_locked, 3'd0, pcs_status[1]}), .dest_clk(eth_clk), .dest_out(link_s2));
    always_ff @(posedge eth_clk) link_s3 <= link_s2;

    eth40_regs #(.NEV(17), .PARAMS(32'(NC))) u_eth_regs (
        .clk (eth_clk), .rst (eth_rst),
        .s_awaddr (e_awaddr[7:0]), .s_awvalid (e_awvalid && w_loc), .s_awready (er_awready),
        .s_wdata (e_wdata), .s_wstrb (e_wstrb), .s_wvalid (e_wvalid && w_loc), .s_wready (er_wready),
        .s_bresp (er_bresp), .s_bvalid (er_bvalid), .s_bready (e_bready),
        .s_araddr (e_araddr[7:0]), .s_arvalid (e_arvalid && r_loc), .s_arready (er_arready),
        .s_rdata (er_rdata), .s_rresp (er_rresp), .s_rvalid (er_rvalid), .s_rready (e_rready),
        .local_mac (local_mac), .local_ip (local_ip), .local_port (local_port),
        .link_stat (link_s3), .bridge_stat (bridge_status), .ev (bridge_ev)
    );

    wire [19:0] k_awaddr, k_araddr;
    wire [31:0] k_wdata, k_rdata;
    wire [3:0]  k_wstrb;
    wire [1:0]  k_bresp, k_rresp;
    wire        k_awvalid, k_awready, k_wvalid, k_wready, k_bvalid, k_bready;
    wire        k_arvalid, k_arready, k_rvalid, k_rready;

    vcu128_control_link u_axil_cdc (
        .s_axi_aclk (eth_clk), .client_reset (eth_rst),
        .s_axi_awaddr (e_awaddr), .s_axi_awprot (3'b0), .s_axi_awvalid (e_awvalid && !w_loc),
        .s_axi_awready (c_awready), .s_axi_wdata (e_wdata), .s_axi_wstrb (e_wstrb),
        .s_axi_wvalid (e_wvalid && !w_loc), .s_axi_wready (c_wready),
        .s_axi_bresp (c_bresp), .s_axi_bvalid (c_bvalid), .s_axi_bready (e_bready),
        .s_axi_araddr (e_araddr), .s_axi_arprot (3'b0), .s_axi_arvalid (e_arvalid && !r_loc),
        .s_axi_arready (c_arready), .s_axi_rdata (c_rdata), .s_axi_rresp (c_rresp),
        .s_axi_rvalid (c_rvalid), .s_axi_rready (e_rready),
        .m_axi_aclk (core_clk), .m_axi_aresetn (!core_rst),
        .m_axi_awaddr (k_awaddr), .m_axi_awprot (), .m_axi_awvalid (k_awvalid),
        .m_axi_awready (k_awready), .m_axi_wdata (k_wdata), .m_axi_wstrb (k_wstrb),
        .m_axi_wvalid (k_wvalid), .m_axi_wready (k_wready), .m_axi_bresp (k_bresp),
        .m_axi_bvalid (k_bvalid), .m_axi_bready (k_bready),
        .m_axi_araddr (k_araddr), .m_axi_arprot (), .m_axi_arvalid (k_arvalid),
        .m_axi_arready (k_arready), .m_axi_rdata (k_rdata), .m_axi_rresp (k_rresp),
        .m_axi_rvalid (k_rvalid), .m_axi_rready (k_rready)
    );

    assign e_awready = w_loc ? er_awready : c_awready;
    assign e_wready  = w_loc ? er_wready  : c_wready;
    assign e_bvalid  = er_bvalid || c_bvalid;
    assign e_bresp   = er_bvalid ? er_bresp : c_bresp;
    assign e_arready = r_loc ? er_arready : c_arready;
    assign e_rvalid  = er_rvalid || c_rvalid;
    assign e_rdata   = er_rvalid ? er_rdata : c_rdata;
    assign e_rresp   = er_rvalid ? er_rresp : c_rresp;

    // Ethernet is the sole AXI4-Lite control master.
    localparam int NS = 3;
    logic [NS-1:0][31:0] y_awaddr, y_araddr;
    logic [NS-1:0][31:0] y_wdata, y_rdata;
    logic [NS-1:0][3:0] y_wstrb;
    logic [NS-1:0][1:0] y_bresp, y_rresp;
    logic [NS-1:0] y_awvalid, y_awready, y_wvalid, y_wready;
    logic [NS-1:0] y_bvalid, y_bready, y_arvalid, y_arready;
    logic [NS-1:0] y_rvalid, y_rready;

    // Windows 0x00000, 0x40000 and 0x60000 are configured in the crossbar XCI.
    vcu128_control_xbar u_xbar (
        .aclk (core_clk), .aresetn (!core_rst),
        .s_axi_awprot (3'b0), .s_axi_arprot (3'b0), .m_axi_awprot (), .m_axi_arprot (),
        .s_axi_awaddr ({12'b0, k_awaddr}), .s_axi_awvalid (k_awvalid), .s_axi_awready (k_awready),
        .s_axi_wdata (k_wdata), .s_axi_wstrb (k_wstrb), .s_axi_wvalid (k_wvalid), .s_axi_wready (k_wready),
        .s_axi_bresp (k_bresp), .s_axi_bvalid (k_bvalid), .s_axi_bready (k_bready),
        .s_axi_araddr ({12'b0, k_araddr}), .s_axi_arvalid (k_arvalid), .s_axi_arready (k_arready),
        .s_axi_rdata (k_rdata), .s_axi_rresp (k_rresp), .s_axi_rvalid (k_rvalid), .s_axi_rready (k_rready),
        .m_axi_awaddr (y_awaddr), .m_axi_awvalid (y_awvalid), .m_axi_awready (y_awready),
        .m_axi_wdata (y_wdata), .m_axi_wstrb (y_wstrb), .m_axi_wvalid (y_wvalid), .m_axi_wready (y_wready),
        .m_axi_bresp (y_bresp), .m_axi_bvalid (y_bvalid), .m_axi_bready (y_bready),
        .m_axi_araddr (y_araddr), .m_axi_arvalid (y_arvalid), .m_axi_arready (y_arready),
        .m_axi_rdata (y_rdata), .m_axi_rresp (y_rresp), .m_axi_rvalid (y_rvalid), .m_axi_rready (y_rready)
    );

    // die temperature and supplies of every SLR (thermal/vcu128_sysmon, DRP in clk100)
    logic [2:0][3:0][15:0] sm_snap;
    logic [2:0]            sm_valid, sm_err, sm_ot;
    logic                  sm_tog;
    vcu128_sysmon #(.NSLR (3), .DCLK_KHZ (100000)) u_sysmon (
        .clk (clk100), .rst (rst100), .snap (sm_snap), .snap_valid (sm_valid),
        .snap_err (sm_err), .snap_tog (sm_tog), .ot (sm_ot)
    );
    wire        th_hold, th_abort;
    wire [11:0] th_temp_code;
    wire [15:0] th_n_abort;

    // slave 1: platform registers
    wire [7:0] hbm_err;
    vcu128_platform_regs u_plat (
        .clk (core_clk), .rst (core_rst),
        .s_axil_awaddr (y_awaddr[1][19:0]), .s_axil_awvalid (y_awvalid[1]), .s_axil_awready (y_awready[1]),
        .s_axil_wdata (y_wdata[1]), .s_axil_wstrb (y_wstrb[1]), .s_axil_wvalid (y_wvalid[1]),
        .s_axil_wready (y_wready[1]), .s_axil_bresp (y_bresp[1]), .s_axil_bvalid (y_bvalid[1]),
        .s_axil_bready (y_bready[1]),
        .s_axil_araddr (y_araddr[1][19:0]), .s_axil_arvalid (y_arvalid[1]), .s_axil_arready (y_arready[1]),
        .s_axil_rdata (y_rdata[1]), .s_axil_rresp (y_rresp[1]), .s_axil_rvalid (y_rvalid[1]),
        .s_axil_rready (y_rready[1]),
        .core_locked (locked), .uclk_locked (locked),
        .hbm_calib (hbm_calib), .hbm_cattrip (hbm_cattrip), .hbm_temp0 (hbm_temp0),
        .hbm_temp1 (hbm_temp1), .hbm_err (hbm_err),
        // 1G: no QSFP; the 40G status fields carry the PCS's (see link_s1), the GT controls are unused
        .qsfp_present_n (1'b1), .qsfp_int_n (1'b1),
        .eth_aligned (pcs_status[0]), .eth_hi_ber (1'b0), .gt_powergood ({3'd0, pcs_locked}),
        .eth_block_lock ({3'd0, pcs_status[1]}),
        .eth_rx_status_s (eth_link), .eth_recover_count_s (16'd0),
        .eth_full_reset (eth_full_reset_req), .eth_rx_reset (),
        .eth_auto_recover (), .gt_rxlpmen (),
        .gt_txdiffctrl (), .gt_txprecursor (), .gt_txpostcursor (), .gt_txmaincursor (),
        .sm_snap (sm_snap), .sm_valid (sm_valid), .sm_err (sm_err), .sm_tog (sm_tog),
        .sm_ot (sm_ot), .th_n_abort_s (th_n_abort),
        .th_hold (th_hold), .th_abort (th_abort), .th_temp_code (th_temp_code)
    );

    // slave 2: vcu128_mdio -- DP83867 start-up (6-wire SGMII clock, 1000BASE-T only), the PCS reset
    // until then, MDIO access for bring-up (Ethernet register batches)
    wire mdio_o, mdio_t, mdio_i;
    vcu128_mdio #(.CLK_KHZ (CORE_KHZ)) u_mdio (
        .clk (core_clk), .rst (core_rst), .reinit (eth_full_reset_req),
        .mdc (ENET_MDC), .mdio_o (mdio_o), .mdio_t (mdio_t), .mdio_i (mdio_i),
        .pcs_reset (eth_pcs_reset), .pcs_locked_async (pcs_locked),
        .an_complete_async (an_complete), .pcs_status_async (pcs_status),
        .phy_int_n_async (ENET_PDWN_B_I_INT_B_O),
        .init_done (), .link_up (eth_link),
        .s_awaddr (y_awaddr[2][7:0]), .s_awvalid (y_awvalid[2]), .s_awready (y_awready[2]),
        .s_wdata (y_wdata[2]), .s_wstrb (y_wstrb[2]), .s_wvalid (y_wvalid[2]), .s_wready (y_wready[2]),
        .s_bresp (y_bresp[2]), .s_bvalid (y_bvalid[2]), .s_bready (y_bready[2]),
        .s_araddr (y_araddr[2][7:0]), .s_arvalid (y_arvalid[2]), .s_arready (y_arready[2]),
        .s_rdata (y_rdata[2]), .s_rresp (y_rresp[2]), .s_rvalid (y_rvalid[2]), .s_rready (y_rready[2])
    );
    IOBUF u_mdio_io (.I (mdio_o), .T (mdio_t), .O (mdio_i), .IO (ENET_MDIO));

    // ------------------------------------------------------------------ accelerator
    // slave 0 through vcu128_ctl_guard: the thermal hold's CTRL = 0 (doc/design.md
    // "Температура и контроль"); while th_hold the calibration input is low (no RUN, no LOAD)
    logic [19:0] g_awaddr, g_araddr;
    logic [31:0] g_wdata, g_rdata;
    logic [3:0]  g_wstrb;
    logic [1:0]  g_bresp, g_rresp;
    logic        g_awvalid, g_awready, g_wvalid, g_wready, g_bvalid, g_bready;
    logic        g_arvalid, g_arready, g_rvalid, g_rready;
    vcu128_ctl_guard u_ctl_guard (
        .clk (core_clk), .rst (core_rst), .stop (th_abort), .n_abort (th_n_abort),
        .s_awaddr (y_awaddr[0][19:0]), .s_awvalid (y_awvalid[0]), .s_awready (y_awready[0]),
        .s_wdata (y_wdata[0]), .s_wstrb (y_wstrb[0]), .s_wvalid (y_wvalid[0]), .s_wready (y_wready[0]),
        .s_bresp (y_bresp[0]), .s_bvalid (y_bvalid[0]), .s_bready (y_bready[0]),
        .s_araddr (y_araddr[0][19:0]), .s_arvalid (y_arvalid[0]), .s_arready (y_arready[0]),
        .s_rdata (y_rdata[0]), .s_rresp (y_rresp[0]), .s_rvalid (y_rvalid[0]), .s_rready (y_rready[0]),
        .m_awaddr (g_awaddr), .m_awvalid (g_awvalid), .m_awready (g_awready),
        .m_wdata (g_wdata), .m_wstrb (g_wstrb), .m_wvalid (g_wvalid), .m_wready (g_wready),
        .m_bresp (g_bresp), .m_bvalid (g_bvalid), .m_bready (g_bready),
        .m_araddr (g_araddr), .m_arvalid (g_arvalid), .m_arready (g_arready),
        .m_rdata (g_rdata), .m_rresp (g_rresp), .m_rvalid (g_rvalid), .m_rready (g_rready)
    );

    wire [2:0] board_led;
    localparam int NLC = P4 ? 4 : 2;          // controller lanes a channel (P4: one per AXI port)
    initial if (P4 && (!P2 || !F450 || S != 4))
        $fatal(1, "otpu_vcu128_top: P4 needs P2, F450 and S = 4");
    logic [NC-1:0][NLC-1:0]    c_cmd_valid, c_cmd_ready, c_cmd_we;
    logic [NC-1:0][NLC-1:0][24:0]  c_cmd_addr;
    logic [NC-1:0][NLC-1:0]        c_wdata_valid, c_wdata_ready;
    logic [NC-1:0][NLC-1:0][511:0] c_wdata_data;
    logic [NC-1:0][NLC-1:0][63:0]  c_wdata_we;
    logic [NC-1:0][NLC-1:0]        c_rdata_valid;
    logic [NC-1:0][NLC-1:0][511:0] c_rdata_data;

    otpu_bcu_sys #(
        .S (S), .D (D), .MCOLS (MCOLS), .ACT_ROWS (ACT_ROWS), .ACT_BLOCKS (ACT_BLOCKS),
        .TMEM_WORDS (TMEM_WORDS), .IMEM_WORDS (IMEM_WORDS), .FIFO_DEPTH (FIFO_DEPTH),
        .LANES (LANES), .WIN (WIN), .RPB (RPB), .WPB (WPB), .TMEM_IMPL (TMEM_IMPL),
        .MXU_IMPL (MXU_IMPL), .MXU_CL (MXU_CL), .VPU_CL (VPU_CL), .ULANES (ULANES),
        .TRACE_DEPTH (0), .PQ_WIN (PQ_WIN), .CHASH (CHASH), .DSTEP (DSTEP),
        .CORE_KHZ (CORE_KHZ), .BUILD_ID (GLOBAL_SHA), .DDR_MTS (DDR_MTS), .SEQ_WC (SEQ_WC),
        .PLATFORM (PLATFORM), .ARCH_HASH (ARCH_HASH), .SLL (SLL), .SLL2 (SLL2), .CH_LOG2 (CH_LOG2),
        .ARD (ARD)
    ) u_sys (
        // clk_f: P4's otpu_bcu_sys_p4 takes hclk there (its SLR crossing; TMEM_PMP 0: unused else)
        .clk (core_clk), .clk_f (P4 ? hclk : core_clk), .rst (core_rst), .ctl_mrst (core_rst),
        .xclk (eth_clk), .xrst (eth_rst),
        .calib ({NC{&hbm_calib && !th_hold}}), .ded ('0), .temp (th_temp_code),
        .led (board_led), .i2c_lo (), .i2c_pin (5'h1F),
        .s_ctl_awaddr (g_awaddr[11:0]), .s_ctl_awvalid (g_awvalid), .s_ctl_awready (g_awready),
        .s_ctl_wdata (g_wdata), .s_ctl_wstrb (g_wstrb), .s_ctl_wvalid (g_wvalid),
        .s_ctl_wready (g_wready), .s_ctl_bresp (g_bresp), .s_ctl_bvalid (g_bvalid),
        .s_ctl_bready (g_bready),
        .s_ctl_araddr (g_araddr[11:0]), .s_ctl_arvalid (g_arvalid), .s_ctl_arready (g_arready),
        .s_ctl_rdata (g_rdata), .s_ctl_rresp (g_rresp), .s_ctl_rvalid (g_rvalid),
        .s_ctl_rready (g_rready),
        .x_awvalid, .x_awready, .x_awaddr, .x_awlen, .x_wvalid, .x_wready, .x_wdata, .x_wstrb,
        .x_wlast, .x_bvalid, .x_bready, .x_bresp, .x_arvalid, .x_arready, .x_araddr, .x_arlen,
        .x_rvalid, .x_rready, .x_rdata, .x_rresp, .x_rlast,
        .uclk ({NC{uclk}}), .urst (channel_urst),
        .c_cmd_valid, .c_cmd_ready, .c_cmd_we, .c_cmd_addr,
        .c_wdata_valid, .c_wdata_ready, .c_wdata_data, .c_wdata_we,
        .c_rdata_valid, .c_rdata_data
    );

    // HBM adapters: channel j at CH_BASE j x 2^CH_LOG2, its ports a on AXI_(hp(j, a))
    for (genvar j = 0; j < NC; j++) begin : g_hbm
        logic err, perr;
        logic [3:0][32:0]  awaddr, araddr;
        logic [3:0][5:0]   awid, arid, bid, rid;
        logic [3:0][3:0]   awlen, arlen;
        logic [3:0][2:0]   awsize, arsize;
        logic [3:0][1:0]   awburst, arburst, bresp, rresp;
        logic [3:0]        awvalid, awready, wvalid, wready, wlast, bvalid, bready;
        logic [3:0]        arvalid, arready, rvalid, rready, rlast;
        logic [3:0][255:0] wdata, rdata;
        logic [3:0][31:0]  wstrb, wpar;
        otpu_hbm_port #(.CH_BASE(33'(j) << CH_LOG2), .PCB(PCB), .NS(HNS), .RD(P2 ? 128 : HRD),
                        .PORT_BIT(P2 ? 0 : 7), .TWO_RETURN(P2 && !P4), .RETURN_BRAM(P2),
                        .LANES(P4),
                        .RETURN_URAM_MASK(P2 ? 4'hF : 4'h0), .AXI_FAST(F450),
                        .LOCAL_AXI_RESET(HBM_LOCAL_AXI_RESET), .WQ_SKID(HBM_WQ_SKID),
                        .W_OUTPUT_FIFO(HBM_W_OUTPUT_FIFO),
                        // F450: B returns through the clock crossing, so a write holds its slot
                        // longer: 64 slots and a 16-beat write FIFO keep 253 of 256 bytes a uclk
                        // cycle per channel (sim/hbm fl4u stream_write; 32/8 gave 166)
                        .WD(F450 ? 64 : 32), .WQ(F450 ? 16 : 8)) u_port (
            .uclk (uclk), .urst (channel_urst[j]), .aclk (hclk),
            .c_cmd_valid (c_cmd_valid[j]), .c_cmd_ready (c_cmd_ready[j]), .c_cmd_we (c_cmd_we[j]),
            .c_cmd_addr (c_cmd_addr[j]),
            .c_wdata_valid (c_wdata_valid[j]), .c_wdata_ready (c_wdata_ready[j]),
            .c_wdata_data (c_wdata_data[j]), .c_wdata_we (c_wdata_we[j]),
            .c_rdata_valid (c_rdata_valid[j]), .c_rdata_data (c_rdata_data[j]),
            .m_awaddr (awaddr), .m_awid (awid), .m_awlen (awlen), .m_awsize (awsize),
            .m_awburst (awburst), .m_awvalid (awvalid), .m_awready (awready),
            .m_wdata (wdata), .m_wstrb (wstrb), .m_wlast (wlast), .m_wvalid (wvalid),
            .m_wready (wready), .m_wid (), .m_wdata_parity (wpar),
            .m_bid (bid), .m_bresp (bresp), .m_bvalid (bvalid), .m_bready (bready),
            .m_araddr (araddr), .m_arid (arid), .m_arlen (arlen), .m_arsize (arsize),
            .m_arburst (arburst), .m_arvalid (arvalid), .m_arready (arready),
            .m_rid (rid), .m_rdata (rdata), .m_rresp (rresp), .m_rlast (rlast),
            .m_rvalid (rvalid), .m_rready (rready),
            .st_rcmd (), .st_wcmd (), .st_rout (), .st_wout (), .st_dep (), .st_busy (),
            .st_err_cnt (), .st_err (err), .st_perr (perr)
        );
        for (genvar a = 0; a < 4; a++) begin : g_ax
            localparam int H = hp(j, a);
            assign h_awaddr[H] = awaddr[a];   assign h_awid[H] = awid[a];
            assign h_awlen[H] = awlen[a];     assign h_awsize[H] = awsize[a];
            assign h_awburst[H] = awburst[a]; assign h_awvalid[H] = awvalid[a];
            assign awready[a] = h_awready[H];
            assign h_wdata[H] = wdata[a];     assign h_wstrb[H] = wstrb[a];
            assign h_wlast[H] = wlast[a];     assign h_wvalid[H] = wvalid[a];
            assign h_wpar[H] = wpar[a];       assign wready[a] = h_wready[H];
            assign bid[a] = h_bid[H];         assign bresp[a] = h_bresp[H];
            assign bvalid[a] = h_bvalid[H];   assign h_bready[H] = bready[a];
            assign h_araddr[H] = araddr[a];   assign h_arid[H] = arid[a];
            assign h_arlen[H] = arlen[a];     assign h_arsize[H] = arsize[a];
            assign h_arburst[H] = arburst[a]; assign h_arvalid[H] = arvalid[a];
            assign arready[a] = h_arready[H];
            assign rid[a] = h_rid[H];         assign rdata[a] = h_rdata[H];
            assign rresp[a] = h_rresp[H];     assign rlast[a] = h_rlast[H];
            assign rvalid[a] = h_rvalid[H];   assign h_rready[H] = rready[a];
        end
        assign hbm_err[j] = err || perr;
    end
    for (genvar j = NC; j < 8; j++) begin : g_noerr
        assign hbm_err[j] = 1'b0;
    end
    for (genvar p = 0; p < NP; p++) begin : g_hbm_off
      if (!HP_USED[p]) begin : g_off
        assign h_awaddr[p] = '0;  assign h_awid[p] = '0;   assign h_awlen[p] = '0;
        assign h_awsize[p] = '0;  assign h_awburst[p] = '0; assign h_awvalid[p] = 1'b0;
        assign h_wdata[p] = '0;   assign h_wstrb[p] = '0;   assign h_wlast[p] = 1'b0;
        assign h_wvalid[p] = 1'b0; assign h_wpar[p] = '0;   assign h_bready[p] = 1'b1;
        assign h_araddr[p] = '0;  assign h_arid[p] = '0;   assign h_arlen[p] = '0;
        assign h_arsize[p] = '0;  assign h_arburst[p] = '0; assign h_arvalid[p] = 1'b0;
        assign h_rready[p] = 1'b1;
      end
    end

    // ------------------------------------------------------------------ board I/O

    logic [25:0] hb = '0;
    always_ff @(posedge core_clk) hb <= hb + 1'b1;

    // HBM error and 40G status into core_clk for the LEDs
    wire [1:0] led_s2;
    xpm_cdc_array_single #(.WIDTH(2), .DEST_SYNC_FF(2), .SRC_INPUT_REG(0), .INIT_SYNC_FF(0)) u_led_s2 (
        .src_clk(1'b0), .src_in({|hbm_err, &hbm_calib}), .dest_clk(core_clk), .dest_out(led_s2));

    assign GPIO_LED = {led_s2[1], board_led, eth_link, led_s2[0], locked, hb[25]};

endmodule
