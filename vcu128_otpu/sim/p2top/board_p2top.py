"""Reproduce full four-SID ISA/RTL comparisons; no physical board access.

All build/run files must live on NVMe (pass --work under build/).
"""
import argparse, hashlib, json, os, re, shutil, sys, tempfile, time, subprocess
from configparser import ConfigParser
from pathlib import Path
import numpy as np
from unittest.mock import patch

SIM = Path(__file__).resolve().parent
LIB = Path(os.environ['P2_LIBRARY'])
sys.path.insert(0, str(LIB))
sys.path.insert(0, str(SIM.parents[1] / 'tools'))
import phase_bench as phase
from opentpu import Config, isa as I, rtlsim
from opentpu.isasim import Machine, Slice


def memory_gate():
    while True:
        subprocess.run(['free', '-g'], check=True)
        with open('/proc/meminfo') as f:
            available = next(int(line.split()[1]) for line in f if line.startswith('MemAvailable:'))
        if available >= 12 * 1024 * 1024:
            return
        print('Available memory below 12 GiB; waiting 120 seconds', flush=True)
        time.sleep(120)


def build(p2, work, sparse=0, write_window=1, dram_bytes=None, board_source=None):
    hog = ConfigParser()
    hog.read(SIM.parents[2] / 'Top/otpu1g_s4/hog.conf')
    expected = {'S': '4', 'P2': str(p2), 'F450': '1', 'HBM_400': '1', 'CORE_DIV8': '48',
                'CORE_KHZ': '200000', 'ARCH_HASH': "32'hf83fc219"}
    for name, value in expected.items():
        if hog.get('generics', name) != value:
            raise ValueError(f'Board parameter {name} differs from the P2 simulation profile')
    rtlsim.BUILD = work / 'verilator'
    # Keep one compiler job, split the generated C++ for the banked XPM board.
    rtlsim.VFLAGS = ['--binary', '--timing', '-j', '1', '--output-groups', '16', '-O1', '-CFLAGS', '-O1',
                     '-Wno-fatal', '-Wno-WIDTHEXPAND', '-Wno-WIDTHTRUNC']
    if models := os.environ.get('OTPU_VIVADO_FILELIST'):
        rtlsim.VFLAGS += ['-f', str(Path(models).resolve()), '-Wno-lint', '-Wno-style']
    rtl = SIM.parents[1]/'src/otpu-fesens/rtl'
    src = [rtl/s for s in rtlsim.RTL_SOURCES + [
        'shell/otpu_afifo.sv', 'shell/otpu_mem_ch.sv', 'shell/otpu_ctrl.sv',
        'shell/otpu_board.sv'] if (rtl/s).exists()]
    src += [SIM.parents[1]/'src/lib/verilog-axi/rtl/axi_register.v', SIM.parents[1]/'src/lib/verilog-axi/rtl/axi_register_rd.v', SIM.parents[1]/'src/lib/verilog-axi/rtl/axi_register_wr.v', SIM.parents[1]/'src/vcu128_xreg.sv', rtl/'shell/otpu_axi_split2.sv', SIM.parents[1]/'src/otpu_bcu_sys_p2.sv', SIM.parents[1]/'src/hbm/otpu_hbm_port.sv', SIM/'tb_p2top.sv']
    if board_source is not None:
        src=[Path(board_source) if str(s).endswith('/shell/otpu_board.sv') else s for s in src]
    params={'P2':p2,'SPARSE':sparse,'WRITE_WINDOW':write_window}
    if dram_bytes is not None:params['DRAM_BYTES']=dram_bytes
    memory_gate()
    # rtlsim's linker-retry fallback otherwise uses make -j8.
    run_orig = subprocess.run
    def run_limited(cmd, *args, **kwargs):
        if cmd and cmd[0] == 'make' and '-j' in cmd:
            cmd = list(cmd)
            cmd[cmd.index('-j') + 1] = '1'
        return run_orig(cmd, *args, **kwargs)
    with patch.object(rtlsim.subprocess, 'run', side_effect=run_limited):
        return rtlsim.build('tb_p2top',src,params)


def exercise(binary, work, evidence, *, p2, workload, m, n, k, fmt, lat, stall, events, prepared=None, dram_bytes=32<<20, trace=False, counter_layout='current'):
    name = f'{workload}_{fmt}_m{m}_n{n}_k{k}_p{p2}_l{lat}_s{stall}'
    (work/'run').mkdir(parents=True,exist_ok=True)
    directory=Path(tempfile.mkdtemp(prefix=name+'_',dir=work/'run'))
    cfg = Config(S=4, D=128, MCOLS=4, ACT_ROWS=4, ACT_BLOCKS=128,
                 TMEM_WORDS=65536, IMEM_WORDS=32768, DRAM_BYTES=dram_bytes,
                 PAIR=True, DSTEP=True, STREAM=True)
    if prepared is None:
        a, w, x = phase.inputs(m, n, k, seed=617)
        # Leave the last part of DRAM for the loader's program image.
        case = phase.compile_case(cfg, workload, a, w, x, wformat=fmt, image_bytes=dram_bytes*3//4)
    else:
        case = prepared
    codes = [I.assemble(p).view(np.uint8) for p in case.compiled.programs]
    ncmd = max(map(len, case.compiled.programs))
    end = max(case.compiled.layout.params['out'][1]+case.expected.nbytes,
              max(next((hi for hi in range(len(img), 0, -4096) if np.any(img[max(0,hi-4096):hi])), 0)
                  for img in case.images))
    boot = (end+127)//128*128
    nb = (boot + ncmd*32 + 127)//128*128
    images = []
    for sid, (img, code) in enumerate(zip(case.images, codes)):
        image = np.zeros(nb, np.uint8)
        image[:boot] = img[:boot]
        image[boot:boot+len(code)] = code
        # Different-length programs are padded with HALT instructions.
        for off in range(len(code), ncmd*32, 32):
            image[boot+off:boot+off+32] = I.assemble([I.halt()]).view(np.uint8)
        image.tofile(directory/f'dram_{sid}.bin')
        images.append(image)
    weight_reads=[0]*4
    mm=Slice._mm
    def count_mm(state, instruction):
        n=instruction.w[3]&65535;kb=instruction.w[3]>>16&255
        k0=instruction.w[3]>>24;rows=instruction.w[5]>>16&255
        wf=instruction.flags>>I.WF_SHIFT&3
        chunks=kb if wf==I.W8 else ((k0+kb+1)//2-k0//2)
        weight_reads[state.sid]+=n*chunks*128*((rows+cfg.MCOLS-1)//cfg.MCOLS)
        return mm(state,instruction)
    memory_gate()
    with patch.object(Slice,'_mm',count_mm):
        oracle = Machine(cfg, case.compiled.programs, [i.copy() for i in images]).run()
    command = [str(binary), f'+dir={directory}', f'+nb={nb}', f'+ncmd={ncmd}',
               f'+boot_addr={boot}', f'+lat={lat}', f'+stall={stall}', '+max_cycles=20000000']
    if os.getenv('P2_RESET_INFLIGHT') == '1':
        command.append('+reset_inflight')
    if events:
        command.append('+events')
    if trace:
        command.append('+trace')
    start = time.monotonic()
    memory_gate()
    result = rtlsim.run_sim(command, timeout=7200)
    log = result.stdout + result.stderr
    (evidence/f'{name}.log').write_text(log)
    assert result.returncode == 0 and 'PASS full S4' in log, log[-6000:]
    hashes = []
    for sid, state in enumerate(oracle.slices):
        tmem = np.array([int(v, 16) for v in (directory/f'tmem_{sid}.hex').read_text().split()], np.uint32)
        dram = np.fromfile(directory/f'dram_out_{sid}.bin', np.uint8)
        assert np.array_equal(tmem, state.tmem), f'{name} SID{sid} TMEM '+str(np.flatnonzero(tmem != state.tmem)[:12])
        assert dram.shape == (nb,), f'{name} SID{sid} short DRAM dump'
        assert np.array_equal(dram, state.dram[:nb]), f'{name} SID{sid} DRAM '+str(np.flatnonzero(dram != state.dram[:nb])[:12])
        dma_out=np.fromfile(directory/f'x_out_{sid}.bin',np.uint8)
        assert np.array_equal(dma_out, state.dram[:nb]), f'{name} SID{sid} host DMA read mismatch'
        assert not np.any(state.dram[nb:]), 'oracle wrote outside dumped DRAM range'
        hashes.append(dict(sid=sid, tmem=hashlib.sha256(tmem.tobytes()).hexdigest(),
                           dram=hashlib.sha256(dram.tobytes()).hexdigest()))
    cycles = int(re.search(r'KERNEL p2=\d+ cycles=(\d+)', log)[1])
    streams = [dict(zip(['sid','stream','b','a','cmd','ret'], map(int, match))) for match in
               re.findall(r'BYTES sid=(\d+) stream=(\d+) b=(\d+) a=(\d+) cmd=(\d+) ret=(\d+)', log)]
    profiles = [dict((key, int(val)) for key, val in re.findall(r'(\w+)=(\d+)', line))
                for line in log.splitlines() if line.startswith('PROFILE ')]
    if counter_layout=='step23':
        # Only debug labels were wrong in 45f596c8. Raw logs stay unchanged.
        for sid in range(4):
            primary=next(s for s in streams if s['sid']==sid and s['stream']==0)
            primary['b'],profiles[sid]['dma_bytes']=profiles[sid]['dma_bytes'],primary['b']
    assert int(re.search(r'KERNEL p2=\d+ cycles=\d+ instructions=(\d+)',log)[1])==oracle.slices[0].icount
    for sid in range(4):
        assert sum(s['b'] for s in streams if s['sid']==sid)==weight_reads[sid], 'MXU/DMA B tag accounting mismatch'
        assert profiles[sid]['instructions']==oracle.slices[sid].icount
        assert profiles[sid]['dma_bytes']>0, 'DMA byte counter is not connected'
    activity={int(mask):int(count) for mask,count in re.findall(r'ACTIVITY mask=(\d+) cycles=(\d+)',log)}
    ooo=sum(map(int,re.findall(r'OOO ch=\d+ ax=\d+ bursts=(\d+)',log)))
    if n>=4096 and workload in ('full','local_mm'):
        assert ooo>0, 'OOO service coverage empty'
    record = dict(name=name, p2=p2, workload=workload, m=m, n=n, k=k, fmt=fmt, lat=lat,
                  write_window=int(re.search(r'write_window=(\d+)',log)[1]) if 'write_window=' in log else 1,
                  row_tile=case.traffic.get('row_tile',0),gather_cols=case.traffic.get('gather_cols',0),
                  stall=stall, cycles=cycles, streams=streams, profiles=profiles, hashes=hashes,
                  checked_tmem_words=4*65536, checked_dram_bytes=4*nb,
                  instructions=[s.icount for s in oracle.slices],weight_read_bytes=weight_reads,
                  binary=str(binary),activity=activity,ooo_bursts=ooo,
                  counter_layout=counter_layout,
                  physical_read_GBps=sum(s['ret'] for s in streams)/(cycles*5),
                  unique_weight_GBps=case.traffic['unique_weight_payload_bytes']/(cycles*5),
                  host_seconds=time.monotonic()-start)
    record['mxu_unit_counters']=[dict(sid=int(sid),starve=int(starve),bp=int(bp),frz=int(frz),deny=int(deny))
        for sid,starve,bp,frz,deny in re.findall(r'T(\d+) U c=\d+ u=1 starve=(\d+) bp=(\d+) frz=(\d+) deny=(\d+)',log)]
    record['axi']=[dict(zip(['ch','ax','read','write','max_write_pending'],map(int,x))) for x in
                   re.findall(r'AXITRAFFIC ch=(\d+) ax=(\d+) read=(\d+) write=(\d+) max_write_pending=(\d+)',log)]
    if events:
        shutil.copyfile(directory/'events.txt', evidence/f'{name}.events.txt')
    with (evidence/'cases.jsonl').open('a') as f:
        f.write(json.dumps(record)+'\n')
    print(json.dumps(record), flush=True)
    shutil.rmtree(directory)
    return record


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--work', type=Path, required=True)
    p.add_argument('--evidence', type=Path, required=True)
    p.add_argument('--p2', type=int, choices=[1], required=True)
    p.add_argument('--phases', default='full,local_mm,gather,copy')
    p.add_argument('--m', default='1')
    p.add_argument('--n', type=int, default=64)
    p.add_argument('--k', type=int, default=256)
    p.add_argument('--formats', default='fp4,int8')
    p.add_argument('--lat', type=int, default=40)
    p.add_argument('--stall', type=int, default=0)
    p.add_argument('--events', action='store_true')
    p.add_argument('--trace',action='store_true')
    p.add_argument('--write-window',type=int,choices=[1,64],default=1)
    p.add_argument('--dram-mib',type=int,choices=[32,64],default=32)
    args = p.parse_args()
    args.work = args.work.resolve()
    assert 'build' in args.work.parts, 'temporary data must stay under build/'
    args.evidence.mkdir(parents=True, exist_ok=True)
    binary = build(args.p2,args.work,write_window=args.write_window,dram_bytes=args.dram_mib<<20)
    for workload in args.phases.split(','):
        for fmt in args.formats.split(',') if workload in ('full','local_mm') else ['int8']:
            for m in map(int, args.m.split(',')):
                exercise(binary, args.work, args.evidence, p2=args.p2, workload=workload,
                         m=m, n=args.n, k=args.k, fmt=fmt, lat=args.lat, stall=args.stall,
                         events=args.events,dram_bytes=args.dram_mib<<20,trace=args.trace)

if __name__ == '__main__':
    main()
