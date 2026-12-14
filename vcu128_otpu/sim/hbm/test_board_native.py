"""One-slice otpu_board control/native glue with the real wide channel fabric."""
import os
import pytest
from test_slice_native import SIM,LIB,rtlsim,exercise_kernel

@pytest.fixture(scope='module',params=[0,1])
def board_exe(request):
    rtlsim.VFLAGS=['--binary','--timing','-j','1','-O1','-CFLAGS','-O1','-Wno-fatal','-Wno-WIDTHEXPAND','-Wno-WIDTHTRUNC']
    src=[LIB/'rtl'/p for p in rtlsim.RTL_SOURCES+['shell/otpu_afifo.sv','shell/otpu_mem_ch.sv',
                                                'shell/otpu_ctrl.sv','shell/otpu_trace.sv','shell/otpu_board.sv']]
    src += [SIM.parents[1]/'src/hbm/otpu_hbm_port.sv',SIM/'tb_memch_hbm_p2.sv',SIM/'tb_board_native.sv']
    return request.param,rtlsim.build('tb_board_native',src,{'URAM':int(os.getenv('OTPU_TEST_URAM','0')),'P2':request.param})

@pytest.mark.parametrize('fmt',['fp4','int8'])
def test_board_load_run_reload(board_exe,tmp_path,fmt):
    exercise_kernel(board_exe,tmp_path,fmt,17,5,lat=80,stall=40,board=True,runs=2)

@pytest.mark.parametrize('lat,stall',[(40,0),(200,40)])
def test_board_sw_invalidation(board_exe,tmp_path,lat,stall):
    exercise_kernel(board_exe,tmp_path,'int8',3,3,lat=lat,stall=stall,coherence=True,board=True)
