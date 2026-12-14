// MDIO (IEEE 802.3 clause 22) master for the VCU128 DP83867 (PHY address 3, UG1302), its start-up
// configuration and an AXI-Lite register window (core_clk; the top maps it at 0x60000).
//
// Start-up (after rst, PHY_WAIT_MS for the PHY's own reset/strap time) and on every reinit: read
// PHYIDR1/2 (0x02/0x03: 0x2000 / 0xA23x), then the DP83867 writes of the BSC MEEP VCU128 shell
// (Sources and documents/vcu128/helper/alex_f_mdio_init; also vcu128_opentpu_hog eth_phy_init.sv):
//   BMCR = 0x8000 software reset, RESET_WAIT_MS; BMCR = 0x0000;
//   SGMIICTL1 (MMD 0x1F, 0x00D3) = 0x4000: 6-wire SGMII -> the PHY drives the 625 MHz ENET_SGMII_CLK;
//   BMCR = 0x1300 (AN on/restart, full duplex); PHYCR (0x10) = 0x5848 (SGMII enable);
//   CFG1 (0x09) = 0x0300 (1000BASE-T advertised); CFG2 (0x14) = 0x2BC0 (speed optimization,
//   SGMII auto-negotiation); CFG4 (0x31) = 0x0070 (SGMII AN timer 11 ms); RGMIICTL (0x32) = 0;
// then SGMIICTL1 read back. MMD registers through REGCR/ADDAR (0x0D/0x0E).
// pcs_reset stays high from reset/reinit until PCS_WAIT_MS after that sequence.
//
// Registers (byte address [7:0]):
//   0x00 CMD   W: [31] go, [30] read, [25:21] PHY address, [20:16] register, [15:0] write data
//              R: [31] busy, [15:0] data of the last read
//   0x04 STAT  R: [0] init done, [1] PHY id ok, [2] pcs_reset, [3] pcs_locked, [4] an_complete,
//                 [5] PHY INT_N pin,
//                 [31:16] PCS status_vector (each bit synchronized, not coherent as a word)
//   0x08 ID    R: {PHYIDR1, PHYIDR2} read at start-up
//   0x0C SGMII R: [15:0] SGMIICTL read back at start-up
//   0x10 CTRL  W: [0] rerun the start-up (the PCS is reset again)
//   0x14 DBG   R: [31:29] state, [28:24] operation, [23] frame busy, [22] MDIO pin, [21:20] user
//                 command pending/active, [19:0] wait counter (top bits)
module vcu128_mdio #(
    parameter int CLK_KHZ     = 200000,
    parameter int MDC_KHZ     = 2000,
    parameter logic [4:0] PHYAD = 5'd3,
    parameter int PHY_WAIT_MS = 20,
    parameter int RESET_WAIT_MS = 200,
    parameter int PCS_WAIT_MS = 10
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        reinit,          // pulse (e.g. the platform's Ethernet reset request)

    output logic        mdc,
    output logic        mdio_o,
    output logic        mdio_t,          // 1: released (input)
    input  logic        mdio_i,

    output logic        pcs_reset,
    input  logic        pcs_locked_async,
    input  logic        an_complete_async,
    input  logic [15:0] pcs_status_async,
    input  logic        phy_int_n_async,  // DP83867 INT_N/PWDN_N pin level (BF22)
    output logic        init_done,
    output logic        link_up,         // PCS status_vector[0], synchronized

    input  logic [7:0]  s_awaddr,
    input  logic        s_awvalid,
    output logic        s_awready,
    input  logic [31:0] s_wdata,
    input  logic [3:0]  s_wstrb,
    input  logic        s_wvalid,
    output logic        s_wready,
    output logic [1:0]  s_bresp,
    output logic        s_bvalid,
    input  logic        s_bready,
    input  logic [7:0]  s_araddr,
    input  logic        s_arvalid,
    output logic        s_arready,
    output logic [31:0] s_rdata,
    output logic [1:0]  s_rresp,
    output logic        s_rvalid,
    input  logic        s_rready
);
    localparam int HALF   = (CLK_KHZ + 2 * MDC_KHZ - 1) / (2 * MDC_KHZ);   // clk cycles per MDC half
    localparam int MS     = CLK_KHZ;                                        // clk cycles per ms
    localparam int WAIT_W = $clog2(PHY_WAIT_MS * MS + RESET_WAIT_MS * MS + PCS_WAIT_MS * MS + 2);

    // ------------------------------------------------------------ status synchronizers
`ifdef OTPU_XILINX_XPM
    wire [18:0] st_s2;
    xpm_cdc_array_single #(.WIDTH(19), .DEST_SYNC_FF(2), .SRC_INPUT_REG(0), .INIT_SYNC_FF(0)) u_status (
        .src_clk(1'b0), .src_in({phy_int_n_async, an_complete_async, pcs_locked_async, pcs_status_async}), .dest_clk(clk), .dest_out(st_s2));
`else
    (* ASYNC_REG = "TRUE" *) logic [18:0] st_s1, st_s2;
    always_ff @(posedge clk) begin
        st_s1 <= {phy_int_n_async, an_complete_async, pcs_locked_async, pcs_status_async};
        st_s2 <= st_s1;
    end
`endif
    assign link_up = st_s2[0];

    // ------------------------------------------------------------ MDIO frame engine
    // One frame: 32 preamble ones, ST 01, OP, PHYAD, REGAD, TA, 16 data bits = 64 MDC periods.
    // Each period: MDC low with the output bit set up, then MDC high (the PHY samples; read data,
    // driven by the PHY after the previous rising edge, is sampled here).
    logic        f_go, f_busy, f_read;
    logic [4:0]  f_phy, f_reg;
    logic [15:0] f_wdata, f_rdata;
    logic [63:0] f_sh;               // output bits, MSB first
    logic [6:0]  f_bit;
    logic        f_phase;            // 0: MDC low half, 1: MDC high half
    logic [$clog2(HALF+1)-1:0] f_cnt;

    always_ff @(posedge clk) begin
        if (rst) begin
            f_busy <= 1'b0; mdc <= 1'b0; mdio_o <= 1'b1; mdio_t <= 1'b1;
            f_bit <= '0; f_phase <= 1'b0; f_cnt <= '0;
        end else if (!f_busy) begin
            mdc <= 1'b0; mdio_t <= 1'b1;
            if (f_go) begin
                f_busy  <= 1'b1;
                f_sh    <= {32'hFFFF_FFFF, 2'b01, f_read ? 2'b10 : 2'b01, f_phy, f_reg,
                            f_read ? 2'b11 : 2'b10, f_read ? 16'hFFFF : f_wdata};
                f_bit   <= '0; f_phase <= 1'b0; f_cnt <= '0;
            end
        end else if (f_cnt != HALF - 1) begin
            f_cnt <= f_cnt + 1'b1;
        end else begin
            f_cnt <= '0;
            if (!f_phase) begin                // end of the low half: rising edge
                mdc <= 1'b1;
                f_phase <= 1'b1;
                if (f_read && f_bit >= 48) f_rdata <= {f_rdata[14:0], mdio_i};
            end else begin                     // end of the high half: next bit or done
                mdc <= 1'b0;
                f_phase <= 1'b0;
                if (f_bit == 63) begin
                    f_busy <= 1'b0; mdio_t <= 1'b1;
                end else begin
                    f_bit <= f_bit + 1'b1;
                end
            end
        end
        // output bit for the period starting (MDC low): set at the falling edge / frame start
        if (f_busy && !f_phase && f_cnt == '0) begin
            mdio_o <= f_sh[63 - f_bit];
            // read frames release the line from the turnaround (bit 46) on
            mdio_t <= f_read && f_bit >= 46;
        end
    end

    // ------------------------------------------------------------ start-up sequence + user commands
    // Start-up operations {read, wait RESET_WAIT_MS after, register, data}. A flat localparam ROM:
    // a function returning a packed struct synthesized wrongly in Vivado 2024.2 (17.11.2026: the FSM
    // lost S_DLY and hung at operation 0 on the board while Verilator and xsim passed).
    localparam int NOPS = 24;
    localparam int OP_ID1 = 0, OP_ID2 = 1, OP_SGMII = NOPS - 1;
    localparam logic [22:0] SEQ [NOPS] = '{
        {1'b1, 1'b0, 5'h02, 16'h0000},   //  0 PHYIDR1
        {1'b1, 1'b0, 5'h03, 16'h0000},   //  1 PHYIDR2
        {1'b0, 1'b1, 5'h00, 16'h8000},   //  2 BMCR: software reset (then wait)
        {1'b0, 1'b0, 5'h00, 16'h0000},   //  3 BMCR
        {1'b0, 1'b0, 5'h0D, 16'h001F},   //  4 SGMIICTL1 (0xD3) = 0x4000: 6-wire, 625 MHz out
        {1'b0, 1'b0, 5'h0E, 16'h00D3},   //  5
        {1'b0, 1'b0, 5'h0D, 16'h401F},   //  6
        {1'b0, 1'b0, 5'h0E, 16'h4000},   //  7
        {1'b0, 1'b0, 5'h00, 16'h1300},   //  8 BMCR: AN enable/restart, full duplex
        {1'b0, 1'b0, 5'h10, 16'h5848},   //  9 PHYCR: SGMII enable
        {1'b0, 1'b0, 5'h09, 16'h0300},   // 10 CFG1: 1000BASE-T advertisement
        {1'b0, 1'b0, 5'h14, 16'h2BC0},   // 11 CFG2: speed optimization, SGMII AN
        {1'b0, 1'b0, 5'h0D, 16'h001F},   // 12 CFG4 (0x31) = 0x0070: SGMII AN timer 11 ms
        {1'b0, 1'b0, 5'h0E, 16'h0031},   // 13
        {1'b0, 1'b0, 5'h0D, 16'h401F},   // 14
        {1'b0, 1'b0, 5'h0E, 16'h0070},   // 15
        {1'b0, 1'b0, 5'h0D, 16'h001F},   // 16 RGMIICTL (0x32) = 0: RGMII off
        {1'b0, 1'b0, 5'h0E, 16'h0032},   // 17
        {1'b0, 1'b0, 5'h0D, 16'h401F},   // 18
        {1'b0, 1'b0, 5'h0E, 16'h0000},   // 19
        {1'b0, 1'b0, 5'h0D, 16'h001F},   // 20 read SGMIICTL1 back
        {1'b0, 1'b0, 5'h0E, 16'h00D3},   // 21
        {1'b0, 1'b0, 5'h0D, 16'h401F},   // 22
        {1'b1, 1'b0, 5'h0E, 16'h0000}    // 23
    };
    logic [4:0]  op_i;
    wire [22:0] cur = SEQ[op_i];
    wire cur_rd = cur[22], cur_dl = cur[21];
    wire [4:0] cur_ra = cur[20:16];
    wire [15:0] cur_wd = cur[15:0];

    typedef enum logic [2:0] {S_WAIT, S_OP, S_OPW, S_DLY, S_SETTLE, S_IDLE} st_t;
    (* fsm_encoding = "none" *) st_t st;
    logic [WAIT_W-1:0] wcnt;
    logic [15:0] id1, id2, sgmii;
    logic        u_pend, u_read, u_act;
    logic [4:0]  u_phy, u_reg;
    logic [15:0] u_wdata, u_rdata;
    logic        reinit_q, reinit_req;

    always_ff @(posedge clk) begin
        f_go <= 1'b0;
        reinit_q <= reinit;
        if (rst) begin
            st <= S_WAIT; wcnt <= '0; op_i <= '0; pcs_reset <= 1'b1; init_done <= 1'b0;
            id1 <= '0; id2 <= '0; sgmii <= '0; u_act <= 1'b0; u_rdata <= '0;
        end else begin
            if (reinit_req) begin
                st <= S_WAIT; wcnt <= '0; op_i <= '0; pcs_reset <= 1'b1; init_done <= 1'b0;
            end else case (st)
                S_WAIT: if (wcnt == WAIT_W'(PHY_WAIT_MS * MS)) begin wcnt <= '0; st <= S_OP; end
                        else wcnt <= wcnt + 1'b1;
                S_OP: if (!f_busy && !f_go) begin
                    f_go <= 1'b1; f_read <= cur_rd; f_phy <= PHYAD;
                    f_reg <= cur_ra; f_wdata <= cur_wd;
                    st <= S_OPW;
                end
                S_OPW: if (!f_busy && !f_go) begin
                    if (op_i == 5'(OP_ID1))   id1 <= f_rdata;
                    if (op_i == 5'(OP_ID2))   id2 <= f_rdata;
                    if (op_i == 5'(OP_SGMII)) sgmii <= f_rdata;
                    wcnt <= '0;
                    if (op_i == 5'(NOPS - 1)) begin init_done <= 1'b1; st <= S_SETTLE; end
                    else if (cur_dl) st <= S_DLY;
                    else begin op_i <= op_i + 1'b1; st <= S_OP; end
                end
                S_DLY: if (wcnt == WAIT_W'(RESET_WAIT_MS * MS)) begin op_i <= op_i + 1'b1; st <= S_OP; end
                       else wcnt <= wcnt + 1'b1;
                S_SETTLE: if (wcnt == WAIT_W'(PCS_WAIT_MS * MS)) begin pcs_reset <= 1'b0; st <= S_IDLE; end
                          else wcnt <= wcnt + 1'b1;
                S_IDLE: if (u_pend && !f_busy && !f_go) begin      // user command
                    f_go <= 1'b1; f_read <= u_read; f_phy <= u_phy; f_reg <= u_reg; f_wdata <= u_wdata;
                    u_act <= 1'b1;
                end else if (u_act && !f_busy && !f_go) begin
                    u_act <= 1'b0;
                    if (f_read) u_rdata <= f_rdata;
                end
                default: st <= S_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------ AXI-Lite
    logic wr_go;
    assign s_awready = s_awvalid && s_wvalid && !s_bvalid;
    assign s_wready  = s_awready;
    assign wr_go     = s_awready;
    assign s_bresp   = 2'b00;
    assign s_rresp   = 2'b00;

    always_ff @(posedge clk) begin
        if (rst) begin
            s_bvalid <= 1'b0; s_rvalid <= 1'b0; s_arready <= 1'b0;
            u_pend <= 1'b0; reinit_req <= 1'b0;
        end else begin
            reinit_req <= (reinit && !reinit_q);
            if (s_bvalid && s_bready) s_bvalid <= 1'b0;
            if (wr_go) begin
                s_bvalid <= 1'b1;
                if (s_awaddr == 8'h00 && s_wdata[31] && !u_pend && !u_act) begin
                    u_pend <= 1'b1; u_read <= s_wdata[30]; u_phy <= s_wdata[25:21];
                    u_reg <= s_wdata[20:16]; u_wdata <= s_wdata[15:0];
                end
                if (s_awaddr == 8'h10 && s_wdata[0]) reinit_req <= 1'b1;
            end
            if (u_pend && st == S_IDLE && !f_busy && !f_go) u_pend <= 1'b0;   // taken this cycle

            s_arready <= 1'b0;
            if (s_rvalid && s_rready) s_rvalid <= 1'b0;
            if (s_arvalid && !s_arready && !s_rvalid) begin
                s_arready <= 1'b1;
                s_rvalid  <= 1'b1;
                case (s_araddr)
                    8'h00: s_rdata <= {u_pend || u_act, 15'd0, u_rdata};
                    8'h04: s_rdata <= {st_s2[15:0], 10'd0, st_s2[18], st_s2[17], st_s2[16], pcs_reset,
                                       id1 == 16'h2000, init_done};
                    8'h08: s_rdata <= {id1, id2};
                    8'h0C: s_rdata <= {16'd0, sgmii};
                    8'h14: s_rdata <= {st, op_i, f_busy, mdio_i, u_pend, u_act, 20'(wcnt >> (WAIT_W - 20))};   // debug
                    default: s_rdata <= 32'd0;
                endcase
            end
        end
    end
endmodule
