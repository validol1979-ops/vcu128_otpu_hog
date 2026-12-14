// vcu128_mdio against a clause-22 PHY model (DP83867 registers, MMD 0x1F through REGCR/ADDAR):
// start-up sequence results, the PCS reset release, AXI-Lite user read/write, reinit.
//   run: Verilator --binary --timing -Wno-fatal --top-module tb_mdio tb_mdio.sv ../../src/eth1g/vcu128_mdio.sv
`timescale 1ns / 1ps
module tb_mdio;
    logic clk = 0, rst = 1, reinit = 0;
    always #5 clk = ~clk;                         // 100 MHz

    wire mdc, mdio_o, mdio_t, pcs_reset, init_done, link_up;
    logic phy_oe = 0, phy_bit = 1;
    wire mdio_line = !mdio_t ? mdio_o : (phy_oe ? phy_bit : 1'b1);   // pull-up when nobody drives

    logic [7:0]  awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    logic awvalid = 0, wvalid = 0, arvalid = 0, rready = 0, bready = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [31:0] rdata;
    wire [1:0] bresp, rresp;

    vcu128_mdio #(.CLK_KHZ (100000), .MDC_KHZ (2000), .PHY_WAIT_MS (0), .RESET_WAIT_MS (1), .PCS_WAIT_MS (0)) dut (
        .clk, .rst, .reinit, .mdc, .mdio_o, .mdio_t, .mdio_i (mdio_line),
        .pcs_reset, .pcs_locked_async (1'b1), .an_complete_async (1'b1),
        .pcs_status_async (16'h0003), .phy_int_n_async (1'b1), .init_done, .link_up,
        .s_awaddr (awaddr), .s_awvalid (awvalid), .s_awready (awready), .s_wdata (wdata),
        .s_wstrb (4'hF), .s_wvalid (wvalid), .s_wready (wready), .s_bresp (bresp), .s_bvalid (bvalid),
        .s_bready (bready), .s_araddr (araddr), .s_arvalid (arvalid), .s_arready (arready),
        .s_rdata (rdata), .s_rresp (rresp), .s_rvalid (rvalid), .s_rready (rready));

    // ---------------- PHY model (address 3)
    logic [15:0] regs [32];
    logic [15:0] mmd [int];
    logic [15:0] mmd_addr = 0, regcr = 0;
    int nframes = 0, nbad = 0;
    initial begin
        foreach (regs[i]) regs[i] = 16'h0000;
        regs[2] = 16'h2000; regs[3] = 16'hA231; regs[4] = 16'h01E1; regs[0] = 16'h1140;
    end
    task automatic phy_frame();
        int ones = 0; logic [13:0] hdr; logic [15:0] d; logic [1:0] op; logic [4:0] pa, ra;
        // preamble: at least 32 ones, then 0 (start of ST = 01)
        forever begin
            @(posedge mdc);
            if (mdio_line) ones++; else if (ones >= 32) break; else ones = 0;
        end
        @(posedge mdc); if (mdio_line !== 1'b1) nbad++;          // ST second bit
        for (int i = 0; i < 12; i++) begin @(posedge mdc); hdr[11 - i] = mdio_line; end
        op = hdr[11:10]; pa = hdr[9:5]; ra = hdr[4:0];
        if (op == 2'b10) begin                                    // read: TA (Z then 0), 16 data bits
            @(negedge mdc);                                       // first TA bit: line released
            @(posedge mdc); if (!mdio_t) nbad++;
            d = (ra == 5'h0E) ? (mmd.exists({regcr[4:0], mmd_addr}) ? mmd[{regcr[4:0], mmd_addr}] : 16'h0) : regs[ra];
            @(negedge mdc); phy_oe = 1; phy_bit = 0;              // second TA bit: 0
            for (int i = 15; i >= 0; i--) begin @(negedge mdc); phy_bit = d[i]; end
            @(negedge mdc); phy_oe = 0;
        end else if (op == 2'b01) begin                           // write: TA 10, 16 data bits
            @(posedge mdc); @(posedge mdc);
            for (int i = 15; i >= 0; i--) begin @(posedge mdc); d[i] = mdio_line; end
            if (pa == 5'd3) begin
                if (ra == 5'h0D) regcr = d;
                else if (ra == 5'h0E) begin
                    if (regcr[15:14] == 2'b00) mmd_addr = d;
                    else mmd[{regcr[4:0], mmd_addr}] = d;
                end else regs[ra] = d;
            end
        end else nbad++;
        nframes++;
    endtask
    initial forever phy_frame();

    // ---------------- AXI-Lite helpers
    task automatic axi_write(input logic [7:0] a, input logic [31:0] d);
        @(negedge clk); awaddr = a; wdata = d; awvalid = 1; wvalid = 1;
        do @(posedge clk); while (!awready);
        @(negedge clk); awvalid = 0; wvalid = 0; bready = 1;
        while (!bvalid) @(negedge clk);
        @(negedge clk); bready = 0;
    endtask
    task automatic axi_read(input logic [7:0] a, output logic [31:0] d);
        @(negedge clk); araddr = a; arvalid = 1;
        do @(posedge clk); while (!arready);
        @(negedge clk); arvalid = 0;
        while (!rvalid) @(negedge clk);
        d = rdata; rready = 1;
        @(negedge clk); rready = 0;
    endtask

    int errors = 0;
    task automatic check(input string what, input logic [31:0] got, input logic [31:0] want);
        if (got !== want) begin errors++; $display("FAIL %s: got %h want %h", what, got, want); end
        else $display("ok   %s = %h", what, got);
    endtask

    logic [31:0] r;
    initial begin
        repeat (10) @(posedge clk); rst = 0;
        check("pcs_reset held at start", pcs_reset, 1);
        wait (init_done); wait (!pcs_reset);
        check("SGMIICTL1 (PHY)", mmd[{5'h1F, 16'h00D3}], 16'h4000);
        check("CFG4 (PHY)", mmd[{5'h1F, 16'h0031}], 16'h0070);
        check("RGMIICTL (PHY)", mmd[{5'h1F, 16'h0032}], 16'h0000);
        check("BMCR (PHY)", regs[0], 16'h1300);
        check("PHYCR (PHY)", regs[16], 16'h5848);
        check("CFG1 (PHY)", regs[9], 16'h0300);
        check("CFG2 (PHY)", regs[20], 16'h2BC0);
        axi_read(8'h08, r); check("ID", r, 32'h2000A231);
        axi_read(8'h0C, r); check("SGMIICTL readback", r, 32'h4000);
        axi_read(8'h04, r); check("STAT", r, {16'h0003, 10'd0, 1'b1, 1'b1, 1'b1, 1'b0, 1'b1, 1'b1});
        check("link_up", link_up, 1);
        // user write of reg 0x1E, then read of reg 3
        axi_write(8'h00, {1'b1, 1'b0, 4'd0, 5'd3, 5'h1E, 16'hBEEF});
        do axi_read(8'h00, r); while (r[31]);
        check("user write (PHY reg 0x1E)", regs[30], 16'hBEEF);
        axi_write(8'h00, {1'b1, 1'b1, 4'd0, 5'd3, 5'h03, 16'h0});
        do axi_read(8'h00, r); while (r[31]);
        check("user read reg 3", r[15:0], 16'hA231);
        // reinit through the register: PCS reset again, sequence again
        regs[16] = 16'h0000;
        axi_write(8'h10, 32'h1);
        repeat (3) @(posedge clk);
        check("pcs_reset on reinit", pcs_reset, 1);
        wait (!pcs_reset);
        check("PHYCR after reinit", regs[16], 16'h5848);
        check("bad frames", nbad, 0);
        $display("frames %0d, errors %0d", nframes, errors);
        if (errors) $display("TB_MDIO FAIL"); else $display("TB_MDIO PASS");
        $finish;
    end
    initial begin #50ms; $display("TB_MDIO TIMEOUT"); $finish; end
endmodule
