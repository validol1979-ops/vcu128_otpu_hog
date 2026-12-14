"""P4: основной контекст n и NRC контекстов только чтения через otpu_mem_ch_p4 и otpu_hbm_port LANES
(4 линии, AXI 450 МГц при HBM_FAST=1), без платы. Образец -- cocotb_memch_p2.py."""
import os
import random
from collections import deque

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge, Timer
from cocotb.utils import get_sim_time

import cocotb_memch_hbm as B
from hbm_model import Cfg

LAT = int(os.getenv('P4_LAT', '40'))        # задержка модели HBM, в тактах её такта
STALL = int(os.getenv('P4_STALL', '0'))
N = int(os.getenv('HBM_N', '3000'))
NRC = int(os.getenv('P4_NRC', '3'))
M512 = (1 << 512) - 1
BASE = 1 << 20                              # область контекста i: BASE * (i + 1)


class Readers:
    """NRC контекстов чтения: каждый -- очередь адресов, ответы в порядке команд."""

    def __init__(self, dut, ref, rng):
        self.d, self.ref, self.rng = dut, ref, rng
        self.q = [deque() for _ in range(NRC)]
        self.exp = [deque() for _ in range(NRC)]
        self.cv = [0] * NRC
        self.reads = [0] * NRC
        self.returns = [0] * NRC
        self.enabled = True
        self.t0 = [None] * NRC
        self.t1 = [None] * NRC
        self.tacc = [None] * NRC

    def drive(self):
        v = a = 0
        if self.enabled:
            for i in range(NRC):
                if not self.cv[i] and self.q[i] and self.rng.random() >= STALL / 100:
                    self.cv[i] = 1
                if self.cv[i]:
                    v |= 1 << i
                    a |= self.q[i][0] << (25 * i)
        self.d.n2_cvalid.value = v
        self.d.n2_caddr.value = a

    def sample(self):
        if not self.enabled:
            return
        rdy = self.d.n2_cready.value.to_unsigned()
        rv = self.d.n2_rvalid.value.to_unsigned()
        data = self.d.n2_rdata.value.to_unsigned() if rv else 0
        for i in range(NRC):
            if self.cv[i] and (rdy >> i) & 1:
                b = self.q[i].popleft()
                self.exp[i].append((b, self.ref.get(b)))
                self.cv[i] = 0
                self.reads[i] += 1
                self.tacc[i] = get_sim_time('ns')
            if (rv >> i) & 1:
                assert self.exp[i], f'контекст {i}: ответ без запроса'
                b, e = self.exp[i].popleft()
                got = (data >> (512 * i)) & M512
                assert got == e, f'контекст {i}, beat {b:x}: прочитано {got:x}, ожидалось {e:x}'
                self.returns[i] += 1
                self.t1[i] = get_sim_time('ns')
                if self.t0[i] is None:
                    self.t0[i] = self.t1[i]

    def done(self):
        return not any(self.q) and not any(self.exp) and not any(self.cv)

    def clear(self):
        for i in range(NRC):
            self.q[i].clear()
            self.exp[i].clear()
            self.cv[i] = 0
            self.reads[i] = self.returns[i] = 0


async def setup(dut):
    dut.n2_cvalid.value = 0
    dut.n2_caddr.value = 0
    if STALL:
        cfg = Cfg(rlat=(LAT, LAT + 50), wlat=(LAT, LAT + 50), p_arready=1 - STALL / 100,
                  p_awready=1 - STALL / 100, p_wready=1 - STALL / 100, p_rgap=STALL / 100,
                  interleave=True)
    else:
        cfg = Cfg.fast(LAT)
    env, axi = await B.setup(dut, cfg, B.SEED)
    rd = Readers(dut, env.ref, random.Random(7919))

    async def loop():
        while not env.stop:
            await RisingEdge(dut.clk)
            rd.drive()
            await ReadOnly()
            rd.sample()
    cocotb.start_soon(loop())
    return env, axi, rd


async def wait_all(env, rd, timeout=4e7):
    begin = get_sim_time('ns')
    while not env.n.done() or not rd.done() or env.n.wdone != env.n.n_wr:
        await RisingEdge(env.dut.clk)
        assert not env.n.errors, env.n.errors
        assert get_sim_time('ns') - begin < timeout, 'не дождались конца'
    await B.wait_idle(env)


@cocotb.test()
async def four_read_streams(dut):
    """n и NRC контекстов читают каждый свою последовательную область: полоса канала."""
    env, axi, rd = await setup(dut)
    env.n.p_cvalid = 1 - STALL / 100
    start = get_sim_time('ns')
    env.n.start(B.n_reads(range(N)))
    for i in range(NRC):
        rd.q[i].extend(range(BASE * (i + 1), BASE * (i + 1) + N))
    await wait_all(env, rd)
    elapsed = get_sim_time('ns') - start
    env.stop = True
    total = env.n.n_rdata + sum(rd.returns)
    assert total == (NRC + 1) * N, (env.n.n_rdata, rd.returns)
    B.finish(env, 'four_read_streams', dict(
        lat=LAT, stall=STALL, nrc=NRC, ctx_reads=rd.reads, ctx_returns=rd.returns,
        multi_return_cycles=env.cdiag['rv2'], elapsed_ns=elapsed, start_ns=start,
        ctx_first_ns=rd.t0, ctx_last_ns=rd.t1, ctx_last_accept_ns=rd.tacc,
        n_first_last=[getattr(env.n, 't_first', None), getattr(env.n, 't_last', None)],
        channel_GBps=round(total * 64 / elapsed, 2)))


@cocotb.test()
async def mixed_and_cross_read(dut):
    """n: случайные чтения/записи (в т. ч. частичные -- RMW) по горячим beat; контексты читают
    ту же область; XDMA пишет и читает рядом; в конце контексты перечитывают всё записанное."""
    env, axi, rd = await setup(dut)
    rng = env.rng
    hot = list(range(64)) + [rng.randrange(1 << 16) for _ in range(32)]
    env.n.start(B.n_rand(rng, N, hot))
    for i in range(NRC):
        rd.q[i].extend(BASE + rng.randrange(4096) for _ in range(N // 2))
    stats = dict(xw=0, xr=0, xw_bytes=0, xr_bytes=0)
    errors = []
    worker = cocotb.start_soon(B.x_worker(axi, env.ref, random.Random(17), B.XBASE, 0x10000,
                                          max(8, N // 100), stats, errors))
    await wait_all(env, rd)
    await worker
    await B.wait_idle(env)
    beats = sorted(env.ref.m)
    for i in range(NRC):
        rd.q[i].extend(beats[i::NRC])
    await wait_all(env, rd)
    for a in list(env.ref.m)[:64]:
        assert bytes((await axi.read(a * 64, 64)).data) == env.ref.read_bytes(a * 64, 64)
    await B.wait_idle(env)
    env.stop = True
    assert not errors, errors
    B.finish(env, 'mixed_and_cross_read', dict(ctx_reads=rd.reads, ctx_returns=rd.returns,
                                               multi_return_cycles=env.cdiag['rv2'], x=stats))


@cocotb.test()
async def reset_read_phases(dut):
    """Короткие сбросы ядра при живом AXI: старые эпохи отброшены, ID дочитаны (как P2)."""
    env, axi, rd = await setup(dut)

    class Suspended:
        def drive(self):
            dut.n_cvalid.value = 0
            dut.n_wvalid.value = 0

        def sample(self):
            pass
    resets = []
    for delay in [1, 4, 13, 37, 79, 151, 233]:
        env.n.start(B.n_reads(range(1024)))
        for i in range(NRC):
            rd.q[i].extend(range(BASE * (i + 1), BASE * (i + 1) + 1024))
        for _ in range(delay):
            await RisingEdge(dut.clk)
        await Timer(1, unit='ns')
        resets.append(dict(delay=delay, accepted=env.n.n_rd, returned=env.n.n_rdata,
                           ctx_accepted=list(rd.reads), ctx_returned=list(rd.returns),
                           axi_pending=sum(len(p.rq) + len(p.rr) for p in env.model.ports)))
        env.n = Suspended()
        rd.enabled = False
        dut.n_cvalid.value = 0
        dut.n_wvalid.value = 0
        dut.n2_cvalid.value = 0
        dut.rst.value = 1
        await Timer(7, unit='ns')
        dut.rst.value = 0
        await Timer(5000, unit='ns')
        assert not int(dut.n_rvalid.value) and not dut.n2_rvalid.value.to_unsigned()
        env.n = B.NMaster(dut, random.Random(delay), env.ref)
        rd.clear()
        rd.enabled = True
        env.n.start(B.n_reads(range(256)))
        for i in range(NRC):
            rd.q[i].extend(range(BASE * (i + 1) + 8192, BASE * (i + 1) + 8448))
        await wait_all(env, rd)
    env.stop = True
    assert any(r['axi_pending'] for r in resets), 'сброс ни разу не застал чтения в HBM'
    B.finish(env, 'reset_read_phases', dict(resets=resets, ctx_reads=rd.reads,
                                            ctx_returns=rd.returns))
