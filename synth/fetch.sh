#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Fetch the ASAP7 7.5-track RVT typical-corner libraries (from the OpenROAD flow
# scripts' copy) and merge them into one liberty file for Yosys and ABC.
set -e
W=build/synth; mkdir -p $W/asap7
B=https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/master/flow/platforms/asap7/lib/NLDM
for f in AO_RVT_TT_nldm_211120.lib.gz INVBUF_RVT_TT_nldm_220122.lib.gz OA_RVT_TT_nldm_211120.lib.gz \
         SIMPLE_RVT_TT_nldm_211120.lib.gz SEQ_RVT_TT_nldm_220123.lib; do
    [ -f $W/asap7/$f ] || curl -sfL -o $W/asap7/$f $B/asap7sc7p5t_$f
done
gunzip -kf $W/asap7/*.gz
python3 - $W <<'PY'
import glob, sys
w = sys.argv[1]
head, cells = None, []
for f in sorted(glob.glob(w + '/asap7/*.lib')):
    s = open(f).read()
    i = s.index('\n  cell (')
    if head is None: head = s[:i]
    body = s[i:]
    cells.append(body[:body.rstrip().rindex('}')])
open(w + '/asap7_merged.lib', 'w').write(head + ''.join(cells) + '\n}\n')
PY
