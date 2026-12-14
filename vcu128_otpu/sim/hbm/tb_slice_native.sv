// Full one-slice kernel: loader + DMA + QACT + MXU + collective + ST.
// Actual native/mem_ch/HBM RTL. Eight 256-bit AXI services at 225MHz.
// OOO services reorder an 8-entry window, preserving same-RID order (6-bit RID).
`timescale 1ns/1ps
module tb_slice_native;
  import otpu_pkg::*;
  parameter bit P2=1,OOO=0,CHASH=1,BOARD_UARCH=0;
  parameter bit URAM = 0;
  localparam int D=128,L=8,TW=65536;
  logic clk=0,uclk=0,sys_rst=1,rst=1,dump=0;
  always #2.5 clk=~clk;always #2.222 uclk=~uclk;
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
  int cycles=0,lat=40,stall=0,nb=0,fd,rc,ncmd=0,max_cycles=10000000;
  string dir;
  byte unsigned dram[1<<27];
  int ooo_bursts[2][4];
  function automatic int byte_address(input int ch,input logic [32:0] address_,input bit half_);
    int off,pc,m,phys;
    off=int'(address_[27:6]);pc=int'(address_[29:28]);
    m=(off<<2)|(pc^(off&3));phys=ch^(CHASH && ^25'(m));
    return m*128+phys*64+int'(half_)*32;
  endfunction
  otpu_slice #(.S(1),.SID(0),.D(D), .MCOLS(4),.ACT_ROWS(4),.ACT_BLOCKS(BOARD_UARCH ? 128 : 256),
    .TMEM_WORDS(TW),.IMEM_WORDS(BOARD_UARCH ? 32768 : 4096),.FIFO_DEPTH(BOARD_UARCH ? 1024 : 256),
    .WIN(BOARD_UARCH ? 16 : 32),.RPB(BOARD_UARCH ? 8*L : 4),.WPB(BOARD_UARCH ? 1 : 2),.LANES(L),.MXU_P2(P2),.MXU_FIFO_URAM(URAM)) dut(
    .clk,.clk_f(clk),.sys_rst,.rst,.rinit,.ld_start,.ld_addr(32'h40000),.ld_n(32'(ncmd)),.ld_busy,
    .a_rdy(ag[0]),.a_req(ar[0]),.a_we,.a_addr(aa[0]),.a_wdata,.a_be,.a_rvalid(av[0]),.a_rdata(ad[0]),
    .sw_req,.sw_rdy,.sw_addr,.sw_wdata,.sw_be,.wr_idle,.rd_idle(&idle),
    .b_rdy(bg[0]),.b_req(br[0]),.b_tag,.b_we,.b_wmask,.b_wdata,.b_addr(ba[0]),.b_par(),.b_rvalid(bv[0]),.b_rtag,.b_rdata(bd[0]),
    .a2_req(ar[1]),.a2_addr(aa[1]),.a2_rdy(ag[1]),.a2_rvalid(av[1]),.a2_rdata(ad[1]),
    .b2_req(br[1]),.b2_addr(ba[1]),.b2_rdy(bg[1]),.b2_rvalid(bv[1]),.b2_rdata(bd[1]),
    .coll_req(cr),.coll_cmd(cc[0]),.coll_ack(ca),.coll_ren(cren[0]),.coll_raddr(cra[0]),.coll_rdata(crd[0]),
    .coll_wen(cwen),.coll_waddr(cwa),.coll_wdata(cwd),.coll_gnt_local(cgl),.coll_gnt(cgl),
    .halted,.error,.wait_to,.a_inval,.icount,.pf(),.dump);
  otpu_coll #(.S(1),.LANES(L)) u_coll(
    .clk,.rst,.req(cr),.cmds(cc),.gnt(cgl),.ack(ca),.r_en(cren),.r_addr(cra),.r_data(crd),.w_en(cwen),.w_addr(cwa),.w_data(cwd));
  always @(posedge clk) begin
    cycles<=cycles+1;
    if(cycles>max_cycles || (!rst && (error || wait_to)) || (!sys_rst && |ne)) $fatal(1,"kernel error/timeout");
  end
  logic [1:0][1:0] nc,nr,nwe,nwv,nwr,nrv;
  logic [1:0][1:0][24:0] na;
  logic [1:0][1:0][511:0] nwd,nrd;
  logic [1:0][1:0][63:0] nwm;
  logic [1:0][15:0] nwdone;
  logic [1:0] idle,ne;
  logic [1:0][3:0] hbusy;
  logic [1:0][63:0] bbytes,abytes,cmdbytes,retbytes;
  otpu_native_dram #(.RD(P2 ? 256 : 128),.CHASH(CHASH)) u_native0(
    .clk,.rst(sys_rst),.a_flush(a_inval || rst),.a_rdy_x(ag[0]),.a_req_x(ar[0]),.a_we_x(a_we),.a_addr_x(aa[0]),
    .a_wdata_x(a_wdata),.a_be_x(a_be),.a_rvalid(av[0]),.a_rdata(ad[0]),
    .sw_rdy,.sw_req,.sw_addr,.sw_wdata,.sw_be,
    .b_rdy(bg[0]),.b_req(br[0]),.b_tag,.b_we,.b_wmask,.b_wdata,.b_addr(ba[0]),
    .b_par(^ba[0][31:5]),.b_rvalid(bv[0]),.b_rtag,.b_rdata(bd[0]),.wr_idle(wr_idle),.rd_idle(idle[0]),
    .st_b_read_bytes(),.st_a_read_bytes(abytes[0]),.st_native_read_bytes(cmdbytes[0]),.st_native_return_bytes(retbytes[0]),
    .n_cvalid(nc[0]),.n_cready(nr[0]),.n_cwe(nwe[0]),.n_caddr(na[0]),
    .n_wvalid(nwv[0]),.n_wready(nwr[0]),.n_wdata(nwd[0]),.n_wmask(nwm[0]),
    .n_rvalid(nrv[0]),.n_rdata(nrd[0]),.n_wdone(nwdone));
  if(P2) begin:g_secondary
    otpu_native_dram_p2 #(.RD(256),.CHASH(CHASH)) u_native1(
      .clk,.rst(sys_rst),.a_flush(a_inval || rst),.write_idle(wr_idle),
      .a_req(ar[1]),.a_addr(aa[1]),.a_rdy(ag[1]),.a_rvalid(av[1]),.a_rdata(ad[1]),
      .b_req(br[1]),.b_addr(ba[1]),.b_rdy(bg[1]),.b_rvalid(bv[1]),.b_rdata(bd[1]),.rd_idle(idle[1]),
      .st_b_read_bytes(bbytes[1]),.st_a_read_bytes(abytes[1]),.st_native_read_bytes(cmdbytes[1]),.st_native_return_bytes(retbytes[1]),
      .n_cvalid(nc[1]),.n_cready(nr[1]),.n_caddr(na[1]),.n_rvalid(nrv[1]),.n_rdata(nrd[1]));
  end else begin
    assign ag[1]=0;assign bg[1]=0;assign av[1]=0;assign bv[1]=0;assign ad[1]='0;assign bd[1]='0;
    assign nc[1]='0;assign na[1]='0;assign idle[1]=1;assign abytes[1]='0;assign cmdbytes[1]='0;assign retbytes[1]='0;
  end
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
    tb_memch_hbm_p2 #(.WIDE(P2),.PAYLOAD_BRAM(P2),.HBM_URAM_MASK(URAM ? 15 : 0),.RD(P2 ? 128 : 32)) u_path(
      .clk,.rst(sys_rst),.uclk,.urst(sys_rst),.xclk(clk),.xrst(sys_rst),
      .n_cvalid(nc[0][ch]),.n_cready(nr[0][ch]),.n_cwe(nwe[0][ch]),.n_caddr(na[0][ch]),
      .n_wvalid(nwv[0][ch]),.n_wready(nwr[0][ch]),.n_wdata(nwd[0][ch]),.n_wmask(nwm[0][ch]),
      .n_rvalid(nrv[0][ch]),.n_rdata(nrd[0][ch]),.n_wdone(nwdone[ch]),.n_err(ne[ch]),
      .n2_cvalid(nc[1][ch]),.n2_cready(nr[1][ch]),.n2_caddr(na[1][ch]),.n2_rvalid(nrv[1][ch]),.n2_rdata(nrd[1][ch]),
      .x_awvalid(1'b0),.x_awid('0),.x_awaddr('0),.x_awlen('0),.x_awsize(3'd4),.x_awburst(2'b01),
      .x_wvalid(1'b0),.x_wdata('0),.x_wstrb('0),.x_wlast(1'b0),.x_bready(1'b1),
      .x_arvalid(1'b0),.x_arid('0),.x_araddr('0),.x_arlen('0),.x_arsize(3'd4),.x_arburst(2'b01),.x_rready(1'b1),
      .m_awvalid(awvalid),.m_awready(awready),.m_awaddr(awaddr),.m_awid(awid),
      .m_wvalid(wvalid),.m_wready(wready),.m_wdata(wdata),.m_wstrb(wstrb),.m_wlast(wlast),
      .m_bvalid(bvalid),.m_bready(bready),.m_bid(bid),.m_bresp('0),
      .m_arvalid(arvalid),.m_arready(arready),.m_araddr(araddr),.m_arid(arid),.m_arlen(arlen),.m_arsize(arsize),.m_arburst(arburst),
      .m_rvalid(rvalid),.m_rready(rready),.m_rid(rid),.m_rdata(rdata),.m_rresp('0),.m_rlast(rlast),.st_busy(hbusy[ch]));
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
      always @(posedge uclk) begin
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
      if(!OOO) begin:g_ordered
        assign ooo_bursts[ch][ax]=0;
      always @(posedge uclk) begin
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
      end else begin:g_ooo
        logic [Q-1:0] live;
        int current_=0;
        always @(posedge uclk) begin
          int pick_,index_,bi;
          ucycles<=ucycles+1;
          random_<={random_[30:0],random_[31]^random_[21]^random_[1]^random_[0]};
          if(sys_rst) begin
            head=0;tail=0;half_=0;live='0;rvalid[ax]<=0;ooo_bursts[ch][ax]=0;
          end else begin
            if(arvalid[ax] && arready[ax]) begin
              if(arlen[ax]!=1 || arsize[ax]!=5 || arburst[ax]!=1) $fatal(1,"AXI read shape");
              // LAT is the minimum, with 0..31 uclk jitter in OOO mode.
              due[tail%Q]=ucycles+lat+int'((random_>>17)%32);
              address[tail%Q]=araddr[ax];ids[tail%Q]=arid[ax];live[tail%Q]=1;tail++;
            end
            if(!rvalid[ax] || rready[ax]) begin
              if(rvalid[ax]) begin
                if(half_) begin
                  live[current_%Q]=0;half_=0;
                  while(head!=tail && !live[head%Q]) head++;
                end else half_=1;
              end
              rvalid[ax]<=0;
              pick_=-1;
              if(half_) pick_=current_;
              else for(int k=0;k<8;k++) begin
                index_=head+int'(((random_>>8)+32'(k))%8);
                if(pick_<0 && index_<tail && live[index_%Q] && due[index_%Q]<=ucycles) pick_=index_;
              end
              // Window <64: a later burst of the same RID cannot overtake its predecessor.
              if(pick_>=0 && (random_>>9)%100>=stall) begin
                if(!half_) begin
                  current_=pick_;
                  if(pick_!=head) ooo_bursts[ch][ax]++;
                end
                bi=byte_address(ch,address[pick_%Q],half_);
                for(int by=0;by<32;by++) rdata[ax][by*8+:8]<=dram[bi+by];
                rid[ax]<=ids[pick_%Q];rlast[ax]<=half_;rvalid[ax]<=1;
              end
            end
          end
        end
      end
    end
  end
  initial begin
    int begin_;
    if(!$value$plusargs("dir=%s",dir)) $fatal(1,"dir required");
    rc=$value$plusargs("max_cycles=%d",max_cycles);
    rc=$value$plusargs("lat=%d",lat);rc=$value$plusargs("stall=%d",stall);
    rc=$value$plusargs("nb=%d",nb);rc=$value$plusargs("ncmd=%d",ncmd);
    fd=$fopen({dir,"/dram.bin"},"rb");rc=$fread(dram,fd,0,nb);$fclose(fd);
    if(rc!=nb) $fatal(1,"short DRAM");
    repeat(5) @(negedge clk);sys_rst=0;
    repeat(100) @(negedge clk);ld_start=1;
    @(negedge clk);ld_start=0;
    while(!ld_busy) @(negedge clk);
    while(ld_busy) @(negedge clk);
    begin_=cycles;rst=0;
    while(!halted) @(negedge clk);
    while(!wr_idle || !(&idle) || (|hbusy)) @(negedge clk);
    $display("KERNEL p2=%0d cycles=%0d instructions=%0d",P2,cycles-begin_,icount);
    repeat(1000) @(negedge clk);
    if(cmdbytes!=retbytes) $fatal(1,"native credit leak");
    $display("FRONT a0=%0d a1=%0d cmd0=%0d cmd1=%0d ret0=%0d ret1=%0d",abytes[0],abytes[1],cmdbytes[0],cmdbytes[1],retbytes[0],retbytes[1]);
    for(int ch=0;ch<2;ch++) for(int ax=0;ax<4;ax++)
      $display("OOO ch=%0d ax=%0d bursts=%0d",ch,ax,ooo_bursts[ch][ax]);
    dump=1;@(negedge clk);dump=0;repeat(3) @(negedge clk);
    fd=$fopen({dir,"/dram_out.bin"},"wb");
    for(int i=0;i<nb;i++) $fwrite(fd,"%c",dram[i]);
    $fclose(fd);$display("PASS full one-slice kernel P2=%0d",P2);$finish;
  end
endmodule
