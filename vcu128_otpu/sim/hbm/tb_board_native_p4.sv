// Full one-slice kernel, S4 P4: loader + DMA + QACT + packed-FP4 MXU (four feeds) + collective + ST.
// Actual native / otpu_mem_ch_p4 / otpu_hbm_port (LANES, AXI_FAST) RTL. Eight 256-bit AXI services
// at 450 MHz (aclk = 2 x uclk, coincident edges).
// The SV memory services keep AR order; random/out-of-order IDs are tested separately in cocotb.
`timescale 1ns/1ps
module tb_board_native_p4;
  import otpu_pkg::*;
  parameter bit P2=1;   // the MXU's P4 (P2 is always on)
  parameter bit URAM = 0;
  localparam int D=128,L=8,TW=65536;
  logic clk=0,uclk=0,aclk=0,sys_rst=1,rst=1,dump=0;
  always #2.5 clk=~clk;always #2.222 uclk=~uclk;always #1.111 aclk=~aclk;
  logic [1:0] ar,br,ag,bg,av,bv;
  logic [1:0][31:0] aa,ba;
  logic [1:0][255:0] ad;
  logic [1:0][1023:0] bd;
  logic a_we,b_we,b_tag,b_rtag,sw_req,sw_rdy,wr_idle,a_inval;
  logic [31:0] a_wdata,sw_addr,sw_wdata;
  logic [3:0] a_be,sw_be;
  logic [31:0] b_wmask;
  logic [1023:0] b_wdata;
  logic ld_start=0,ld_busy,halted,error,wait_to;
  logic [31:0] rinit[8]='{default:0},icount;
  logic cr,ca,cgl;
  cmd_t cc[1];
  logic [0:0][L-1:0] cren;
  logic [0:0][L-1:0][31:0] cra,crd;
  logic [L-1:0] cwen;
  logic [L-1:0][31:0] cwa,cwd;
  int cycles=0,lat=40,stall=0,nb=0,fd,rc,ncmd=0;
  string dir;
  byte unsigned dram[1<<27];
  function automatic int byte_address(input int ch,input logic [32:0] address_,input bit half_);
    int off,pc,m,phys;
    off=int'(address_[27:6]);pc=int'(address_[29:28]);
    m=(off<<2)|(pc^(off&3));phys=ch^(^25'(m));
    return m*128+phys*64+int'(half_)*32;
  endfunction
  logic [11:0] awaddr=0,araddr=0;
  logic [31:0] wdata=0,rdata;
  logic awvalid=0,wvalid=0,awready,wready,bvalid,arvalid=0,arready,rvalid;
  logic [1:0] bresp,rresp;
  logic [0:0][1:0][3:0][63:0] stream_bytes;
  otpu_board #(.S(1),.D(D),.MCOLS(4),.ACT_ROWS(4),.ACT_BLOCKS(256),
    .TMEM_WORDS(TW),.IMEM_WORDS(4096),.FIFO_DEPTH(256),.LANES(L),.MXU_P2(1'b1),.MXU_P4(P2),.MXU_FIFO_URAM(URAM),.CORE_KHZ(200000)) dut(
    .clk,.clk_f(clk),.rst(sys_rst),.ctl_mrst(1'b0),.calib(2'b11),.ded('0),.temp('0),.led(),.i2c_lo(),.i2c_pin('1),
    .s_ctl_awaddr(awaddr),.s_ctl_awvalid(awvalid),.s_ctl_awready(awready),
    .s_ctl_wdata(wdata),.s_ctl_wstrb(4'hf),.s_ctl_wvalid(wvalid),.s_ctl_wready(wready),
    .s_ctl_bresp(bresp),.s_ctl_bvalid(bvalid),.s_ctl_bready(1'b1),
    .s_ctl_araddr(araddr),.s_ctl_arvalid(arvalid),.s_ctl_arready(arready),
    .s_ctl_rdata(rdata),.s_ctl_rresp(rresp),.s_ctl_rvalid(rvalid),.s_ctl_rready(1'b1),
    .n_cvalid(nc[0]),.n_cready(nr[0]),.n_cwe(nwe[0]),.n_caddr(na[0]),
    .n_wvalid(nwv[0]),.n_wready(nwr[0]),.n_wdata(nwd[0]),.n_wmask(nwm[0]),
    .n_rvalid(nrv[0]),.n_rdata(nrd[0]),.n_wdone(nwdone),.n_err(ne),
    .n2_cvalid(nc[1]),.n2_cready(nr[1]),.n2_caddr(na[1]),.n2_rvalid(nrv[1]),.n2_rdata(nrd[1]),
    .n34_cvalid({nc[3],nc[2]}),.n34_cready({nr[3],nr[2]}),.n34_caddr({na[3],na[2]}),
    .n34_rvalid({nrv[3],nrv[2]}),.n34_rdata({nrd[3],nrd[2]}),
    .stream_bytes,.dma_read_bytes());
  for(genvar st=0;st<2;st++) begin:g_counters
    assign abytes[st]=stream_bytes[0][st][1];
    assign cmdbytes[st]=stream_bytes[0][st][2];
    assign retbytes[st]=stream_bytes[0][st][3];
  end
  task automatic lwrite(input logic[11:0] a,input logic[31:0] v);
    @(negedge clk);awaddr=a;wdata=v;awvalid=1;wvalid=1;#0.1;
    while(!(awready && wready)) begin @(negedge clk);#0.1;end
    @(negedge clk);awvalid=0;wvalid=0;
    while(!bvalid) @(negedge clk);
    if(bresp!=0) $fatal(1,"CSR write failed");
  endtask
  task automatic lread(input logic[11:0] a,output logic[31:0] v);
    @(negedge clk);araddr=a;arvalid=1;
    while(!arready) @(negedge clk);
    @(negedge clk);arvalid=0;
    while(!rvalid) @(negedge clk);
    v=rdata;
    if(rresp!=0) $fatal(1,"CSR read failed");
  endtask
  always @(posedge clk) begin
    cycles<=cycles+1;
    if(cycles>10000000 || (!rst && (error || wait_to)) || (!sys_rst && |ne)) $fatal(1,"kernel error/timeout");
  end
  // [context][channel]: 0 the accelerator's, 1..3 the read contexts (MXU feeds 2..4)
  logic [3:0][1:0] nc,nr,nwe,nwv,nwr,nrv;
  logic [3:0][1:0][24:0] na;
  logic [3:0][1:0][511:0] nwd,nrd;
  logic [3:0][1:0][63:0] nwm;
  longint unsigned nret_beats=0;            // every context's returned beats (DRAM_RD's check)
  always @(posedge clk) if(!sys_rst)
    for(int k=0;k<4;k++) for(int c=0;c<2;c++) if(nrv[k][c]) nret_beats++;
  logic [1:0][15:0] nwdone;
  logic [1:0] idle,ne;
  logic [1:0][3:0] hbusy;
  logic [1:0][63:0] bbytes,abytes,cmdbytes,retbytes;
  for(genvar ch=0;ch<2;ch++) begin:g_channel
    logic [3:0] arvalid,arready,rvalid,rready,rlast,awvalid,awready,wvalid,wready,wlast,bvalid,bready;
    logic [3:0][32:0] awaddr;
    logic [3:0][5:0] awid,bid;
    logic [3:0][255:0] wdata;
    logic [3:0][31:0] wstrb;
    logic [3:0][32:0] araddr;
    logic [3:0][5:0] arid,rid;
    logic [3:0][255:0] rdata;
    logic [3:0][3:0] arlen;
    logic [3:0][2:0] arsize;
    logic [3:0][1:0] arburst;
    tb_memch_hbm_p4 #(.FAST(1'b1),.PAYLOAD_BRAM(1'b1),.HBM_URAM_MASK(15),.RD(128),.EXT(1'b1),.XS(3)) u_path(
      .clk,.rst(sys_rst),.uclk,.urst(sys_rst),.aclk,.xclk(clk),.xrst(sys_rst),
      .n_cvalid(nc[0][ch]),.n_cready(nr[0][ch]),.n_cwe(nwe[0][ch]),.n_caddr(na[0][ch]),
      .n_wvalid(nwv[0][ch]),.n_wready(nwr[0][ch]),.n_wdata(nwd[0][ch]),.n_wmask(nwm[0][ch]),
      .n_rvalid(nrv[0][ch]),.n_rdata(nrd[0][ch]),.n_wdone(nwdone[ch]),.n_err(ne[ch]),
      .n2_cvalid({nc[3][ch],nc[2][ch],nc[1][ch]}),.n2_cready({nr[3][ch],nr[2][ch],nr[1][ch]}),
      .n2_caddr({na[3][ch],na[2][ch],na[1][ch]}),.n2_rvalid({nrv[3][ch],nrv[2][ch],nrv[1][ch]}),
      .n2_rdata({nrd[3][ch],nrd[2][ch],nrd[1][ch]}),
      .x_awvalid(1'b0),.x_awid('0),.x_awaddr('0),.x_awlen('0),.x_awsize(3'd4),.x_awburst(2'b01),
      .x_wvalid(1'b0),.x_wdata('0),.x_wstrb('0),.x_wlast(1'b0),.x_bready(1'b1),
      .x_arvalid(1'b0),.x_arid('0),.x_araddr('0),.x_arlen('0),.x_arsize(3'd4),.x_arburst(2'b01),.x_rready(1'b1),
      .m_awvalid(awvalid),.m_awready(awready),.m_awaddr(awaddr),.m_awid(awid),
      .m_wvalid(wvalid),.m_wready(wready),.m_wdata(wdata),.m_wstrb(wstrb),.m_wlast(wlast),
      .m_bvalid(bvalid),.m_bready(bready),.m_bid(bid),.m_bresp('0),
      .m_arvalid(arvalid),.m_arready(arready),.m_araddr(araddr),.m_arid(arid),.m_arlen(arlen),.m_arsize(arsize),.m_arburst(arburst),
      .m_rvalid(rvalid),.m_rready(rready),.m_rid(rid),.m_rdata(rdata),.m_rresp('0),.m_rlast(rlast),.st_busy(hbusy[ch]),
      .m_wid(),.m_wdata_parity(),.st_rcmd(),.st_wcmd(),.st_rout(),.st_wout(),.st_dep(),.st_err_cnt(),.st_err(),.st_perr(),
      .c_cmd_valid(),.c_cmd_ready(),.c_rdata_valid(),.x_awready(),.x_wready(),.x_bvalid(),.x_bid(),.x_bresp(),
      .x_arready(),.x_rvalid(),.x_rid(),.x_rdata(),.x_rresp(),.x_rlast());
    for(genvar ax=0;ax<4;ax++) begin:g_axi
      localparam int Q=512;
      int head=0,tail=0,ucycles=0;
      int due[Q];logic [32:0] address[Q];logic [5:0] ids[Q];
      logic half_=0;logic [31:0] random_=32'hfa13b275+ch*13+ax*71;
      logic wpending=0,whalf=0;
      logic [32:0] waddr_q;
      logic [5:0] wid_q;
      int bdelay=0;
      assign awready[ax]=!sys_rst && !wpending && !bvalid[ax] && bdelay==0;
      assign wready[ax]=!sys_rst && wpending && bdelay==0 && (random_>>13)%100>=stall;
      always @(posedge aclk) begin
        int bi;
        if(sys_rst) begin wpending<=0;whalf<=0;bvalid[ax]<=0;bdelay<=0;end
        else begin
          if(awvalid[ax] && awready[ax]) begin wpending<=1;waddr_q<=awaddr[ax];wid_q<=awid[ax];end
          if(wvalid[ax] && wready[ax]) begin
            if(wlast[ax]!=whalf) $fatal(1,"AXI WLAST");
            bi=byte_address(ch,waddr_q,whalf);
            for(int b=0;b<32;b++) if(wstrb[ax][b]) dram[bi+b]<=wdata[ax][b*8+:8];
            whalf<=!whalf;
            if(whalf) begin bdelay<=lat;wpending<=0;end
          end
          if(bdelay>0) begin
            bdelay<=bdelay-1;
            if(bdelay==1) begin bvalid[ax]<=1;bid[ax]<=wid_q;end
          end
          if(bvalid[ax] && bready[ax]) bvalid[ax]<=0;
        end
      end
      assign arready[ax]=!sys_rst && tail-head<Q && random_%100>=stall;
      always @(posedge aclk) begin
        int m,off,pc,phys,bi;
        ucycles<=ucycles+1;
        random_<={random_[30:0],random_[31]^random_[21]^random_[1]^random_[0]};
        if(sys_rst) begin head=0;tail=0;half_=0;rvalid[ax]<=0;end
        else begin
          if(arvalid[ax] && arready[ax]) begin
            if(arlen[ax]!=1 || arsize[ax]!=5 || arburst[ax]!=1) $fatal(1,"AXI read shape");
            due[tail%Q]=ucycles+lat;address[tail%Q]=araddr[ax];ids[tail%Q]=arid[ax];tail++;
          end
          if(!rvalid[ax] || rready[ax]) begin
            if(rvalid[ax]) begin
              if(half_) begin head++;half_=0;end else half_=1;
            end
            rvalid[ax]<=0;
            if(head!=tail && due[head%Q]<=ucycles && (random_>>9)%100>=stall) begin
              bi=byte_address(ch,address[head%Q],half_);
              for(int b=0;b<32;b++) rdata[ax][b*8+:8]<=dram[bi+b];
              rid[ax]<=ids[head%Q];rlast[ax]<=half_;rvalid[ax]<=1;
            end
          end
        end
      end
    end
  end
  initial begin
    int begin_,runs=1;logic[31:0] status_,instructions_,rdlo_,rdhi_;
    if(!$value$plusargs("dir=%s",dir)) $fatal(1,"dir required");
    rc=$value$plusargs("lat=%d",lat);rc=$value$plusargs("stall=%d",stall);
    rc=$value$plusargs("nb=%d",nb);rc=$value$plusargs("ncmd=%d",ncmd);rc=$value$plusargs("runs=%d",runs);
    fd=$fopen({dir,"/dram.bin"},"rb");rc=$fread(dram,fd,0,nb);$fclose(fd);
    if(rc!=nb) $fatal(1,"short DRAM");
    repeat(5) @(negedge clk);sys_rst=0;
    repeat(100) @(negedge clk);
    for(int run_=0;run_<runs;run_++) begin
      lwrite(12'h008,0);
      lwrite(12'h010,32'h40000);lwrite(12'h014,32'(ncmd));lwrite(12'h008,2);
      repeat(20) @(negedge clk);
      do lread(12'h00c,status_);while(status_&4);
      begin_=cycles;lwrite(12'h008,1);
      repeat(20) @(negedge clk);
      do begin
        lread(12'h00c,status_);
        if(status_&18) $fatal(1,"board error status %h",status_);
      end while((status_&9)!=9);
      while(|hbusy) @(negedge clk);
      lread(12'h020,instructions_);
      if(instructions_!=ncmd) $fatal(1,"instruction count %0d != %0d",instructions_,ncmd);
      $display("BOARD_RUN epoch=%0d cycles=%0d",run_,cycles-begin_);
    end
    $display("KERNEL p2=%0d cycles=%0d instructions=%0d",P2,cycles-begin_,instructions_);
    repeat(10) @(negedge clk);
    if(cmdbytes!=retbytes) $fatal(1,"native credit leak");
    lwrite(12'h050,1);lread(12'h140,rdlo_);lread(12'h144,rdhi_);
    if({rdhi_,rdlo_}!=nret_beats) $fatal(1,"DRAM_RD %0d != returned beats %0d",{rdhi_,rdlo_},nret_beats);
    $display("FRONT a0=%0d a1=%0d cmd0=%0d cmd1=%0d ret0=%0d ret1=%0d",abytes[0],abytes[1],cmdbytes[0],cmdbytes[1],retbytes[0],retbytes[1]);
    fd=$fopen({dir,"/dram_out.bin"},"wb");
    for(int i=0;i<nb;i++) $fwrite(fd,"%c",dram[i]);
    $fclose(fd);$display("PASS full one-slice kernel board P4=%0d",P2);$finish;
  end
endmodule
