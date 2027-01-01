#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# One block's synthesis results, from Yosys's reports: cells, area in ASAP7,
# NAND2 equivalents, a transistor estimate (4 per NAND2 equivalent),
# flip-flops, SRAM bits left as memories, and ABC's critical path.
import json, re, sys
base = sys.argv[1]
stat = open(base + '.stat').read()
log = open(base + '.log', errors='replace').read()
NAND2 = 0.05832                      # NAND2xp5_ASAP7_75t_R, um^2
cells = int(re.search(r'Number of cells:\s+(\d+)', stat).group(1))
area = float(re.search(r"Chip area for (?:top )?module '[^']+': ([0-9.]+)", stat).group(1))
ffs = sum(int(n) for n in re.findall(r'^\s+\S*DFF\S*\s+(\d+)$', stat, re.M))
ff_area = 0.0
unmapped = {k: int(v) for k, v in re.findall(r'^\s+(\$_\S+)\s+(\d+)$', stat, re.M)}
boxes = {}
for k, v in re.findall(r'^\s+(\S+)\s+(\d+)$', stat, re.M):
    if 'ASAP7' in k or k.startswith('$_'): continue
    k = re.sub(r'^\$paramod(\$[0-9a-f]+)?\\\\', '', k).split('\\')[0]     # a parameterized box: its module's name
    boxes[k] = boxes.get(k, 0) + int(v)
# memories left as memories (SRAM_BB boxes): words x width of each
import os
sram_bits, srams = 0, []
if os.path.exists(base + '.srams'):
    d = open(base + '.srams').read()
    for blk in d.split('cell $mem_v2')[1:]:
        size = int(re.search(r'parameter (?:signed )?\\SIZE (\d+)', blk).group(1))
        width = int(re.search(r'parameter (?:signed )?\\WIDTH (\d+)', blk).group(1))
        sram_bits += size * width
        srams.append('%dx%d' % (size, width))
d = re.findall(r'Delay\s*=\s*([0-9.]+)\s*ps', log)
delay = float(d[-1]) if d else None
# flip-flops Yosys could not map to a library cell are costed as a library
# flip-flop with asynchronous set and reset
extra = sum(unmapped.values()) * 0.33534
ge = (area + extra) / NAND2
out = dict(cells=cells, area_um2=round(area + extra, 1), nand2_eq=round(ge), transistors=round(4 * ge),
           flops=ffs + sum(unmapped.values()), unmapped=unmapped, boxes=boxes,
           sram_bits=sram_bits, srams=srams, frontend=open(base + '.frontend').read().strip() if os.path.exists(base + '.frontend') else '', critical_path_ps=delay)
json.dump(out, open(base + '.json', 'w'), indent=1)
print(json.dumps(out))
