`ifdef VERILATOR
  `ifndef OTPU_VIVADO_MODELS
    `define OTPU_PORTABLE_SIM
  `endif
`endif
// Один канал памяти openTPU на HBM2 (VCU128): сторона контроллера otpu_mem_ch (два native-порта
// LiteDRAM, c_*) -> 2 x NS AXI3-мастеров к портам Xilinx HBM IP (PG276). Всё в домене uclk
// (225 МГц). Описание, функция адресов и ограничения: README.md рядом.
//
// Native-порт p (= бит 7 номера beat, его выбирает otpu_mem_ch) обслуживают NS независимых
// AXI-портов («подпорты» k = 0..NS-1, AXI-порт a = p + 2k): beat идёт в подпорт по старшим битам
// номера своего псевдоканала (otpu_hbm_amap), так что подпорт k обращается только к псевдоканалам
// своей четверти (NS = 2) канала -- на плате это псевдоканалы мини-коммутатора его AXI-порта.
// Поток соседних beat одного native-порта (серия 128 beat) делится между NS AXI-портами: native-
// порт принимает beat каждый такт uclk (64 байта), AXI-порт -- 32 байта за такт. Одинаковые beat
// всегда в одном подпорте, поэтому порядок по beat держит подпорт, как прежде порт; данные чтения
// native-порта собираются из подпортов в порядке его команд (FIFO номеров подпортов).
// Beat (64 байта) = пакет из двух 256-битных слов: AxLEN = 1, AxSIZE = 5, INCR.
//
// Конвейер команд подпорта: A (приём команды; сравнение её beat со всеми невыполненными
// операциями подпорта -- CAM, результат в вектор зависимостей) -> H (голова: выдаёт AR или AW,
// когда её вектор пуст) -> FIFO AR/AW (выходы из регистров) -> HBM. Каналы чтения и записи HBM
// между собой не упорядочены, поэтому порядок по beat держится здесь:
//   - запись невыполнена до своего B (слот записи = AWID, освобождается по B);
//   - чтение невыполнено до своего последнего R (слот чтения = ARID);
//   - любая команда ждёт невыполненную запись того же beat (RAW, WAW), запись ждёт и невыполненное
//     чтение того же beat (WAR); чтение после чтения не ждёт.
// Команда в A сравнивается с таблицами в такте приёма, а с командой, которую H выдаёт в том же
// такте (её ещё нет в таблицах), -- отдельным компаратором; бит зависимости гаснет, когда
// операция завершается. Так проверка на голове -- регистр (h_ok), без CAM на пути c_cmd_ready.
//
// Запись: otpu_mem_ch кладёт данные записи в свою FIFO порта в такте, когда команда входит в
// очередь команд порта, поэтому к моменту, когда команда записи стоит на c_cmd, её данные уже на
// голове c_wdata (данные идут в порядке команд записи). Команда записи принимается только вместе
// с данными (c_wdata_ready = приём команды записи); данные ждут в FIFO WQ подпорта и уходят на W
// после своего AW (W никогда не опережает AW, по 2 слова, WLAST на втором). c_wdata_we -> WSTRB.
//
// Чтение: каждому AR при выдаче резервируется слот кольцевого буфера подпорта (ARID = слот),
// поэтому после выхода FIFO из сброса R принимается в любом порядке ID и с чередованием пакетов разных
// ID. Данные уходят в otpu_mem_ch в порядке команд native-порта (голова кольца подпорта, который
// назван на голове FIFO номеров, когда оба слова пришли), без обратного давления; два native-порта
// делят одну шину c_rdata_data: арбитр (по очереди при конфликте) выдаёт не больше одного beat за
// такт, valid ровно одного порта.
//
// Ошибки: RRESP/BRESP != OKAY -- счётчик st_err_cnt (насыщающийся) и флаг st_err; нарушение
// протокола HBM (R/B с неизвестным ID, неверный RLAST) -- флаг st_perr. Оба держатся до urst.
// Сброс urst синхронный.
module otpu_hbm_port #(
  parameter logic [32:0] CH_BASE = 33'h0, // байтовый адрес канала в HBM (кратен размеру канала)
  parameter int  PCB = 3,                 // log2 псевдоканалов в канале: 3 -- 8 (2 GiB), 2 -- 4 (1 GiB)
  parameter int  PC_GRAN = 0,             // log2 соседних beat подряд в одном псевдоканале
  parameter bit  PC_XOR  = 1'b1,          // номер псевдоканала XOR со следующими тремя битами
  parameter int  NS = 1,                  // AXI-портов на native-порт: 1, 2, 4
  parameter int  RD = 32,                 // слоты чтения на AXI-порт (ARID, буфер), 2^k, 4..256; до4 упорядоченных запросов на RID
  parameter int  WD = 32,                 // слоты записи на AXI-порт (AWID), 2^k, 4..64
  parameter int  WQ = 8,                  // FIFO данных записи на AXI-порт, beats
  parameter int  AQ = 4,                  // FIFO AR и AW на AXI-порт
  parameter int PORT_BIT = 7,              // beat ownership, same as mem_ch (P2 uses0)
  parameter bit TWO_RETURN = 1'b0,        // независимый 512-bit return каждого native-порта
  parameter bit RETURN_BRAM = 1'b0,       // registered r_lo/r_hi в block RAM
  parameter logic [2*NS-1:0] RETURN_URAM_MASK = '0, // synchronous per-AXI payload only
  // AXI_FAST = 1: AXI-сторона (m_*) в своём такте aclk (450 МГц), остальное -- в uclk (225).
  // AR/AW/W -- асинхронные FIFO uclk -> aclk с регистровым выходом; R пишется прямо в слот
  // (ARID) двухтактовой RAM: слово с RLAST = 0 -- младшая половина, RLAST = 1 -- старшая
  // (AxLEN = 1), в uclk уходит только номер готового слота; B -- асинхронная FIFO aclk -> uclk.
  // Зависимости по beat, кольца слотов и выдача в otpu_mem_ch -- в uclk без изменений.
  parameter bit AXI_FAST = 1'b0,
  parameter bit LOCAL_AXI_RESET = 1'b0,
  // LANES = 1: каждый AXI-порт -- своя линия c_* (NL = NA): beat идёт в линию своего псевдоканала
  // (lane_of: номер псевдоканала, при PCB = 2 и NA = 4 -- AXI-порт a с его локальным псевдоканалом
  // a мини-коммутатора), данные чтения -- в порядке команд линии, линии независимы (до NA beat за
  // такт uclk). Порядок между линиями держит otpu_mem_ch (та же функция lane_of).
  // LANES = 0: два native-порта, как прежде (NL = 2).
  parameter bit LANES = 1'b0,
  parameter bit WQ_SKID = 1'b0,         // Registered output of the fast write-data FIFO
  parameter bit W_OUTPUT_FIFO = 1'b0,   // Two AXI W words with independently read payload banks
  localparam int NA = 2 * NS,             // AXI-портов: a = p + 2k (native-порт p, подпорт k)
  localparam int NL = LANES ? NA : 2      // линий c_*
) (
  input  logic              uclk,
  input  logic              urst,
  input  logic              aclk,         // такт AXI при AXI_FAST (иначе не используется)
  // сторона контроллера otpu_mem_ch (native-порты LiteDRAM)
  input  logic [NL-1:0]        c_cmd_valid,
  output logic [NL-1:0]        c_cmd_ready,
  input  logic [NL-1:0]        c_cmd_we,
  input  logic [NL-1:0][24:0]  c_cmd_addr,
  input  logic [NL-1:0]        c_wdata_valid,
  output logic [NL-1:0]        c_wdata_ready,
  input  logic [NL-1:0][511:0] c_wdata_data,
  input  logic [NL-1:0][63:0]  c_wdata_we,
  output logic [NL-1:0]        c_rdata_valid,
  output logic [NL-1:0][511:0] c_rdata_data,  // LANES = 0 без TWO_RETURN: одна шина, [1] = [0]
  // NA AXI3-мастеров к портам HBM IP
  output logic [NA-1:0]        m_awvalid,
  input  logic [NA-1:0]        m_awready,
  output logic [NA-1:0][32:0]  m_awaddr,
  output logic [NA-1:0][5:0]   m_awid,
  output logic [NA-1:0][3:0]   m_awlen,
  output logic [NA-1:0][2:0]   m_awsize,
  output logic [NA-1:0][1:0]   m_awburst,
  output logic [NA-1:0]        m_wvalid,
  input  logic [NA-1:0]        m_wready,
  output logic [NA-1:0][255:0] m_wdata,
  output logic [NA-1:0][31:0]  m_wstrb,
  output logic [NA-1:0]        m_wlast,
  output logic [NA-1:0][5:0]   m_wid,           // AXI3 WID (= AWID); у HBM IP вывода нет
  output logic [NA-1:0][31:0]  m_wdata_parity,  // XOR битов байта (если в IP включена чётность)
  input  logic [NA-1:0]        m_bvalid,
  output logic [NA-1:0]        m_bready,
  input  logic [NA-1:0][5:0]   m_bid,
  input  logic [NA-1:0][1:0]   m_bresp,
  output logic [NA-1:0]        m_arvalid,
  input  logic [NA-1:0]        m_arready,
  output logic [NA-1:0][32:0]  m_araddr,
  output logic [NA-1:0][5:0]   m_arid,
  output logic [NA-1:0][3:0]   m_arlen,
  output logic [NA-1:0][2:0]   m_arsize,
  output logic [NA-1:0][1:0]   m_arburst,
  input  logic [NA-1:0]        m_rvalid,
  output logic [NA-1:0]        m_rready,
  input  logic [NA-1:0][5:0]   m_rid,
  input  logic [NA-1:0][255:0] m_rdata,
  input  logic [NA-1:0][1:0]   m_rresp,
  input  logic [NA-1:0]        m_rlast,
  // состояние (регистр платформы), по AXI-портам
  output logic [NA-1:0][31:0]  st_rcmd,         // команды чтения, принятые от otpu_mem_ch
  output logic [NA-1:0][31:0]  st_wcmd,         // команды записи
  output logic [NA-1:0][6:0]   st_rout,         // чтения в HBM (AR выдан, последний R не пришёл)
  output logic [NA-1:0][15:0]  st_rout_full,    // полный read count; st_rout насыщается при RD>64
  output logic [NA-1:0][6:0]   st_wout,         // записи в HBM (AW выдан, B не пришёл)
  output logic [NA-1:0][31:0]  st_dep,          // такты, которые голова ждала зависимость по beat
  output logic [NA-1:0]        st_busy,         // в порту есть команда или операция
  output logic [15:0]          st_err_cnt,      // ответы RRESP/BRESP != OKAY (насыщается)
  output logic                 st_err,          // был ответ != OKAY
  output logic                 st_perr          // HBM нарушил протокол (ID, RLAST)
);
  // untyped: Vivado 2024.2 rejects a string-typed parameter in an attribute (Synth 8-281)
  localparam RETURN_STYLE = RETURN_BRAM ? "block" : "distributed";
  localparam int RSW = $clog2(RD);
  localparam int WSW = $clog2(WD);
  localparam int KW  = (NS > 1) ? $clog2(NS) : 1;   // номер подпорта (при NS = 1 -- всегда 0)
  localparam int TQ  = 2 * NS * RD;         // FIFO номеров подпортов чтения native-порта
  localparam int QW  = 33 + 6;              // AR/AW: {адрес, ID}
  localparam int DW  = 64 + 512;            // данные записи: {WSTRB, WDATA}
  localparam int G   = PC_GRAN;
  initial begin
    if (RD != (1 << RSW) || RD < 4 || RD > 256) $fatal(1, "otpu_hbm_port: RD = 2^k, 4..256");
    if (WD != (1 << WSW) || WD < 4 || WD > 64) $fatal(1, "otpu_hbm_port: WD = 2^k, 4..64");
    if (NS != 1 && NS != 2 && NS != 4) $fatal(1, "otpu_hbm_port: NS = 1, 2, 4");
    if (PCB != 2 && PCB != 3) $fatal(1, "otpu_hbm_port: PCB = 2, 3");
    if (NS > (1 << PCB)) $fatal(1, "otpu_hbm_port: NS больше числа псевдоканалов");
    if (LANES && NA > (1 << PCB)) $fatal(1, "otpu_hbm_port: LANES: AXI-портов больше псевдоканалов");
    if ((CH_BASE & ((33'd1 << (28 + PCB)) - 33'd1)) != '0)
      $fatal(1, "otpu_hbm_port: CH_BASE не кратен размеру канала");
    if (PC_GRAN < 0 || PC_GRAN + (PC_XOR ? 2 * PCB : PCB) > 22 + PCB)
      $fatal(1, "otpu_hbm_port: PC_GRAN");
  end
  // AXI_FAST с URAM (RETURN_URAM_MASK): у URAM один такт, поэтому RAM слотов и пишется, и
  // читается в aclk, а qd (uclk) берёт её выходной регистр. Это требует, чтобы aclk = 2 x uclk
  // с одного MMCM (фронты совпадают, путь aclk -> uclk 2,22 нс анализируется как синхронный);
  // при несвязанных тактах URAM не использовать.

  // ---------------------------------------------------------------- такт и сброс AXI-стороны
  // xclk -- такт всего, что работает с m_*: aclk при AXI_FAST, иначе uclk (постоянный алиас,
  // не мультиплексор). xrst -- urst, пересинхронизированный в aclk (urst держится много тактов).
  logic xclk, xrst;
  if (AXI_FAST) begin : g_xclk
    (* ASYNC_REG = "TRUE" *) logic [2:0] xrst_s = '1;
    always_ff @(posedge aclk) xrst_s <= {xrst_s[1:0], urst};
    assign xclk = aclk;
    assign xrst = xrst_s[2];
  end else begin : g_uclk
    assign xclk = uclk;
    assign xrst = urst;
  end
  localparam int AFQ = (AQ < 8) ? 8 : AQ;   // AR/AW через границу: запас на задержку синхронизации
  localparam int WFQ = (WQ < 8) ? 8 : WQ;

  // подпорт beat: старшие биты номера псевдоканала в канале (как в otpu_hbm_amap)
  function automatic logic [KW-1:0] sub_of(input logic [24:0] b);
    logic [PCB-1:0] pc;
    pc = b[G +: PCB] ^ (PC_XOR ? b[G + PCB +: PCB] : PCB'(0));
    return (NS == 1) ? '0 : KW'(pc >> (PCB - KW));
  endfunction

  // LANES: линия beat -- старшие биты номера его псевдоканала (как otpu_hbm_amap)
  function automatic logic [$clog2(NA)-1:0] lane_of(input logic [24:0] b);
    logic [PCB-1:0] pc;
    pc = b[G +: PCB] ^ (PC_XOR ? b[G + PCB +: PCB] : PCB'(0));
    return $clog2(NA)'(pc >> (PCB - $clog2(NA)));
  endfunction

  // ================================================================ native-порты: выбор подпорта
  logic [1:0][KW-1:0] sel;                  // подпорт команды на c_cmd
  logic [NA-1:0]      e_rdy;                // подпорт готов принять команду своего native-порта
  logic [1:0]         tq_wr, tq_rv;         // FIFO номеров подпортов чтения: место, непуста
  logic [1:0][KW-1:0] tq_rd;                // подпорт следующего beat чтения native-порта
  logic [NA-1:0]      hr;                   // голова кольца чтения подпорта готова (оба слова)
  logic [NA-1:0]      pk;                   // её beat уходит в otpu_mem_ch в этом такте
  logic [NA-1:0][511:0] q;                  // beat, прочитанный из буфера подпорта при выдаче
  logic [1:0]         hn, pkn;              // native-порт: голова готова / выдаёт beat
  logic [NA-1:0]      e_br, e_prot;         // ошибки этого такта: BRESP, протокол
  logic [NA-1:0][1:0] e_rr;                 // слов R с RRESP != OKAY в этом такте (0..2)
  logic [1:0]         ck_wnd;               // (симуляция) команда записи без данных

  if (LANES) begin : g_nl
    // линия = AXI-порт: свой приём команды, без FIFO номеров подпортов
    for (genvar a = 0; a < NA; a++) begin : g_l
      assign c_cmd_ready[a]   = e_rdy[a];
      assign c_wdata_ready[a] = c_cmd_valid[a] && c_cmd_ready[a] && c_cmd_we[a];
    end
    assign sel = '0; assign tq_wr = '1; assign tq_rv = '1; assign tq_rd = '0; assign hn = '0;
    assign ck_wnd = '0;
  end else begin : g_nn
  for (genvar p = 0; p < 2; p++) begin : g_n
    logic rdy_s;
    assign sel[p] = sub_of(c_cmd_addr[p]);
    always_comb begin
      rdy_s = 1'b0;
      for (int k = 0; k < NS; k++) if (sel[p] == KW'(k)) rdy_s = e_rdy[p + 2 * k];
    end
    // чтение принимается, только если есть место для номера его подпорта
    assign c_cmd_ready[p]   = rdy_s && (c_cmd_we[p] || tq_wr[p]);
    assign c_wdata_ready[p] = c_cmd_valid[p] && c_cmd_ready[p] && c_cmd_we[p];
    assign ck_wnd[p] = c_cmd_valid[p] && c_cmd_we[p] && !c_wdata_valid[p];
    if (NS > 1) begin : g_tq
      otpu_hbm_fifo #(.W(KW), .DEPTH(TQ)) u_tq (.clk(uclk), .rst(urst),
        .wvalid(c_cmd_valid[p] && c_cmd_ready[p] && !c_cmd_we[p]), .wready(tq_wr[p]),
        .wdata(sel[p]), .rvalid(tq_rv[p]), .rready(pkn[p]), .rdata(tq_rd[p]));
    end else begin : g_ntq
      assign tq_wr[p] = 1'b1;
      assign tq_rv[p] = 1'b1;
      assign tq_rd[p] = '0;
    end
    always_comb begin
      hn[p] = 1'b0;
      for (int k = 0; k < NS; k++) if (tq_rd[p] == KW'(k)) hn[p] = tq_rv[p] && hr[p + 2 * k];
    end
  end
  end

  // ================================================================ AXI-порты (подпорты)
  for (genvar a = 0; a < NA; a++) begin : g_p
    // The adapter reset is synchronized to aclk. Distribute it to a register at each AXI port.
    logic port_rst;
    if (AXI_FAST && LOCAL_AXI_RESET) begin : g_local_reset
      (* DONT_TOUCH = "TRUE" *) logic reset_q = 1'b1;
      always_ff @(posedge aclk) reset_q <= xrst;
      assign port_rst = reset_q;
    end else begin : g_shared_reset
      assign port_rst = xrst;
    end
    localparam int p = a % 2;               // native-порт
    localparam int k = a / 2;               // подпорт
    localparam int ci = LANES ? a : p;      // линия c_* этого порта
    // ---------------------------------------------------------------- таблицы операций
    logic [RD-1:0]        r_pend;           // чтение в HBM (для CAM)
    logic [RD-1:0]        r_done;           // оба слова в буфере, ждёт выдачи
    logic [RD-1:0]        r_half;           // принято первое слово
    logic [RD-1:0][24:0]  r_beat;
    logic [RSW-1:0]       r_wp, r_rp;       // кольцо слотов чтения: выдача AR, выдача данных
    logic [RSW:0]         r_cnt;            // занятые слоты
    logic [RD-1:0]        r_fr;             // чтение завершилось в прошлом такте (onehot)
    logic [WD-1:0]        w_v;              // запись в HBM (до B)
    logic [WD-1:0][24:0]  w_beat;
    logic [WSW-1:0]       w_wp;
    logic [WD-1:0]        w_fr;             // B пришёл в прошлом такте (onehot)
    logic                 rs_ok, ws_ok;     // свободен следующий слот чтения / записи

    // ---------------------------------------------------------------- A и H
    logic                 a_v, a_we, h_v, h_we, h_ok;
    logic [24:0]          a_beat, h_beat;
    logic [RD-1:0]        a_rdep, h_rdep, c_rm;
    logic [WD-1:0]        a_wdep, h_wdep, c_wm;
    logic                 h_go, a_mv, c_acc, al_r, al_w, eq_c, eq_a;
    logic [RD-1:0]        al_rv, a_rdep_n;
    logic [WD-1:0]        al_wv, a_wdep_n;
    logic                 ar_wr, aw_wr, wq_wr;   // место в FIFO AR, AW, WQ (регистры)
    logic [32:0]          h_addr;

    assign h_go  = h_v && h_ok && (h_we ? (aw_wr && ws_ok) : (ar_wr && rs_ok));
    assign a_mv  = a_v && (!h_v || h_go);
    assign e_rdy[a] = !urst && (!a_v || a_mv) &&
                      (!c_cmd_we[ci] || (c_wdata_valid[ci] && wq_wr));
    assign c_acc = c_cmd_valid[ci] && c_cmd_ready[ci] && (LANES || sel[p] == KW'(k));
    assign al_r  = h_go && !h_we;
    assign al_w  = h_go && h_we;
    assign al_rv = RD'(al_r) << r_wp;
    assign al_wv = WD'(al_w) << w_wp;
    assign eq_c  = h_beat == c_cmd_addr[ci];
    assign eq_a  = h_beat == a_beat;

    // CAM: невыполненные операции подпорта с beat принимаемой команды
    always_comb begin
      for (int e = 0; e < RD; e++) c_rm[e] = r_pend[e] && r_beat[e] == c_cmd_addr[ci];
      for (int e = 0; e < WD; e++) c_wm[e] = w_v[e] && w_beat[e] == c_cmd_addr[ci];
    end
    // вектор зависимостей A в следующем такте (если A не принимает новую команду): завершённые
    // гаснут, выданная сейчас головой операция того же beat добавляется
    assign a_rdep_n = (a_rdep & ~r_fr) | ((eq_a && a_we) ? al_rv : '0);
    assign a_wdep_n = (a_wdep & ~w_fr) | (eq_a ? al_wv : '0);

    always_ff @(posedge uclk) begin
      if (urst) a_v <= 1'b0;
      else if (c_acc) a_v <= 1'b1;
      else if (a_mv) a_v <= 1'b0;
      if (c_acc) begin
        a_we   <= c_cmd_we[ci];
        a_beat <= c_cmd_addr[ci];
        a_rdep <= c_cmd_we[ci] ? ((c_rm & ~r_fr) | (eq_c ? al_rv : '0)) : '0;
        a_wdep <= (c_wm & ~w_fr) | (eq_c ? al_wv : '0);
      end else begin
        a_rdep <= a_rdep_n;
        a_wdep <= a_wdep_n;
      end

      if (urst) h_v <= 1'b0;
      else if (a_mv) h_v <= 1'b1;
      else if (h_go) h_v <= 1'b0;
      if (a_mv) begin
        h_we   <= a_we;
        h_beat <= a_beat;
        h_rdep <= a_rdep_n;
        h_wdep <= a_wdep_n;
        h_ok   <= !(|(a_rdep & ~r_fr)) && !(|(a_wdep & ~w_fr)) &&
                  !(eq_a && (al_w || (al_r && a_we)));
      end else begin
        h_rdep <= h_rdep & ~r_fr;
        h_wdep <= h_wdep & ~w_fr;
        h_ok   <= !(|(h_rdep & ~r_fr)) && !(|(h_wdep & ~w_fr));
      end
    end

    otpu_hbm_amap #(.CH_BASE(CH_BASE), .PCB(PCB), .PC_GRAN(PC_GRAN), .PC_XOR(PC_XOR)) u_amap (
      .beat(h_beat), .addr(h_addr));

    // ---------------------------------------------------------------- AR, AW
    logic [QW-1:0] ar_rd, aw_rd;
    if (AXI_FAST) begin : g_ax_fast
      // uclk -> aclk: асинхронная FIFO (wready -- регистр), затем регистровый срез в aclk, чтобы
      // выходы к HBM начинались с триггеров
      logic          arq_v, arq_r, awq_v, awq_r;
      logic [QW-1:0] arq_d, awq_d;
      vcu128_hbm_cdc_fifo #(.W(QW), .DEPTH(AFQ)) u_arq (.s_aclk(uclk), .s_reset(urst),
        .enqueue(al_r), .room(ar_wr), .in_data({h_addr, 6'(r_wp)}), .m_aclk(aclk), .m_reset(port_rst), .m_axis_tvalid(arq_v), .m_axis_tready(arq_r), .m_axis_tdata(arq_d));
      vcu128_hbm_cdc_fifo #(.W(QW), .DEPTH(AFQ)) u_awq (.s_aclk(uclk), .s_reset(urst),
        .enqueue(al_w), .room(aw_wr), .in_data({h_addr, 6'(w_wp)}), .m_aclk(aclk), .m_reset(port_rst), .m_axis_tvalid(awq_v), .m_axis_tready(awq_r), .m_axis_tdata(awq_d));
      otpu_hbm_rs #(.W(QW)) u_ars (.clk(aclk), .rst(port_rst), .ivalid(arq_v), .iready(arq_r),
        .idata(arq_d), .ovalid(m_arvalid[a]), .oready(m_arready[a]), .odata(ar_rd));
      otpu_hbm_rs #(.W(QW)) u_aws (.clk(aclk), .rst(port_rst), .ivalid(awq_v), .iready(awq_r),
        .idata(awq_d), .ovalid(m_awvalid[a]), .oready(m_awready[a]), .odata(aw_rd));
    end else begin : g_ax
      otpu_hbm_fifo #(.W(QW), .DEPTH(AQ)) u_arq (.clk(uclk), .rst(urst), .wvalid(al_r),
        .wready(ar_wr), .wdata({h_addr, 6'(r_wp)}), .rvalid(m_arvalid[a]), .rready(m_arready[a]),
        .rdata(ar_rd));
      otpu_hbm_fifo #(.W(QW), .DEPTH(AQ)) u_awq (.clk(uclk), .rst(urst), .wvalid(al_w),
        .wready(aw_wr), .wdata({h_addr, 6'(w_wp)}), .rvalid(m_awvalid[a]), .rready(m_awready[a]),
        .rdata(aw_rd));
    end
    assign m_araddr[a]  = ar_rd[QW-1 -: 33];
    assign m_arid[a]    = ar_rd[5:0];
    assign m_arlen[a]   = 4'd1;
    assign m_arsize[a]  = 3'd5;
    assign m_arburst[a] = 2'b01;
    assign m_awaddr[a]  = aw_rd[QW-1 -: 33];
    assign m_awid[a]    = aw_rd[5:0];
    assign m_awlen[a]   = 4'd1;
    assign m_awsize[a]  = 3'd5;
    assign m_awburst[a] = 2'b01;

    // ---------------------------------------------------------------- W
    // данные записи в порядке команд записи подпорта = в порядке AW; пакет начинается, только
    // когда его AW уже принят HBM (w_cred: AW принятые минус начатые пакеты W)
    logic          wq_rv, wq_rr, wo_v, wo_h, wo_room, w_start, aw_hs;
    logic [DW-1:0] wq_rd;
    localparam int WCW = $clog2((WFQ < 16 ? 16 : WFQ) + 6) + 1;
    logic [WCW-1:0] w_cred;
    logic [WSW-1:0] w_idc;
    logic [255:0]  wo_data;
    logic [31:0]   wo_strb, wo_par;
    logic          wo_last;
    logic [5:0]    wo_id;
    if (AXI_FAST) begin : g_wq_fast
      logic fifo_valid, fifo_ready;
      logic [DW-1:0] fifo_data;
      vcu128_hbm_cdc_fifo #(.W(DW), .DEPTH(WFQ)) u_wq (
        .s_aclk(uclk), .s_reset(urst), .enqueue(c_acc && c_cmd_we[ci]), .room(wq_wr),
        .in_data({c_wdata_we[ci], c_wdata_data[ci]}), .m_aclk(aclk), .m_reset(port_rst),
        .m_axis_tvalid(fifo_valid), .m_axis_tready(fifo_ready), .m_axis_tdata(fifo_data));
      if (WQ_SKID) begin : g_skid
        otpu_hbm_rs #(.W(DW)) u_output (
          .clk(aclk), .rst(port_rst), .ivalid(fifo_valid), .iready(fifo_ready),
          .idata(fifo_data), .ovalid(wq_rv), .oready(wq_rr), .odata(wq_rd));
      end else begin : g_direct
        assign fifo_ready = wq_rr;
        assign wq_rv = fifo_valid;
        assign wq_rd = fifo_data;
      end
    end else begin : g_wq
      otpu_hbm_fifo #(.W(DW), .DEPTH(WQ)) u_wq (.clk(uclk), .rst(urst), .wvalid(c_acc && c_cmd_we[ci]),
        .wready(wq_wr), .wdata({c_wdata_we[ci], c_wdata_data[ci]}), .rvalid(wq_rv), .rready(wq_rr),
        .rdata(wq_rd));
    end
    // пакеты W -- в такте AXI-стороны (xclk)
    assign aw_hs   = m_awvalid[a] && m_awready[a];
    assign w_start = wo_room && !wo_h && wq_rv && w_cred != 0;
    assign wq_rr   = wo_room && wo_h;
    always_ff @(posedge xclk) begin
      if (port_rst) begin
        wo_h <= 1'b0; w_cred <= '0; w_idc <= '0;
      end else begin
        w_cred <= w_cred + WCW'(aw_hs) - WCW'(w_start);
        if (wo_room) begin
          wo_h <= w_start;
          if (wo_h) w_idc <= w_idc + 1'b1;
        end
      end
    end

    wire [255:0] w_word = wo_h ? wq_rd[511:256] : wq_rd[255:0];
    wire [31:0] w_mask = wo_h ? wq_rd[575:544] : wq_rd[543:512];
    wire [31:0] w_parity;
    for (genvar i = 0; i < 32; i++) assign w_parity[i] = ^w_word[8 * i +: 8];

    if (AXI_FAST && W_OUTPUT_FIFO) begin : g_w_output
      localparam int WORD_W = 256 + 32 + 32 + 1 + 6;
      (* ram_style = "registers" *) logic [WORD_W-1:0] payload [2];
      logic head, tail;
      logic [1:0] used;
      wire enqueue = w_start || wq_rr;
      wire dequeue = wo_v && m_wready[a];

      // Accepted W words advance the head. The producer uses registered
      // occupancy, so WREADY reaches only the head and count registers.
      assign wo_room = !used[1];
      assign wo_v = |used;
      assign {wo_data, wo_strb, wo_par, wo_last, wo_id} = payload[head];
      always_ff @(posedge xclk) begin
        if (port_rst) begin
          head <= 1'b0; tail <= 1'b0; used <= '0;
        end else begin
          used <= used + 2'(enqueue) - 2'(dequeue);
          if (enqueue) tail <= !tail;
          if (dequeue) head <= !head;
        end
        if (enqueue) payload[tail] <= {w_word, w_mask, w_parity, wo_h, 6'(w_idc)};
      end
    end else begin : g_w_register
      assign wo_room = !wo_v || m_wready[a];
      always_ff @(posedge xclk) begin
        if (port_rst) wo_v <= 1'b0;
        else if (wo_room) wo_v <= w_start || wo_h;
        if (wo_room) begin
          wo_data <= w_word;
          wo_strb <= w_mask;
          wo_last <= wo_h;
          wo_id   <= 6'(w_idc);
          wo_par  <= w_parity;
        end
      end
    end
    assign m_wvalid[a]       = wo_v;
    assign m_wdata[a]        = wo_data;
    assign m_wstrb[a]        = wo_strb;
    assign m_wlast[a]        = wo_last;
    assign m_wid[a]          = wo_id;
    assign m_wdata_parity[a] = wo_par;

    // ---------------------------------------------------------------- B
    // bb_* -- регистр B в xclk; bu_* -- тот же ответ в uclk (при AXI_FAST -- через FIFO)
    logic          bb_v, bu_v;
    logic [5:0]    bb_id, bu_id;
    logic [1:0]    bb_resp, bu_resp;
    logic b_room;
    assign m_bready[a] = !port_rst && (!bb_v || b_room);
    always_ff @(posedge xclk) begin
      if (port_rst) bb_v <= 1'b0;
      else if (m_bready[a]) begin
        bb_v <= m_bvalid[a];
        bb_id <= m_bid[a];
        bb_resp <= m_bresp[a];
      end
    end
    if (AXI_FAST) begin : g_b_fast
      logic [7:0] bq_d;
      vcu128_hbm_cdc_fifo #(.W(8), .DEPTH(WD)) u_bq (
        .s_aclk(aclk), .s_reset(port_rst), .enqueue(bb_v && b_room),
        .room(b_room), .in_data({bb_resp, bb_id}),
        .m_aclk(uclk), .m_reset(urst), .m_axis_tvalid(bu_v),
        .m_axis_tready(1'b1), .m_axis_tdata(bq_d));
      assign {bu_resp, bu_id} = bq_d;
    end else begin : g_b
      assign b_room = 1'b1;
      assign bu_v = bb_v;
      assign bu_id = bb_id;
      assign bu_resp = bb_resp;
    end

    // ---------------------------------------------------------------- R
    // rr_* -- регистр R в xclk. cu_* -- завершение чтения (оба слова в буфере) в uclk: слот и
    // число слов с RRESP != OKAY; при AXI_FAST -- через FIFO номеров слотов.
    logic          rr_v, rr_last, rr_h;
    logic [5:0]    rr_id;
    logic [1:0]    rr_resp;
    logic [255:0]  rr_data;
    logic [RSW-1:0] rr_s;
    logic          cu_v;
    logic [RSW-1:0] cu_s;
    logic [1:0]    cu_e;
    logic          xperr;                   // ошибка протокола R, обнаруженная в xclk (в uclk)
    // Each half has a separate write port and the existing qd read register.
    // AXI_FAST writes go through one registered stage (g_wr_stage): the payload reaches
    // the slot memory one aclk later, together with the CQ push, so completion ordering
    // is preserved; dependency/phase/valid logic is unchanged.
    localparam int RSTORE_DEPTH = RETURN_URAM_MASK[a] ? ((RD+4095)/4096)*4096 : RD;
    localparam RSTORE_STYLE = RETURN_URAM_MASK[a] ? "ultra" : RETURN_STYLE;
    logic rr_pending, cq_room;
    // CQ-продвижение: в AXI_FAST это регистровый слот завершения (cq_pending_q ниже),
    // иначе -- непосредственно комната FIFO (cq_room == 1). Отказ от retire последнего
    // слова при занятом слоте сохраняет импульс завершения (в vcu128_hbm_cdc_fifo
    // запись идёт при enqueue && room, потерянный импульс не воспроизводится).
    wire cq_advance;
    wire can_retire_r = !rr_last || cq_advance;
    assign m_rready[a] = !port_rst && (!rr_pending || can_retire_r);
    assign rr_v = !port_rst && rr_pending && can_retire_r;
    always_ff @(posedge xclk) begin
      if (port_rst) rr_pending <= 1'b0;
      else if (m_rready[a]) begin
        rr_pending <= m_rvalid[a];
        rr_id <= m_rid[a];
        rr_resp <= m_rresp[a];
        rr_last <= m_rlast[a];
        rr_data <= m_rdata[a];
      end
    end
    if (RD <= 64) begin : g_single_rid
      assign rr_s = rr_id[RSW-1:0];
    end else begin : g_ordered_rid
      // AXI transactions sharing RID return in issue order. The low six slot
      // bits are RID; this per-RID phase selects its oldest unreturned slot.
      logic [RSW-7:0] phase [64];
      assign rr_s = {phase[rr_id],rr_id};
      always_ff @(posedge xclk)
        if (port_rst) for (int id=0;id<64;id++) phase[id] <= '0;
        else if (rr_v && rr_h) phase[rr_id] <= phase[rr_id] + 1'b1;
    end
    // половина слова: при AXI_FAST -- по RLAST (AxLEN = 1), иначе по таблице r_half (uclk)
    assign rr_h = AXI_FAST ? rr_last : r_half[rr_s];
    if (AXI_FAST) begin : g_r_fast
      // В xclk: первое слово ID -- RLAST = 0, второе -- RLAST = 1 (пакеты одного ID не
      // чередуются); иначе -- нарушение протокола. Завершение уходит в uclk номером слота;
      // невыполненных чтений не больше RD, поэтому FIFO глубины RD не переполняется.
      logic [63:0] got_lo, lo_err;
      logic        xp, xp_any;
      (* ASYNC_REG = "TRUE" *) logic [1:0] xp_s;
      logic [RSW+1:0] cq_d;
      always_ff @(posedge aclk) begin
        if (port_rst) begin
          got_lo <= '0; lo_err <= '0; xp_any <= 1'b0;
        end else if (rr_v) begin
          got_lo[rr_id] <= !rr_last;
          if (!rr_last) lo_err[rr_id] <= rr_resp != 2'b00;
          if (xp) xp_any <= 1'b1;
        end
      end
      assign xp = rr_v && (rr_last != got_lo[rr_id] || (RD <= 64 && {1'b0, rr_id} >= 7'(RD)));
      // Ступень завершения: снимок слота/ошибок в такт retire последнего слова, толчка в
      // FIFO, когда есть комната. Отрыв удерживаемого сигнала от однотактного импульса
      // нужен, чтобы ступень записи URAM (g_wr_stage) не зависела от комнаты FIFO.
      logic           cq_pending_q;
      logic [RSW-1:0] cq_slot_q;
      logic [1:0]     cq_err_q;
      assign cq_advance = !cq_pending_q || cq_room;
      // !port_rst: в OTPU_PORTABLE_SIM wready у otpu_afifo на первом фронте wrst ещё может
      // быть 1 (запись в отменяемое указателем слово памяти); XPM отсекает это через room.
      wire  cq_push = !port_rst && cq_pending_q && cq_room;
      always_ff @(posedge aclk) begin
        if (port_rst)              cq_pending_q <= 1'b0;
        else if (cq_advance) begin
          cq_pending_q <= rr_v && rr_last;
          if (rr_v && rr_last) begin
            cq_slot_q <= rr_s;
            cq_err_q  <= {lo_err[rr_id], rr_resp != 2'b00};
          end
        end
      end
      vcu128_hbm_cdc_fifo #(.W(RSW + 2), .DEPTH(RD)) u_cq (
        .s_aclk(aclk), .s_reset(port_rst), .enqueue(cq_push),
        .room(cq_room), .in_data({cq_slot_q, cq_err_q}),
        .m_aclk(uclk), .m_reset(urst), .m_axis_tvalid(cu_v),
        .m_axis_tready(1'b1), .m_axis_tdata(cq_d));
      assign cu_s = cq_d[RSW+1:2];
      assign cu_e = {1'b0, cq_d[1]} + {1'b0, cq_d[0]};
      always_ff @(posedge uclk) xp_s <= urst ? 2'b00 : {xp_s[0], xp_any};
      assign xperr = xp_s[1];
    end else begin : g_r
      assign cq_room = 1'b1;
      assign cq_advance = 1'b1;
      assign cu_v  = rr_v && rr_h;
      assign cu_s  = rr_s;
      assign cu_e  = 2'(rr_v && rr_resp != 2'b00);
      assign xperr = 1'b0;
    end

    // Ступень записи URAM (AXI_FAST): RID -> phase-мультиплексор -> регистр, и лишь затем
    // порт записи URAM. Разрывает критический путь мультиплексора в ADDR_B (V2ae: 836 пс
    // на ADDR_B[6], половина -- трасса). Импульсы halves и толчок CQ сдвигаются на тот же
    // такт aclk, поэтому относительный порядок "запись halves -> завершение" не меняется:
    // завершение по-прежнему физически не раньше обеих записей слота. phase/got_lo/lo_err/
    // xp остаются на такте retire (rr_v), как и требовала инвариантность фаз RID.
    logic [255:0]   wr_data_q;
    logic [RSW-1:0] wr_slot_q;
    logic           wr_lo_q, wr_hi_q;
    if (AXI_FAST) begin : g_wr_stage
      always_ff @(posedge xclk) begin
        if (port_rst) begin wr_lo_q <= 1'b0; wr_hi_q <= 1'b0; end
        else begin
          wr_lo_q <= rr_v && !rr_h;
          wr_hi_q <= rr_v &&  rr_h;
          if (rr_v) begin wr_data_q <= rr_data; wr_slot_q <= rr_s; end
        end
      end
    end else begin : g_wr_direct
      assign wr_lo_q = 1'b0;  assign wr_hi_q = 1'b0;
      assign wr_data_q = '0;  assign wr_slot_q = '0;
    end

    // ---------------------------------------------------------------- состояние таблиц
    logic [RSW:0] r_cnt_n;
    logic [WSW-1:0] w_wp_n;
    logic [WD-1:0] w_v_n;
    localparam int RIW = RD <= 64 ? 7 : RSW+1;
    logic [RIW-1:0] r_inf;
    logic [6:0] w_inf;
    logic [511:0] qd, qsrc;
`ifdef OTPU_XILINX_XPM
    if (AXI_FAST && RETURN_URAM_MASK[a]) begin : g_slot_uram
      localparam int RAW = $clog2(RSTORE_DEPTH);
      for (genvar half = 0; half < 2; half++) begin : g_half
        // R data arrives by ID. Read the issue-order head on the 450 MHz clock;
        // qd below captures both halves on the related 225 MHz clock.
        xpm_memory_sdpram #(
          .MEMORY_PRIMITIVE("ultra"), .MEMORY_SIZE(RSTORE_DEPTH*256), .CASCADE_HEIGHT(1),
          .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(256), .BYTE_WRITE_WIDTH_A(256),
          .READ_DATA_WIDTH_B(256), .ADDR_WIDTH_A(RAW), .ADDR_WIDTH_B(RAW),
          .READ_LATENCY_B(1), .WRITE_MODE_B("read_first"), .USE_MEM_INIT(0)
        ) u_ram (
          .clka(aclk), .ena(half == 0 ? wr_lo_q : wr_hi_q), .wea(1'b1), .addra(RAW'(wr_slot_q)),
          .dina(wr_data_q), .clkb(aclk), .enb(1'b1), .addrb(RAW'(r_rp)),
          .doutb(qsrc[256*half +: 256]), .regceb(1'b1), .rstb(1'b0),
          .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0), .sbiterrb(), .dbiterrb()
        );
      end
    end else
`endif
    begin : g_slot_ram
      (* ram_style = RSTORE_STYLE, cascade_height = 1 *) logic [255:0] r_lo [RSTORE_DEPTH];
      (* ram_style = RSTORE_STYLE, cascade_height = 1 *) logic [255:0] r_hi [RSTORE_DEPTH];
      if (AXI_FAST) begin : g_wstage_ram
        // портативное зеркало ступени записи URAM (g_slot_uram): тот же такт записи,
        // что и толчок завершения cq_push
        always_ff @(posedge xclk) begin
          if (wr_lo_q) r_lo[wr_slot_q] <= wr_data_q;
          if (wr_hi_q) r_hi[wr_slot_q] <= wr_data_q;
        end
      end else begin : g_direct_ram
        always_ff @(posedge xclk) begin
          if (rr_v && !rr_h) r_lo[rr_s] <= rr_data;
          if (rr_v &&  rr_h) r_hi[rr_s] <= rr_data;
        end
      end
      if (AXI_FAST && RETURN_URAM_MASK[a]) begin : g_qsync
        // URAM одного такта: чтение головы в aclk (r_rp из uclk -- синхронный путь 2:1), qd в
        // uclk берёт регистр, обновлённый на среднем фронте aclk: тот же beat, что и r_rp такта
        logic [511:0] qa;
        always_ff @(posedge aclk) qa <= {r_hi[r_rp], r_lo[r_rp]};
        assign qsrc = qa;
      end else begin : g_qasync
        assign qsrc = {r_hi[r_rp], r_lo[r_rp]};
      end
    end
    assign hr[a]   = r_done[r_rp];
    // LANES: голова уходит, как только готова (линия без обратного давления)
    assign pk[a]   = LANES ? hr[a] : (pkn[p] && tq_rd[p] == KW'(k));
    assign q[a]    = qd;
    assign r_cnt_n = r_cnt + (RSW + 1)'(al_r) - (RSW + 1)'(pk[a]);
    assign w_wp_n  = w_wp + WSW'(al_w);
    assign w_v_n   = (w_v & ~w_fr) | al_wv;
    always_ff @(posedge uclk) begin
      if (urst) begin
        r_pend <= '0; r_done <= '0; r_half <= '0; r_wp <= '0; r_rp <= '0; r_cnt <= '0;
        r_fr <= '0; rs_ok <= 1'b1;
        w_v <= '0; w_wp <= '0; w_fr <= '0; ws_ok <= 1'b1;
        r_inf <= '0; w_inf <= '0;
      end else begin
        r_pend <= (r_pend & ~r_fr) | al_rv;
        r_fr   <= cu_v ? RD'(1) << cu_s : '0;
        if (!AXI_FAST && rr_v) r_half[rr_s] <= !rr_h;
        r_done <= (r_done | (cu_v ? RD'(1) << cu_s : '0)) &
                  ~(pk[a] ? RD'(1) << r_rp : '0);
        if (al_r)  r_wp <= r_wp + 1'b1;
        if (pk[a]) r_rp <= r_rp + 1'b1;
        r_cnt <= r_cnt_n;
        rs_ok <= r_cnt_n != (RSW + 1)'(RD);
        w_v   <= w_v_n;
        w_fr  <= bu_v ? WD'(1) << bu_id[WSW-1:0] : '0;
        w_wp  <= w_wp_n;
        ws_ok <= !w_v_n[w_wp_n];
        r_inf <= r_inf + RIW'(al_r) - RIW'(cu_v);
        w_inf <= w_inf + 7'(al_w) - 7'(bu_v);
      end
      if (al_r) r_beat[r_wp] <= h_beat;
      if (al_w) w_beat[w_wp] <= h_beat;
      // голова кольца читается каждый такт (без разветвления pk на 512 разрядов): в такте
      // после выбора qd -- выбранный beat, r_rp сдвигается тем же фронтом
      qd <= qsrc;
    end

    // ошибки этого такта: ответ != OKAY; R/B с ID без операции, RLAST не на втором слове
    // AXI_FAST: cu_e -- с выхода FIFO, только при cu_v; иначе -- уже по каждому слову R
    assign e_rr[a]   = (!AXI_FAST || cu_v) ? cu_e : 2'b00;
    assign e_br[a]   = bu_v && bu_resp != 2'b00;
    if (AXI_FAST) begin : g_prot_fast
      // RLAST/ID проверены в xclk (xperr); здесь -- завершение слота без операции или повторное
      assign e_prot[a] = xperr || (cu_v && (!r_pend[cu_s] || r_done[cu_s])) ||
                         (bu_v && ({1'b0, bu_id} >= 7'(WD) || !w_v[bu_id[WSW-1:0]]));
    end else begin : g_prot
      assign e_prot[a] = (rr_v && ((RD <= 64 && {1'b0, rr_id} >= 7'(RD)) || !r_pend[rr_s] || r_done[rr_s] ||
                                   rr_last != rr_h)) ||
                         (bb_v && ({1'b0, bb_id} >= 7'(WD) || !w_v[bb_id[WSW-1:0]]));
    end

    // ---------------------------------------------------------------- счётчики
    logic [31:0] s_rcmd, s_wcmd, s_dep;
    logic        s_busy;
    always_ff @(posedge uclk) begin
      if (urst) begin
        s_rcmd <= '0; s_wcmd <= '0; s_dep <= '0; s_busy <= 1'b0;
      end else begin
        if (c_acc && !c_cmd_we[ci]) s_rcmd <= s_rcmd + 1'b1;
        if (c_acc &&  c_cmd_we[ci]) s_wcmd <= s_wcmd + 1'b1;
        if (h_v && !h_ok) s_dep <= s_dep + 1'b1;
        // AXI_FAST: сигналы xclk не читаются; команды и данные учтены в a_v/h_v, r_cnt (до
        // выдачи данных), w_inf (до B в uclk)
        s_busy <= a_v || h_v || r_cnt != 0 || w_inf != 0 ||
                  (!AXI_FAST && (wq_rv || wo_v || m_arvalid[a] || m_awvalid[a]));
      end
    end
    assign st_rcmd[a] = s_rcmd;
    assign st_wcmd[a] = s_wcmd;
    assign st_dep[a]  = s_dep;
    assign st_busy[a] = s_busy;
    assign st_rout[a] = r_inf > 127 ? 7'd127 : 7'(r_inf);
    assign st_rout_full[a] = 16'(r_inf);
    assign st_wout[a] = w_inf;
  end

  // ================================================================ данные чтения в otpu_mem_ch
  // по очереди при конфликте: beat уходит через 2 такта после выбора, valid ровно одного порта
  if (LANES) begin : g_out_lanes
    // каждая линия: beat через 2 такта после выдачи (qd, затем выходной регистр)
    logic [NA-1:0] o_v;
    always_ff @(posedge uclk) begin
      if (urst) begin o_v <= '0; c_rdata_valid <= '0; end
      else begin o_v <= pk; c_rdata_valid <= o_v; end
      for (int a = 0; a < NA; a++) c_rdata_data[a] <= q[a];
    end
    assign pkn = '0;
  end else begin : g_out_ports
  logic       last1;
  logic [1:0] o_v;
  localparam int OAW = $clog2(NA);
  logic [OAW-1:0] o_a;                      // AXI-порт выбранного beat
  assign pkn[0] = hn[0] && (TWO_RETURN || !hn[1] || last1);
  assign pkn[1] = hn[1] && (TWO_RETURN || !hn[0] || !last1);
  always_ff @(posedge uclk) begin
    if (urst) begin
      last1 <= 1'b0; o_v <= '0; c_rdata_valid <= '0;
    end else begin
      if (pkn[1]) last1 <= 1'b1;
      else if (pkn[0]) last1 <= 1'b0;
      o_v <= pkn;
      c_rdata_valid <= o_v;
    end
    o_a <= pkn[1] ? OAW'(1 + 2 * tq_rd[1]) : OAW'(2 * tq_rd[0]);
    if (!TWO_RETURN) begin
      c_rdata_data[0] <= q[o_a];
      c_rdata_data[1] <= q[o_a];
    end
  end
  if (TWO_RETURN) begin : g_two_return
    logic [1:0][OAW-1:0] oa;
    always_ff @(posedge uclk) begin
      for (int p = 0; p < 2; p++) begin
        oa[p] <= OAW'(p + 2 * tq_rd[p]);
        c_rdata_data[p] <= q[oa[p]];
      end
    end
  end
  end

  // ================================================================ ошибки
  logic [15:0] e_n;
  always_comb begin
    e_n = '0;
    for (int a = 0; a < NA; a++) e_n = e_n + 16'(e_rr[a]) + 16'(e_br[a]);
    // e_rr -- до двух слов R за такт uclk (AXI_FAST: оба слова завершённого чтения)
  end
  always_ff @(posedge uclk) begin
    if (urst) begin
      st_err_cnt <= '0; st_err <= 1'b0; st_perr <= 1'b0;
    end else begin
      if (e_n != 0) st_err_cnt <= (st_err_cnt > 16'hFFFF - e_n) ? 16'hFFFF : st_err_cnt + e_n;
      if (e_n != 0) st_err <= 1'b1;
      if (|e_prot) st_perr <= 1'b1;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge uclk) if (!urst) begin
    for (int l = 0; l < NL; l++)
      if (LANES && c_cmd_valid[l] && lane_of(c_cmd_addr[l]) != $clog2(NA)'(l))
        $error("otpu_hbm_port: beat %0d на линии %0d (не её AXI-порт)", c_cmd_addr[l], l);
    for (int p = 0; p < 2; p++) if (!LANES) begin
      if (c_cmd_valid[p] && c_cmd_addr[p][PORT_BIT] != 1'(p))
        $error("otpu_hbm_port: beat %0d на порту %0d (бит 7)", c_cmd_addr[p], p);
      if (ck_wnd[p])
        $warning("otpu_hbm_port: порт %0d: команда записи без данных на c_wdata", p);
      if (pkn[p] && !tq_rv[p])
        $error("otpu_hbm_port: порт %0d: данные чтения без номера подпорта", p);
    end
    if (!LANES && !TWO_RETURN && &c_rdata_valid) $error("otpu_hbm_port: c_rdata_valid обоих портов в одном такте");
    if (|e_prot) $error("otpu_hbm_port: HBM нарушил протокол (R/B: ID, RLAST)");
  end
`endif
endmodule

// Отображение номера beat канала в глобальный байтовый адрес HBM (взаимно однозначное).
// G = PC_GRAN, P = PCB (2^P псевдоканалов по 256 MiB в канале): блок из 2^G соседних beat лежит
// в одном псевдоканале; номер псевдоканала в канале (адрес[27+P:28]) -- биты beat[G+P-1:G], при
// PC_XOR ещё XOR beat[G+2P-1:G+P]; остальные биты beat по порядку -- адрес внутри псевдоканала
// (адрес[27:6]). Канал -- 2^(22+P) beat; старшие биты beat выше этого не используются.
// Обоснование: README.md.
module otpu_hbm_amap #(
  parameter logic [32:0] CH_BASE = 33'h0,
  parameter int  PCB     = 3,
  parameter int  PC_GRAN = 0,
  parameter bit  PC_XOR  = 1'b1
) (
  input  logic [24:0] beat,
  output logic [32:0] addr
);
  localparam int G = PC_GRAN;
  logic [PCB-1:0] pc;
  logic [21:0]    off;
  always_comb begin
    pc = beat[G +: PCB];
    if (PC_XOR) pc = pc ^ beat[G + PCB +: PCB];
    off = 22'((beat >> (G + PCB)) << G) | 22'(beat & ((25'd1 << G) - 25'd1));
    addr = CH_BASE | (33'(pc) << 28) | (33'(off) << 6);
  end
endmodule

// Синхронная FIFO, first-word fall-through, распределённая RAM; rvalid, wready и голова -- из
// регистров (как otpu_sfifo RO в otpu_mem_ch.sv), чтобы выходы AXI и c_cmd_ready начинались с
// триггеров.
module otpu_hbm_fifo #(
  parameter int W = 8,
  parameter int DEPTH = 4,
  parameter RAM_STYLE = "distributed"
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
  localparam int AW = $clog2(DEPTH);
  initial if (DEPTH != (1 << AW) || DEPTH < 2) $fatal(1, "otpu_hbm_fifo: DEPTH = 2^k >= 2");
  logic [AW:0]   wp, rp, wp_n, rp_n;
  logic [AW-1:0] rp1;
  logic          one, one_free, rv, wr, push, pop;
  logic [W-1:0] ram_head, bypass_head;
  logic bypass;
  // The RAM presents the next head after the pop edge. Forward a simultaneous
  // write when becoming nonempty or replacing the last word.
  wire ram_read = pop && !one;
`ifdef OTPU_PORTABLE_SIM
  logic [W-1:0] mem [DEPTH];
  always_ff @(posedge clk) begin
    if (push) mem[wp[AW-1:0]] <= wdata;
    if (ram_read) ram_head <= mem[rp1];
  end
`else
  xpm_memory_sdpram #(.MEMORY_SIZE(W*DEPTH), .MEMORY_PRIMITIVE(RAM_STYLE),
    .CLOCKING_MODE("common_clock"), .WRITE_DATA_WIDTH_A(W), .BYTE_WRITE_WIDTH_A(W),
    .ADDR_WIDTH_A(AW), .READ_DATA_WIDTH_B(W), .ADDR_WIDTH_B(AW), .READ_LATENCY_B(1),
    .WRITE_MODE_B("read_first"), .USE_MEM_INIT(0)) u_ram (
    .clka(clk), .ena(push), .wea(1'b1), .addra(wp[AW-1:0]), .dina(wdata),
    .clkb(clk), .enb(ram_read), .addrb(rp1), .doutb(ram_head), .regceb(1'b1),
    .rstb(1'b0), .sleep(1'b0), .injectsbiterra(1'b0), .injectdbiterra(1'b0),
    .sbiterrb(), .dbiterrb());
`endif
  assign push = wvalid && wr;
  assign pop  = rv && rready;
  assign wp_n = wp + (AW + 1)'(push);
  assign rp_n = rp + (AW + 1)'(pop);
  assign rp1  = rp[AW-1:0] + 1'b1;
  assign one  = (wp - rp) == (AW + 1)'(1);
  // At full occupancy, the pointers differ only in the wrap bit.
  // Detect the last free slot from the current pointers, before push/pop.
  assign one_free = (wp + (AW + 1)'(1)) == (rp ^ (AW + 1)'(DEPTH));
  always_ff @(posedge clk) begin
    if (rst) begin
      wp <= '0; rp <= '0; rv <= 1'b0; wr <= 1'b1;
    end else begin
      wp <= wp_n; rp <= rp_n;
      rv <= wp_n != rp_n;
      wr <= pop || (wr && !(push && one_free));
    end
    if (pop || !rv) bypass <= !ram_read;
    if ((pop && one) || !rv) bypass_head <= wdata;
  end
  assign rvalid = rv;
  assign wready = wr;
  assign rdata  = bypass ? bypass_head : ram_head;
endmodule

// Регистровый срез valid/ready на два места: odata/ovalid и iready -- из триггеров, без
// комбинационного пути ready вход -> выход (выходы AXI-стороны 450 МГц начинаются с триггеров).
module otpu_hbm_rs #(
  parameter int W = 8
) (
  input  logic         clk,
  input  logic         rst,
  input  logic         ivalid,
  output logic         iready,
  input  logic [W-1:0] idata,
  output logic         ovalid,
  input  logic         oready,
  output logic [W-1:0] odata
);
`ifndef OTPU_PORTABLE_SIM
  if (W == 39) begin : g_catalog
    wire [39:0] packed_data;
    vcu128_hbm_addr_slice u_reg (
      .aclk(clk), .aresetn(!rst), .s_axis_tdata({1'b0,idata}),
      .s_axis_tvalid(ivalid), .s_axis_tready(iready),
      .m_axis_tvalid(ovalid), .m_axis_tready(oready), .m_axis_tdata(packed_data));
    assign odata = packed_data[38:0];
  end else
`endif
  begin : g_generic
    logic         sv;                      // запасное место занято
    logic [W-1:0] sd;
    always_ff @(posedge clk) begin
      if (rst) begin
        ovalid <= 1'b0; sv <= 1'b0; iready <= 1'b1;
      end else begin
        if (!ovalid || oready) begin
          // выход свободен в следующем такте: сначала запасное, потом вход
          ovalid <= sv || (ivalid && iready);
          sv     <= 1'b0;
          iready <= 1'b1;
        end else if (ivalid && iready) begin
          // выход занят и стоит: вход уходит в запасное место
          sv     <= 1'b1;
          iready <= 1'b0;
        end
      end
      if (!ovalid || oready) odata <= sv ? sd : idata;
      if (ovalid && !oready && ivalid && iready) sd <= idata;
    end
  end
endmodule

// AR/AW/W allocations and B/read completions share the same crossing primitive.
// The enqueue input is an accepted write pulse. The read port is a stallable stream.
// Both clocks run continuously. m_reset is the synchronized reset of the same HBM port.
module vcu128_hbm_cdc_fifo #(parameter int W=32, DEPTH=16) (
  input wire s_aclk, s_reset, enqueue,
  output wire room,
  input wire [W-1:0] in_data,
  input wire m_aclk, m_reset,
  output wire m_axis_tvalid,
  input wire m_axis_tready,
  output wire [W-1:0] m_axis_tdata
);
  localparam int WORDS = DEPTH < 16 ? 16 : DEPTH;
`ifdef OTPU_PORTABLE_SIM
  otpu_afifo #(.W(W), .DEPTH(WORDS), .RWR(1'b1)) u_model (
    .wclk(s_aclk), .wrst(s_reset), .wvalid(enqueue), .wready(room), .wdata(in_data),
    .wslot('0), .wcommit(), .wused(), .rclk(m_aclk), .rrst(m_reset),
    .rvalid(m_axis_tvalid), .rready(m_axis_tready), .rdata(m_axis_tdata), .rused());
`else
  wire full, empty, wr_busy, rd_busy;
  assign room = !s_reset && !wr_busy && !full;
  assign m_axis_tvalid = !m_reset && !rd_busy && !empty;
  xpm_fifo_async #(.FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(WORDS),
    .WRITE_DATA_WIDTH(W), .READ_DATA_WIDTH(W), .READ_MODE("fwft"), .FIFO_READ_LATENCY(0),
    .FULL_RESET_VALUE(1), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0),
    .USE_ADV_FEATURES("0000"), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)) u_fifo (
    .rst(s_reset), .wr_clk(s_aclk), .wr_en(enqueue && room), .din(in_data),
    .full(full), .wr_rst_busy(wr_busy), .rd_clk(m_aclk), .rd_en(m_axis_tvalid && m_axis_tready),
    .dout(m_axis_tdata), .empty(empty), .rd_rst_busy(rd_busy),
    .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0));
`endif
endmodule
