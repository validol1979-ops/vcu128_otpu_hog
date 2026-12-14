"""The exact production S4 slice uarch, S=1 boundary (not the S=4 hub)."""
import os
import pytest
from test_slice_native import SIM,LIB,rtlsim,exercise_kernel

@pytest.fixture(scope='module',params=[0,1])
def s4_exe(request):
    rtlsim.VFLAGS=['--binary','--timing','-j','1','-O1','-CFLAGS','-O1','-Wno-fatal','-Wno-WIDTHEXPAND','-Wno-WIDTHTRUNC']
    src=[LIB/'rtl'/p for p in rtlsim.RTL_SOURCES+['shell/otpu_afifo.sv','shell/otpu_mem_ch.sv']]
    src += [SIM.parents[1]/'src/hbm/otpu_hbm_port.sv',SIM/'tb_memch_hbm_p2.sv',SIM/'tb_slice_native.sv']
    return request.param,rtlsim.build('tb_slice_native',src,{'URAM':int(os.getenv('OTPU_TEST_URAM','0')),'P2':request.param,'OOO':1,'BOARD_UARCH':1})

@pytest.mark.parametrize('fmt',['fp4','int8'])
@pytest.mark.parametrize('m',[2,4])
def test_s4_legacy(s4_exe,tmp_path,fmt,m):
    exercise_kernel(s4_exe,tmp_path,fmt,17,5,m=m,lat=80,stall=20,board_uarch=True)

def test_s4_shapes(s4_exe,tmp_path):
    shapes=[(4096,32),(12288,32),(4096,96)] if os.getenv('P2_LARGE') else [(64,8)]
    for fmt in ['fp4','int8']:
        for n,kb in shapes:
            for lat in [40,200]:
                r=exercise_kernel(s4_exe,tmp_path/f'{fmt}_{n}_{kb}_{lat}',fmt,n,kb,lat=lat,board_uarch=True)
                assert r['ooo_bursts']>0
