#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Write an empty copy of a module -- its header (parameters and ports) and
# nothing else -- so that a block above it can be synthesized with it as a box.
#   synth/stub.py MODULE FILE.sv > stub.sv
import re, sys
name, path = sys.argv[1], sys.argv[2]
s = open(path).read()
s = re.sub(r'//[^\n]*', '', s)
s = re.sub(r'/\*.*?\*/', '', s, flags=re.S)
m = re.search(r'\bmodule\s+' + re.escape(name) + r'\b', s)
if not m: sys.exit('no module %s in %s' % (name, path))
i = m.end()
def group(i):                      # s[i] == '(' : index just past its matching ')'
    depth = 0
    while True:
        if s[i] == '(': depth += 1
        elif s[i] == ')':
            depth -= 1
            if depth == 0: return i + 1
        i += 1
# optional imports, optional #( parameters ), then ( ports ) ;
while True:
    j = re.compile(r'\s*').match(s, i).end()
    if s.startswith('import', j): i = s.index(';', j) + 1
    elif s.startswith('#', j): i = group(s.index('(', j))
    elif s[j] == '(': i = group(j); break
    else: sys.exit('cannot read the header of ' + name)
i = s.index(';', i) + 1
print('(* blackbox *)\n' + s[m.start():i] + '\nendmodule')
