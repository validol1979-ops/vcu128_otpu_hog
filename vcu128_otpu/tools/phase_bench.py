"""Compare complete benchmark kernels without treating them as additive timing phases.

full: load(A), quantize/MM, all_gather, store a full result on every slice.
local_mm: the same sharded MM, store only this slice's N/S columns (host joins after timing).
gather: load a different N/S-column input segment on each slice, all_gather, store all replicas.
copy: load/store the full FP32 input on every slice, with no MM or collective.

Each kernel is independently compiled and run. Its time includes its LD/ST and control work;
subtracting two times does not isolate a phase because overlap and scheduling can change.
effective_weight_GBps = unique packed weight payload / the WHOLE kernel time. It excludes
scales, repeated weight passes and other traffic, and is never a physical HBM measurement.
The ISA backend is functional: device cycles/time/rates are null, not Python wall time.
board-rtl uses upstream tb_board, including the multi-slice collective hub/XR and a simulated
native memory, NOT VCU128 HBM IP, the HBM adapter, Ethernet or routed FPGA timing.

  PYTHONPATH=.local/opentpu python -B vcu128_otpu/tools/phase_bench.py \
      --backend isa --slices 4 --n 16 --k 128 --m 1,4,8,16 --json /tmp/phases.json
  ... phase_bench.py --backend board-rtl --small-model --slices 2 --n 16 --k 128 --m 1
  ... phase_bench.py --backend board --host 192.168.41.2 --n 2048 --k 2048 --m 1,4,8,16

Physical board access requires the explicit --backend board option. Defaults use ISA only.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import dataclasses
import json
import os
from pathlib import Path
import sys
import time

import numpy as np

from opentpu import language as ol
from opentpu import target as targets
from opentpu.runtime import Input, Output, Weight, collect, compile_kernel, run

PHASES = ("full", "local_mm", "gather", "copy")
REPO = Path(__file__).resolve().parents[2]
DEFAULT_TARGET = REPO / "vcu128_otpu/target/vcu128_s4.toml"
TIMING_NOTE = ("Independent complete kernels; timings are not an additive phase decomposition. "
               "effective_weight_GBps uses one unique packed weight matrix divided by the whole "
               "kernel time; it is not measured physical HBM bandwidth.")


@ol.jit
def full(a, w, out):
    ol.store(out, ol.all_gather(ol.dot(ol.load(a), w)))


@ol.jit
def local_mm(a, w, out):
    n = w.shape[0]
    s = ol.program_id()
    ol.store(out[:, s * n:(s + 1) * n], ol.dot(ol.load(a), w))


@ol.jit
def gather(x, out):
    n = x.shape[1] // ol.num_programs()
    s = ol.program_id()
    ol.store(out, ol.all_gather(ol.load(x[:, s * n:(s + 1) * n])))


@ol.jit
def copy(x, out):
    ol.store(out, ol.load(x))


@dataclasses.dataclass
class Case:
    phase: str
    compiled: object
    images: list
    expected: np.ndarray
    traffic: dict


def inputs(M: int, N: int, K: int, seed: int = 0):
    rng = np.random.default_rng(seed)
    a = rng.standard_normal((M, K)).astype(np.float32)
    w = (rng.standard_normal((N, K)) / np.sqrt(K)).astype(np.float32)
    # Exact, distinct values: accidentally gathering slice 0 S times is observable.
    x = np.arange(M * N, dtype=np.float32).reshape(M, N) + np.float32(0.25)
    return a, w, x


def compile_case(cfg, phase, a, w, x, *, wformat="int8", image_bytes=None):
    if phase not in PHASES:
        raise ValueError(f"unknown phase {phase!r}")
    M, K = a.shape
    N = w.shape[0]
    if min(M, N, K) <= 0 or w.shape != (N, K) or x.shape != (M, N):
        raise ValueError("positive compatible A[M,K], W[N,K], X[M,N] required")
    if N % cfg.S or K % cfg.D:
        raise ValueError("N must be divisible by S and K by D")
    if wformat not in ("int8", "fp4"):
        raise ValueError("wformat must be int8 or fp4")
    reserve = cfg.IMEM_WORDS * 8 + 4096
    available = cfg.DRAM_BYTES - reserve
    if image_bytes is None:
        image_bytes = min(64 << 20, cfg.DRAM_BYTES // 2)
    if image_bytes <= 0 or image_bytes > available:
        raise ValueError("image leaves no separate program area in the device DRAM")
    args = dict(out=Output((M, N)))
    if phase in ("full", "local_mm"):
        args.update(a=Input(a), w=Weight(w, 0, fmt=wformat))
        expected = a.astype(np.float64) @ w.astype(np.float64).T
    else:
        args["x"] = Input(x)
        expected = x
    compiled, images = compile_kernel(globals()[phase],
                                      dataclasses.replace(cfg, DRAM_BYTES=image_bytes), **args)
    weight_bytes = N * K if wformat == "int8" else N * K // 2
    traffic = dict(
        input_fp32_read_bytes=(cfg.S * M * K * 4 if phase in ("full", "local_mm")
                               else M * N * 4 * (1 if phase == "gather" else cfg.S)),
        output_fp32_store_bytes=M * N * 4 * (1 if phase == "local_mm" else cfg.S),
        unique_weight_payload_bytes=weight_bytes if phase in ("full", "local_mm") else 0,
        weight_scale_bytes_included=False,
        collective_source_fp32_bytes=M * N * 4 if phase in ("full", "gather") and cfg.S > 1 else 0,
    )
    return Case(phase, compiled, images, expected, traffic)


def slice_outputs(case, drams):
    """Read every stored replica/part; runtime.collect alone would hide a bad earlier replica."""
    out, addr = case.compiled.layout.params["out"]
    M, N = out.shape
    n = N // case.compiled.cfg.S
    arrays = []
    for s, dram in enumerate(drams):
        value = np.asarray(dram, np.uint8)[addr:addr + M * N * 4].view(np.float32).reshape(M, N)
        arrays.append(value[:, s * n:(s + 1) * n].copy() if case.phase == "local_mm"
                      else value.copy())
    return arrays


def bit_equal(a, b):
    return a.shape == b.shape and np.array_equal(a.view(np.uint32), b.view(np.uint32))


@contextmanager
def simulator_files(build_dir, jobs=4):
    """Keep upstream sources read-only and restore process-local simulator configuration."""
    from opentpu import rtlsim
    build_dir = Path(build_dir).resolve()
    build_dir.mkdir(parents=True, exist_ok=True)
    saved_build, saved_flags = rtlsim.BUILD, rtlsim.VFLAGS
    keys = ("OTPU_SIM_TMP", "OTPU_RUN_DIR")
    saved_env = {key: os.environ.get(key) for key in keys}
    try:
        rtlsim.BUILD = build_dir / "verilator"
        rtlsim.VFLAGS = list(saved_flags)
        rtlsim.VFLAGS[rtlsim.VFLAGS.index("-j") + 1] = str(jobs)
        # C++ optimization changes host simulation speed, never the RTL cycle count.
        rtlsim.VFLAGS += ["-CFLAGS", "-O0"]
        os.environ["OTPU_SIM_TMP"] = str(build_dir / "tmp")
        os.environ["OTPU_RUN_DIR"] = str(build_dir / "run")
        yield
    finally:
        rtlsim.BUILD, rtlsim.VFLAGS = saved_build, saved_flags
        for key, value in saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def model_description(cfg, core_khz, *, stall=20):
    # tb_board exposes WORDS for allocation but not CH_LOG2: its otpu_board still reports
    # 2 x 2 GiB channels. Hash that identity, not the much smaller allocated arrays.
    if cfg.D != 128 or cfg.LANES != 8 or not cfg.PAIR or cfg.STREAM != cfg.DSTEP:
        raise ValueError("board-rtl supports D128/LANES8/PAIR and STREAM equal to DSTEP")
    if cfg.DRAM_BYTES > 64 << 20:
        raise ValueError("board-rtl requires bounded simulation DRAM; use --small-model")
    reported = dataclasses.replace(cfg, DRAM_BYTES=4 << 30)
    params = {key: int(getattr(cfg, key)) for key in
              ("S", "D", "MCOLS", "ACT_BLOCKS", "TMEM_WORDS", "IMEM_WORDS", "LANES", "DSTEP", "SEQ_WC")}
    params.update(ACT_ROWS=cfg.act_rows, CORE_KHZ=core_khz, TRACE_DEPTH=128, PQ_WIN=64,
                  WORDS=cfg.DRAM_BYTES // 4, MEM_NATIVE=1, NREG=0, WIN=16, MXU_IMPL=2,
                  MXU_E=0, VPU_CL=2, ULANES=8, TMEM_IMPL=0, COLL_GATHER=1,
                  TMEM_NSB=8, TMEM_SBP=3, TMEM_SBH=0, TMEM_RPL=0, TMEM_TDP=0,
                  TMEM_GST=0, TMEM_PMP=0, TMEM_PRK=0, TMEM_SDM=-1,
                  LAT=20, HOSTCAL=0, TRACE_QD=32,
                  ARCH_HASH=f"32'h{targets.arch_hash(reported):08x}")
    return dict(parameters=params, reported_config=dataclasses.asdict(reported),
                reported_channel_bytes=2 << 30, allocated_channel_bytes=cfg.DRAM_BYTES // 2,
                memory_stall=stall, memory_seed=1, fifo_depth=1024, mxu_cl=16, rpb=8 * cfg.LANES, wpb=1,
                clock_period_ns=10, frequency_basis="cycles normalized to requested core_khz",
                cpp_optimization="-O0 (no effect on RTL cycle counts)")


def simulated_transport(cfg, target, core_khz, *, stall=20, seed=1):
    from opentpu.host.board import SimTransport
    spec = model_description(cfg, core_khz, stall=stall)
    platform = dict(target.platform, channel_bytes=spec["reported_channel_bytes"],
                    channel_phys_bytes=spec["reported_channel_bytes"], core_mhz=core_khz / 1000)
    model_target = dataclasses.replace(target, arch=spec["reported_config"], platform=platform)
    return SimTransport(ch_bytes=cfg.DRAM_BYTES // 2, target=model_target,
                        params=spec["parameters"], native=True, stall=stall, seed=seed)


def measure(case, cfg, core_khz, *, backend="isa", reps=1, host="192.168.41.2",
            target=None, build_dir=None, jobs=4, stall=20):
    if reps < 1 or core_khz <= 0 or jobs < 1:
        raise ValueError("reps, core_khz and jobs must be positive")
    if backend not in ("isa", "board", "board-rtl"):
        raise ValueError(f"unknown backend {backend!r}")
    reference_start = time.perf_counter()
    reference = run(case.compiled, case.images, "isa")
    reference_seconds = time.perf_counter() - reference_start
    start = time.perf_counter()
    cycles, stats, run_checks = [], [], []
    if backend == "isa":
        result = reference
        isa_exact = None       # This is the reference itself, not an independent comparison.
    else:
        from opentpu.host.board import BoardBackend
        from contextlib import nullcontext
        context = (simulator_files(build_dir or REPO / "vcu128_otpu/build/phase_bench", jobs)
                   if backend == "board-rtl" else nullcontext())
        with context:
            if backend == "board-rtl":
                tr = simulated_transport(cfg, target, core_khz, stall=stall)
            else:
                from otpu_eth import EthTransport
                tr = EthTransport(host)
            be = BoardBackend(cfg, case.images, transport=tr, status=False)
            try:
                for _ in range(reps):
                    st = be.run(case.compiled.programs)
                    if int(st["cycles"]) <= 0:
                        raise AssertionError(f"{case.phase}: non-positive device cycle counter")
                    drams = [np.asarray(be.read(s, 0, len(image)), np.uint8).copy()
                             for s, image in enumerate(case.images)]
                    result = collect(case.compiled, drams, [None] * cfg.S, st)
                    exact = all(bit_equal(a, b) for a, b in zip(slice_outputs(case, result.drams),
                                                                slice_outputs(case, reference.drams)))
                    if not exact:
                        raise AssertionError(f"{case.phase}: run {len(cycles) + 1} ISA/replica check failed")
                    stats.append(st)
                    cycles.append(int(st["cycles"]))
                    run_checks.append(exact)
            finally:
                be.close()
        isa_exact = all(run_checks)
    value = result.outputs["out"]
    raw_exact = all(bit_equal(v, case.expected.astype(np.float32))
                    for v in slice_outputs(case, result.drams)) if case.phase in ("gather", "copy") else None
    denominator = float(np.linalg.norm(case.expected))
    error = float(np.linalg.norm(value.astype(np.float64) - case.expected))
    relative_error = error / denominator if denominator else (0.0 if error == 0 else None)
    if isa_exact is False or raw_exact is False or not np.isfinite(value).all():
        raise AssertionError(f"{case.phase}: ISA/replica/data check failed")
    cyc = min(cycles) if cycles else None
    seconds = cyc / (core_khz * 1000) if cyc else None
    M, N = value.shape
    weight_bytes = case.traffic["unique_weight_payload_bytes"]
    K = case.compiled.layout.params["a"][0].array.shape[1] if weight_bytes else None
    return dict(phase=case.phase, backend=backend, M=M, N=N, K=K, slices=cfg.S,
                local_N=N // cfg.S, cycles=cyc, cycle_runs=cycles,
                device_seconds=seconds, gops=2 * M * N * K / seconds / 1e9 if seconds and K else None,
                effective_weight_GBps=weight_bytes / seconds / 1e9 if seconds and weight_bytes else None,
                isa_exact=isa_exact, isa_exact_runs=run_checks, runs_executed=len(cycles) or 1,
                data_exact=raw_exact, numpy_relative_error=relative_error,
                timing_kind="functional_only" if backend == "isa" else "core_cycle_counter",
                execution_wall_seconds=(reference_seconds if backend == "isa" else time.perf_counter() - start),
                isa_reference_wall_seconds=reference_seconds,
                board_model=model_description(cfg, core_khz, stall=stall) if backend == "board-rtl" else None,
                traffic=case.traffic, stats=stats if stats else [reference.stats])


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--backend", choices=("isa", "board-rtl", "board"), default="isa")
    p.add_argument("--target", default=str(DEFAULT_TARGET))
    p.add_argument("--slices", type=int, choices=(1, 2, 4))
    p.add_argument("--n", type=int, default=2048)
    p.add_argument("--k", type=int, default=2048)
    p.add_argument("--m", default="1,4,8,16")
    p.add_argument("--phases", default=",".join(PHASES))
    p.add_argument("--wformat", choices=("int8", "fp4"), default="int8")
    p.add_argument("--reps", type=int, default=3)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--host", default="192.168.41.2")
    p.add_argument("--json", metavar="PATH", help="write report; '-' emits JSON to stdout")
    p.add_argument("--small-model", action="store_true", help="smaller simulation memories; never hardware")
    p.add_argument("--build-dir", type=Path, default=REPO / "vcu128_otpu/build/phase_bench")
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--stall", type=int, default=20, help="board-rtl simulated memory stalls")
    args = p.parse_args(argv)
    if args.backend == "board-rtl" and not args.small_model:
        p.error("--backend board-rtl requires --small-model to bound model memory allocation")
    target = targets.load(args.target)
    cfg, khz = targets.config(target), target.core_khz
    if args.backend == "board":
        if args.small_model:
            p.error("--small-model is simulation-only")
        from opentpu.host.board import Board, device_config
        from otpu_eth import EthTransport
        board = Board(EthTransport(args.host), lock=False)
        try:
            info = board.info()
        finally:
            board.close()
        cfg, khz = device_config(info), info["core_khz"]
        if args.slices is not None and args.slices != cfg.S:
            p.error("--slices disagrees with the loaded board")
    else:
        if args.slices is not None:
            cfg = dataclasses.replace(cfg, S=args.slices)
        if args.small_model:
            cfg = dataclasses.replace(cfg, DRAM_BYTES=2 << 20, TMEM_WORDS=8192,
                                      IMEM_WORDS=1024, ACT_BLOCKS=16)
    try:
        ms = [int(m) for m in args.m.split(",")]
        phases = args.phases.split(",")
        if not ms or any(m <= 0 for m in ms) or args.reps < 1 or args.jobs < 1:
            raise ValueError("M, reps and jobs must be positive")
        if any(phase not in PHASES for phase in phases):
            raise ValueError(f"--phases must be a comma-separated subset of {PHASES}")
        rows = []
        for M in ms:
            a, w, x = inputs(M, args.n, args.k, args.seed)
            for phase in phases:
                case = compile_case(cfg, phase, a, w, x, wformat=args.wformat)
                row = measure(case, cfg, khz, backend=args.backend, reps=args.reps,
                              host=args.host, target=target, build_dir=args.build_dir,
                              jobs=args.jobs, stall=args.stall)
                rows.append(row)
                if args.json != "-":
                    cycles = str(row["cycles"]) if row["cycles"] is not None else "n/a (ISA)"
                    print(f"{phase:8s} M={M} N={args.n} K={args.k} S={cfg.S}: "
                          f"cycles={cycles} ISA={row['isa_exact']} "
                          f"relative_error={row['numpy_relative_error']:.6g}", flush=True)
    except (ValueError, MemoryError) as exc:
        p.error(str(exc))
    report = dict(schema_version=1, note=TIMING_NOTE, config=dataclasses.asdict(cfg),
                  input_seed=args.seed, requested_reps=args.reps,
                  target=dict(path=str(target.path.resolve()), name=target.name, variant=target.variant,
                              arch_hash=f"{targets.arch_hash(targets.config(target)):08x}"),
                  configuration_source="device registers" if args.backend == "board" else "target with simulation overrides",
                  core_khz=khz, wformat=args.wformat, results=rows,
                  model_scope=("upstream board RTL with native memory; no HBM IP/adapter/Ethernet"
                               if args.backend == "board-rtl" else args.backend))
    if args.json:
        data = json.dumps(report, indent=2, allow_nan=False) + "\n"
        if args.json == "-":
            sys.stdout.write(data)
        else:
            Path(args.json).write_text(data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
