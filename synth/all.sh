#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Synthesize every block of the die, one at a time, each with the blocks below
# it left as boxes, so that the die's total is the sum over the hierarchy
# (synth/rollup.py). Results: build/synth/NAME.json. A block that already has
# its .json is skipped; T is the time limit per block in seconds.
#
#   synth/all.sh [NAME ...]
#
# One Yosys at a time: the larger blocks take 9 GB and more, and two of them
# together were killed for memory on a 15 GB machine.
T=${T:-2400}
WORKER="rtl/worker/worker_core.sv rtl/worker/worker_muldiv.sv rtl/worker/worker_pmp.sv"
LANE="$WORKER rtl/lane/lane_line_ram.sv rtl/lane/lane.sv"
C=rtl/controller
CTRL="$C/pkg/riscv_mclass_pkg.sv $C/frontend/tage_predictor.sv $C/frontend/fetch_10wide.sv $C/frontend/decode_10wide.sv \
$C/backend/rename_10wide.sv $C/backend/issue_queue.sv $C/backend/phys_regfile.sv $C/backend/exec_21pipe_engine.sv \
$C/backend/fpu.sv $C/backend/rob_640.sv $C/core/riscv_mclass_top.sv $C/mem/l1i_cache.sv $C/mem/l1d_cache.sv \
$C/mem/tlb_sv39.sv $C/mem/pmp_check.sv $C/riscv_soc_tile.sv $C/uart16550.sv $C/plic.sv"
# the controller as the die builds it (Makefile CTRL_VFLAGS)
CF="-D BRV_WIDTH=2 -D BRV_ROB=32 -D BRV_PREGS=96 -D BRV_ALU=2"
UNIT="$CTRL $LANE rtl/unit/unit.sv"
DIE="$UNIT rtl/die/hbm3.sv rtl/mesh/megalane_mesh.sv rtl/die/die_cluster.sv rtl/die/pcie_link.sv rtl/die/unit_clock.sv \
rtl/die/unit_port_cdc.sv rtl/die/async_fifo.sv rtl/die/brians_supercompute_die.sv"
CORE_LEAVES="tlb_sv39 pmp_check fetch_10wide tage_predictor decode_10wide rename_10wide issue_queue phys_regfile exec_21pipe_engine rob_640"

run() {   # NAME TOP FILES FLAGS BOXES [CHPARAM]
    [ -n "$ONLY" ] && ! echo " $ONLY " | grep -q " $1 " && return
    [ -f build/synth/$1.json ] && return
    echo "== $1 $(date +%H:%M:%S)"
    if CHPARAM="$6" timeout $T synth/run.sh "$1" "$2" "$3" "$4" "$5" > build/synth/$1.out 2>&1
    then grep -v '^Warning' build/synth/$1.out | tail -1
    else echo "   FAILED ($?): $(grep -v '^Warning' build/synth/$1.out | tail -1 | cut -c1-200)"
    fi
}
ONLY="$*"
mkdir -p build/synth
run worker        worker_core        "$WORKER" "" ""
run lane          lane               "$LANE"   "" "worker_core lane_line_ram"
# the controller: its leaves, then the core and the tile around them
for m in pmp_check fetch_10wide decode_10wide tage_predictor fpu rename_10wide exec_21pipe_engine tlb_sv39 issue_queue; do
    run ctrl_$m $m "$CTRL" "$CF" ""
done
# the register file with the ports the core gives it (2 * NUM_ALU + 2 read, NUM_ALU + 2 write)
run ctrl_phys_regfile phys_regfile   "$CTRL" "$CF" "" "NREAD=6 NWRITE=4"
run ctrl_rob_640  rob_640            "$CTRL" "$CF" "pmp_check fpu"
# the L1s at 4 lines: the report takes the lines' own flip-flops out, leaving the control
run ctrl_l1i_cache l1i_cache         "$CTRL" "$CF" "" "LINES=4"
run ctrl_l1d_cache l1d_cache         "$CTRL" "$CF" "" "LINES=4"
run ctrl_core     riscv_mclass_top   "$CTRL" "$CF" "$CORE_LEAVES"
run ctrl_tile     riscv_soc_tile     "$CTRL" "$CF" "riscv_mclass_top l1i_cache l1d_cache"
run plic          plic               "$CTRL" "$CF" ""
run uart          uart16550          "$CTRL" "$CF" ""
# the unit and the die around them
run unit          unit               "$UNIT" "$CF -D UNIT_LANES=16" "riscv_soc_tile lane"
run unit_clock    unit_clock         "rtl/die/unit_clock.sv" "" ""
run unit_port_cdc unit_port_cdc      "rtl/die/unit_port_cdc.sv" "" ""
run pcie_link     pcie_link          "rtl/die/pcie_link.sv" "" ""
run die_cluster   die_cluster        "$DIE" "$CF" "riscv_soc_tile plic uart16550"
run mesh          megalane_mesh      "$DIE" "$CF" "" "NUM_UNITS=256 ROW_UNITS=16"
run die           brians_supercompute_die "$DIE" "$CF -D UNIT_LANES=16" "unit megalane_mesh die_cluster pcie_link hbm3 unit_clock unit_port_cdc" "NUM_UNITS=256 ROW_UNITS=16"
echo "== done $(date +%H:%M:%S)"
