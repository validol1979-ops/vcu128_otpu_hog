// 1G Ethernet front end of the VCU128 RJ45 (TI DP83867 U62, SGMII over LVDS in bank 67):
// eth1g_sgmii (gig_ethernet_pcs_pma 16.2, SGMII, LVDS, synchronous 625 MHz ENET_SGMII_CLK from the
// PHY's 6-wire mode, shared logic in the core) -> GMII 125 MHz -> eth_mac_1g_fifo (verilog-ethernet,
// FCS insert/check, 16 KiB frame FIFOs) -> 256-bit AXIS in logic_clk for otpu_eth_bridge.
// Based on the S8 1G fallback frontend (branch minor_version/s8-1g-component-20261029,
// vcu128_eth1g_frontend.sv: 1000BASE-X on QSFP1); the PCS is replaced, the MAC side is the same.
//
// The PHY gives the 625 MHz clock only after vcu128_mdio has set SGMIICTL bit 14: pcs_reset_in
// must stay high until then (the core's PLL locks on that clock). 1000 Mb/s only (the MDIO init
// advertises 1000BASE-T alone); sgmii_clk_en still gates the MAC so 10/100 would not corrupt data.
// RX has no backpressure (the bridge takes every beat); the RX FIFO drops bad / oversized frames.
module vcu128_eth1g #(
    parameter int FIFO_BYTES = 16384
) (
    input  wire         clk100,          // free-running board clock (reset synchronizers)
    input  wire         rst100,
    input  wire         pcs_reset_in,    // async, high: hold the PCS (and with it the MAC) in reset
    input  wire         logic_clk,       // bridge clock (eth_clk)
    input  wire         logic_locked,    // its MMCM locked (async)
    output wire         logic_rst,       // reset of the bridge side (logic_clk)

    input  wire         refclk625_p, refclk625_n,
    input  wire         rxp, rxn,
    input  wire         dummy_in,        // RX nibble's bitslice 0 (BL23 DUMMY_NC): native-mode BISC
    output wire         txp, txn,

    input  wire [255:0] tx_tdata,
    input  wire [31:0]  tx_tkeep,
    input  wire         tx_tvalid, tx_tlast, tx_tuser,
    output wire         tx_tready,
    output wire [255:0] rx_tdata,
    output wire [31:0]  rx_tkeep,
    output wire         rx_tvalid, rx_tlast, rx_tuser,

    // PCS status (asynchronous to every user clock: synchronize before use)
    output wire [15:0]  pcs_status,      // status_vector: [0] link, [1] sync, [11:10] speed, [12] duplex
    output wire         pcs_locked,      // tx_locked && rx_locked (core PLL)
    output wire         an_complete,
    // MAC status pulses (logic_clk)
    output wire         tx_error_underflow, tx_fifo_overflow, tx_fifo_bad_frame, tx_fifo_good_frame,
    output wire         rx_error_bad_frame, rx_error_bad_fcs,
    output wire         rx_fifo_overflow, rx_fifo_bad_frame, rx_fifo_good_frame
);
    wire       clk125, rst125;
    wire       sgmii_clk_en;
    wire [7:0] gmii_txd, gmii_rxd;
    wire       gmii_tx_en, gmii_tx_er, gmii_rx_dv, gmii_rx_er, gmii_isolate;
    wire       tx_locked, rx_locked;

    eth1g_sgmii u_pcs (
        .refclk625_p (refclk625_p), .refclk625_n (refclk625_n),
        .txp_0 (txp), .txn_0 (txn), .rxp_0 (rxp), .rxn_0 (rxn),
        .reset (pcs_reset_in),
        .dummy_port_in (dummy_in),
        .clk125_out (clk125), .clk312_out (), .rst_125_out (rst125),
        .sgmii_clk_r_0 (), .sgmii_clk_f_0 (), .sgmii_clk_en_0 (sgmii_clk_en),
        .speed_is_10_100_0 (1'b0), .speed_is_100_0 (1'b0),
        .gmii_txd_0 (gmii_txd), .gmii_tx_en_0 (gmii_tx_en), .gmii_tx_er_0 (gmii_tx_er),
        .gmii_rxd_0 (gmii_rxd), .gmii_rx_dv_0 (gmii_rx_dv), .gmii_rx_er_0 (gmii_rx_er),
        .gmii_isolate_0 (gmii_isolate),
        .signal_detect_0 (1'b1),
        .configuration_vector_0 (5'b10000),           // auto-negotiation on, no isolate/loopback
        .an_adv_config_vector_0 (16'h0021),           // SGMII MAC side (the vendor example's value)
        .an_restart_config_0 (1'b0),
        .an_interrupt_0 (an_complete),
        .status_vector_0 (pcs_status),
        // one lane: the other nibbles' handshakes as in the vendor example design
        .tx_dly_rdy_1 (1'b1), .rx_dly_rdy_1 (1'b1), .tx_vtc_rdy_1 (1'b1), .rx_vtc_rdy_1 (1'b1),
        .tx_dly_rdy_2 (1'b1), .rx_dly_rdy_2 (1'b1), .tx_vtc_rdy_2 (1'b1), .rx_vtc_rdy_2 (1'b1),
        .tx_dly_rdy_3 (1'b1), .rx_dly_rdy_3 (1'b1), .tx_vtc_rdy_3 (1'b1), .rx_vtc_rdy_3 (1'b1),
        .riu_valid_1 (1'b0), .riu_valid_2 (1'b0), .riu_valid_3 (1'b0),
        .riu_prsnt_1 (1'b0), .riu_prsnt_2 (1'b0), .riu_prsnt_3 (1'b0),
        .riu_rddata_1 (16'b0), .riu_rddata_2 (16'b0), .riu_rddata_3 (16'b0),
        .tx_logic_reset (), .rx_logic_reset (), .rx_locked (rx_locked), .tx_locked (tx_locked),
        .tx_bsc_rst_out (), .rx_bsc_rst_out (), .tx_bs_rst_out (), .rx_bs_rst_out (),
        .tx_rst_dly_out (), .rx_rst_dly_out (), .tx_bsc_en_vtc_out (), .rx_bsc_en_vtc_out (),
        .tx_bs_en_vtc_out (), .rx_bs_en_vtc_out (), .riu_clk_out (), .riu_wr_en_out (),
        .tx_pll_clk_out (), .rx_pll_clk_out (), .tx_rdclk_out (), .riu_addr_out (),
        .riu_wr_data_out (), .riu_nibble_sel_out (), .rx_btval_1 (), .rx_btval_2 (), .rx_btval_3 ()
    );
    assign pcs_locked = tx_locked && rx_locked;

    // Resets (S8 frontend scheme): assert asynchronously even with a stopped clock, release after
    // four local edges; every cause synchronized separately, the local outputs ORed.
    wire [3:0] reset_reason = {!logic_locked, pcs_reset_in, rst100, rst125};
    wire [3:0] phy_reset_reason, logic_reset_reason;
    for (genvar r = 0; r < 4; r++) begin : g_reset_reason
`ifdef OTPU_XILINX_XPM
        xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_phy_reset (
            .src_arst(reset_reason[r]), .dest_clk(clk125), .dest_arst(phy_reset_reason[r]));
        xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_logic_reset (
            .src_arst(reset_reason[r]), .dest_clk(logic_clk), .dest_arst(logic_reset_reason[r]));
`else
        (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [3:0] phy_reset_sync = 4'hf;
        (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [3:0] logic_reset_sync = 4'hf;
        always @(posedge clk125 or posedge reset_reason[r])
            if (reset_reason[r]) phy_reset_sync <= 4'hf;
            else                 phy_reset_sync <= {phy_reset_sync[2:0], 1'b0};
        always @(posedge logic_clk or posedge reset_reason[r])
            if (reset_reason[r]) logic_reset_sync <= 4'hf;
            else                 logic_reset_sync <= {logic_reset_sync[2:0], 1'b0};
        assign phy_reset_reason[r]   = phy_reset_sync[3];
        assign logic_reset_reason[r] = logic_reset_sync[3];
`endif
    end
    wire phy_rst = |phy_reset_reason;
    assign logic_rst = |logic_reset_reason;

    eth_mac_1g_fifo #(
        .AXIS_DATA_WIDTH (256),
        .TX_FIFO_DEPTH (FIFO_BYTES), .RX_FIFO_DEPTH (FIFO_BYTES)
    ) u_mac (
        .rx_clk (clk125), .rx_rst (phy_rst), .tx_clk (clk125), .tx_rst (phy_rst),
        .logic_clk (logic_clk), .logic_rst (logic_rst),
        .tx_axis_tdata (tx_tdata), .tx_axis_tkeep (tx_tkeep), .tx_axis_tvalid (tx_tvalid),
        .tx_axis_tlast (tx_tlast), .tx_axis_tuser (tx_tuser), .tx_axis_tready (tx_tready),
        .rx_axis_tdata (rx_tdata), .rx_axis_tkeep (rx_tkeep), .rx_axis_tvalid (rx_tvalid),
        .rx_axis_tlast (rx_tlast), .rx_axis_tuser (rx_tuser), .rx_axis_tready (1'b1),
        .gmii_rxd (gmii_rxd), .gmii_rx_dv (gmii_rx_dv), .gmii_rx_er (gmii_rx_er),
        .gmii_txd (gmii_txd), .gmii_tx_en (gmii_tx_en), .gmii_tx_er (gmii_tx_er),
        .rx_clk_enable (sgmii_clk_en), .tx_clk_enable (sgmii_clk_en),
        .rx_mii_select (1'b0), .tx_mii_select (1'b0),
        .cfg_ifg (8'd12), .cfg_tx_enable (!gmii_isolate), .cfg_rx_enable (!gmii_isolate),
        .tx_error_underflow (tx_error_underflow), .tx_fifo_overflow (tx_fifo_overflow),
        .tx_fifo_bad_frame (tx_fifo_bad_frame), .tx_fifo_good_frame (tx_fifo_good_frame),
        .rx_error_bad_frame (rx_error_bad_frame), .rx_error_bad_fcs (rx_error_bad_fcs),
        .rx_fifo_overflow (rx_fifo_overflow), .rx_fifo_bad_frame (rx_fifo_bad_frame),
        .rx_fifo_good_frame (rx_fifo_good_frame)
    );
endmodule
