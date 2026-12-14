// Синхронная FIFO без задержки чтения (голова видна сразу, распределённая память):
// очереди дескрипторов 40G-моста. DEPTH — степень двойки.
module eth40_fifo #(
    parameter int W     = 32,
    parameter int DEPTH = 4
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
    localparam int AW = DEPTH > 1 ? $clog2(DEPTH) : 1;


    logic [AW:0]  wp, rp;

    assign wready = (wp - rp) != (AW+1)'(DEPTH);
    assign rvalid = wp != rp;
`ifdef OTPU_XILINX_XPM
    xpm_memory_sdpram #(.MEMORY_PRIMITIVE("distributed"), .MEMORY_SIZE(DEPTH*W),
      .WRITE_DATA_WIDTH_A(W), .BYTE_WRITE_WIDTH_A(W), .READ_DATA_WIDTH_B(W),
      .ADDR_WIDTH_A(AW), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(0),
      .CLOCKING_MODE("common_clock"), .WRITE_MODE_B("read_first")) u_storage (
      .clka(clk), .ena(wvalid && wready), .wea(1'b1), .addra(wp[AW-1:0]), .dina(wdata),
      .clkb(clk), .enb(1'b1), .addrb(rp[AW-1:0]), .doutb(rdata), .regceb(1'b1),
      .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0));
`else
    logic [W-1:0] mem [DEPTH];
    assign rdata = mem[rp[AW-1:0]];
    always_ff @(posedge clk) if (wvalid && wready) mem[wp[AW-1:0]] <= wdata;
`endif

    always_ff @(posedge clk) begin
        if (wvalid && wready) wp <= wp + 1'b1;
        if (rvalid && rready) rp <= rp + 1'b1;
        if (rst) begin
            wp <= '0;
            rp <= '0;
        end
    end
endmodule
