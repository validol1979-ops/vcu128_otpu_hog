// Exercise the single Ethernet master and its three address windows.
`timescale 1ns/1ps
module tb_control;
  bit clk=0, ethclk=0, rst=1, client_reset=1;
  always #3 clk=~clk;
  always #4.25 ethclk=~ethclk;


  logic [19:0] aw, ar;
  logic [31:0] wd, rd;
  logic [3:0] strb;
  logic av, ardy, wv, wrdy, bv, br, rv, rr, arv, arr;
  logic [1:0] bp, rp;
  wire [19:0] ca, cr;
  wire [31:0] cd, cq;
  wire [3:0] cs;
  wire [1:0] cbp, crp;
  wire cav, car, cwv, cwr, cbv, cbr, crv, crr, carv, carr;
  vcu128_control_link u_link (
    .s_axi_aclk(ethclk), .client_reset, .m_axi_aclk(clk), .m_axi_aresetn(!rst),
    .s_axi_awaddr(aw), .s_axi_awprot(3'b0), .s_axi_awvalid(av), .s_axi_awready(ardy),
    .s_axi_wdata(wd), .s_axi_wstrb(strb), .s_axi_wvalid(wv), .s_axi_wready(wrdy),
    .s_axi_bresp(bp), .s_axi_bvalid(bv), .s_axi_bready(br),
    .s_axi_araddr(ar), .s_axi_arprot(3'b0), .s_axi_arvalid(arv), .s_axi_arready(arr),
    .s_axi_rdata(rd), .s_axi_rresp(rp), .s_axi_rvalid(rv), .s_axi_rready(rr),
    .m_axi_awaddr(ca), .m_axi_awprot(), .m_axi_awvalid(cav), .m_axi_awready(car),
    .m_axi_wdata(cd), .m_axi_wstrb(cs), .m_axi_wvalid(cwv), .m_axi_wready(cwr),
    .m_axi_bresp(cbp), .m_axi_bvalid(cbv), .m_axi_bready(cbr),
    .m_axi_araddr(cr), .m_axi_arprot(), .m_axi_arvalid(carv), .m_axi_arready(carr),
    .m_axi_rdata(cq), .m_axi_rresp(crp), .m_axi_rvalid(crv), .m_axi_rready(crr));

  wire [2:0][31:0] ya, yr, yd;
  logic [2:0][31:0] yq;
  wire [2:0][3:0] ys;
  wire [2:0] yav, ywrv, ybv, ybr, yarv, yrv, yrr;
  logic [2:0] yar, ywrr, yarr;
  vcu128_control_xbar u_xbar (
    .aclk(clk), .aresetn(!rst),
    .s_axi_awaddr({12'b0,ca}), .s_axi_awprot(3'b0),
    .s_axi_awvalid(cav), .s_axi_awready(car),
    .s_axi_wdata(cd), .s_axi_wstrb(cs),
    .s_axi_wvalid(cwv), .s_axi_wready(cwr),
    .s_axi_bresp(cbp), .s_axi_bvalid(cbv), .s_axi_bready(cbr),
    .s_axi_araddr({12'b0,cr}), .s_axi_arprot(3'b0),
    .s_axi_arvalid(carv), .s_axi_arready(carr),
    .s_axi_rresp(crp), .s_axi_rdata(cq), .s_axi_rvalid(crv), .s_axi_rready(crr),
    .m_axi_awaddr(ya), .m_axi_awprot(), .m_axi_awvalid(yav), .m_axi_awready(yar),
    .m_axi_wdata(yd), .m_axi_wstrb(ys), .m_axi_wvalid(ywrv), .m_axi_wready(ywrr),
    .m_axi_bresp(6'b0), .m_axi_bvalid(ybv), .m_axi_bready(ybr),
    .m_axi_araddr(yr), .m_axi_arprot(), .m_axi_arvalid(yarv), .m_axi_arready(yarr),
    .m_axi_rresp(6'b0), .m_axi_rdata(yq), .m_axi_rvalid(yrv), .m_axi_rready(yrr));
  logic [2:0][31:0] scratch;
  int writes[3], reads[3];
  bit freeze=0;
  for (genvar s=0;s<3;s++) begin : g_slave
    bit bpending, rpending;
    localparam int WINDOW = s==0 ? 0 : s==1 ? 4 : 6;
    // Actual platform/MDIO slaves only take AW and W together.
    assign yar[s] = !freeze && yav[s] && ywrv[s] && !bpending;
    assign ywrr[s]=yar[s];
    assign ybv[s]=bpending;
    assign yarr[s]=!freeze && !rpending;
    assign yrv[s]=rpending;
    always @(posedge clk) begin
      if (rst) begin
        bpending<=0; rpending<=0; scratch[s]<='0; writes[s]<=0; reads[s]<=0;
      end else begin
        if (yar[s]) begin
          if (ya[s][31:16] != WINDOW) $fatal(1,"AW window");
          for(int b=0;b<4;b++) if(ys[s][b]) scratch[s][8*b+:8]<=yd[s][8*b+:8];
          writes[s]<=writes[s]+1;
          bpending<=1;
        end
        if (ybr[s] && bpending) bpending<=0;
        if (yarv[s] && yarr[s]) begin
          if (yr[s][31:16] != WINDOW) $fatal(1,"AR window");
          yq[s]<=scratch[s]; reads[s]<=reads[s]+1; rpending<=1;
        end
        if (yrr[s] && rpending) rpending<=0;
      end
    end
  end

  task automatic address(input logic [19:0] a,input int wait_cycles);
    repeat(wait_cycles+1) @(negedge ethclk);
    aw=a; av=1;
    do @(posedge ethclk); while(!ardy);
    @(negedge ethclk); av=0;
  endtask
  task automatic payload(input logic [31:0] d,input logic [3:0] st,input int wait_cycles);
    repeat(wait_cycles+1) @(negedge ethclk);
    wd=d; strb=st; wv=1;
    do @(posedge ethclk); while(!wrdy);
    @(negedge ethclk); wv=0;
  endtask
  task automatic write_tx(input logic [19:0] a,input logic [31:0] d,input logic [3:0] st,
                          input int aw_wait,w_wait,input logic [1:0] status);
    fork
      address(a,aw_wait);
      payload(d,st,w_wait);
    join
    do @(posedge ethclk); while(!bv);
    repeat(4) begin @(posedge ethclk); if (!bv || bp !== status) $fatal(1,"B under stall %x",a); end
    @(negedge ethclk); br=1; @(negedge ethclk); br=0;
  endtask
  task automatic send_read(input logic [19:0] a);
    @(negedge ethclk); ar=a; arv=1;
    do @(posedge ethclk); while(!arr);
    @(negedge ethclk); arv=0;
  endtask
  task automatic read_tx(input logic [19:0] a,input logic [31:0] expect_data,input logic [1:0] status);
    send_read(a);
    do @(posedge ethclk); while(!rv);
    repeat (4) begin
      @(posedge ethclk);
      if (!rv || rp !== status || (status==0 && rd !== expect_data))
        $fatal(1,"R under stall %x data=%x status=%x",a,rd,rp);
    end
    @(negedge ethclk); rr=1; @(negedge ethclk); rr=0;
  endtask
  task automatic reset_client;
    @(negedge ethclk); client_reset=1;
    repeat(5) @(negedge ethclk);
    client_reset=0;
  endtask
  initial begin
    av=0; wv=0; arv=0; br=0; rr=0; aw=0; ar=0; wd=0; strb=0;
    repeat(40) @(negedge clk); rst=0;
    repeat(20) @(negedge ethclk); client_reset=0;
    write_tx('h00010,'h12345678,4'hf,0,3,0);
    write_tx('h40020,'h89abcdef,4'hf,5,0,0);
    write_tx('h60000,'h76543210,4'hf,0,4,0);
    write_tx('h00010,'haa55beef,4'h5,2,0,0);
    read_tx('h00010,'h125556ef,0);
    read_tx('h40020,'h89abcdef,0);
    read_tx('h60000,'h76543210,0);
    write_tx('h30000,0,4'hf,3,0,3);
    read_tx('h30000,0,3);
    address('h00010,0); reset_client();
    payload('hbad00001,4'hf,0); reset_client();
    // Hold the peripheral after dispatch; the rebooted client must not get its response.
    freeze=1;
    fork address('h60000,0); payload('hfee1dead,4'hf,0); join
    wait(yav[2]); reset_client(); freeze=0;
    write_tx('h40000,'hc001d00d,4'hf,0,2,0);
    freeze=1; send_read('h60000); wait(yarv[2]); reset_client(); freeze=0;
    read_tx('h40000,'hc001d00d,0);
    read_tx('h60000,'hfee1dead,0);
    if (writes[0]!=2 || writes[1]!=2 || writes[2]!=2 || reads[0]!=1 || reads[1]!=2 || reads[2]!=3)
      $fatal(1,"duplicate or lost control access");
    $display("PASS VIVADO CONTROL windows=3 decerr=2 AW/W-skew masters=1 client-resets=4");
    $finish;
  end
  initial begin #100000; $fatal(1,"control timeout"); end
endmodule
