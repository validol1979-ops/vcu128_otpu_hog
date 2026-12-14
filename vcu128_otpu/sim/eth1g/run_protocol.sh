#!/usr/bin/env bash
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../../.." && pwd)
venv=${ETH1G_VENV:-$root/.local/eth1g}
[[ -x "$venv/bin/python" ]] || { echo "Set ETH1G_VENV to the cocotb 1.9.2 environment" >&2; exit 2; }
export PATH="$HOME/.local/bin:$venv/bin:$PATH"
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$here/out/protocol"
# The transport module imports NumPy; the existing cocotb1.9 environment lacks
# it. Expose only the already installed Python3.12 NumPy, avoiding older distro
# pluggy/pytest packages and leaving the shared virtual environment untouched.
if ! "$venv/bin/python" -c 'import numpy' >/dev/null 2>&1; then
    numpy_dir=${ETH1G_NUMPY_DIR:-/usr/lib/python3/dist-packages/numpy}
    [[ -f "$numpy_dir/__init__.py" ]] || { echo "Set ETH1G_NUMPY_DIR to a compatible NumPy package" >&2; exit 2; }
    mkdir -p "$here/out/protocol/python_deps"
    ln -sfn -- "$numpy_dir" "$here/out/protocol/python_deps/numpy"
    if [[ -d "$(dirname -- "$numpy_dir")/numpy.libs" ]]; then
        ln -sfn -- "$(dirname -- "$numpy_dir")/numpy.libs" "$here/out/protocol/python_deps/numpy.libs"
    fi
    export PYTHONPATH="$here/out/protocol/python_deps${PYTHONPATH:+:$PYTHONPATH}"
fi
"$venv/bin/python" -c 'import cocotb,numpy,pluggy; print("cocotb",cocotb.__version__,"numpy",numpy.__version__,"pluggy",pluggy.__version__)'
rc=0
"$venv/bin/python" -m pytest "$here/test_protocol.py" -v --tb=short \
    -o "cache_dir=$here/out/protocol/pytest-cache" \
    --log-file="$here/out/protocol/sim.log" --log-file-level=INFO \
    --junitxml="$here/out/protocol/pytest_report.xml" "$@" \
    > "$here/out/protocol/pytest.log" 2>&1 || rc=$?
cat "$here/out/protocol/pytest.log"
exit "$rc"
