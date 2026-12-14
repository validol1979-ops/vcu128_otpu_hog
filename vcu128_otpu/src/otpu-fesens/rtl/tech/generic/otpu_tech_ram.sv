// The technology RAMs, behavioural (rtl/tech/generic): Verilator, yosys and the FPGA flows infer
// them; rtl/tech/asic/otpu_tech_ram.sv has the same modules on SRAM macros. Every large memory of
// the core goes through one of these, so a target's file list picks the cells
// (docs/superpowers/specs/2026-10-10-multi-target-design.md, D4 and D5).
//
// All reads are synchronous and registered with an enable: rd holds while re (en) is low. A read
// of the word written at the same edge returns the old word here (read-first); the macros do not
// promise it (a 1R1W macro's same-address read is undefined), so a user must not depend on it
// (otpu_tmem bypasses the write it would hit); otpu_ram_1rw1r is read-first on both families
// (below). STYLE is the FPGA's ram_style ("block",
// "distributed" or "auto"); the macros ignore it. In simulation every word starts at 0, unless
// ZERO is 0 (a user that loads the memory from its own initial block: their order is undefined).

// One read port and one write port (simple dual-port).
module otpu_ram_1r1w #(
  parameter int    W     = 32,
  parameter int    N     = 1024,
  parameter string STYLE = "block",
  parameter bit    ZERO  = 1'b1,
  parameter bit    INSPECT_STORAGE = 0
) (
  input  logic                 clk,
  input  logic                 we,
  input  logic [$clog2(N)-1:0] wa,
  input  logic [W-1:0]         wd,
  input  logic                 re,
  input  logic [$clog2(N)-1:0] ra,
  output logic [W-1:0]         rd
);
`ifdef OTPU_XILINX_XPM
  if (ZERO && !INSPECT_STORAGE) begin : g_xpm
    // Vivado 2024.2 XPM compares its untyped primitive parameter to integers.
    localparam int PRIMITIVE = STYLE == "ultra" ? 3 : STYLE == "block" ? 2 : STYLE == "distributed" ? 1 : 0;
    localparam int PN = STYLE == "ultra" ? ((N+4095)/4096)*4096 : N;
    localparam int AW = $clog2(PN);
    xpm_memory_sdpram #(.MEMORY_SIZE(PN*W), .MEMORY_PRIMITIVE(PRIMITIVE), .CASCADE_HEIGHT(1),
      .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(W), .READ_DATA_WIDTH_B(W),
      .ADDR_WIDTH_A(AW), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(1), .WRITE_MODE_B("read_first"),
      .BYTE_WRITE_WIDTH_A(W)) u_ram (
      .clka(clk), .ena(we), .wea(1'b1), .addra(AW'(wa)), .dina(wd),
      .clkb(clk), .enb(re), .addrb(AW'(ra)), .doutb(rd), .regceb(1'b1),
      .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0));
  end else
`endif
  if (STYLE == "distributed") begin : g_lut
    (* ram_style = "distributed" *) logic [W-1:0] mem [N];
    always_ff @(posedge clk) begin
      if (we) mem[wa] <= wd;
      if (re) rd <= mem[ra];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end else if (STYLE == "auto") begin : g_auto
    logic [W-1:0] mem [N];
    always_ff @(posedge clk) begin
      if (we) mem[wa] <= wd;
      if (re) rd <= mem[ra];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end else if (STYLE == "ultra") begin : g_ultra
    // A single physical clock, registered read, logical addresses unchanged.
    // Padding only reserves physical rows; it does not increase FIFO credits.
    localparam int PN = ((N + 4095) / 4096) * 4096;
    localparam int PA = $clog2(PN);
    (* ram_style = "ultra", cascade_height = 1 *) logic [W-1:0] mem [PN];
    always_ff @(posedge clk) begin
      if (re) rd <= mem[PA'(ra)];
      if (we) mem[PA'(wa)] <= wd;
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < PN; i++) mem[i] = '0;
`endif
  end else begin : g_bram
    (* ram_style = "block" *) logic [W-1:0] mem [N];
    always_ff @(posedge clk) begin
      if (we) mem[wa] <= wd;
      if (re) rd <= mem[ra];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end
endmodule

// One read port and one write port with byte enables (wbe[k]: write byte k of wd).
module otpu_ram_1r1w_be #(
  parameter int    W     = 64,           // a multiple of 8
  parameter int    N     = 1024,
  parameter string STYLE = "block",
  parameter bit    ZERO  = 1'b1
) (
  input  logic                 clk,
  input  logic                 we,
  input  logic [W/8-1:0]       wbe,
  input  logic [$clog2(N)-1:0] wa,
  input  logic [W-1:0]         wd,
  input  logic                 re,
  input  logic [$clog2(N)-1:0] ra,
  output logic [W-1:0]         rd
);
  initial if (W % 8 != 0) $fatal(1, "otpu_ram_1r1w_be: W %0d is not a multiple of 8", W);
`ifdef OTPU_XILINX_XPM
  if (ZERO) begin : g_xpm
    // Vivado 2024.2 XPM compares its untyped primitive parameter to integers.
    localparam int PRIMITIVE = STYLE == "ultra" ? 3 : STYLE == "block" ? 2 : STYLE == "distributed" ? 1 : 0;
    localparam int PN = STYLE == "ultra" ? ((N+4095)/4096)*4096 : N;
    localparam int AW = $clog2(PN);
    xpm_memory_sdpram #(.MEMORY_SIZE(PN*W), .MEMORY_PRIMITIVE(PRIMITIVE), .CASCADE_HEIGHT(1),
      .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(W), .READ_DATA_WIDTH_B(W),
      .ADDR_WIDTH_A(AW), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(1), .WRITE_MODE_B("read_first"),
      .BYTE_WRITE_WIDTH_A(8)) u_ram (
      .clka(clk), .ena(we), .wea(wbe), .addra(AW'(wa)), .dina(wd),
      .clkb(clk), .enb(re), .addrb(AW'(ra)), .doutb(rd), .regceb(1'b1),
      .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0));
  end else
`endif
  if (STYLE == "block") begin : g_bram
    (* ram_style = "block" *) logic [W-1:0] mem [N];
    always_ff @(posedge clk) begin
      for (int k = 0; k < W / 8; k++) if (we && wbe[k]) mem[wa][8*k +: 8] <= wd[8*k +: 8];
      if (re) rd <= mem[ra];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end else begin : g_auto
    logic [W-1:0] mem [N];
    always_ff @(posedge clk) begin
      for (int k = 0; k < W / 8; k++) if (we && wbe[k]) mem[wa][8*k +: 8] <= wd[8*k +: 8];
      if (re) rd <= mem[ra];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end
endmodule

// One port: a read or a write per cycle (en: the access, we: it is a write; a write does not
// change rd).
module otpu_ram_1rw #(
  parameter int    W     = 32,
  parameter int    N     = 1024,
  parameter string STYLE = "block",
  parameter bit    ZERO  = 1'b1
) (
  input  logic                 clk,
  input  logic                 en,
  input  logic                 we,
  input  logic [$clog2(N)-1:0] a,
  input  logic [W-1:0]         wd,
  output logic [W-1:0]         rd
);
`ifdef OTPU_XILINX_XPM
  if (ZERO) begin : g_xpm
    // Vivado 2024.2 XPM compares its untyped primitive parameter to integers.
    localparam int PRIMITIVE = STYLE == "ultra" ? 3 : STYLE == "block" ? 2 : STYLE == "distributed" ? 1 : 0;
    localparam int PN = STYLE == "ultra" ? ((N+4095)/4096)*4096 : N;
    localparam int AW = $clog2(PN);
    xpm_memory_sdpram #(.MEMORY_SIZE(PN*W), .MEMORY_PRIMITIVE(PRIMITIVE), .CASCADE_HEIGHT(1),
      .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(W), .READ_DATA_WIDTH_B(W),
      .ADDR_WIDTH_A(AW), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(1), .WRITE_MODE_B("read_first"),
      .BYTE_WRITE_WIDTH_A(W)) u_ram (
      .clka(clk), .ena(en && we), .wea(1'b1), .addra(AW'(a)), .dina(wd),
      .clkb(clk), .enb(en && !we), .addrb(AW'(a)), .doutb(rd), .regceb(1'b1),
      .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0));
  end else
`endif
  if (STYLE == "block") begin : g_bram
    (* ram_style = "block" *) logic [W-1:0] mem [N];
    always_ff @(posedge clk) if (en) begin
      if (we) mem[a] <= wd;
      else rd <= mem[a];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end else begin : g_auto
    logic [W-1:0] mem [N];
    always_ff @(posedge clk) if (en) begin
      if (we) mem[a] <= wd;
      else rd <= mem[a];
    end
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end
endmodule

// Two ports (true dual-port, one writing): port A a read or a write per cycle (ena: the access,
// wea: a write), port B a read (enb). Both read first: port A's write cycle loads rda with the
// word before the write, and port B's read of the word port A writes at that edge returns the
// word before it (the FPGA's true dual-port block RAM in READ_FIRST; the ASIC's 1RW1R macros as
// tools/asic/fakeram.py models them). otpu_tmem IMPL 3 TDP's replays depend on it.
module otpu_ram_1rw1r #(
  parameter int    W     = 32,
  parameter int    N     = 1024,
  parameter string STYLE = "block",
  parameter bit    ZERO  = 1'b1
) (
  input  logic                 clk,
  input  logic                 ena,
  input  logic                 wea,
  input  logic [$clog2(N)-1:0] aa,
  input  logic [W-1:0]         wda,
  output logic [W-1:0]         rda,
  input  logic                 enb,
  input  logic [$clog2(N)-1:0] ab,
  output logic [W-1:0]         rdb
);
`ifdef OTPU_XILINX_XPM
  if (ZERO) begin : g_xpm
    // Vivado 2024.2 XPM compares its untyped primitive parameter to integers.
    localparam int PRIMITIVE = STYLE == "ultra" ? 3 : STYLE == "block" ? 2 : STYLE == "distributed" ? 1 : 0;
    xpm_memory_tdpram #(.MEMORY_SIZE(N*W), .MEMORY_PRIMITIVE(PRIMITIVE), .CLOCKING_MODE("common_clock"),
      .WRITE_DATA_WIDTH_A(W), .WRITE_DATA_WIDTH_B(W), .READ_DATA_WIDTH_A(W), .READ_DATA_WIDTH_B(W),
      .BYTE_WRITE_WIDTH_A(W), .BYTE_WRITE_WIDTH_B(W), .ADDR_WIDTH_A($clog2(N)), .ADDR_WIDTH_B($clog2(N)),
      .READ_LATENCY_A(1), .READ_LATENCY_B(1), .WRITE_MODE_A("read_first"), .WRITE_MODE_B("read_first")) u_ram (
      .clka(clk), .ena(ena), .wea(wea), .addra(aa), .dina(wda), .douta(rda), .regcea(1'b1),
      .clkb(clk), .enb(enb), .web(1'b0), .addrb(ab), .dinb('0), .doutb(rdb), .regceb(1'b1),
      .rsta(1'b0), .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0),
      .injectsbiterrb(1'b0), .injectdbiterrb(1'b0));
  end else
`endif
  if (STYLE == "block") begin : g_bram
    (* ram_style = "block" *) logic [W-1:0] mem [N];
    always_ff @(posedge clk)
      if (ena) begin
        if (wea) mem[aa] <= wda;
        rda <= mem[aa];
      end
    always_ff @(posedge clk)
      if (enb) rdb <= mem[ab];
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end else begin : g_auto
    logic [W-1:0] mem [N];
    always_ff @(posedge clk)
      if (ena) begin
        if (wea) mem[aa] <= wda;
        rda <= mem[aa];
      end
    always_ff @(posedge clk)
      if (enb) rdb <= mem[ab];
`ifndef SYNTHESIS
    initial if (ZERO) for (int i = 0; i < N; i++) mem[i] = '0;
`endif
  end
endmodule
