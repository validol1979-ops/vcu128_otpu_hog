// Compare the P2 XPM payload bank to a numbered word stream and measure its refill latency.
module tb_p2_return_bank #(parameter int READ_HALF_PS=2500);
  timeunit 1ps;
  timeprecision 1ps;
  localparam int DEPTH = 16;
  localparam int PW = $clog2(DEPTH)+1;
  bit wclk, rclk, rst=1, push, pop;
  logic [511:0] din, data[2];
  logic [1:0] ready, valid;
  logic [PW-1:0] wused[2], rused[2];
  int first[2], tick, expected;
  always #2500 wclk = !wclk;
  always #(READ_HALF_PS) rclk = !rclk;

  for (genvar i=0; i<2; i++) begin : g_bank
    otpu_afifo #(.W(512), .DEPTH(DEPTH), .BRAM(1), .XPM_PAYLOAD(i==1)) bank (
      .wclk, .wrst(rst), .wvalid(push), .wready(ready[i]), .wdata(din),
      .wslot('0), .wcommit(), .wused(wused[i]), .rclk, .rrst(rst),
      .rready(pop), .rvalid(valid[i]), .rdata(data[i]), .rused(rused[i]));
  end

  // Observe the actual macro enable, including when the public FIFO is empty.
  wire macro_read = g_bank[1].bank.g_xpm_bank.u_payload.enb;
  wire [PW-1:0] read_after_pop = g_bank[1].bank.rbin + PW'(valid[1] && pop);
  always @(posedge rclk) begin
    if (macro_read && (rst || ((read_after_pop >> 1) ^ read_after_pop) == g_bank[1].bank.wgray_r2))
      $fatal(1, "XPM read of an uncommitted slot");
  end

  function automatic logic [511:0] word(input int seq);
    for (int i=0; i<16; i++) word[i*32+:32] = 32'hac1dcafe ^ (seq*997 + i);
  endfunction

  always @(posedge wclk) begin
    if (!rst && (ready[0] !== ready[1] || wused[0] !== wused[1]))
      $fatal(1, "write credits differ");
  end

  always @(posedge rclk) begin
    if (!rst && rused[0] !== rused[1]) $fatal(1, "read credits differ");
    tick++;
    for (int i=0; i<2; i++) begin
      if (rst) first[i] = -1;
      else if (valid[i]) begin
        if (first[i] < 0) first[i] = tick;
        if (data[i] !== word(expected)) $fatal(1, "bank %0d word %0d mismatch", i, expected);
      end
    end
    if (!rst && pop) begin
      if (valid !== 2'b11) $fatal(1, "bubble while draining committed data");
      expected++;
    end
  end

  task automatic fill(input int start, input int count);
    for (int i=0; i<count; i++) begin
      @(negedge wclk);
      din=word(start+i); push=1;
      do @(posedge wclk); while (ready !== 2'b11);
    end
    @(negedge wclk); push=0;
  endtask

  task automatic drain(input int count);
    wait (valid === 2'b11);
    repeat (5) @(negedge rclk); // Both heads must stay stable throughout the stall.
    pop=1;
    repeat (count) @(negedge rclk);
    pop=0;
    if (valid !== 0) $fatal(1, "empty after draining %0d", count);
  endtask

  initial begin
    expected=0;
    repeat (8) @(negedge wclk); rst=0;
    repeat (3) begin
      fill(expected, DEPTH);
      drain(DEPTH);
    end
    if (first[1] != first[0]+1) $fatal(1, "unexpected first-word latency");
    fill(expected, 3);
    wait (valid === 2'b11);
    @(negedge rclk); rst=1; // Drop a visible head and two pending words.
    repeat (8) @(negedge wclk);
    expected=100; rst=0;
    fill(100, DEPTH/2);
    fork
      fill(100+DEPTH/2, 2*DEPTH);
      drain(DEPTH/2+2*DEPTH);
    join
    if (first[1] != first[0]+1) $fatal(1, "unexpected latency after reset");
    $display("PASS P2 bank read_half_ps=%0d cold_extra_cycles=1 sustained_words_per_cycle=1", READ_HALF_PS);
    $finish;
  end
  initial #10000000 $fatal(1, "timeout");
endmodule
