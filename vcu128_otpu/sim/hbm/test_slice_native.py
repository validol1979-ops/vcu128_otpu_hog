"""Full one-slice kernel with actual loader, DMA/QACT/MM/GATHER/ST and HBM adapters.

S=1 tests one S4-width slice (4 columns), not the full S=4 collective fabric.
"""
import sys,os,json,re,hashlib
from pathlib import Path
import numpy as np
import pytest
SIM=Path(__file__).resolve().parent
LIB=Path(os.getenv('P2_LIBRARY',SIM.parents[2].parent/'s4_wide_rtl_20261103-lib'))
sys.path.insert(0,str(LIB))
from opentpu import Config,isa as I,quant as Q,rtlsim
from opentpu.isasim import Machine

@pytest.fixture(scope='module',params=[0,1])
def kernel_exe(request):
    rtlsim.VFLAGS=['--binary','--timing','-j','2','-O1','-CFLAGS','-O1','-Wno-fatal','-Wno-WIDTHEXPAND','-Wno-WIDTHTRUNC']
    src=[LIB/'rtl'/p for p in rtlsim.RTL_SOURCES+['shell/otpu_afifo.sv','shell/otpu_mem_ch.sv']]
    src += [SIM.parents[1]/'src/hbm/otpu_hbm_port.sv',SIM/'tb_memch_hbm_p2.sv',SIM/'tb_slice_native.sv']
    return request.param,rtlsim.build('tb_slice_native',src,{'URAM':int(os.getenv('OTPU_TEST_URAM','0')),'P2':request.param})

def exercise_kernel(exe,path,fmt='fp4',n=17,kb=5,m=1,lat=40,stall=0,coherence=False,mixed=False,board=False,runs=1,board_uarch=False):
    p2,binary=exe
    path.mkdir(parents=True,exist_ok=True)
    rng=np.random.default_rng(931+n+kb+m)
    x=rng.standard_normal((1,kb*128)).astype(np.float32)
    signs=np.where(np.arange(kb*128)%2,-1,1).astype(np.float32)
    x=np.concatenate([x,-x,x*signs,-x*signs])
    weights,scales=Q.quantize_mxu(rng.standard_normal((n,kb*128)).astype(np.float32),fmt,128)
    wa=1<<19;rs=((weights.shape[1]+127)//128)*128+128
    sa=(wa+n*rs+255)//128*128;srs=scales.shape[1]+(0 if coherence else 4 if fmt=='int8' else 8)
    oa=(sa+n*srs+4095)//128*128+128
    nb=1<<max(20,(oa+m*n*4+4096).bit_length())
    cfg=Config(S=1,D=128,MCOLS=4,ACT_BLOCKS=128 if board_uarch else 256,TMEM_WORDS=65536,IMEM_WORDS=32768 if board_uarch else 4096,DRAM_BYTES=nb,PAIR=True)
    img=np.zeros(nb,np.uint8);img[:x.nbytes]=x.view(np.uint8).ravel()
    for row in range(n):
        img[wa+row*rs:wa+row*rs+weights.shape[1]]=weights[row]
        img[sa+row*srs:sa+row*srs+scales.shape[1]]=scales[row]
    out=0;gdst=m*(n+8)+128
    assert gdst+m*n<65536
    prog=[I.ld(0,0,x.size),I.qact(0,4,1,kb,kb*128),
          I.mm(wa,sa,out,n,kb,rs,n+8,m,1,srs,wf=Q.mxu_wf(fmt),pair=fmt=='fp4' and m<=2),
          I.gather(out,gdst,m,n,n+8,n,m*n),I.st(oa,gdst,m*n),I.halt()]
    if coherence:
        assert fmt=='int8' and n<=4
        # Replace Sw and block offsets through the real SW gather/RMW path.
        # A2 may retain old cached scale lines from the first MM until this write.
        prog[3:3]=[I.qst(0,wa,sa,n,kb,kb*128,rs,1),prog[2]]
    if mixed:
        for rows in [4,1,2,1]:
            prog.insert(-3,I.mm(wa,sa,out,n,kb,rs,n+8,rows,1,srs,
                        wf=Q.mxu_wf(fmt),pair=fmt=='fp4' and rows<=2))
    code=I.assemble(prog).view(np.uint8)
    img[0x40000:0x40000+len(code)]=code
    img.tofile(path/'dram.bin')
    want=Machine(cfg,[prog],[img.copy()]).run().slices[0]
    result=rtlsim.run_sim([binary,f'+dir={path}',f'+nb={nb}',f'+ncmd={len(prog)}',f'+lat={lat}',f'+stall={stall}',f'+runs={runs}',f'+max_cycles={10000000 if n>=4096 else 100000}','+boot'],timeout=600)
    log=result.stdout+result.stderr;(path/'run.log').write_text(log)
    assert result.returncode==0 and 'PASS full' in log,log[-5000:]
    got=np.zeros(0,np.uint32)
    if not board:
        got=np.array([int(v,16) for v in (path/'tmem_0.hex').read_text().split()],np.uint32)
        bad=np.flatnonzero(got!=want.tmem)
        assert not len(bad),[(int(i),hex(int(got[i])),hex(int(want.tmem[i]))) for i in bad[:8]]
    mem=np.fromfile(path/'dram_out.bin',np.uint8)
    assert np.array_equal(mem,want.dram),'full DRAM mismatch: '+str(np.flatnonzero(mem!=want.dram)[:16])
    cycles,ins=map(int,re.search(r'KERNEL p2=\d+ cycles=(\d+) instructions=(\d+)',log).groups())
    ooo=sum(map(int,re.findall(r'OOO ch=\d+ ax=\d+ bursts=(\d+)',log)))
    record=dict(uram=int(os.getenv('OTPU_TEST_URAM','0')),profile='target_s4' if board_uarch else 'prototype',ooo_bursts=ooo,level='board' if board else 'slice',runs=runs,p2=p2,coherence=coherence,mixed=mixed,fmt=fmt,n=n,k=kb*128,m=m,lat=lat,stall=stall,cycles=cycles,instructions=ins,
                weight_bytes=n*((kb+1)//2 if fmt=='fp4' else kb)*128,
                weight_GBps=n*((kb+1)//2 if fmt=='fp4' else kb)*128/(cycles*5),
                tmem_words_checked=len(got),dram_bytes_checked=len(mem),
                tmem_sha256=hashlib.sha256(got.tobytes()).hexdigest(),dram_sha256=hashlib.sha256(mem.tobytes()).hexdigest())
    print(json.dumps(record))
    if os.getenv('P2_KERNEL_EVIDENCE'):
        target=Path(os.environ['P2_KERNEL_EVIDENCE']);target.mkdir(parents=True,exist_ok=True)
        with (target/'kernels.jsonl').open('a') as f:f.write(json.dumps(record)+'\n')
    return record

@pytest.mark.parametrize('fmt',['fp4','int8'])
@pytest.mark.parametrize('n,kb,m,lat,stall',[(17,5,1,40,0),(3,3,1,80,20),(16,32,1,150,40),(2,1,1,200,0),
                                          (17,5,2,80,20),(17,5,4,150,40)])
def test_full_kernel(kernel_exe,tmp_path,fmt,n,kb,m,lat,stall):
    exercise_kernel(kernel_exe,tmp_path,fmt,n,kb,m,lat,stall)

def test_full_kernel_large(kernel_exe,tmp_path):
    shapes=[(4096,32),(12288,32),(4096,96)] if os.getenv('P2_LARGE') else [(64,8)]
    for fmt in ['fp4','int8']:
        for n,kb in shapes:
            for lat in [40,200]:
                exercise_kernel(kernel_exe,tmp_path/f'{fmt}_{n}_{kb}_{lat}',fmt,n,kb,lat=lat)

@pytest.mark.parametrize('lat,stall',[(40,0),(80,20),(150,40),(200,40)])
def test_full_kernel_sw_invalidation(kernel_exe,tmp_path,lat,stall):
    exercise_kernel(kernel_exe,tmp_path,'int8',3,3,lat=lat,stall=stall,coherence=True)

@pytest.mark.parametrize('fmt',['fp4','int8'])
def test_full_kernel_mode_switch(kernel_exe,tmp_path,fmt):
    exercise_kernel(kernel_exe,tmp_path,fmt,17,5,lat=80,stall=40,mixed=True)
