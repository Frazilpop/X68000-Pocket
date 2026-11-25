#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# The DMAC alone on the Pocket's part, its pins virtual, in build/fit_dmac/<which>: a quick read of its size and
# timing (a few minutes) while it changes. new = rtl/DMAC; old = as released in 1.0.3 (77f2a66), a dma1ch a channel.
#   sh pocket/fit/dmac.sh new|old
set -eu
colima status >/dev/null 2>&1 || colima start >/dev/null 2>&1 || { echo "Colima would not start"; exit 1; }
[ $# = 1 ] || { sed -n 3,5p "$0"; exit 2; }
cd "$(dirname "$0")/../.."
root=$(pwd -P); which=$1; d=build/fit_dmac/$which
rm -rf "$d"; mkdir -p "$d/src"
cp rtl/LIB/g_srff.vhd "$d/src/"
if [ "$which" = old ]; then
  git show 77f2a66:rtl/DMAC/DMA63450.vhd > "$d/src/DMA63450.vhd"; git show 77f2a66:rtl/DMAC/dma1ch.vhd > "$d/src/dma1ch.vhd"
  files="g_srff.vhd dma1ch.vhd DMA63450.vhd"
else
  cp rtl/DMAC/DMA63450.vhd rtl/DMAC/dma63450_ch.vhd "$d/src/"; files="g_srff.vhd dma63450_ch.vhd DMA63450.vhd"
fi
{
  echo 'set_global_assignment -name FAMILY "Cyclone V"'
  echo 'set_global_assignment -name DEVICE 5CEBA4F23C8'
  echo 'set_global_assignment -name TOP_LEVEL_ENTITY DMA63450'
  echo 'set_global_assignment -name NUM_PARALLEL_PROCESSORS 1'
  echo 'set_global_assignment -name OPTIMIZATION_MODE "HIGH PERFORMANCE EFFORT"'
  echo 'set_global_assignment -name SDC_FILE dmac.sdc'
  echo 'set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files'
  echo 'set_instance_assignment -name VIRTUAL_PIN ON -to *'
  for f in $files; do echo "set_global_assignment -name VHDL_FILE src/$f"; done
} > "$d/dmac.qsf"
echo 'create_clock -name clk -period 25.000 [get_ports clk]' > "$d/dmac.sdc"
echo 'derive_clock_uncertainty' >> "$d/dmac.sdc"
touch "$d/dmac.qpf"
for s in "quartus_map dmac -c dmac" "quartus_fit dmac -c dmac" "quartus_sta dmac -c dmac"; do
  docker run --rm --platform linux/amd64 -v "$root":/build -w "/build/$d" raetro/quartus:21.1 $s >> "$d/compile.log" 2>&1 || { echo "failed: $s"; tail -20 "$d/compile.log" | grep -i error; exit 1; }
done
grep -E 'Logic utilization|Total registers' "$d/output_files/dmac.fit.summary" | head -2
echo "setup slack at 25 ns, slow 85C: $(grep -A4 '^; Slow 1100mV 85C Model Setup Summary' "$d/output_files/dmac.sta.rpt" | grep '^; clk' | awk -F';' '{print $3}' | tr -d ' ') ns"
