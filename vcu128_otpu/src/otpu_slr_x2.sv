// SLR crossings of the S4 P4 channel returns (project file). otpu_slr_x2: a channel's NL return
// lanes ({valid, master, 512 bits} a uclk cycle) across the SLRs on half the wires: 2:1 onto aclk
// (= 2 x uclk from one MMCM, coincident edges), NS register stages in aclk (the first and the last
// the Laguna TX / RX flip-flops: vcu128_floorplan.tcl; two crossings: NS = 5, the middle three in
// SLR1, the Laguna pairs (0, 1) and (3, 4), stage 2 plain),
// reassembled into uclk on the far side. Fixed latency, no backpressure (the returns have none),
// every word once. Per lane 1 + 1 + KW + 256 wires instead of 1 + KW + 512.
//
// Phase: tg toggles every uclk cycle; aclk samples it (tgd), so tg ^ tgd is 1 between a uclk edge
// and the middle aclk edge (each lane uses its own registered copy, lo_l): the low half leaves
// on the middle edge, the high half on the next (coincident) edge, both of the word registered at
// the uclk edge before. Each half carries its
// phase bit, so the far side needs no knowledge of NS: it keeps the low half and, with the high
// half, registers the word -- once a uclk period, at a fixed aclk parity -- which uclk takes.
module otpu_slr_x2 #(
  parameter int NL = 4,
  parameter int KW = 3,
  parameter int NS = 2           // aclk stages, >= 2 (TX, [middle,] RX)
) (
  input  logic                  uclk,
  input  logic                  aclk,
  input  logic [NL-1:0]         iv,      // near side (uclk)
  input  logic [NL-1:0][KW-1:0] ik,
  input  logic [NL-1:0][511:0]  id,
  output logic [NL-1:0]         ov,      // far side (uclk), the same words NS / 2 + 2 cycles later
  output logic [NL-1:0][KW-1:0] ok,
  output logic [NL-1:0][511:0]  od
);
  initial if (NS < 2) $fatal(1, "otpu_slr_x2: NS >= 2");
  localparam int HW = 2 + KW + 256;          // {phase (1 = low half), valid, master, half}
  logic [NL-1:0]         v0;
  logic [NL-1:0][KW-1:0] k0;
  logic [NL-1:0][511:0]  d0;
  always_ff @(posedge uclk) begin v0 <= iv; k0 <= ik; d0 <= id; end
  logic tg = 1'b0, tgd = 1'b0;
  always_ff @(posedge uclk) tg <= !tg;
  always_ff @(posedge aclk) tgd <= tg;
  wire lo = tg ^ tgd;
  // the phase a lane: lo alternates every aclk cycle, so a lane's own flip-flop takes !lo and
  // holds lo of the next cycle; no single net to all NL x HW selects (hclk, 04s 12.11.2026)
  (* max_fanout = 64 *) logic [NL-1:0] lo_l;
  always_ff @(posedge aclk) for (int l = 0; l < NL; l++) lo_l[l] <= !lo;
  (* keep = "true" *) logic [NL-1:0][HW-1:0] st [NS];   // st[0]: TX, st[NS-1]: RX
  always_ff @(posedge aclk) begin
    for (int l = 0; l < NL; l++)
      st[0][l] <= lo_l[l] ? {1'b1, v0[l], k0[l], d0[l][255:0]} : {1'b0, v0[l], k0[l], d0[l][511:256]};
    for (int s = 1; s < NS; s++) st[s] <= st[s-1];
  end
  logic [NL-1:0][255:0]  lo_q;
  logic [NL-1:0]         wv;
  logic [NL-1:0][KW-1:0] wk;
  logic [NL-1:0][511:0]  wq;
  always_ff @(posedge aclk)
    for (int l = 0; l < NL; l++)
      if (st[NS-1][l][HW-1]) lo_q[l] <= st[NS-1][l][255:0];
      else begin
        wq[l] <= {st[NS-1][l][255:0], lo_q[l]};
        wv[l] <= st[NS-1][l][HW-2];
        wk[l] <= st[NS-1][l][256 +: KW];
      end
  always_ff @(posedge uclk) begin ov <= wv; ok <= wk; od <= wq; end
endmodule

// N register stages of a narrow bundle in one clock (the issues, holds, resets and pop counts that
// cross the SLRs beside otpu_slr_x2): the first and the last are the Laguna TX / RX flip-flops.
module otpu_slr_pipe #(
  parameter int W = 8,
  parameter int N = 2
) (
  input  logic         clk,
  input  logic [W-1:0] d,
  output logic [W-1:0] q
);
  (* keep = "true" *) logic [W-1:0] st [N];
  always_ff @(posedge clk) begin
    st[0] <= d;
    for (int s = 1; s < N; s++) st[s] <= st[s-1];
  end
  assign q = st[N-1];
endmodule
