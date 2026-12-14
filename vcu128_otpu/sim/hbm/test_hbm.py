"""pytest: сборка (Verilator) и запуск cocotb-тестов otpu_hbm_port и связки otpu_mem_ch +
otpu_hbm_port; полный перебор отображения адресов (tb_amap, verilator --binary); проверка
чувствительности тестов (мутант без зависимостей по beat должен упасть). Всё в out/."""

import json
import os
import re
import subprocess
from pathlib import Path
import xml.etree.ElementTree as ET

import pytest
from cocotb_tools.runner import get_runner

SIM = Path(__file__).resolve().parent
SRC = SIM.parents[1] / "src"
HBM = SRC / "hbm/otpu_hbm_port.sv"
AFIFO = SRC / "otpu-fesens/rtl/shell/otpu_afifo.sv"
SHELL = SRC / "otpu-fesens/rtl/shell"
OUT = Path(os.environ.get("HBM_OUT_DIR", SIM / "out"))
N = os.environ.get("HBM_N", "20000")
SEED = os.environ.get("SEED", "1")

# конфигурации DUT: параметры RTL и окружение теста
CONFIGS = {
    "base": dict(params={}, env=dict(HBM_CH_BASE="0", HBM_PC_GRAN="0", HBM_PC_XOR="1")),
    "small": dict(params={"CH_BASE": "33'h180000000", "PC_GRAN": 2, "RD": 8, "WD": 4, "WQ": 4,
                          "AQ": 2},
                  env=dict(HBM_CH_BASE="0x180000000", HBM_PC_GRAN="2", HBM_PC_XOR="1")),
    "big": dict(params={"CH_BASE": "33'h080000000", "PC_GRAN": 5, "PC_XOR": 0, "RD": 64,
                        "WD": 64, "WQ": 16, "AQ": 8},
                env=dict(HBM_CH_BASE="0x80000000", HBM_PC_GRAN="5", HBM_PC_XOR="0")),
    # NS = 2: два AXI-порта на native-порт (подпорт -- старший бит номера псевдоканала)
    "base2": dict(params={"NS": 2},
                  env=dict(HBM_CH_BASE="0", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2")),
    "small2": dict(params={"NS": 2, "CH_BASE": "33'h180000000", "PC_GRAN": 2, "RD": 8, "WD": 4,
                           "WQ": 4, "AQ": 2},
                   env=dict(HBM_CH_BASE="0x180000000", HBM_PC_GRAN="2", HBM_PC_XOR="1",
                            HBM_NS="2")),
    "deep2": dict(params={"NS": 2, "CH_BASE": "33'h080000000", "PC_GRAN": 1, "PC_XOR": 0,
                          "RD": 64, "WD": 64, "WQ": 16, "AQ": 8},
                  env=dict(HBM_CH_BASE="0x80000000", HBM_PC_GRAN="1", HBM_PC_XOR="0",
                           HBM_NS="2")),
    # NS = 4: четыре AXI-порта на native-порт
    "base4": dict(params={"NS": 4},
                  env=dict(HBM_CH_BASE="0", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="4")),
    # PCB = 2: канал 1 GiB из 4 псевдоканалов (S = 4: восемь каналов), канал 3 (3 GiB)
    "p2ns2": dict(params={"NS": 2, "PCB": 2, "CH_BASE": "33'h0C0000000"},
                  env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                           HBM_PCB="2")),
    "p2ns4": dict(params={"NS": 4, "PCB": 2, "CH_BASE": "33'h1C0000000", "PC_GRAN": 3},
                  env=dict(HBM_CH_BASE="0x1C0000000", HBM_PC_GRAN="3", HBM_PC_XOR="1", HBM_NS="4",
                           HBM_PCB="2")),
    # AXI_FAST: AXI-сторона в aclk 450 МГц (2222 пс), uclk 225 (4444 пс); fodd -- несвязанная фаза
    "fast2": dict(params={"NS": 2, "AXI_FAST": 1},
                  env=dict(HBM_CH_BASE="0", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2", HBM_FAST="1")),
    "fsmall2": dict(params={"NS": 2, "AXI_FAST": 1, "CH_BASE": "33'h180000000", "PC_GRAN": 2,
                            "RD": 8, "WD": 4, "WQ": 4, "AQ": 2},
                    env=dict(HBM_CH_BASE="0x180000000", HBM_PC_GRAN="2", HBM_PC_XOR="1",
                             HBM_NS="2", HBM_FAST="1")),
    "fp2": dict(params={"NS": 2, "PCB": 2, "AXI_FAST": 1, "CH_BASE": "33'h0C0000000", "RD": 128,
                        "TWO_RETURN": 1, "RETURN_BRAM": 1},
                env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                         HBM_PCB="2", HBM_FAST="1", HBM_TWO_RETURN="1")),
    # P2-раскладка сборки: RAM слотов в URAM, aclk = 2 x uclk с совпадающими фронтами
    "fp2u": dict(params={"NS": 2, "PCB": 2, "AXI_FAST": 1, "CH_BASE": "33'h0C0000000", "RD": 128,
                         "TWO_RETURN": 1, "RETURN_URAM_MASK": "4'hF", "WD": 64, "WQ": 16},
                 env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                          HBM_PCB="2", HBM_FAST="1", HBM_TWO_RETURN="1")),
    # копия аппаратной конфигурации otpu1g_s4 (hog.conf HBM_LOCAL_AXI_RESET/HBM_WQ_SKID/
    # HBM_W_OUTPUT_FIFO = 1): без неё ветки g_local_reset/g_skid/g_w_output в регрессе не исполняются
    "fp2u_s4": dict(params={"NS": 2, "PCB": 2, "AXI_FAST": 1, "LOCAL_AXI_RESET": 1, "WQ_SKID": 1,
                            "W_OUTPUT_FIFO": 1, "CH_BASE": "33'h0C0000000", "RD": 128,
                            "TWO_RETURN": 1, "RETURN_URAM_MASK": "4'hF", "WD": 64, "WQ": 16},
                    env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                             HBM_PCB="2", HBM_FAST="1", HBM_TWO_RETURN="1")),
    # LANES: линия c_* на AXI-порт (4 на канал при NS 2), без и с AXI_FAST (URAM, 2:1)
    "lanes2": dict(params={"NS": 2, "LANES": 1},
                   env=dict(HBM_CH_BASE="0", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                            HBM_LANES="1")),
    "fl4u": dict(params={"NS": 2, "PCB": 2, "AXI_FAST": 1, "LANES": 1, "CH_BASE": "33'h0C0000000",
                         "RD": 128, "RETURN_URAM_MASK": "4'hF", "WD": 64, "WQ": 16},
                 env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                          HBM_PCB="2", HBM_FAST="1", HBM_LANES="1")),
    "fodd": dict(params={"NS": 2, "PCB": 2, "AXI_FAST": 1, "CH_BASE": "33'h0C0000000", "RD": 64,
                         "WD": 64, "WQ": 16, "AQ": 8},
                 env=dict(HBM_CH_BASE="0xC0000000", HBM_PC_GRAN="0", HBM_PC_XOR="1", HBM_NS="2",
                          HBM_PCB="2", HBM_FAST="1", HBM_APS="2302")),
}
VFLAGS = ["-Wno-fatal", "-Wno-lint", "-Wno-style", "-O3"]
if ip_models := os.getenv("OTPU_VIVADO_FILELIST"):
    VFLAGS += ["-DOTPU_VIVADO_MODELS", "-f", str(Path(ip_models).resolve()), "--timing", "--no-public-flat-rw", "--public-depth", "1"]



def build(name, sources, top, params):
    runner = get_runner("verilator")
    runner.build(sources=sources, hdl_toplevel=top, build_dir=OUT / f"build_{name}",
                 parameters=params, timescale=("1ns", "1ps"), build_args=VFLAGS, waves=False,
                 log_file=OUT / f"build_{name}.log")
    return runner


def run(runner, top, module, case, tag, env):
    xml = OUT / f"{tag}.xml"
    log = OUT / f"{tag}.log"
    xml.unlink(missing_ok=True)
    try:
        runner.test(hdl_toplevel=top, test_module=module, testcase=case, test_dir=OUT,
                    results_xml=str(xml), waves=False, log_file=log,
                    extra_env={"PYTHONDONTWRITEBYTECODE": "1", "HBM_OUT": str(OUT), "HBM_N": N,
                               "SEED": SEED, "HBM_TAG": tag, **env})
    except SystemExit as exc:
        if exc.code and not xml.exists():
            raise AssertionError(f"{tag}: код {exc.code}, журнал {log}") from exc
    root = ET.parse(xml).getroot()
    fails = [tc.get("name") for tc in root.iter("testcase")
             if tc.find("failure") is not None or tc.find("error") is not None]
    return fails, log


@pytest.fixture(scope="session")
def runners():
    OUT.mkdir(exist_ok=True)
    return {}


def get(runners, name):
    if name not in runners:
        runners[name] = build(name, [HBM, AFIFO], "otpu_hbm_port", CONFIGS[name]["params"])
    return runners[name]


UNIT = [("base", c) for c in ("random_traffic", "hazard_pairs", "resp_errors", "stream_read",
                              "stream_write", "stream_mixed", "stream_read_lat100")] + \
       [(k, c) for k in ("small", "big") for c in ("random_traffic", "hazard_pairs",
                                                   "resp_errors", "stream_read")] + \
       [("base2", c) for c in ("random_traffic", "hazard_pairs", "resp_errors", "stream_read",
                               "stream_write", "stream_mixed", "stream_read_lat100")] + \
       [(k, c) for k in ("small2", "deep2", "base4") for c in ("random_traffic", "hazard_pairs",
                                                              "resp_errors", "stream_read")] + \
       [("p2ns2", c) for c in ("random_traffic", "hazard_pairs", "resp_errors", "stream_read",
                               "stream_write", "stream_mixed", "stream_read_lat100")] + \
       [("p2ns4", c) for c in ("random_traffic", "hazard_pairs", "resp_errors", "stream_read")] + \
       [(k, c) for k in ("fast2", "fp2", "fp2u") for c in ("random_traffic", "hazard_pairs",
                                                   "resp_errors", "resp_errors_halves",
                                                   "stream_read", "stream_write",
                                                   "stream_mixed", "stream_read_lat100")] + \
       [("fp2u_s4", c) for c in ("random_traffic", "hazard_pairs", "resp_errors",
                                 "resp_errors_halves", "stream_read",
                                 "stream_write", "stream_mixed", "stream_read_lat100",
                                 "reset_full_queues")] + \
       [(k, c) for k in ("lanes2", "fl4u") for c in ("random_traffic", "hazard_pairs",
                                                     "resp_errors", "stream_read", "stream_write",
                                                     "stream_mixed", "stream_read_lat100")] + \
       [(k, c) for k in ("fsmall2", "fodd") for c in ("random_traffic", "hazard_pairs",
                                                      "resp_errors", "stream_read")]


@pytest.mark.parametrize("cfg,case", UNIT)
def test_port(runners, cfg, case):
    fails, log = run(get(runners, cfg), "otpu_hbm_port", "cocotb_hbm_port", case,
                     f"{cfg}_{case}", CONFIGS[cfg]["env"])
    assert not fails, f"{fails}: {log}"


MUTANTS = {
    # голова не ждёт ничего
    "nodep": [("assign h_go  = h_v && h_ok &&", "assign h_go  = h_v &&")],
    # запись не ждёт чтений того же beat (нет WAR)
    "nowar": [("a_rdep <= c_cmd_we[ci] ? ((c_rm & ~r_fr) | (eq_c ? al_rv : '0)) : '0;",
               "a_rdep <= '0;"),
              ("((eq_a && a_we) ? al_rv : '0)", "'0"),
              ("!(eq_a && (al_w || (al_r && a_we)))", "!(eq_a && al_w)")],
    # чтение не ждёт записей того же beat (нет RAW; WAW остаётся)
    "noraw": [("a_wdep <= (c_wm & ~w_fr) | (eq_c ? al_wv : '0);",
               "a_wdep <= c_cmd_we[ci] ? ((c_wm & ~w_fr) | (eq_c ? al_wv : '0)) : '0;"),
              ("(eq_a ? al_wv : '0)", "((eq_a && a_we) ? al_wv : '0)"),
              ("!(eq_a && (al_w || (al_r && a_we)))", "!(eq_a && a_we && (al_w || al_r))")],
}


@pytest.mark.parametrize("mut", list(MUTANTS))
def test_mutant(runners, mut):
    """Испорченный механизм зависимостей обязан быть пойман случайным тестом (по данным)."""
    src = HBM.read_text()
    for x, y in MUTANTS[mut]:
        assert src.count(x) == 1, x
        src = src.replace(x, y)
    path = OUT / f"otpu_hbm_port_{mut}.sv"
    path.write_text(src)
    r = build(f"mutant_{mut}", [path, AFIFO], "otpu_hbm_port", {})
    fails, log = run(r, "otpu_hbm_port", "cocotb_hbm_port", "random_traffic", f"mutant_{mut}",
                     {**CONFIGS["base"]["env"], "HBM_N": "4000"})
    assert fails == ["random_traffic"], f"мутант не пойман: {log}"
    assert "ожидалось" in log.read_text(), f"мутант упал не на данных: {log}"


def test_amap_exhaustive():
    """Все 2^25 beat, 6 наборов параметров: окно канала, взаимно однозначно, 8 псевдоканалов."""
    OUT.mkdir(exist_ok=True)
    mdir = OUT / "amap"
    with open(OUT / "amap.log", "w") as log:
        subprocess.run(["verilator", "--binary", "-O3", *VFLAGS[:3], "--top-module", "tb_amap",
                        "-Mdir", str(mdir), str(SIM / "tb_amap.sv"), str(HBM)], check=True,
                       stdout=log, stderr=subprocess.STDOUT)
        res = subprocess.run([str(mdir / "Vtb_amap")], check=True, capture_output=True, text=True)
        log.write(res.stdout)
    assert "tb_amap: PASS" in res.stdout, res.stdout


# ---------------------------------------------------------------- связка otpu_mem_ch + otpu_hbm_port
SYS = [("random_both", 10000), ("stream_n_read", 10000), ("stream_n_write", 10000),
       ("stream_n_read", 4444), ("stream_n_write", 4444), ("stream_x", 10000),
       # ядро 150 и 200 МГц (TODO «Сначала тракт HBM»: цель 64 Б/такт ядра)
       ("stream_n_read", 6666), ("stream_n_write", 6666), ("stream_n_read", 5000),
       ("stream_n_write", 5000)]


# NS = 2 (сборка платы): те же тесты, ядро 100/150/200/225 МГц
SYS2 = [("random_both", 10000), ("stream_x", 10000)] + \
       [(c, k) for k in (10000, 6666, 5000, 4444) for c in ("stream_n_read", "stream_n_write")]


def sys_case(runners, ns, case, clk_ps, ard=None, lat=None, pcb=None):
    name = ("sys" if ns == 1 else f"sys{ns}") + (f"_ard{ard}" if ard else "") + \
        (f"_p{pcb}" if pcb else "")
    if name not in runners:
        params = {} if ns == 1 else {"NS": ns}
        if ard:
            params["ARD"] = ard
        if pcb:
            params["PCB"] = pcb
        runners[name] = build(name, [SHELL / "otpu_afifo.sv", SHELL / "otpu_mem_ch.sv", HBM,
                                     SIM / "tb_memch_hbm.sv"], "tb_memch_hbm", params)
    env = {**CONFIGS["base"]["env"], "SYS_CLK_PS": str(clk_ps), "HBM_NS": str(ns)}
    if lat:
        env["SYS_HBM_LAT"] = str(lat)
    if pcb:
        env["HBM_PCB"] = str(pcb)
    fails, log = run(runners[name], "tb_memch_hbm", "cocotb_memch_hbm", case,
                     f"{name}_{case}_clk{clk_ps}" + (f"_lat{lat}" if lat else ""), env)
    assert not fails, f"{fails}: {log}"


@pytest.mark.parametrize("case,clk_ps", SYS)
def test_system(runners, case, clk_ps):
    sys_case(runners, 1, case, clk_ps)


@pytest.mark.parametrize("case,clk_ps", SYS2)
def test_system_ns2(runners, case, clk_ps):
    sys_case(runners, 2, case, clk_ps)


# Кредиты чтения otpu_mem_ch (ARD, патч P1): поток чтения ускорителя при задержке HBM 60/100
# тактов uclk, NS = 2, ядро 150 и 200 МГц. Предел -- ARD beat в полёте на задержку тракта.
SYSARD = [(ard, lat, clk) for ard in (64, 128, 256) for lat in (60, 100) for clk in (6666, 5000)]


@pytest.mark.parametrize("ard,lat,clk_ps", SYSARD)
def test_system_ard(runners, ard, lat, clk_ps):
    sys_case(runners, 2, "stream_n_read", clk_ps, ard=ard, lat=lat)


# Канал 1 GiB (PCB = 2, S = 4: восемь каналов), NS = 2, ARD 256: случайный трафик обоих мастеров,
# потоки ускорителя при 200 МГц, XDMA
SYSP2 = [("random_both", 5000), ("stream_x", 5000), ("stream_n_read", 5000),
         ("stream_n_write", 5000)]


@pytest.mark.parametrize("case,clk_ps", SYSP2)
def test_system_pcb2(runners, case, clk_ps):
    sys_case(runners, 2, case, clk_ps, ard=256, pcb=2)
