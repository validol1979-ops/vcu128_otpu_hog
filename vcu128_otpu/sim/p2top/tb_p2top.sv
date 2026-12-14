// Full S4 board model: four real slices + hub/XR/prefetch4 + eight memory bridges.
// Real native/mem_ch/HBM RTL; bounded AXI service models are not vendor PHY simulation.
`timescale 1ns/1ps
module tb_p2top;
  import otpu_pkg::*;
  parameter bit P2=1,OOO=1,SPARSE=0;
  parameter int S=4,DRAM_BYTES=32*1024*1024,WRITE_WINDOW=1;
  localparam int D=128,L=8,TW=65536;
  logic clk=0,uclk=0,hclk=1,xclk=0,sys_rst=1,dump=0;
  always #4 xclk=~xclk;
  always #2.5 clk=~clk;
  always #2.5 uclk=~uclk;
  always #1.25 hclk=~hclk;
  int cycles=0,lat=40,stall=0,nb=0,fd,rc,ncmd=0,max_cycles=20000000,boot_addr=24*1024*1024;
  string dir;
  logic counting=0,trace_events=0;
  int event_fd;
  logic [11:0] awaddr=0,araddr=0;
  logic [31:0] wdata=0,rdata;
  logic awvalid=0,wvalid=0,awready,wready,bvalid,arvalid=0,arready,rvalid;
  logic [1:0] bresp,rresp;
  logic [1:0][2*S-1:0] nc,nr,nwe,nwv,nwr,nrv;
  logic [1:0][2*S-1:0][24:0] na;
  logic [1:0][2*S-1:0][511:0] nwd,nrd;
  logic [1:0][2*S-1:0][63:0] nwm;
  logic [2*S-1:0][15:0] nwdone;
  logic [2*S-1:0] ne, herror, hperr;
  logic [2*S-1:0][3:0] hbusy;
  logic [S-1:0][1:0][3:0][63:0] stream_bytes;
  logic [S-1:0][63:0] dma_read_bytes;
  logic [S-1:0][1:0][3:0][63:0] initial_bytes;
  logic [S-1:0][63:0] initial_dma;
  int ooo_bursts[2*S][4];
  longint axi_read_bytes[2*S][4],axi_write_bytes[2*S][4];
  longint start_axi_read[2*S][4],start_axi_write[2*S][4];
  int max_write_pending[2*S][4];
  function automatic int byte_address(input int ch,input logic [32:0] address_,input bit half_);
    int off,pc,m,phys;
    off=int'(address_[27:6]);pc=int'(address_[29:28]);
    m=(off<<2)|(pc^(off&3));phys=(ch%2)^(^25'(m));
    return m*128+phys*64+int'(half_)*32;
  endfunction
  byte unsigned image_[SPARSE ? 1 : S*DRAM_BYTES];
  for(genvar sid=0;sid<S;sid++) begin:g_memory
    byte unsigned dram[SPARSE ? 1 : DRAM_BYTES];
    logic [255:0] sparse[int];
    logic [255:0] program_[4096];
    function automatic logic [255:0] read_word(input int address_);
      logic [255:0] value_;
      if(SPARSE) begin
        if(address_>=boot_addr && address_<boot_addr+ncmd*32)
          return program_[(address_-boot_addr)/32];
        if(sparse.exists(address_/32)) return sparse[address_/32];
        return '0;
      end
      for(int b=0;b<32;b++) value_[b*8+:8]=dram[address_+b];
      return value_;
    endfunction
    task automatic write_word(input int address_, input logic[255:0] data_,input logic[31:0] mask_);
      logic [255:0] value_;
      if(!SPARSE && (address_<0 || address_+32>nb) && |mask_)
        $fatal(1,"write outside checked DRAM SID%0d address=%h nb=%h",sid,address_,nb);
      value_=read_word(address_);
      for(int b=0;b<32;b++) if(mask_[b]) value_[b*8+:8]=data_[b*8+:8];
      if(SPARSE) sparse[address_/32]=value_;
      else for(int b=0;b<32;b++) dram[address_+b]=value_[b*8+:8];
    endtask
    initial begin
      int f,count;
      wait(nb>0);
      if(SPARSE) begin
        $readmemh($sformatf("%s/program_%0d.hex",dir,sid),program_);
        // Optional finite initial regions: host WAITW handshake and input constants.
        f=$fopen($sformatf("%s/init_%0d.hex",dir,sid),"r");
        if(f) begin
          int address_;logic[255:0] value_;
          while(!$feof(f)) begin
            count=$fscanf(f,"%h %h\n",address_,value_);
            if(count==2) sparse[address_/32]=value_;
          end
          $fclose(f);
        end
      end else begin
        f=$fopen($sformatf("%s/dram_%0d.bin",dir,sid),"rb");
        count=$fread(image_,f,sid*DRAM_BYTES,nb);$fclose(f);
        if(count!=nb) $fatal(1,"short DRAM SID%0d",sid);
      end
    end
    always @(posedge clk) if(dump && !SPARSE) begin
      int f;
      f=$fopen($sformatf("%s/dram_out_%0d.bin",dir,sid),"wb");
      for(int b=0;b<nb;b++) $fwrite(f,"%c",dram[b]);
      $fclose(f);
    end
  end
  logic [2*S-1:0][1:0] cv,cr,cwe,wv,wr,rv;
  logic [2*S-1:0][1:0][24:0] ca;
  logic [2*S-1:0][1:0][511:0] wd,rd;
  logic [2*S-1:0][1:0][63:0] wm;
  logic [7:0] x_awvalid='0,x_awready,x_wvalid='0,x_wready,x_wlast='0,x_bvalid;
  logic [7:0][30:0] x_awaddr='0;
  logic [7:0][7:0] x_awlen='0;
  logic [7:0][127:0] x_wdata='0;
  logic [7:0][15:0] x_wstrb='0;
  logic [7:0][1:0] x_bresp;
  logic [7:0] x_arvalid='0,x_arready,x_rvalid,x_rlast;
  logic [7:0][30:0] x_araddr='0;
  logic [7:0][7:0] x_arlen='0;
  logic [7:0][127:0] x_rdata;
  logic [7:0][1:0] x_rresp;
  byte unsigned downloaded[SPARSE ? 1 : S*DRAM_BYTES];
  task automatic xread64(input int ch,input int addr_,output logic[511:0] data_);
    @(negedge xclk);x_araddr[ch]=31'(addr_);x_arlen[ch]=3;x_arvalid[ch]=1;
    do @(posedge xclk); while(!x_arready[ch]);
    @(negedge xclk);x_arvalid[ch]=0;
    for(int beat=0;beat<4;beat++) begin
      do @(posedge xclk); while(!x_rvalid[ch]);
      if(x_rresp[ch]!=0 || x_rlast[ch]!=(beat==3)) $fatal(1,"host DMA read response");
      data_[beat*128+:128]=x_rdata[ch];
    end
    @(negedge xclk);
  endtask
  task automatic download();
    logic [511:0] data_;int channel_,offset_,f;
    for(int sid=0;sid<S;sid++) begin
      for(int pos_=0;pos_<nb;pos_+=64) begin
        channel_=2*sid+((pos_/64%2) ^ (^25'(pos_/128)));
        offset_=(pos_/128)*64;
        xread64(channel_,offset_,data_);
        for(int b=0;b<64;b++) if(pos_+b<nb) downloaded[sid*DRAM_BYTES+pos_+b]=data_[b*8+:8];
      end
      f=$fopen($sformatf("%s/x_out_%0d.bin",dir,sid),"wb");
      for(int pos_=0;pos_<nb;pos_++) $fwrite(f,"%c",downloaded[sid*DRAM_BYTES+pos_]);
      $fclose(f);
    end
  endtask
  task automatic xwrite64(input int ch,input int addr_,input logic [511:0] data_);
    @(negedge xclk); x_awaddr[ch]=31'(addr_); x_awlen[ch]=3; x_awvalid[ch]=1;
    do @(posedge xclk); while (!x_awready[ch]);
    @(negedge xclk);x_awvalid[ch]=0;
    for (int beat=0;beat<4;beat++) begin
      x_wdata[ch]=data_[beat*128+:128];x_wstrb[ch]='1;x_wlast[ch]=(beat==3);x_wvalid[ch]=1;
      do @(posedge xclk); while (!x_wready[ch]);
      @(negedge xclk);x_wvalid[ch]=0;
    end
    do @(posedge xclk); while (!x_bvalid[ch]);
    if(x_bresp[ch]!=0) $fatal(1,"host DMA write error");
    @(negedge xclk);
  endtask
  bit upload_all=0;
  task automatic upload();
    logic [511:0] data_;
    int channel_,offset_;
    for(int sid=0;sid<S;sid++) begin
      for(int pos_=0;pos_<nb;pos_+=64) begin
        data_='0;
        for(int b=0;b<64;b++) if(pos_+b<nb) data_[b*8+:8]=image_[sid*DRAM_BYTES+pos_+b];
        if(data_!='0 || upload_all) begin
          channel_=2*sid+((pos_/64%2) ^ (^25'(pos_/128)));
          offset_=(pos_/128)*64;
          xwrite64(channel_,offset_,data_);
        end
      end
    end
  endtask
  logic [7:0] m_awvalid,m_awready,m_wvalid,m_wready,m_wlast,m_bvalid,m_bready;
  logic [7:0] m_arvalid,m_arready,m_rvalid,m_rready,m_rlast;
  logic [7:0][30:0] m_awaddr,m_araddr;
  logic [7:0][7:0] m_awlen,m_arlen;
  logic [7:0][127:0] m_wdata,m_rdata;
  logic [7:0][15:0] m_wstrb;
  logic [7:0][1:0] m_bresp,m_rresp;
  vcu128_xreg #(.NC(8),.STAGES(3)) xreg(.clk(xclk),.rst(sys_rst),
    .s_awvalid(x_awvalid),
    .s_awready(x_awready),
    .s_awaddr(x_awaddr),
    .s_awlen(x_awlen),
    .s_wvalid(x_wvalid),
    .s_wready(x_wready),
    .s_wdata(x_wdata),
    .s_wstrb(x_wstrb),
    .s_wlast(x_wlast),
    .s_bvalid(x_bvalid),
    .s_bready('1),
    .s_bresp(x_bresp),
    .s_arvalid(x_arvalid),
    .s_arready(x_arready),
    .s_araddr(x_araddr),
    .s_arlen(x_arlen),
    .s_rvalid(x_rvalid),
    .s_rready('1),
    .s_rdata(x_rdata),
    .s_rresp(x_rresp),
    .s_rlast(x_rlast),
    .m_awvalid(m_awvalid),
    .m_awready(m_awready),
    .m_awaddr(m_awaddr),
    .m_awlen(m_awlen),
    .m_wvalid(m_wvalid),
    .m_wready(m_wready),
    .m_wdata(m_wdata),
    .m_wstrb(m_wstrb),
    .m_wlast(m_wlast),
    .m_bvalid(m_bvalid),
    .m_bready(m_bready),
    .m_bresp(m_bresp),
    .m_arvalid(m_arvalid),
    .m_arready(m_arready),
    .m_araddr(m_araddr),
    .m_arlen(m_arlen),
    .m_rvalid(m_rvalid),
    .m_rready(m_rready),
    .m_rdata(m_rdata),
    .m_rresp(m_rresp),
    .m_rlast(m_rlast));
  otpu_bcu_sys #(.S(4),.D(128),.MCOLS(4),.ACT_ROWS(4),.ACT_BLOCKS(128),
    .TMEM_WORDS(65536),.IMEM_WORDS(32768),.FIFO_DEPTH(1024),.LANES(8),
    .WIN(16),.RPB(64),.WPB(1),.TMEM_IMPL(0),.MXU_IMPL(2),.MXU_CL(16),
    .VPU_CL(2),.ULANES(8),.TRACE_DEPTH(0),.PQ_WIN(1024),.CHASH(1),
    .DSTEP(1),.CORE_KHZ(200000),.DDR_MTS(1800),.SEQ_WC(0),.PLATFORM(3),
    .ARCH_HASH(32'hf83fc219),.SLL(8'hff),.SLL2(8'hf0),.CH_LOG2(30),.ARD(256)) dut(
    .clk,.clk_f(clk),.rst(sys_rst),.ctl_mrst(sys_rst),.xclk,.xrst(sys_rst),
    .calib('1),.ded('0),.temp('0),.led(),.i2c_lo(),.i2c_pin('1),
    .s_ctl_awaddr(awaddr),.s_ctl_awvalid(awvalid),.s_ctl_awready(awready),
    .s_ctl_wdata(wdata),.s_ctl_wstrb(4'hf),.s_ctl_wvalid(wvalid),.s_ctl_wready(wready),
    .s_ctl_bresp(bresp),.s_ctl_bvalid(bvalid),.s_ctl_bready(1'b1),
    .s_ctl_araddr(araddr),.s_ctl_arvalid(arvalid),.s_ctl_arready(arready),
    .s_ctl_rdata(rdata),.s_ctl_rresp(rresp),.s_ctl_rvalid(rvalid),.s_ctl_rready(1'b1),
    .x_awvalid(m_awvalid),
    .x_awready(m_awready),
    .x_awaddr(m_awaddr),
    .x_awlen(m_awlen),
    .x_wvalid(m_wvalid),
    .x_wready(m_wready),
    .x_wdata(m_wdata),
    .x_wstrb(m_wstrb),
    .x_wlast(m_wlast),
    .x_bvalid(m_bvalid),
    .x_bready(m_bready),
    .x_bresp(m_bresp),
    .x_arvalid(m_arvalid),
    .x_arready(m_arready),
    .x_araddr(m_araddr),
    .x_arlen(m_arlen),
    .x_rvalid(m_rvalid),
    .x_rready(m_rready),
    .x_rdata(m_rdata),
    .x_rresp(m_rresp),
    .x_rlast(m_rlast),
    .uclk({8{uclk}}),.urst({8{sys_rst}}),
    .c_cmd_valid(cv),.c_cmd_ready(cr),.c_cmd_we(cwe),.c_cmd_addr(ca),
    .c_wdata_valid(wv),.c_wdata_ready(wr),.c_wdata_data(wd),.c_wdata_we(wm),
    .c_rdata_valid(rv),.c_rdata_data(rd));
  initial force dut.u_board.sim_dump = dump;
  assign stream_bytes=dut.u_board.stream_bytes;
  assign dma_read_bytes=dut.u_board.dma_read_bytes;
  assign ne=dut.b_err;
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
  longint unit_busy[S][5],unit_deny[S],mxu_mac[S],mxu_starve[S],coll_wait[S],all_idle;
  longint activity[32];
  perf_t pf[S];
  assign pf[0]=dut.u_board.u_slice.pf;
  for(genvar sid=1;sid<S;sid++) begin:g_pf
    assign pf[sid]=dut.u_board.g_slice[sid].u_slice.pf;
  end
  always @(posedge clk) begin
    logic[4:0] union_;
    cycles<=cycles+1;
    if(counting && cycles%1000000==0) $display("PROGRESS cycles=%0d",cycles);
    if(cycles>max_cycles || (!sys_rst && (|ne || |herror || |hperr))) $fatal(1,"board timeout/memory error");
    if(counting) begin
      union_='0;
      for(int sid=0;sid<S;sid++) union_|=pf[sid].sq.busy;
      activity[union_]++;
      for(int sid=0;sid<S;sid++) begin
        for(int u=0;u<5;u++) if(pf[sid].sq.busy[u]) unit_busy[sid][u]++;
        if(pf[sid].deny) unit_deny[sid]++;
        if(pf[sid].mac) mxu_mac[sid]++;
        if(pf[sid].starve) mxu_starve[sid]++;
        if(dut.u_board.sc_req[sid]) coll_wait[sid]++;
        if(trace_events) begin
          if(pf[sid].sq.d) $fdisplay(event_fd,"D %0d %0d %0d %0d %0d %h %h %h",cycles,sid,pf[sid].sq.d_slot,pf[sid].sq.d_pc,pf[sid].sq.d_op,pf[sid].sq.d_w1,pf[sid].sq.d_w2,pf[sid].sq.d_w3);
          for(int u=0;u<5;u++) if(pf[sid].sq.s[u]) $fdisplay(event_fd,"S %0d %0d %0d %0d %0d",cycles,sid,u,pf[sid].sq.s_slot[u],pf[sid].sq.s_rdy[u]);
          if(pf[sid].sq.g) $fdisplay(event_fd,"G %0d %0d %0d",cycles,sid,pf[sid].sq.g_slot);
          if(pf[sid].sq.e) $fdisplay(event_fd,"E %0d %0d %h",cycles,sid,pf[sid].sq.e);
        end
      end
    end
  end
  for(genvar ch=0;ch<2*S;ch++) begin:g_channel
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
    otpu_hbm_port #(.CH_BASE(33'(ch)<<30),.PCB(2),.NS(2),.RD(128),
      .PORT_BIT(0),.TWO_RETURN(1),.RETURN_BRAM(1),.RETURN_URAM_MASK(4'hf),.AXI_FAST(1),.WD(64),.WQ(16)) u_port(
      .aclk(hclk),.uclk,.urst(sys_rst),.c_cmd_valid(cv[ch]),.c_cmd_ready(cr[ch]),.c_cmd_we(cwe[ch]),.c_cmd_addr(ca[ch]),
      .c_wdata_valid(wv[ch]),.c_wdata_ready(wr[ch]),.c_wdata_data(wd[ch]),.c_wdata_we(wm[ch]),
      .c_rdata_valid(rv[ch]),.c_rdata_data(rd[ch]),
      .m_awvalid(awvalid),.m_awready(awready),.m_awaddr(awaddr),.m_awid(awid),
      .m_awlen(),.m_awsize(),.m_awburst(),.m_wvalid(wvalid),.m_wready(wready),
      .m_wdata(wdata),.m_wstrb(wstrb),.m_wlast(wlast),.m_wid(),.m_wdata_parity(),
      .m_bvalid(bvalid),.m_bready(bready),.m_bid(bid),.m_bresp('0),
      .m_arvalid(arvalid),.m_arready(arready),.m_araddr(araddr),.m_arid(arid),
      .m_arlen(arlen),.m_arsize(arsize),.m_arburst(arburst),
      .m_rvalid(rvalid),.m_rready(rready),.m_rid(rid),.m_rdata(rdata),.m_rresp('0),.m_rlast(rlast),
      .st_rcmd(),.st_wcmd(),.st_rout(),.st_wout(),.st_dep(),.st_busy(hbusy[ch]),
      .st_err_cnt(),.st_err(herror[ch]),.st_perr(hperr[ch]),.st_rout_full());
    for(genvar ax=0;ax<4;ax++) begin:g_axi
      localparam int Q=512;
      int head=0,tail=0,ucycles=0;
      int due[Q];logic [32:0] address[Q];logic [5:0] ids[Q];
      logic half_=0;logic [31:0] random_=32'hfa13b275+ch*13+ax*71;
      logic wpending=0,whalf=0;
      logic [32:0] waddr_q;
      logic [5:0] wid_q;
      int bdelay=0;
      always @(posedge hclk) begin
        if(sys_rst) begin axi_read_bytes[ch][ax]=0;axi_write_bytes[ch][ax]=0;end
        else begin
          if(arvalid[ax] && arready[ax]) axi_read_bytes[ch][ax]+=64;
          if(wvalid[ax] && wready[ax]) axi_write_bytes[ch][ax]+=32;
        end
      end
      if(WRITE_WINDOW==1) begin:g_write_single
      always @(posedge hclk) if(!sys_rst && (wpending || bdelay || bvalid[ax])) max_write_pending[ch][ax]=1;
      assign awready[ax]=!sys_rst && !wpending && !bvalid[ax] && bdelay==0;
      assign wready[ax]=!sys_rst && wpending && bdelay==0 && (random_>>13)%100>=stall;
      always @(posedge hclk) begin
        int bi;
        if(sys_rst) begin wpending<=0;whalf<=0;bvalid[ax]<=0;bdelay<=0;end
        else begin
          if(awvalid[ax] && awready[ax]) begin wpending<=1;waddr_q<=awaddr[ax];wid_q<=awid[ax];end
          if(awvalid[ax] && awready[ax] && awaddr[ax][32:30]!=3'(ch)) $fatal(1,"AW channel ownership");
          if(wvalid[ax] && wready[ax]) begin
            if(wlast[ax]!=whalf) $fatal(1,"AXI WLAST");
            bi=byte_address(ch,waddr_q,whalf);
            g_memory[ch/2].write_word(bi,wdata[ax],wstrb[ax]);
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
      end else begin:g_write_pipeline
        localparam int WQ=WRITE_WINDOW,BQ=2*WRITE_WINDOW;
        int ah=0,at=0,bh=0,bt=0;
        logic[32:0] addresses[WQ];logic[5:0] identifiers[WQ],bids[BQ];
        int bdue[BQ];
        logic half_w=0;
        assign awready[ax]=!sys_rst && at-ah<WQ && (at-ah)+(bt-bh)<BQ;
        assign wready[ax]=!sys_rst && at!=ah && bt-bh<BQ && (random_>>13)%100>=stall;
        always @(posedge hclk) begin
          int bi;
          if(sys_rst) begin ah=0;at=0;bh=0;bt=0;half_w=0;bvalid[ax]<=0;end
          else begin
            if(awvalid[ax] && awready[ax]) begin
              if(awaddr[ax][32:30]!=3'(ch)) $fatal(1,"AW channel ownership");
              addresses[at%WQ]=awaddr[ax];identifiers[at%WQ]=awid[ax];at++;
            end
            if(wvalid[ax] && wready[ax]) begin
              if(wlast[ax]!=half_w) $fatal(1,"AXI WLAST pipeline");
              bi=byte_address(ch,addresses[ah%WQ],half_w);
              g_memory[ch/2].write_word(bi,wdata[ax],wstrb[ax]);
              if(half_w) begin bids[bt%BQ]=identifiers[ah%WQ];bdue[bt%BQ]=ucycles+lat;bt++;ah++;end
              half_w=!half_w;
            end
            if(!bvalid[ax] || bready[ax]) begin
              if(bvalid[ax]) bh++;
              bvalid[ax]<=0;
              if(bh!=bt && bdue[bh%BQ]<=ucycles) begin bvalid[ax]<=1;bid[ax]<=bids[bh%BQ];end
            end
            if(at-ah+bt-bh>max_write_pending[ch][ax]) max_write_pending[ch][ax]=at-ah+bt-bh;
          end
        end
      end
      assign arready[ax]=!sys_rst && tail-head<Q && random_%100>=stall;
      if(!OOO) begin:g_ordered
        assign ooo_bursts[ch][ax]=0;
      always @(posedge hclk) begin
        int m,off,pc,phys,bi;
        ucycles<=ucycles+1;
        random_<={random_[30:0],random_[31]^random_[21]^random_[1]^random_[0]};
        if(sys_rst) begin head=0;tail=0;half_=0;rvalid[ax]<=0;end
        else begin
          if(arvalid[ax] && arready[ax]) begin
            if(araddr[ax][32:30]!=3'(ch)) $fatal(1,"AR channel ownership");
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
              rdata[ax]<=g_memory[ch/2].read_word(bi);
              rid[ax]<=ids[head%Q];rlast[ax]<=half_;rvalid[ax]<=1;
            end
          end
        end
      end
      end else begin:g_ooo
        logic [Q-1:0] live;
        int current_=0;
        always @(posedge hclk) begin
          int pick_,index_,bi;
          ucycles<=ucycles+1;
          random_<={random_[30:0],random_[31]^random_[21]^random_[1]^random_[0]};
          if(sys_rst) begin
            head=0;tail=0;half_=0;live='0;rvalid[ax]<=0;ooo_bursts[ch][ax]=0;
          end else begin
            if(arvalid[ax] && arready[ax]) begin
              if(araddr[ax][32:30]!=3'(ch)) $fatal(1,"AR channel ownership");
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
                rdata[ax]<=g_memory[ch/2].read_word(bi);
                rid[ax]<=ids[pick_%Q];rlast[ax]<=half_;rvalid[ax]<=1;
              end
            end
          end
        end
      end
    end
  end
  initial begin
    int begin_,arg_;logic[31:0] status_,instructions_,rdlo_,rdhi_;
    longint total_rd;
    if(!$value$plusargs("dir=%s",dir)) $fatal(1,"dir required");
    rc=$value$plusargs("lat=%d",lat);rc=$value$plusargs("stall=%d",stall);
    rc=$value$plusargs("max_cycles=%d",max_cycles);
    rc=$value$plusargs("ncmd=%d",ncmd);
    rc=$value$plusargs("boot_addr=%d",boot_addr);
    trace_events=$test$plusargs("events");
    if(trace_events) event_fd=$fopen({dir,"/events.txt"},"w");
    if(!$value$plusargs("nb=%d",nb) || nb>DRAM_BYTES) $fatal(1,"DRAM capacity");
    repeat(5) @(negedge clk);sys_rst=0;
    repeat(100) @(negedge clk);
    if (!SPARSE) upload();
    lwrite(12'h010,32'(boot_addr));lwrite(12'h014,32'(ncmd));lwrite(12'h008,2);
    repeat(20) @(negedge clk);
    do lread(12'h00c,status_);while(status_&4);
    for(int a=0;a<8;a++) begin
      arg_=0;rc=$value$plusargs($sformatf("arg%0d=%%d",a),arg_);
      lwrite(12'h060+12'(a*4),32'(arg_));
    end
    initial_bytes=stream_bytes;initial_dma=dma_read_bytes;
    for(int c=0;c<2*S;c++) for(int a=0;a<4;a++) begin
      start_axi_read[c][a]=axi_read_bytes[c][a];start_axi_write[c][a]=axi_write_bytes[c][a];
    end
    begin_=cycles;counting=1;lwrite(12'h008,1);
    if($test$plusargs("reset_inflight")) begin
      wait(|hbusy);repeat(3) @(negedge clk);
      if (!(|hbusy)) $fatal(1,"reset did not occur during HBM activity");
      $display("RESET_INFLIGHT cycles=%0d busy=%h",cycles,hbusy);
      sys_rst=1;counting=0;repeat(20) @(negedge clk);sys_rst=0;
      repeat(100) @(negedge clk);upload_all=1;upload();upload_all=0;
      lwrite(12'h010,32'(boot_addr));lwrite(12'h014,32'(ncmd));lwrite(12'h008,2);
      repeat(20) @(negedge clk);
      do lread(12'h00c,status_);while(status_&4);
      initial_bytes=stream_bytes;initial_dma=dma_read_bytes;
      begin_=cycles;counting=1;lwrite(12'h008,1);
    end
    repeat(20) @(negedge clk);
    do begin
      lread(12'h00c,status_);
      if(status_&18) $fatal(1,"board status %h",status_);
    end while((status_&9)!=9);
    while(|hbusy) @(negedge clk);
    counting=0;
    lread(12'h020,instructions_);
    $display("KERNEL p2=%0d cycles=%0d instructions=%0d write_window=%0d",P2,cycles-begin_,instructions_,WRITE_WINDOW);
    repeat(20) @(negedge clk);
    lwrite(12'h050,1);lread(12'h140,rdlo_);lread(12'h144,rdhi_);
    total_rd=0;
    for(int sid=0;sid<S;sid++) begin
      for(int st=0;st<2;st++) begin
        if(stream_bytes[sid][st][2]!=stream_bytes[sid][st][3]) $fatal(1,"credit leak SID%0d stream%0d",sid,st);
        total_rd+=stream_bytes[sid][st][3];
        $display("BYTES sid=%0d stream=%0d b=%0d a=%0d cmd=%0d ret=%0d",sid,st,
          stream_bytes[sid][st][0]-initial_bytes[sid][st][0],stream_bytes[sid][st][1]-initial_bytes[sid][st][1],
          stream_bytes[sid][st][2]-initial_bytes[sid][st][2],stream_bytes[sid][st][3]-initial_bytes[sid][st][3]);
      end
      $display("PROFILE sid=%0d dma=%0d mxu=%0d quant=%0d vpu=%0d coll=%0d deny=%0d mac=%0d starve=%0d sync=%0d dma_bytes=%0d instructions=%0d",sid,unit_busy[sid][0],unit_busy[sid][1],unit_busy[sid][2],unit_busy[sid][3],unit_busy[sid][4],unit_deny[sid],mxu_mac[sid],mxu_starve[sid],coll_wait[sid],dma_read_bytes[sid]-initial_dma[sid],dut.u_board.q_icount[sid]);
    end
    for(int a=0;a<32;a++) $display("ACTIVITY mask=%0d cycles=%0d",a,activity[a]);
    for(int c=0;c<2*S;c++) for(int a=0;a<4;a++) begin
      $display("OOO ch=%0d ax=%0d bursts=%0d",c,a,ooo_bursts[c][a]);
      $display("AXITRAFFIC ch=%0d ax=%0d read=%0d write=%0d max_write_pending=%0d",c,a,
        axi_read_bytes[c][a]-start_axi_read[c][a],axi_write_bytes[c][a]-start_axi_write[c][a],max_write_pending[c][a]);
    end
    if({rdhi_,rdlo_}*64!=total_rd) $fatal(1,"DRAM_RD count mismatch");
    if(!SPARSE) download();
    @(negedge clk);dump=1;@(negedge clk);dump=0;repeat(4) @(negedge clk);
    if(trace_events) $fclose(event_fd);
    $display("PASS full S4 board P2=%0d",P2);$finish;
  end
endmodule
