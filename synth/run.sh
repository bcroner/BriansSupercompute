#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Synthesize one block to ASAP7 cells (the open 7 nm predictive library) and
# report its cells, area, flip-flops, memory bits and critical path.
#
#   synth/run.sh NAME TOP "SV FILES" ["DEFINES"] ["BLACK BOXES"] [SRAM_WORDS]
#
# NAME        results go to build/synth/NAME.{log,stat,srams,json}
# TOP         top module
# DEFINES     "-D X=1 -D Y" for the SystemVerilog frontend
# BLACK BOXES modules synthesized on their own and left as boxes here: each is
#             replaced by its header alone (synth/stub.py)
# SRAM_WORDS  memories of at least this many words stay memories (an SRAM_BB
#             box, counted in bits); smaller ones become flip-flops. Default 64.
#
# Environment: PERIOD (ps, the mapper's target, default 500), CHPARAM
# ("LINES=4 X=2", overrides of the top module's parameters). SAT-based resource
# sharing is off (synth -noshare): on the lane it ran for more than twenty
# minutes without finishing.
#
# Needs Yosys with the slang SystemVerilog frontend (the OSS CAD Suite has
# both) and the merged library (synth/fetch.sh).
set -e
NAME=$1; TOP=$2; FILES=$3; DEFS=$4; BOXES=$5; SRAMW=${6:-64}
W=build/synth; LIB=$W/asap7_merged.lib; PERIOD=${PERIOD:-500}
mkdir -p $W/stubs
[ -f $LIB ] || synth/fetch.sh
G=""; for kv in $CHPARAM; do G="$G -G $kv"; done
# a boxed module's file is replaced by its header
SRC=""
for f in $FILES; do
    keep=$f
    for b in $BOXES; do
        if grep -qE "^\s*module\s+$b\b" $f; then
            python3 synth/stub.py $b $f > $W/stubs/$NAME.$b.sv; keep=$W/stubs/$NAME.$b.sv
        fi
    done
    SRC="$SRC $keep"
done
sed "s/{D}/$PERIOD/g" synth/abc.script > $W/$NAME.abc
back() {   # everything after the design has been read
  echo "hierarchy -top $TOP"
  echo "proc; flatten"
  echo "synth -top $TOP -noshare -run :fine"
  # small memories and lookup tables are logic; the rest stay memories
  echo "memory_map t:\$mem_v2 r:SIZE<$SRAMW %i"
  echo "memory_map t:\$mem_v2 r:WR_PORTS=0 %i"
  echo "tee -o $W/$NAME.srams dump t:\$mem_v2"
  echo "techmap -map synth/mem_bb.v t:\$mem_v2"
  echo "synth -top $TOP -noshare -run fine:"
  echo "dfflibmap -liberty $LIB"
  echo "abc -liberty $LIB -D $PERIOD -script $W/$NAME.abc"
  echo "opt_clean"
  echo "tee -o $W/$NAME.stat stat -liberty $LIB"
}
# Two ways to read SystemVerilog, because neither reads all of this design.
# sv2v and Yosys's own Verilog frontend come first: that frontend finds the
# memories in arrays of arrays (the predictor's tables), which the other turns
# into flip-flops. Where it cannot read a block (the TLB's array reads inside a
# function, the reorder buffer's casts), the slang frontend does.
try_sv2v() {
  DD=$(echo "$DEFS" | sed 's/-D /-D/g')
  GG=""; for kv in $CHPARAM; do GG="$GG -chparam ${kv%%=*} ${kv#*=}"; done
  sv2v -DSYNTHESIS $DD $SRC > $W/$NAME.v 2> $W/$NAME.sv2v.log || return 1
  { echo "read_verilog -lib synth/mem_bb.v"
    echo "read_verilog -defer $W/$NAME.v"
    echo "hierarchy -top $TOP $GG"
    back; } > $W/$NAME.ys
  yosys -q -l $W/$NAME.log $W/$NAME.ys
}
try_slang() {
  { echo "plugin -i slang"
    echo "read_verilog -lib synth/mem_bb.v"
    echo "read_slang --top $TOP -D SYNTHESIS $DEFS $G --empty-blackboxes --ignore-assertions --allow-use-before-declare $SLANG_FLAGS $SRC"
    # an empty module is only a box once it is marked as one (left alone,
    # flatten dissolves it and the logic that fed it is optimized away)
    for b in $BOXES; do echo "blackbox $b $b\$*"; done
    back; } > $W/$NAME.ys
  yosys -q -l $W/$NAME.log $W/$NAME.ys
}
FE=${FRONTEND:-sv2v}
if [ $FE = sv2v ] && ! try_sv2v; then
    # only a block the first frontend cannot read goes to the second; one that
    # ran out of time or memory would only do so again
    grep -q "ERROR" $W/$NAME.log 2>/dev/null || exit 1
    echo "$NAME: the Verilog frontend could not read it ($(grep -m1 ERROR $W/$NAME.log | cut -c1-120)); using slang" >&2
    FE=slang
fi
if [ $FE = slang ]; then try_slang; fi
echo $FE > $W/$NAME.frontend
python3 synth/report.py $W/$NAME
