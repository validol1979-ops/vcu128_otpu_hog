#!/usr/bin/env bash
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../../.." && pwd)
venv=${ETH1G_VENV:-$root/.local/eth1g}
[[ -x "$venv/bin/python" ]] || { echo "Set ETH1G_VENV to the cocotb 1.9.2 environment" >&2; exit 2; }
export PATH="$HOME/.local/bin:$venv/bin:$PATH"
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$here/out"
rc=0
"$venv/bin/python" -m pytest "$here/test_mac.py" -v --tb=short \
    -o "cache_dir=$here/out/pytest-cache" --junitxml="$here/out/report.xml" "$@" \
    > "$here/out/pytest.log" 2>&1 || rc=$?
cat "$here/out/pytest.log"
exit "$rc"
