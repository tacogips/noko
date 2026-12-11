#!/usr/bin/env bash
set -euo pipefail
if [[ ${NOKO_P10_LIVE:-} != 1 || $# != 2 || $1 != --case || ! $2 =~ ^V([1-9]|10)$ ]]; then
    printf '%s\n' 'Live execution requires NOKO_P10_LIVE=1 and --case V1..V10.' >&2
    exit 2
fi
root=$(git rev-parse --show-toplevel)
cd "$root"
exec python3 - "$2" <<'PY'
import datetime
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile

case_id = sys.argv[1]
ledger = pathlib.Path('testdata/audit/live-evidence.toml')
# The checked-in ledger uses one JSON-compatible TOML value per line. Fail closed
# if a different syntax is used rather than guessing at an argv or secret list.
cases = []
for raw in ledger.read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith('#'):
        continue
    if line == '[[case]]':
        cases.append({})
        continue
    key, sep, value = line.partition('=')
    if not sep or not cases:
        raise SystemExit('Unsupported ledger syntax')
    key = key.strip()
    if key in cases[-1]:
        raise SystemExit('Duplicate ledger field')
    try:
        cases[-1][key] = json.loads(value.strip())
    except ValueError:
        raise SystemExit('Unsupported ledger value for ' + key)
selected = [c for c in cases if c.get('id') == case_id]
if len(selected) != 1:
    raise SystemExit('Case missing or duplicated')
case = selected[0]
commands, secrets, gates = (case.get(k) for k in ('commands', 'kinko_secrets', 'gates'))
if not isinstance(commands, list) or not commands or any(not isinstance(c, list) or not c or any(not isinstance(x, str) or not x for x in c) for c in commands):
    raise SystemExit('Case has no complete executable procedure')
if not isinstance(secrets, list) or any(not isinstance(x, str) or not re.fullmatch(r'[A-Z][A-Z0-9_]*', x) for x in secrets):
    raise SystemExit('Invalid secret names')
if not isinstance(gates, list) or any(not isinstance(x, str) or not re.fullmatch(r'NOKO_TEST_LIVE_[A-Z0-9_]+', x) for x in gates):
    raise SystemExit('Invalid gates')
now = datetime.datetime.now(datetime.timezone.utc)
date = now.strftime('%Y-%m-%dT%H:%M:%SZ')
log = pathlib.Path('target/IMPL-07/evidence/P10-C5-LIVE') / case_id / (now.strftime('%Y%m%dT%H%M%SZ') + '.log')
log.parent.mkdir(parents=True, exist_ok=True)
revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
env = {k: v for k, v in os.environ.items() if not k.startswith('NOKO_TEST_LIVE_') and k not in {s for c in cases for s in c.get('kinko_secrets', [])}}
env.update({gate: '1' for gate in gates})
env['CARGO_TERM_QUIET'] = 'true'
status = 0
with tempfile.TemporaryDirectory(prefix='noko-live-home-') as home, log.open('x') as output:
    for command in commands:
        # Cargo test harnesses need the real HOME for mise's toolchain and
        # offline cache; their noko state remains isolated in the temporary dir.
        cargo_test = command[:4] == ['mise', 'exec', '--', 'cargo'] and command[4:5] == ['test']
        isolation = ['NOKO_STATE_DIR=' + home + '/state']
        if not cargo_test:
            isolation.insert(0, 'HOME=' + home)
        prefix = ['kinko', 'exec', '--env', ','.join(secrets), '--'] if secrets else []
        argv = prefix + ['env'] + isolation + command
        output.write('$ ' + shlex.join(argv) + '\n')
        output.flush()
        try:
            status = subprocess.run(argv, env=env, check=False).returncode if case_id == 'V1' else subprocess.run(argv, env=env, stdout=output, stderr=subprocess.STDOUT, check=False).returncode
        except OSError as exc:
            output.write(str(exc) + '\n')
            status = 127
        if status:
            break
    output.write('EXIT_STATUS={}\n'.format(status))
print('date = ' + json.dumps(date))
print('revision = ' + json.dumps(revision))
print('command = ' + json.dumps('; '.join(shlex.join(c) for c in commands)))
print('observed = "OWNER: describe the observed result"')
print('result = ' + json.dumps('pass' if status == 0 else 'fail'))
print('evidence_path = ' + json.dumps(str(log)))
sys.exit(0 if status == 0 else 1)
PY
