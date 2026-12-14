"""Compare every upstream RAM port configuration with the installed XPM model."""
import argparse
from itertools import zip_longest
from pathlib import Path
import subprocess
import tempfile


def trace(directory, bench, ram, models, kind, width, depth):
    command = ["verilator", "--binary", "--timing", "-j", "2", "-Wno-fatal",
               "-Wno-lint", "-Wno-style", "--top-module", "tb_tech_ram",
               "-Mdir", str(directory), f"-GW={width}", f"-GN={depth}", f"-GKIND={kind}"]
    if models is not None:
        command += ["-f", str(models)]
    directory.mkdir()
    with (directory / "compile.log").open("w") as log:
        subprocess.run(command + [str(ram), str(bench)], stdout=log,
                       stderr=subprocess.STDOUT, check=True)
    output = subprocess.check_output([str(directory / "Vtb_tech_ram"), "+seed=3"], text=True)
    return [line for line in output.splitlines() if line[:1].isdigit()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("filelist", type=Path, help="file list from prepare_models.py")
    parser.add_argument("bench", type=Path, help="upstream sim/tech/tb_tech_ram.sv")
    args = parser.parse_args()
    ram = Path(__file__).resolve().parents[2] / "src/otpu-fesens/rtl/tech/generic/otpu_tech_ram.sv"
    with tempfile.TemporaryDirectory() as scratch:
        for kind, width, depth in [(0, 40, 8192), (1, 64, 256), (2, 130, 8192), (3, 200, 64)]:
            def run(backend, filelist):
                return trace(Path(scratch) / f"{kind}-{backend}", args.bench.resolve(),
                             ram, filelist, kind, width, depth)
            expected = run("generic", None)
            observed = run("xpm", args.filelist.resolve())
            if len(expected) <= 10000:
                raise ValueError(f"insufficient samples for RAM kind {kind}")
            for index, (old, new) in enumerate(zip_longest(expected, observed)):
                if old != new:
                    raise ValueError(f"RAM kind {kind} sample {index}: expected {old}, read {new}")
            print(f"PASS RAM kind {kind}, {width} x {depth}, {len(expected)} read samples", flush=True)


if __name__ == "__main__":
    main()
