"""P4 (этап 2): otpu_mem_ch_p4 + otpu_hbm_port LANES, настоящая модель AXI HBM, без пропусков.
RTL библиотеки -- P4_LIBRARY (рабочая копия с патчем P4), по умолчанию копия проекта."""
import os
from pathlib import Path

import pytest
from cocotb_tools import runner as R

import test_hbm as H

R.MAX_PARALLEL_BUILD_JOBS = 1
LIB = Path(os.environ.get('P4_LIBRARY', H.SRC / 'otpu-fesens'))
SHELL = LIB / 'rtl/shell'
OUT = Path(os.environ.get('HBM_P4_OUT', H.SIM / 'out_p4'))
OUT.mkdir(parents=True, exist_ok=True)
H.OUT = OUT


@pytest.fixture(scope='module')
def runners():
    return {}


# fast: AXI 450 (URAM слотов, WD 64/WQ 16); bram: BRAM payload FIFO mem_ch
# ext: возвраты за пересечением SLR (otpu_slr_x2, xs ступеней aclk) в otpu_mem_ret4
@pytest.mark.parametrize('fast,bram,ext,xs', [(1, 1, 0, 2), (1, 0, 0, 2), (0, 1, 0, 2), (1, 1, 1, 2),
                                              (1, 1, 1, 3), (1, 0, 1, 4), (1, 1, 1, 5)])
@pytest.mark.parametrize('lat,stall', [(40, 0), (80, 20), (200, 0), (300, 40)])
def test_p4_channel(runners, fast, bram, ext, xs, lat, stall):
    name = f'p4_f{fast}_b{bram}' + (f'_x{xs}' if ext else '')
    if name not in runners:
        runners[name] = H.build(name, [SHELL / 'otpu_afifo.sv', SHELL / 'otpu_mem_ch.sv', H.HBM,
                                       H.SRC / 'otpu_slr_x2.sv', H.SIM / 'tb_memch_hbm_p4.sv'],
                                'tb_memch_hbm_p4',
                                dict(FAST=fast, PAYLOAD_BRAM=bram, NS=2, PCB=2, ARD=256, RD=128,
                                     EXT=ext, XS=xs))
    env = dict(HBM_NS='2', HBM_PCB='2', HBM_TWO_RETURN='1', HBM_FAST=str(fast), SYS_CLK_PS='5000',
               P4_LAT=str(lat), P4_STALL=str(stall), HBM_N='3000')
    for case in ['four_read_streams', 'mixed_and_cross_read', 'reset_read_phases']:
        failed, log = H.run(runners[name], 'tb_memch_hbm_p4', 'cocotb_memch_p4', case,
                            f'{name}_l{lat}_s{stall}_{case}', env)
        assert not failed, f'{failed}: {log}'
