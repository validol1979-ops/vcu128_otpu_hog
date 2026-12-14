// MXU boundary: real four-column array + finite FIFOs, registered ACT/TMEM.
// Two independent ordered ideal DRAM services, each up to 128 B/core cycle.
// This is intentionally not a board/native/HBM bandwidth model.
`timescale 1ns/1ps
module tb_mxu_native;
  import otpu_pkg::*;
  parameter bit P2 = 1;
  parameter int DEPTH = 256;
  parameter bit URAM = 0;
  localparam int D = 128, C = 4, L = 8, AB = 256, TW = 65536;
  logic clk = 0, rst = 1, start = 0, go = 0;
  always #2.5 clk = ~clk;
  logic uclk=0; always #2.222 uclk=~uclk;
  cmd_t cmd, commands[64];
  logic rdy, done, computing;
  logic [15:0] act_blk, act_blk2;
  logic [C-1:0] act_hi, act_ren;
  logic [7:0] act_grp;
  logic [C*D*8-1:0] act_data;
  logic [C*64-1:0] act_scale;
  logic [L-1:0] t_ren, t_wen;
  logic [L-1:0][31:0] t_raddr, t_rdata, t_waddr, t_wdata;
  logic t_gnt;
  logic [1:0] ar, br, ag, bg, av = 0, bv = 0;
  logic [1:0][31:0] aa, ba;
  logic [1:0][255:0] ad;
  logic [1:0][D*8-1:0] bd;
  logic [D*8-1:0] acts[C*AB];
  logic [63:0] scales[C*AB];
  logic [31:0] tm[TW];
  byte unsigned dram[1<<27];
  int cycles = 0, lat = 2, stall = 0, ncmd = 1, nb, fd, rc;
  int ac[2], bc[2], apop[2], bpop[2], writes = 0, dones = 0;
  int aq[2][$], bq[2][$], atime[2][$], btime[2][$];
  logic [31:0] rng = 32'h12345678;
  string dir;
  logic [63:0] trace_hash = 64'hc0decafe12345678;
  function automatic logic [63:0] mix(input logic [63:0] h, input logic [63:0] x);
    return {h[56:0],h[63:57]} ^ x ^ 64'h9e3779b97f4a7c15;
  endfunction
  // Hash all legacy boundary handshakes/addresses/data at every cycle, including
  // stalls and prefetch-before-go. Invalid payloads are excluded deliberately.
  always @(posedge clk) if (!rst) begin
    trace_hash = mix(trace_hash,64'({rdy,done,computing,act_ren,act_hi,act_grp,act_blk,act_blk2}));
    for (int s = 0; s < 2; s++) begin
      trace_hash = mix(trace_hash,64'({ar[s],br[s]}));
      if (ar[s]) trace_hash = mix(trace_hash,64'(aa[s]));
      if (br[s]) trace_hash = mix(trace_hash,64'(ba[s]));
    end
    trace_hash = mix(trace_hash,64'({t_ren,t_wen,t_gnt}));
    for (int l = 0; l < L; l++) begin
      if (t_ren[l]) trace_hash = mix(trace_hash,64'(t_raddr[l]));
      if (t_wen[l]) trace_hash = mix(trace_hash,{t_waddr[l],t_wdata[l]});
    end
  end
  otpu_mxu #(.D(D), .MCOLS(C), .ROWS(C), .DEPTH(DEPTH), .LANES(L), .P2(P2), .FIFO_URAM(URAM)) dut (
    .clk, .rst, .start, .go, .cmd, .rdy, .done, .computing,
    .pf_level(), .pf_starve(), .pf_block(), .pf_u(), .pf_uv(),
    .act_blk, .act_blk2, .act_hi, .act_grp, .act_ren, .act_data, .act_scale,
    .a_req(ar[0]), .a_addr(aa[0]), .a_gnt(ag[0]), .a_rvalid(av[0]), .a_rdata(ad[0]),
    .b_req(br[0]), .b_addr(ba[0]), .b_gnt(bg[0]), .b_rvalid(bv[0]), .b_rdata(bd[0]),
    .a2_req(ar[1]), .a2_addr(aa[1]), .a2_gnt(ag[1]), .a2_rvalid(av[1]), .a2_rdata(ad[1]),
    .b2_req(br[1]), .b2_addr(ba[1]), .b2_gnt(bg[1]), .b2_rvalid(bv[1]), .b2_rdata(bd[1]),
    .t_ren, .t_raddr, .t_rdata, .t_wen, .t_waddr, .t_wdata, .t_gnt);
  assign t_gnt = !rst && ((rng >> 11) % 100 >= stall);
  always @(posedge clk) begin
    logic [L-1:0] banks;
    cycles <= cycles + 1;
    rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
    if (cycles > 5000000) $fatal(1, "timeout");
    if (!rst) begin
      if (dut.p2_mode && act_ren[3:2] != 0) $fatal(1, "P2 reads ACT2/3");
      for (int j = 0; j < C; j++) if (act_ren[j]) begin
        int block_;
        block_ = act_hi[j] ? int'(act_blk2) : int'(act_blk);
        if (block_ >= AB || act_grp != 0) $fatal(1, "ACT address");
        act_data[j*D*8 +: D*8] <= acts[j*AB + block_];
        act_scale[j*64 +: 64] <= scales[j*AB + block_];
      end
      if (t_gnt) begin
        banks = '0;
        for (int l = 0; l < L; l++) begin
          if (t_ren[l]) begin
            if (t_raddr[l] >= TW) $fatal(1, "TMEM read range");
            t_rdata[l] <= tm[t_raddr[l]];
          end
          if (t_wen[l]) begin
            if (t_waddr[l] >= TW || banks[t_waddr[l]%L]) $fatal(1, "TMEM write range/bank");
            banks[t_waddr[l]%L] = 1;
            tm[t_waddr[l]] <= t_wdata[l]; writes++;
          end
        end
      end
      if (done) dones++;
    end
  end
  logic [1:0][1:0] nc,nr,nwe,nwv,nwr,nrv;
  logic [1:0][1:0][24:0] na;
  logic [1:0][1:0][511:0] nwd,nrd;
  logic [1:0][1:0][63:0] nwm;
  logic [1:0][15:0] nwdone;
  logic [1:0] idle,ne;
  logic [1:0][63:0] bbytes,abytes,cmdbytes,retbytes;
  otpu_native_dram #(.RD(P2 ? 256 : 128)) u_native0(
    .clk,.rst,.a_flush(1'b0),.a_rdy_x(ag[0]),.a_req_x(ar[0]),.a_we_x(1'b0),.a_addr_x(aa[0]),
    .a_wdata_x('0),.a_be_x('0),.a_rvalid(av[0]),.a_rdata(ad[0]),
    .sw_rdy(),.sw_req(1'b0),.sw_addr('0),.sw_wdata('0),.sw_be('0),
    .b_rdy(bg[0]),.b_req(br[0]),.b_tag(1'b1),.b_we(1'b0),.b_wmask('0),.b_wdata('0),.b_addr(ba[0]),
    .b_par(^ba[0][31:5]),.b_rvalid(bv[0]),.b_rtag(),.b_rdata(bd[0]),.wr_idle(),.rd_idle(idle[0]),
    .st_b_read_bytes(),.st_a_read_bytes(abytes[0]),.st_native_read_bytes(cmdbytes[0]),.st_native_return_bytes(retbytes[0]),
    .n_cvalid(nc[0]),.n_cready(nr[0]),.n_cwe(nwe[0]),.n_caddr(na[0]),
    .n_wvalid(nwv[0]),.n_wready(nwr[0]),.n_wdata(nwd[0]),.n_wmask(nwm[0]),
    .n_rvalid(nrv[0]),.n_rdata(nrd[0]),.n_wdone(nwdone));
  if(P2) begin:g_secondary
    otpu_native_dram_p2 #(.RD(256)) u_native1(
      .clk,.rst,.a_flush(1'b0),.write_idle(1'b1),
      .a_req(ar[1]),.a_addr(aa[1]),.a_rdy(ag[1]),.a_rvalid(av[1]),.a_rdata(ad[1]),
      .b_req(br[1]),.b_addr(ba[1]),.b_rdy(bg[1]),.b_rvalid(bv[1]),.b_rdata(bd[1]),.rd_idle(idle[1]),
      .st_b_read_bytes(bbytes[1]),.st_a_read_bytes(abytes[1]),.st_native_read_bytes(cmdbytes[1]),.st_native_return_bytes(retbytes[1]),
      .n_cvalid(nc[1]),.n_cready(nr[1]),.n_caddr(na[1]),.n_rvalid(nrv[1]),.n_rdata(nrd[1]));
  end else begin
    assign ag[1]=0;assign bg[1]=0;assign av[1]=0;assign bv[1]=0;assign ad[1]='0;assign bd[1]='0;
    assign nc[1]='0;assign na[1]='0;assign idle[1]=1;assign abytes[1]='0;assign cmdbytes[1]='0;assign retbytes[1]='0;
  end
  for(genvar ch=0;ch<2;ch++) begin:g_channel
    logic [3:0] arvalid,arready,rvalid,rready,rlast;
    logic [3:0][32:0] araddr;
    logic [3:0][5:0] arid,rid;
    logic [3:0][255:0] rdata;
    logic [3:0][3:0] arlen;
    logic [3:0][2:0] arsize;
    logic [3:0][1:0] arburst;
    tb_memch_hbm_p2 #(.WIDE(P2),.PAYLOAD_BRAM(P2),.HBM_URAM_MASK(URAM ? 15 : 0),.RD(P2 ? 128 : 32)) u_path(
      .clk,.rst,.uclk,.urst(rst),.xclk(clk),.xrst(rst),
      .n_cvalid(nc[0][ch]),.n_cready(nr[0][ch]),.n_cwe(nwe[0][ch]),.n_caddr(na[0][ch]),
      .n_wvalid(nwv[0][ch]),.n_wready(nwr[0][ch]),.n_wdata(nwd[0][ch]),.n_wmask(nwm[0][ch]),
      .n_rvalid(nrv[0][ch]),.n_rdata(nrd[0][ch]),.n_wdone(nwdone[ch]),.n_err(ne[ch]),
      .n2_cvalid(nc[1][ch]),.n2_cready(nr[1][ch]),.n2_caddr(na[1][ch]),.n2_rvalid(nrv[1][ch]),.n2_rdata(nrd[1][ch]),
      .x_awvalid(1'b0),.x_awid('0),.x_awaddr('0),.x_awlen('0),.x_awsize(3'd4),.x_awburst(2'b01),
      .x_wvalid(1'b0),.x_wdata('0),.x_wstrb('0),.x_wlast(1'b0),.x_bready(1'b1),
      .x_arvalid(1'b0),.x_arid('0),.x_araddr('0),.x_arlen('0),.x_arsize(3'd4),.x_arburst(2'b01),.x_rready(1'b1),
      .m_awready(4'b1111),.m_wready(4'b1111),.m_bvalid('0),.m_bid('0),.m_bresp('0),
      .m_arvalid(arvalid),.m_arready(arready),.m_araddr(araddr),.m_arid(arid),.m_arlen(arlen),.m_arsize(arsize),.m_arburst(arburst),
      .m_rvalid(rvalid),.m_rready(rready),.m_rid(rid),.m_rdata(rdata),.m_rresp('0),.m_rlast(rlast));
    for(genvar ax=0;ax<4;ax++) begin:g_axi
      localparam int Q=512;
      int head=0,tail=0,ucycles=0;
      int due[Q];logic [32:0] address[Q];logic [5:0] ids[Q];
      logic half_=0;logic [31:0] random_=32'hfa13b275+ch*13+ax*71;
      assign arready[ax]=!rst && tail-head<Q && random_%100>=stall;
      always @(posedge uclk) begin
        int m,off,pc,phys,bi;
        ucycles<=ucycles+1;
        random_<={random_[30:0],random_[31]^random_[21]^random_[1]^random_[0]};
        if(rst) begin head=0;tail=0;half_=0;rvalid[ax]<=0;end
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
              off=int'(address[head%Q][27:6]);pc=int'(address[head%Q][29:28]);
              m=(off<<2)|(pc^(off&3));phys=(ch^(^25'(m)));
              bi=m*128+phys*64+int'(half_)*32;
              if(bi+32>(1<<27)) $fatal(1,"HBM model address");
              for(int b=0;b<32;b++) rdata[ax][b*8+:8]<=dram[bi+b];
              rid[ax]<=ids[head%Q];rlast[ax]<=half_;rvalid[ax]<=1;
            end
          end
        end
      end
    end
  end
  always @(posedge clk) if(!rst) begin
    if(|ne) $fatal(1,"mem_ch error");
    for(int s=0;s<2;s++) begin
      if(ar[s]) ac[s]++;
      if(br[s]) bc[s]++;
      if(av[s]) apop[s]++;
      if(bv[s]) bpop[s]++;
    end
  end
  initial begin
    if (!$value$plusargs("dir=%s", dir)) $fatal(1, "dir required");
    rc = $value$plusargs("lat=%d", lat); rc = $value$plusargs("stall=%d", stall);
    rc = $value$plusargs("ncmd=%d", ncmd); rc = $value$plusargs("nb=%d", nb);
    if (nb > (1<<27)) $fatal(1, "DRAM capacity");
    fd = $fopen({dir,"/dram.bin"}, "rb"); rc = $fread(dram,fd,0,nb); $fclose(fd);
    if (rc != nb) $fatal(1, "short DRAM");
    $readmemh({dir,"/act.hex"}, acts); $readmemh({dir,"/scale.hex"}, scales);
    $readmemh({dir,"/tmem.hex"}, tm); $readmemh({dir,"/cmd.hex"}, commands, 0, ncmd-1);
    repeat (5) @(negedge clk);
    rst = 0;
    for (int c = 0; c < ncmd; c++) begin
      int begin_, wbegin;
      while (!rdy) @(negedge clk);
      begin_ = cycles; wbegin = writes;
      cmd = commands[c]; start = 1;
      @(negedge clk); start = 0;
      // Exercise prefetch before release; no output is allowed before go.
      repeat (7) begin
        @(negedge clk);
        if (writes != wbegin) $fatal(1, "write before go");
      end
      go = 1; @(negedge clk); go = 0;
      while (!done) @(negedge clk);
      $display("RESULT cmd=%0d cycles=%0d a0=%0d b0=%0d a1=%0d b1=%0d writes=%0d mode=%0d",
                c, cycles-begin_, ac[0], bc[0], ac[1], bc[1], writes, dut.p2_mode);
      @(negedge clk);
    end
    repeat (1000) @(negedge clk);
    if(!(&idle) || cmdbytes != retbytes) $fatal(1,"native drain/credit leak");
    $display("FRONT a0=%0d a1=%0d cmd0=%0d cmd1=%0d ret0=%0d ret1=%0d",abytes[0],abytes[1],cmdbytes[0],cmdbytes[1],retbytes[0],retbytes[1]);
    if (dones != ncmd || ac[0] != apop[0] || ac[1] != apop[1] ||
        bc[0] != bpop[0] || bc[1] != bpop[1]) $fatal(1, "completion/read leak");
    fd = $fopen({dir,"/got.hex"}, "w");
    for (int t = 0; t < TW; t++) $fdisplay(fd,"%08x",tm[t]);
    $fclose(fd);
    $display("TRACE hash=%016h cycles=%0d",trace_hash,cycles);
    $display("PASS P2=%0d commands=%0d writes=%0d",P2,ncmd,writes);
    $finish;
  end
endmodule
