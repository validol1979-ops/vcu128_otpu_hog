// AXI4-Lite from the independently restartable Ethernet master to the core.
// Once both write halves have arrived, keep them until the core accepts them.
// A PHY reset discards the client's response and drains any issued transfer.
module vcu128_control_link (
    input wire s_axi_aclk, client_reset, m_axi_aclk, m_axi_aresetn,
    input wire [19:0] s_axi_awaddr, s_axi_araddr,
    input wire [2:0] s_axi_awprot, s_axi_arprot,
    input wire s_axi_awvalid, s_axi_wvalid, s_axi_arvalid, s_axi_bready, s_axi_rready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    output wire s_axi_awready, s_axi_wready, s_axi_arready, s_axi_bvalid, s_axi_rvalid,
    output wire [31:0] s_axi_rdata,
    output wire [1:0] s_axi_bresp, s_axi_rresp,
    output wire [19:0] m_axi_awaddr, m_axi_araddr,
    output wire [2:0] m_axi_awprot, m_axi_arprot,
    output wire m_axi_awvalid, m_axi_wvalid, m_axi_arvalid, m_axi_bready, m_axi_rready,
    output wire [31:0] m_axi_wdata,
    output wire [3:0] m_axi_wstrb,
    input wire m_axi_awready, m_axi_wready, m_axi_arready, m_axi_bvalid, m_axi_rvalid,
    input wire [31:0] m_axi_rdata,
    input wire [1:0] m_axi_bresp, m_axi_rresp
);
    wire bus_reset;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .RST_ACTIVE_HIGH(1)) u_bus_reset (
        .src_arst(!m_axi_aresetn), .dest_clk(s_axi_aclk), .dest_arst(bus_reset));
    wire accept = !bus_reset && !client_reset;
    logic aw_saved, w_saved, write_active, drop_b;
    logic [19:0] awaddr, araddr;
    logic [2:0] awprot, arprot;
    logic [31:0] wdata;
    logic [3:0] wstrb;
    wire awready, wready, bvalid, arready, rvalid;
    assign s_axi_awready = accept && !write_active && !aw_saved;
    assign s_axi_wready  = accept && !write_active && !w_saved;
    assign s_axi_bvalid  = accept && write_active && !drop_b && bvalid;
    wire bready = write_active && (drop_b || client_reset || s_axi_bready);
    always_ff @(posedge s_axi_aclk) begin
        if (bus_reset) begin
            aw_saved <= 0;
            w_saved <= 0;
            write_active <= 0;
            drop_b <= 0;
        end else if (write_active) begin
            if (awready) aw_saved <= 0;
            if (wready) w_saved <= 0;
            if (client_reset) drop_b <= 1;
            if (bvalid && bready) begin
                write_active <= 0;
                drop_b <= 0;
            end
        end else if (client_reset) begin
            aw_saved <= 0;
            w_saved <= 0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) begin
                awaddr <= s_axi_awaddr;
                awprot <= s_axi_awprot;
                aw_saved <= 1;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                wdata <= s_axi_wdata;
                wstrb <= s_axi_wstrb;
                w_saved <= 1;
            end
            if (aw_saved && w_saved) write_active <= 1;
        end
    end

    logic read_active, ar_saved, drop_r;
    assign s_axi_arready = accept && !read_active;
    assign s_axi_rvalid = accept && read_active && !drop_r && rvalid;
    wire rready = read_active && (drop_r || client_reset || s_axi_rready);
    always_ff @(posedge s_axi_aclk) begin
        if (bus_reset) begin
            read_active <= 0;
            ar_saved <= 0;
            drop_r <= 0;
        end else if (read_active) begin
            if (arready) ar_saved <= 0;
            if (client_reset) drop_r <= 1;
            if (rvalid && rready) begin
                read_active <= 0;
                drop_r <= 0;
            end
        end else if (s_axi_arready && s_axi_arvalid) begin
            araddr <= s_axi_araddr;
            arprot <= s_axi_arprot;
            ar_saved <= 1;
            read_active <= 1;
        end
    end

    vcu128_control_cdc u_converter (
        .s_axi_aclk, .s_axi_aresetn(!bus_reset), .m_axi_aclk, .m_axi_aresetn,
        .s_axi_awvalid(aw_saved && write_active), .s_axi_awready(awready), .s_axi_awaddr(awaddr), .s_axi_awprot(awprot),
        .s_axi_wvalid(w_saved && write_active), .s_axi_wready(wready), .s_axi_wdata(wdata), .s_axi_wstrb(wstrb),
        .s_axi_bvalid(bvalid), .s_axi_bready(bready), .s_axi_bresp,
        .s_axi_arvalid(ar_saved), .s_axi_arready(arready), .s_axi_araddr(araddr), .s_axi_arprot(arprot),
        .s_axi_rvalid(rvalid), .s_axi_rready(rready), .s_axi_rresp, .s_axi_rdata,
        .m_axi_awaddr, .m_axi_awprot, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bresp, .m_axi_bvalid, .m_axi_bready,
        .m_axi_araddr, .m_axi_arprot, .m_axi_arvalid, .m_axi_arready,
        .m_axi_rdata, .m_axi_rresp, .m_axi_rvalid, .m_axi_rready);
endmodule
