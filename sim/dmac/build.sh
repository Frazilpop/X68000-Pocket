#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# The DMAC alone, in lockstep with the one it replaces: rtl/DMAC (one engine for the four channels) and
# upstream's DMA63450 with a dma1ch a channel, as released in 1.0.3 (77f2a66, upstream's dma1ch unchanged),
# both through GHDL into Verilog and run side by side by bench.cpp on the same random bus, requests and
# register traffic, every output compared every clock.
#   bash sim/dmac/build.sh [true|false]     HAS_CH1 (default false, as the core builds it)
#   build/sim/dmac/run_<has_ch1> [cycles] [seed]
set -euo pipefail
cd "$(dirname "$0")/../.."
H=${1:-false}
R=$PWD
S=$R/sim/dmac
B=$R/build/sim/dmac
G=$R/build/tools/ghdl/bin/ghdl
bash tools/get-ghdl.sh
A=(--std=08 -frelaxed -fsynopsys -fexplicit -Wno-hide -Wno-binding -Wno-nowrite)
rm -rf "$B/new_$H" "$B/ref_$H"; mkdir -p "$B/new_$H" "$B/ref_$H/src"
# the reference: the files as released, renamed so both can sit in one model
for f in DMAC/DMA63450.vhd DMAC/dma1ch.vhd LIB/g_srff.vhd; do
  git show 77f2a66:rtl/$f | perl -pe 's/\bDMA63450\b/dma63450_ref/g; s/\bdma1ch\b/dma1ch_ref/g; s/\bg_srff\b/g_srff_ref/g' \
    > "$B/ref_$H/src/$(basename $f)"
done
( cd "$B/ref_$H" && "$G" -a "${A[@]}" src/g_srff.vhd src/dma1ch.vhd src/DMA63450.vhd &&
  "$G" --synth "${A[@]}" -gHAS_CH1=$H --out=verilog dma63450_ref > ref.v )
( cd "$B/new_$H" && "$G" -a "${A[@]}" "$R/rtl/LIB/g_srff.vhd" "${DMAC_SRC:-$R/rtl/DMAC}/dma63450_ch.vhd" "${DMAC_SRC:-$R/rtl/DMAC}/DMA63450.vhd" &&
  "$G" --synth "${A[@]}" -gHAS_CH1=$H --out=verilog dma63450 > new.v )
verilator --cc --exe --build -j 4 -O3 --x-assign 0 --x-initial 0 --trace -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN \
  -Wno-UNOPTFLAT -Wno-COMBDLY +1364-2005ext+v --top-module dmac_pair -Mdir "$B/obj_$H" -CFLAGS "-O2 -std=gnu++17" \
  "$S/dmac_pair.v" "$B/ref_$H/ref.v" "$B/new_$H/new.v" "$S/bench.cpp" > "$B/verilator_$H.log" 2>&1 ||
  { grep -E '%Error' "$B/verilator_$H.log" | head -20; exit 1; }
ln -sf "obj_$H/Vdmac_pair" "$B/run_$H"
echo "built: $B/run_$H"
