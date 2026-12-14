#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
out=$(realpath -m ../../../build/pdf)
mkdir -p "$out"
export SOURCE_DATE_EPOCH=1797206400
for pass in 1 2; do
    xelatex -interaction=nonstopmode -halt-on-error -output-directory="$out" guide.tex
done
if grep -E 'Overfull|Missing character' "$out/guide.log"; then exit 1; fi
cp "$out/guide.pdf" ../guide.pdf
sha256sum ../guide.pdf
