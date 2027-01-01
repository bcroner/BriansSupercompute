#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# The die's totals from the per-block results in build/synth/*.json: each block
# was synthesized with the blocks below it as boxes, so a block's total is its
# own logic plus its children's, times how many of each it holds. Prints a
# markdown table (docs/synthesis.md is made from it) and says which blocks have
# no result.
import json, os, sys
W = sys.argv[1] if len(sys.argv) > 1 else 'build/synth'
DFF = 0.2916 / 0.05832 * 4          # transistors in one library flip-flop, at 4 per NAND2 equivalent

# block: (result file, {child: count})
H = {
    'worker':        ('worker', {}),
    'lane':          ('lane', {'worker': 16}),
    'pmp_check':     ('ctrl_pmp_check', {}),
    'tlb':           ('ctrl_tlb_sv39', {}),
    'fetch':         ('ctrl_fetch_10wide', {}),
    'tage':          ('ctrl_tage_predictor', {}),
    'decode':        ('ctrl_decode_10wide', {}),
    'rename':        ('ctrl_rename_10wide', {}),
    'issue queue':   ('ctrl_issue_queue', {}),
    'register file': ('ctrl_phys_regfile', {}),
    'execute':       ('ctrl_exec_21pipe_engine', {}),
    'fpu':           ('ctrl_fpu', {}),
    'rob':           ('ctrl_rob_640', {'pmp_check': 2, 'fpu': 1}),
    'l1i control':   ('ctrl_l1i_cache', {}),
    'l1d control':   ('ctrl_l1d_cache', {}),
    'core':          ('ctrl_core', {'tlb': 1, 'pmp_check': 3, 'fetch': 1, 'tage': 1, 'decode': 1, 'rename': 1,
                                    'issue queue': 1, 'register file': 1, 'execute': 1, 'rob': 1}),
    'controller':    ('ctrl_tile', {'core': 1, 'l1i control': 1, 'l1d control': 1}),
    'plic':          ('plic', {}),
    'uart':          ('uart', {}),
    'unit':          ('unit', {'controller': 17, 'lane': 16}),
    'unit clock':    ('unit_clock', {}),
    'unit crossing': ('unit_port_cdc', {}),
    'pcie link':     ('pcie_link', {}),
    'host cluster':  ('die_cluster', {'controller': 4, 'plic': 1, 'uart': 1}),
    'die controller cluster': ('die_cluster', {'controller': 17, 'plic': 1, 'uart': 1}),
    'mesh':          ('mesh', {}),
    'die':           ('die', {'unit': 256, 'unit clock': 256, 'unit crossing': 256, 'mesh': 1, 'pcie link': 1,
                              'host cluster': 1, 'die controller cluster': 1}),
}
missing = []
def own(b):
    f = os.path.join(W, H[b][0] + '.json')
    if not os.path.exists(f):
        if b not in missing: missing.append(b)
        return None
    r = json.load(open(f))
    t = r['transistors']
    # the L1s were synthesized at 4 lines with their lines as flip-flops: take those out
    if 'lines_as_flops' in r: t -= r['lines_as_flops'] * DFF
    return dict(t=t, ff=r['flops'] - r.get('lines_as_flops', 0), sram=r.get('sram_bits', 0), ps=r.get('critical_path_ps'))
def total(b):
    o = own(b) or dict(t=0, ff=0, sram=0, ps=None)
    t, ff, sram = o['t'], o['ff'], o['sram']
    for c, n in H[b][1].items():
        ct, cf, cs = total(c)
        t += n * ct; ff += n * cf; sram += n * cs
    return t, ff, sram
def fmt(n):
    return ('%.2f B' % (n / 1e9)) if n >= 1e9 else ('%.2f M' % (n / 1e6)) if n >= 1e6 else ('%.1f k' % (n / 1e3))
print('| block | its own logic (transistors) | with what it holds | flip-flops | critical path (ps) |')
print('|---|---|---|---|---|')
for b in H:
    o = own(b)
    t, ff, sram = total(b)
    print('| %s | %s | %s | %s | %s |' % (b, fmt(o['t']) if o else 'not synthesized', fmt(t), format(ff, ','),
                                       ('%.0f' % o['ps']) if o and o['ps'] else ''))
if missing: print('\nnot synthesized:', ', '.join(missing))
