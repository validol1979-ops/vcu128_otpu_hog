"""Qwen3.5-9B layer 0 MLP program and real quantized checkpoint, ISA versus P2.

Input artifacts are the previously generated step4 g1 fixture; this is the MLP
subprogram with token-embedding input, not a full resident decode invocation.
"""
import argparse, hashlib, json, os, re, sys
from pathlib import Path
import numpy as np
sys.path.insert(0, os.environ['P2_LIBRARY'])
from opentpu import Config, isa as I, rtlsim
from opentpu.isasim import Machine
from board_p2top import memory_gate
p=argparse.ArgumentParser()
p.add_argument('--fixture',type=Path,required=True)
p.add_argument('--binary',type=Path,required=True)
p.add_argument('--work',type=Path,required=True)
p.add_argument('--evidence',type=Path,required=True)
a=p.parse_args();a.work.mkdir(parents=True,exist_ok=True);a.evidence.mkdir(parents=True,exist_ok=True)
nb=32<<20;boot=31<<20
cfg=Config(S=4,D=128,MCOLS=4,ACT_ROWS=4,ACT_BLOCKS=128,TMEM_WORDS=65536,IMEM_WORDS=32768,DRAM_BYTES=nb,PAIR=True,DSTEP=True,STREAM=True)
images=[];programs=[];input_hash={}
for sid in range(4):
 img=np.zeros(nb,np.uint8)
 path=a.fixture/f'init_{sid}.hex'
 input_hash[path.name]=hashlib.sha256(path.read_bytes()).hexdigest()
 with path.open() as f:
  for line in f:
   addr,value=line.split();addr=int(addr,16)
   assert addr+32<boot
   img[addr:addr+32]=np.frombuffer(bytes.fromhex(value)[::-1],np.uint8)
 lines=(a.fixture/f'program_{sid}.hex').read_text().splitlines()
 input_hash[f'program_{sid}.hex']=hashlib.sha256((a.fixture/f'program_{sid}.hex').read_bytes()).hexdigest()
 code=b''.join(bytes.fromhex(x)[::-1] for x in lines)
 program=[I.Instr.decode(np.frombuffer(code[i:i+32],dtype='<u4')) for i in range(0,len(code),32)]
 img[boot:boot+len(code)]=np.frombuffer(code,np.uint8)
 images.append(img);programs.append(program)
 img.tofile(a.work/f'dram_{sid}.bin')
print('ISA running',flush=True)
oracle=Machine(cfg,programs,[im.copy() for im in images]).run()
cmd=[str(a.binary),f'+dir={a.work}',f'+nb={nb}',f'+boot_addr={boot}',f'+ncmd={max(map(len,programs))}','+lat=40','+stall=7','+max_cycles=3000000']
memory_gate();result=rtlsim.run_sim(cmd,timeout=7200);log=result.stdout+result.stderr
(a.evidence/'qwen9b_mlp.log').write_text(log)
assert result.returncode==0 and 'PASS full S4' in log,log[-4000:]
records=[]
for sid,state in enumerate(oracle.slices):
 tm=np.array([int(v,16) for v in (a.work/f'tmem_{sid}.hex').read_text().split()],np.uint32)
 dr=np.fromfile(a.work/f'dram_out_{sid}.bin',np.uint8)
 assert np.array_equal(tm,state.tmem),(sid,'TMEM',np.flatnonzero(tm!=state.tmem)[:20])
 assert np.array_equal(dr,state.dram),(sid,'DRAM',np.flatnonzero(dr!=state.dram)[:20])
 records.append(dict(sid=sid,tmem_sha256=hashlib.sha256(tm.tobytes()).hexdigest(),dram_sha256=hashlib.sha256(dr.tobytes()).hexdigest()))
summary=dict(test='Qwen3.5-9B checkpoint layer 0 MLP',input='token 32 embedding',scope='isolated subprogram derived from resident implementation',weight_format='fp4',cycles=int(re.search(r'KERNEL p2=\d+ cycles=(\d+)',log)[1]),checked_tmem_words=4*65536,checked_dram_bytes=4*nb,inputs=input_hash,slices=records)
(a.evidence/'qwen9b_mlp.json').write_text(json.dumps(summary,indent=2)+'\n');print(json.dumps(summary),flush=True)
