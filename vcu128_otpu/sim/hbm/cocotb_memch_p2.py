"""Два native read contexts через настоящий mem_ch/HBM adapter, без платы."""
import os,random,json
from collections import deque
from pathlib import Path
import cocotb
from cocotb.triggers import RisingEdge,ReadOnly,Timer
from cocotb.utils import get_sim_time
import cocotb_memch_hbm as B
from hbm_model import Cfg

WIDE=int(os.getenv('P2_WIDE','1'))
LAT=int(os.getenv('P2_LAT','40'))
STALL=int(os.getenv('P2_STALL','0'))
N=int(os.getenv('HBM_N','3000'))

class Reader:
    def __init__(self,dut,ref,rng):
        self.d,self.ref,self.rng=dut,ref,rng
        self.q=deque();self.exp=deque();self.cv=0;self.reads=0;self.returns=0;self.errors=[]
        self.first=self.last=None;self.enabled=True;self.max_inflight=0
    def drive(self):
        if not self.enabled:self.d.n2_cvalid.value=0;return
        if not self.cv and self.q and self.rng.random()>=STALL/100:self.cv=1
        self.d.n2_cvalid.value=self.cv
        if self.cv:self.d.n2_caddr.value=self.q[0]
    def sample(self):
        if not self.enabled:return
        if self.cv and int(self.d.n2_cready.value):
            a=self.q.popleft();self.exp.append((a,self.ref.get(a)));self.cv=0;self.reads+=1
            if self.first is None:self.first=get_sim_time('ns')
        if int(self.d.n2_rvalid.value):
            assert self.exp,'unrequested secondary response'
            a,e=self.exp.popleft();got=int(self.d.n2_rdata.value)
            assert got==e,f'secondary {a:x}: got {got:x}, expected {e:x}'
            self.returns+=1;self.last=get_sim_time('ns')
        self.max_inflight=max(self.max_inflight,len(self.exp))
    def done(self):return not self.q and not self.exp and not self.cv

async def setup(dut):
    dut.n2_cvalid.value=0;dut.n2_caddr.value=0
    if STALL:
        cfg=Cfg(rlat=(LAT,LAT+50),wlat=(LAT,LAT+50),p_arready=1-STALL/100,
                p_awready=1-STALL/100,p_wready=1-STALL/100,p_rgap=STALL/100,interleave=True)
    else:cfg=Cfg.fast(LAT)
    env,axi=await B.setup(dut,cfg,B.SEED)
    reader=Reader(dut,env.ref,random.Random(7919))
    async def loop():
        while not env.stop:
            await RisingEdge(dut.clk);reader.drive();await ReadOnly();reader.sample()
    cocotb.start_soon(loop())
    env.max_axi_pending=[0]*len(env.model.ports)
    async def monitor():
        while not env.stop:
            await RisingEdge(dut.uclk);await ReadOnly()
            for i,p in enumerate(env.model.ports):
                env.max_axi_pending[i]=max(env.max_axi_pending[i],len(p.rq)+len(p.rr))
    cocotb.start_soon(monitor())
    return env,axi,reader

async def wait_all(env,rd,timeout=2e7):
    begin=get_sim_time('ns')
    while not env.n.done() or not rd.done() or env.n.wdone != env.n.n_wr:
        await RisingEdge(env.dut.clk)
        assert not env.n.errors,env.n.errors
        assert get_sim_time('ns')-begin<timeout,'drain timeout'
    await B.wait_idle(env)

@cocotb.test()
async def two_read_streams(dut):
    env,axi,rd=await setup(dut)
    env.n.p_cvalid=1-STALL/100
    start=get_sim_time('ns')
    env.n.start(B.n_reads(range(2*N if not WIDE else N)))
    if WIDE:rd.q.extend(range(1<<20,(1<<20)+N))
    await wait_all(env,rd)
    elapsed=get_sim_time('ns')-start
    env.stop=True
    assert env.n.n_rdata+rd.returns==2*N
    assert not WIDE or env.cdiag['rv2']>0,'no two-return cycles'
    record=B.finish(env,'two_read_streams',dict(wide=WIDE,lat=LAT,stall=STALL,
        secondary_reads=rd.reads,secondary_returns=rd.returns,dual_cycles=env.cdiag['rv2'],
        secondary_max_inflight=rd.max_inflight,max_axi_pending=env.max_axi_pending,
        elapsed_ns=elapsed,channel_GBps=2*N*64/elapsed))

@cocotb.test()
async def mixed_and_cross_read(dut):
    env,axi,rd=await setup(dut)
    rng=env.rng
    hot=list(range(64))+[rng.randrange(1<<16) for _ in range(32)]
    env.n.start(B.n_rand(rng,N,hot))
    if WIDE:rd.q.extend((1<<20)+rng.randrange(4096) for _ in range(N))
    stats=dict(xw=0,xr=0,xw_bytes=0,xr_bytes=0);errors=[]
    worker=cocotb.start_soon(B.x_worker(axi,env.ref,random.Random(17),B.XBASE,0x10000,
                                       max(8,N//100),stats,errors))
    await wait_all(env,rd);await worker;await B.wait_idle(env)
    if WIDE:
        rd.q.extend(sorted(env.ref.m))
        await wait_all(env,rd)
    for a in list(env.ref.m)[:64]:
        assert bytes((await axi.read(a*64,64)).data)==env.ref.read_bytes(a*64,64)
    await B.wait_idle(env);env.stop=True
    assert not errors,errors
    B.finish(env,'mixed_and_cross_read',dict(secondary_reads=rd.reads,secondary_returns=rd.returns,
              dual_cycles=env.cdiag['rv2'],x=stats))

@cocotb.test()
async def reset_read_phases(dut):
    """Short core resets while AXI remains live: discard old epochs and drain IDs.

    Includes command CDC, late R, and split 256-bit words. Writes are covered by
    mixed_and_cross_read, but an interrupted RMW is not a gate closed here.
    """
    env,axi,rd=await setup(dut)
    class Suspended:
        def drive(self):
            dut.n_cvalid.value=0;dut.n_wvalid.value=0
        def sample(self):pass
    resets=[]
    for delay in [1,4,13,37,79,151,233]:
        env.n.start(B.n_reads(range(1024)))
        if WIDE:rd.q.extend(range(1<<20,(1<<20)+1024))
        for _ in range(delay):await RisingEdge(dut.clk)
        await Timer(1,unit='ns')
        resets.append(dict(delay=delay,accepted=env.n.n_rd,returned=env.n.n_rdata,
                           secondary_accepted=rd.reads,secondary_returned=rd.returns,
                           axi_pending=sum(len(p.rq)+len(p.rr) for p in env.model.ports)))
        env.n=Suspended();rd.enabled=False
        dut.n_cvalid.value=0;dut.n_wvalid.value=0;dut.n2_cvalid.value=0;dut.rst.value=1
        await Timer(7,unit='ns');dut.rst.value=0
        # Held contexts must absorb even LAT200 R before admitting a new epoch.
        await Timer(5000,unit='ns')
        assert not int(dut.n_rvalid.value) and not int(dut.n2_rvalid.value)
        env.n=B.NMaster(dut,random.Random(delay),env.ref)
        rd.q.clear();rd.exp.clear();rd.cv=0;rd.reads=rd.returns=0;rd.enabled=True
        env.n.start(B.n_reads(range(256)))
        if WIDE:rd.q.extend(range((1<<20)+8192,(1<<20)+8448))
        await wait_all(env,rd)
    env.stop=True
    assert any(r['axi_pending'] for r in resets),'reset never hit pending AXI reads'
    B.finish(env,'reset_read_phases',dict(resets=resets,secondary_reads=rd.reads,secondary_returns=rd.returns))
