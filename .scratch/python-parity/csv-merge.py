#!/usr/bin/env python3
"""git merge driver for test/python-tests.csv: merge row by row, keyed on (file, test)."""
import csv, sys
base, ours, theirs = sys.argv[1:4]
def load(p):
    with open(p, newline='') as f:
        r = list(csv.reader(f))
    return r[0], {(x[1], x[2]): x for x in r[1:]}, [(x[1], x[2]) for x in r[1:]]
hb, B, ob = load(base); ho, O, oo = load(ours); ht, T, ot = load(theirs)
assert hb == ho == ht, "header changed"
order = oo + [k for k in ot if k not in O]
out, bad = [], []
for k in order:
    o, t, b = O.get(k), T.get(k), B.get(k)
    if o == t: v = o
    elif o == b: v = t
    elif t == b: v = o
    else: bad.append(k); v = o
    if v is not None: out.append(v)
with open(ours, 'w', newline='') as f:
    w = csv.writer(f, lineterminator='\r\n'); w.writerow(ho); w.writerows(out)
if bad:
    sys.stderr.write("csv-merge conflicts: %r\n" % bad); sys.exit(1)
