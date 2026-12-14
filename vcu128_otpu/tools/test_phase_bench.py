"""Functional coverage of phase_bench kernels and reporting; no physical board access.

Run with the patched upstream on PYTHONPATH. The board RTL smoke run is an explicit CLI
command documented in phase_bench.py, so this fast suite does not silently skip it.
"""
import dataclasses
import json
import os

import numpy as np
import pytest

import phase_bench as B
from opentpu.runtime import run


def config(slices=2):
    return dataclasses.replace(B.targets.config(B.targets.load(str(B.DEFAULT_TARGET))),
                               S=slices, DRAM_BYTES=2 << 20, TMEM_WORDS=8192,
                               ACT_BLOCKS=16, IMEM_WORDS=1024)


@pytest.mark.parametrize("slices", [1, 2, 4])
@pytest.mark.parametrize("M", [1, 4, 8, 16])
@pytest.mark.parametrize("fmt", ["int8", "fp4"])
def test_phase_results_match_across_slices_and_matrix_reference(slices, M, fmt):
    """Disjoint local stores join to exactly the full GEMM; GATHER uses distinct sources."""
    cfg = config(slices)
    a, w, x = B.inputs(M, 16, 128, seed=4)
    results = {}
    for phase in B.PHASES:
        case = B.compile_case(cfg, phase, a, w, x, wformat=fmt)
        result = run(case.compiled, case.images, "isa")
        results[phase] = result.outputs["out"]
        for s, value in enumerate(B.slice_outputs(case, result.drams)):
            expected = (result.outputs["out"][:, s * (16 // slices):(s + 1) * (16 // slices)]
                        if phase == "local_mm" else result.outputs["out"])
            assert B.bit_equal(value, expected)
        if phase in ("full", "local_mm"):
            ref = a.astype(np.float64) @ w.astype(np.float64).T
            relative = np.linalg.norm(result.outputs["out"] - ref) / np.linalg.norm(ref)
            assert relative < (0.04 if fmt == "int8" else 0.3)
        else:
            assert B.bit_equal(result.outputs["out"], x)
    assert B.bit_equal(results["full"], results["local_mm"])
    # With S>1 every participant must contribute a different segment, not S copies of one.
    if slices > 1:
        assert not B.bit_equal(results["gather"][:, :16 // slices],
                               results["gather"][:, 16 // slices:2 * (16 // slices)])


def test_independent_kernels_do_not_claim_isa_hardware_rates():
    cfg = config(4)
    a, w, x = B.inputs(4, 16, 128)
    for phase in B.PHASES:
        case = B.compile_case(cfg, phase, a, w, x)
        row = B.measure(case, cfg, 200000, backend="isa")
        assert row["cycles"] is row["device_seconds"] is row["gops"] is None
        assert row["effective_weight_GBps"] is row["isa_exact"] is None
        assert row["timing_kind"] == "functional_only"
        assert row["numpy_relative_error"] < 0.04
        assert row["local_N"] == 4
        assert row["traffic"]["output_fp32_store_bytes"] == 4 * 16 * 4 * (1 if phase == "local_mm" else 4)
        assert row["traffic"]["unique_weight_payload_bytes"] == (16 * 128 if phase in ("full", "local_mm") else 0)
        if phase in ("gather", "copy"):
            assert row["data_exact"] is True
        json.dumps(row, allow_nan=False)


def test_each_replica_is_available_for_comparison():
    cfg = config(2)
    a, w, x = B.inputs(1, 16, 128)
    case = B.compile_case(cfg, "gather", a, w, x)
    result = run(case.compiled, case.images, "isa")
    addr = case.compiled.layout.params["out"][1]
    result.drams[0][addr] ^= np.uint8(1)
    # The last slice is correct: runtime.collect would conceal the earlier replica error.
    assert not B.bit_equal(B.slice_outputs(case, result.drams)[0], x)
    assert B.bit_equal(B.slice_outputs(case, result.drams)[1], x)


@pytest.mark.parametrize("bad_replica", [False, True])
def test_independent_result_check_and_effective_rate_use_whole_counter(tmp_path, monkeypatch, bad_replica):
    """A hidden earlier replica error must fail; rates use min core cycles, never wall time."""
    import opentpu.host.board as board_api
    cfg = config(2)
    a, w, x = B.inputs(1, 16, 128)
    case = B.compile_case(cfg, "full", a, w, x, wformat="fp4")
    expected = run(case.compiled, case.images, "isa")
    addr = case.compiled.layout.params["out"][1]

    class Backend:
        def __init__(self, *args, **kwargs):
            self.cycles = iter([100, 80])
            self.run_index = 0

        def run(self, programs):
            self.run_index += 1
            return {"cycles": next(self.cycles)}

        def read(self, s, off, n):
            data = expected.drams[s][off:off + n].copy()
            if bad_replica and s == 0 and self.run_index == 1:
                data[addr] ^= np.uint8(1)
            return data

        def close(self):
            pass

    monkeypatch.setattr(board_api, "BoardBackend", Backend)
    monkeypatch.setattr(B, "simulated_transport", lambda *args, **kwargs: object())
    kw = dict(backend="board-rtl", reps=2, build_dir=tmp_path,
              target=B.targets.load(str(B.DEFAULT_TARGET)))
    if bad_replica:
        with pytest.raises(AssertionError, match="check failed"):
            B.measure(case, cfg, 200000, **kw)
    else:
        row = B.measure(case, cfg, 200000, **kw)
        assert row["isa_exact"] is True
        assert row["isa_exact_runs"] == [True, True]
        assert row["cycle_runs"] == [100, 80]
        assert row["device_seconds"] == 80 / 200e6
        assert row["effective_weight_GBps"] == (16 * 128 // 2) / (80 / 200e6) / 1e9
        assert row["gops"] == 2 * 1 * 16 * 128 / (80 / 200e6) / 1e9


def test_simulator_context_restores_upstream_globals_and_environment(tmp_path):
    from opentpu import rtlsim
    before_build, before_flags = rtlsim.BUILD, rtlsim.VFLAGS
    before_env = {key: os.environ.get(key) for key in ("OTPU_SIM_TMP", "OTPU_RUN_DIR")}
    with pytest.raises(RuntimeError, match="intentional"):
        with B.simulator_files(tmp_path, jobs=2):
            assert rtlsim.BUILD == tmp_path / "verilator"
            assert rtlsim.VFLAGS[rtlsim.VFLAGS.index("-j") + 1] == "2"
            raise RuntimeError("intentional")
    assert rtlsim.BUILD == before_build and rtlsim.VFLAGS is before_flags
    assert {key: os.environ.get(key) for key in before_env} == before_env


def test_board_model_identity_and_allocation_are_distinct_and_fixed(monkeypatch):
    from opentpu import rtlsim
    cfg = config(2)
    monkeypatch.setitem(rtlsim.UARCH, "TMEM_PMP", 1)
    monkeypatch.setitem(rtlsim.UARCH, "TMEM_TDP", 1)
    spec = B.model_description(cfg, 200000)
    assert spec["allocated_channel_bytes"] == 1 << 20
    assert spec["reported_channel_bytes"] == 2 << 30
    assert spec["parameters"]["ARCH_HASH"] == f"32'h{B.targets.arch_hash(dataclasses.replace(cfg, DRAM_BYTES=4 << 30)):08x}"
    assert spec["parameters"]["TMEM_PMP"] == spec["parameters"]["TMEM_TDP"] == 0
    assert spec["parameters"]["NREG"] == 0
    assert spec["parameters"]["VPU_CL"] == 2


def test_nonpositive_cycle_counter_cannot_produce_a_rate(tmp_path, monkeypatch):
    import opentpu.host.board as board_api
    cfg = config(2)
    a, w, x = B.inputs(1, 16, 128)
    case = B.compile_case(cfg, "full", a, w, x)

    class Backend:
        def __init__(self, *args, **kwargs):
            pass

        def run(self, programs):
            return {"cycles": 0}

        def close(self):
            pass

    monkeypatch.setattr(board_api, "BoardBackend", Backend)
    monkeypatch.setattr(B, "simulated_transport", lambda *args, **kwargs: object())
    with pytest.raises(AssertionError, match="non-positive"):
        B.measure(case, cfg, 200000, backend="board-rtl", build_dir=tmp_path,
                  target=B.targets.load(str(B.DEFAULT_TARGET)))


def test_cli_json_uses_only_isa_by_default(capsys, monkeypatch):
    def forbidden(*args, **kwargs):
        raise AssertionError("a simulator transport must not be constructed by ISA")
    monkeypatch.setattr(B, "simulated_transport", forbidden)
    assert B.main(["--small-model", "--slices", "4", "--n", "16", "--k", "128",
                   "--m", "1", "--json", "-"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["config"]["S"] == 4
    assert report["input_seed"] == 0 and report["target"]["name"] == "vcu128"
    assert [row["phase"] for row in report["results"]] == list(B.PHASES)
    assert all(row["backend"] == "isa" for row in report["results"])
    assert "not an additive" in report["note"]


def test_invalid_sharding_is_rejected_before_compile():
    cfg = config(4)
    a, w, x = B.inputs(1, 15, 128)
    with pytest.raises(ValueError, match="divisible"):
        B.compile_case(cfg, "local_mm", a, w, x)


def test_board_model_rejects_unbounded_allocation_before_constructing_transport():
    with pytest.raises(ValueError, match="bounded"):
        B.model_description(dataclasses.replace(config(), DRAM_BYTES=4 << 30), 200000)
    with pytest.raises(SystemExit) as exc:
        B.main(["--backend", "board-rtl"])
    assert exc.value.code == 2
