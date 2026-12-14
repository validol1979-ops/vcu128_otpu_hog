"""S4 P2 + HBM AXI 400 МГц (otpu1g_s4): otpu_mem_ch_p2 + otpu_hbm_port AXI_FAST, как в
верхнем модуле (RD 128, URAM слотов, WD 64, WQ 16), модель HBM в aclk; все случаи P2, без пропусков."""
import os
from pathlib import Path
import pytest
from cocotb_tools import runner as R
import test_hbm as H
R.MAX_PARALLEL_BUILD_JOBS = 1
LIB = Path(os.environ.get('P2_LIBRARY', H.SRC / 'otpu-fesens'))
SHELL = LIB / 'rtl/shell'
OUT = Path(os.environ.get('HBM_P2F_OUT', H.SIM / 'out_p2fast'))
OUT.mkdir(parents=True, exist_ok=True)
H.OUT = OUT


@pytest.fixture(scope='module')
def runners():
    return {}


@pytest.mark.parametrize('umask', [15, 0])
@pytest.mark.parametrize('lat,stall', [(40, 0), (80, 20), (200, 0), (300, 40)])
def test_p2_fast(runners, umask, lat, stall):
    name = f'p2f_u{umask}'
    if name not in runners:
        runners[name] = H.build(name, [SHELL / 'otpu_afifo.sv', SHELL / 'otpu_mem_ch.sv', H.HBM,
                                       H.SIM / 'tb_memch_hbm_p2.sv'], 'tb_memch_hbm_p2',
                                dict(FAST=1, WIDE=1, PAYLOAD_BRAM=1, NS=2, PCB=2, ARD=256, RD=128,
                                     HBM_URAM_MASK=umask))
    env = dict(HBM_NS='2', HBM_PCB='2', HBM_TWO_RETURN='1', HBM_FAST='1', SYS_CLK_PS='5000', SYS_UCLK_PS='5000', SYS_XCLK_PS='8000',
               P2_WIDE='1', P2_LAT=str(lat), P2_STALL=str(stall), HBM_N='3000')
    for case in ['two_read_streams', 'mixed_and_cross_read', 'reset_read_phases']:
        failed, log = H.run(runners[name], 'tb_memch_hbm_p2', 'cocotb_memch_p2', case,
                            f'{name}_l{lat}_s{stall}_{case}', env)
        assert not failed, f'{failed}: {log}'
