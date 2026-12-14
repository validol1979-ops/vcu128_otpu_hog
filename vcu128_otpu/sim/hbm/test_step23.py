"""Частные этапы2–3: отдельные сборки, настоящий AXI HBM model, никаких skipped."""
import os
from pathlib import Path
import pytest
import test_hbm as H
from cocotb_tools import runner as R
R.MAX_PARALLEL_BUILD_JOBS=1
LIB=Path(os.environ.get('P2_LIBRARY',H.SIM.parents[2].parent/'s4_wide_rtl_20261103-lib'))
SHELL=LIB/'rtl/shell'
OUT=Path(os.environ.get('HBM_STEP23_OUT',H.SIM/'out_step23'))
OUT.mkdir(parents=True,exist_ok=True)
H.OUT=OUT

@pytest.fixture(scope='module')
def runners():return {}

@pytest.mark.parametrize('wide,bram,rd,umask',[(0,0,32,0),(0,1,32,0),(1,1,64,0),(1,1,128,0),(1,0,128,0),(1,1,128,5),(1,1,128,15)])
@pytest.mark.parametrize('lat,stall',[(40,0),(80,20),(150,40),(200,0)])
def test_wide_channel(runners,wide,bram,rd,umask,lat,stall):
    name=f'p2_w{wide}_b{bram}_rd{rd}_u{umask}'
    if name not in runners:
        runners[name]=H.build(name,[SHELL/'otpu_afifo.sv',SHELL/'otpu_mem_ch.sv',H.HBM,
                                   H.SIM/'tb_memch_hbm_p2.sv'],'tb_memch_hbm_p2',
                              dict(WIDE=wide,PAYLOAD_BRAM=bram,NS=2,PCB=2,ARD=256,RD=rd,HBM_URAM_MASK=umask))
    env=dict(HBM_NS='2',HBM_PCB='2',HBM_TWO_RETURN=str(wide),SYS_CLK_PS='5000',
             P2_WIDE=str(wide),P2_LAT=str(lat),P2_STALL=str(stall),HBM_N='3000')
    for case in ['two_read_streams','mixed_and_cross_read','reset_read_phases']:
        failed,log=H.run(runners[name],'tb_memch_hbm_p2','cocotb_memch_p2',case,
                        f'{name}_l{lat}_s{stall}_{case}',env)
        assert not failed,f'{failed}: {log}'
