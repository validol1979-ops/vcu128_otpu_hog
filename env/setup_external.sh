#!/usr/bin/env bash
# Local dependencies only. Never reset an existing checkout or system Python.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
python=${PYTHON:-python3.13}
"$python" -c 'import sys; assert sys.version_info[:2]==(3,13), "Use Python 3.13"'
base=f237dab2f196855a59a083b1454786df8f01291f
mkdir -p .local
dest=$root/.local/opentpu
key=$(sha256sum env/opentpu-patches/*.patch | sha256sum | cut -d' ' -f1)
if [[ ! -e $dest ]]; then
    temp=$(mktemp -d "$root/.local/source.XXXXXXXX")
    trap 'rm -rf -- "$temp"' EXIT
    git -C "$temp" init -q
    git -C "$temp" fetch -q --depth=1 https://github.com/FeSens/openTPU.git "$base"
    git -C "$temp" checkout -q --detach "$base"
    for patch in "$root"/env/opentpu-patches/*.patch; do
        git -C "$temp" apply --whitespace=nowarn "$patch"
    done
    echo "$base $key" > "$temp/.vcu128-series"
    mv -T "$temp" "$dest"
    trap - EXIT
fi
if [[ $(cat "$dest/.vcu128-series" 2>/dev/null || true) != "$base $key" ]]; then
    echo 'Move .local/opentpu aside before installing a different patch series.' >&2
    exit 1
fi
for file in $(git ls-files vcu128_otpu/src/otpu-fesens/{rtl,boards}); do
    cmp "$file" "$dest/${file#vcu128_otpu/src/otpu-fesens/}"
done
[[ -x .local/venv/bin/python ]] || "$python" -m venv .local/venv
.local/venv/bin/python -m pip install --disable-pip-version-check -r env/requirements-pc.txt \
    --extra-index-url https://download.pytorch.org/whl/cpu
.local/venv/bin/python -m pip check
if [[ ${1:-} == --rtl ]]; then
    "$python" -m venv .local/rtl
    .local/rtl/bin/python -m pip install -r env/requirements-rtl.txt
fi
echo "openTPU $base, $(ls env/opentpu-patches/*.patch | wc -l) patches. Run ./board test."
