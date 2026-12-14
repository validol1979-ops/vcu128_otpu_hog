"""Full kernel with inter-RID reordering and bounded real AXI/HBM service."""
import os
import pytest
from test_slice_native import SIM,LIB,rtlsim,exercise_kernel

def build_ooo(p2,**params):
    rtlsim.VFLAGS=['--binary','--timing','-j',os.getenv('P2_BUILD_JOBS','2'),'-O1','-CFLAGS','-O1','-Wno-fatal','-Wno-WIDTHEXPAND','-Wno-WIDTHTRUNC']
    src=[LIB/'rtl'/p for p in rtlsim.RTL_SOURCES+['shell/otpu_afifo.sv','shell/otpu_mem_ch.sv']]
    src += [SIM.parents[1]/'src/hbm/otpu_hbm_port.sv',SIM/'tb_memch_hbm_p2.sv',SIM/'tb_slice_native.sv']
    return p2,rtlsim.build('tb_slice_native',src,{'P2':p2,'OOO':1,'URAM':int(os.getenv('OTPU_TEST_URAM','0')),**params})

@pytest.fixture(scope='module',params=[0,1])
def ooo_exe(request):return build_ooo(request.param)

@pytest.fixture(scope='module')
def hash_off_exe():return build_ooo(1,CHASH=0)

@pytest.mark.parametrize('fmt',['fp4','int8'])
@pytest.mark.parametrize('lat,stall',[(40,0),(80,20),(150,40),(200,0)])
def test_kernel_ooo(ooo_exe,tmp_path,fmt,lat,stall):
    shapes=[(4096,32),(12288,32),(4096,96)] if os.getenv('P2_LARGE') else [(64,8)]
    for n,kb in shapes:
        r=exercise_kernel(ooo_exe,tmp_path/f'{n}_{kb}',fmt,n,kb,lat=lat,stall=stall)
        assert r['ooo_bursts']>0,'OOO service never reordered a burst'

@pytest.mark.parametrize('lat,stall',[(40,0),(200,40)])
def test_kernel_ooo_invalidation(ooo_exe,tmp_path,lat,stall):
    exercise_kernel(ooo_exe,tmp_path,'int8',3,3,lat=lat,stall=stall,coherence=True)

@pytest.mark.parametrize('fmt',['fp4','int8'])
def test_kernel_chash_off(hash_off_exe,tmp_path,fmt):
    exercise_kernel(hash_off_exe,tmp_path,fmt,17,5,lat=150,stall=40,mixed=True)

def test_kernel_chash_off_cache(hash_off_exe,tmp_path):
    exercise_kernel(hash_off_exe,tmp_path,'int8',3,3,lat=200,stall=40,coherence=True)

def test_kernel_chash_off_n1(hash_off_exe,tmp_path):
    exercise_kernel(hash_off_exe,tmp_path,'fp4',1,3,lat=80,stall=20)
