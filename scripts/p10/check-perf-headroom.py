#!/usr/bin/env python3
"""Check retained calibration samples against the declared time budgets."""
import json
import pathlib
import re
import statistics
import sys

root = pathlib.Path(__file__).resolve().parents[2]
blocks = (root / 'testdata/audit/budgets.toml').read_text().split('[[budget]]')[1:]
budgets = {}
for block in blocks:
    fields = dict(re.findall(r'^\s*(id|budget)\s*=\s*([^\n#]+)', block, re.MULTILINE))
    budgets[fields['id'].strip().strip('"')] = float(fields['budget'])
results = json.loads((root / 'testdata/perf/calibration-macos-aarch64.json').read_text())['results']
failed = False
for item in results:
    if item['metric'] not in ('wall_ms_p95', 'startup_ms') or not item['samples']:
        continue
    required = max(10.0, 3 * statistics.median(item['samples']))
    actual = budgets[item['id']]
    print(f"{item['id']}: budget={actual:.3f} required={required:.6f} samples={len(item['samples'])}")
    if len(item['samples']) != 20 or actual < required:
        failed = True
sys.exit(int(failed))
