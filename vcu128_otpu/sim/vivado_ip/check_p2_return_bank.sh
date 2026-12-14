#!/usr/bin/env bash
# XSim behavioral models, run in an empty scratch directory.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
cd "$dir"
xvlog -sv -d OTPU_XILINX_XPM "$here/../../src/otpu-fesens/rtl/shell/otpu_afifo.sv" "$here/tb_p2_return_bank.sv"
# Core, Ethernet and an additional read clock with a drifting phase.
for half in 2500 4000 2788; do
    xelab --timescale 1ps/1ps -L xpm -generic_top "READ_HALF_PS=$half" work.tb_p2_return_bank -s "bank_$half"
    xsim "bank_$half" -runall
    grep -F "PASS P2 bank read_half_ps=$half" xsim.log
done
