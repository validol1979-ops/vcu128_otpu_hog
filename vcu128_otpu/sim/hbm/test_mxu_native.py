"""MXU exact ISA + real native, mem_ch, HBM adapters; bounded SV AXI service.

This boundary test does not execute slice LD/QACT/ST/GATHER: ACT/TMEM are snapshots.
"""
import sys,os,re,subprocess
from pathlib import Path
import pytest
import test_step23 as H
sys.path.insert(0,str(H.LIB/'tests'))
from test_mxu_p2 import exercise
from opentpu import rtlsim

@pytest.fixture(scope='module',params=[0] if os.getenv('P2_NATIVE_REFERENCE') else [0,1])
def native_exe(request,tmp_path_factory):
    rtlsim.VFLAGS=['--binary','--timing','-j','2','-O1','-CFLAGS','-O1','-Wno-fatal','-Wno-WIDTHEXPAND','-Wno-WIDTHTRUNC']
    src=[H.LIB/'rtl'/p for p in ['vpu/otpu_fp.sv','vpu/otpu_fpipe.sv','top/otpu_pkg.sv',
         'mxu/otpu_mxu.sv','tech/generic/otpu_tech_dsp.sv','tech/generic/otpu_tech_ram.sv',
         'mem/otpu_native_dram.sv','shell/otpu_afifo.sv','shell/otpu_mem_ch.sv']]
    src += [H.H.HBM,H.H.SIM/'tb_memch_hbm_p2.sv',H.H.SIM/'tb_mxu_native.sv']
    if os.getenv('P2_NATIVE_REFERENCE'):
        tmp=tmp_path_factory.mktemp('reference_sources')
        for index in [6,7,8,9]:
            path=src[index]
            repo=H.LIB if index<9 else H.H.SIM.parents[2]
            commit='c80274598a9e616d8ddd6d99057b510603355fa9' if index<9 else '1915fd21c7f7bb48cb588ab31df7a544ddaa1133'
            data=subprocess.check_output(['git','show',commit+':'+str(path.relative_to(repo))],cwd=repo)
            src[index]=tmp/path.name;src[index].write_bytes(data)
        wrapper=src[-2].read_text().replace(',.RETURN_URAM_MASK(HBM_URAM_MASK)','').replace('.PORT_BIT(WIDE ? 0 : 7), ','').replace(',.TWO_RETURN(WIDE)','').replace(',.RETURN_BRAM(WIDE || PAYLOAD_BRAM)','').replace(',.PAYLOAD_BRAM(PAYLOAD_BRAM)','')
        src[-2]=tmp/'tb_memch_hbm_p2.sv';src[-2].write_text(wrapper)
        top=re.sub(r'\.st_(?:b_read_bytes|a_read_bytes|native_read_bytes|native_return_bytes)\([^)]*\),?','',src[-1].read_text())
        top=top.replace('  otpu_native_dram #(',"  assign abytes[0]='0;assign cmdbytes[0]='0;assign retbytes[0]='0;\n  otpu_native_dram #(",1)
        src[-1]=tmp/'tb_mxu_native.sv';src[-1].write_text(top)
    return request.param,rtlsim.build('tb_mxu_native',src,{'URAM':int(os.getenv('OTPU_TEST_URAM','0')),'P2':request.param})

@pytest.mark.parametrize('fmt',['fp4','int8'])
@pytest.mark.parametrize('n,kb,m,lat,stall',[(17,5,1,40,0),(3,3,1,80,20),(16,32,1,150,40),(2,1,1,200,0),
                                          (17,5,2,80,20),(17,5,4,150,40)])
def test_mxu_native(native_exe,tmp_path,fmt,n,kb,m,lat,stall):
    exercise(native_exe,tmp_path,fmt=fmt,n=n,kb=kb,m=m,lat=lat,stall=stall)

def test_mxu_native_large(native_exe,tmp_path):
    shapes=[(4096,32),(12288,32),(4096,96)] if os.getenv('P2_LARGE') else [(64,8)]
    for fmt in ['fp4','int8']:
        for n,kb in shapes:
            exercise(native_exe,tmp_path/f'{fmt}_{n}_{kb}',fmt=fmt,n=n,kb=kb,lat=40)

@pytest.mark.parametrize('fmt',['fp4','int8'])
def test_mxu_native_mode_switch(native_exe,tmp_path,fmt):
    exercise(native_exe,tmp_path,fmt=fmt,n=17,kb=5,lat=80,stall=40,mixed=True)

@pytest.mark.parametrize('m',[2,4])
def test_mxu_native_large_legacy(native_exe,tmp_path,m):
    shapes=[(4096,32),(12288,32),(4096,96)] if os.getenv('P2_LARGE') else [(64,8)]
    for fmt in ['fp4','int8']:
        for n,kb in shapes:
            exercise(native_exe,tmp_path/f'{fmt}_{m}_{n}_{kb}',fmt=fmt,n=n,kb=kb,m=m,lat=40)
