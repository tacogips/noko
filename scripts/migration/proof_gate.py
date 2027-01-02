#!/usr/bin/env python3
"""Validate a signed review before running the package proof verifier."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = frozenset('adapter cliargs aicli pdfcli flowgraph flowapi flowrun runstate runstore runhost flowplan planhost catalog agentpolicy codexturn agentusage agentquota'.split())
LINEAR = frozenset('adapter cliargs aicli pdfcli flowgraph'.split())
ID = re.compile(r'[A-Za-z0-9._-]+\Z')
DIGEST = re.compile(r'[0-9a-f]{64}\Z')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def paths(package):
    base = Path('odin') / package
    return [base / 'design.md', base / 'design-review.md', base / 'proofs' / (package.capitalize() + '.lean')]


def snapshot_path(package, session):
    if package not in PACKAGES or not isinstance(session, str) or not ID.fullmatch(session):
        raise ValueError('invalid package or workflow session')
    return Path('.raven') / ('design-' + package + '-' + session + '.sha256')


def canonical_program(package, mode):
    if package not in PACKAGES or mode not in ('record', 'recheck'):
        raise ValueError('invalid package or mode')
    return f'mise exec -- sh scripts/verify-design.sh {package} {mode} >&2'


def preflight(package, session, envelope):
    metadata = envelope['input']['_rielaInput']
    if metadata['workflowExecutionId'] != session:
        raise ValueError('workflow session mismatch')
    messages = metadata['messages']
    if not isinstance(messages, list) or not messages:
        raise ValueError('expected direct review message')
    latest = metadata.get('latest')
    if latest is None and len(messages) == 1:
        message = messages[0]
    else:
        if not isinstance(latest, dict) or not latest.get('communicationId'):
            raise ValueError('missing current review identity')
        matches = [m for m in messages if isinstance(m, dict)
                   and m.get('communicationId') == latest['communicationId']]
        if len(matches) != 1 or messages[-1] != matches[0]:
            raise ValueError('ambiguous or stale current review')
        message = matches[0]
        for key in ('createdOrder', 'fromStepId', 'toStepId', 'sourceStepExecutionId',
                    'workflowExecutionId', 'transitionCondition', 'deliveryKind', 'lifecycleStatus'):
            if key in latest and latest[key] != message.get(key):
                raise ValueError('current review metadata mismatch')
        if message.get('lifecycleStatus') != 'delivered':
            raise ValueError('current review was not delivered')
    if (message.get('fromStepId') != 'design-review'
            or message.get('transitionCondition') != 'approved'
            or message.get('toStepId') not in ('proof-gate', 'verify-design')
            or message.get('workflowExecutionId') != session
            or message.get('deliveryKind') != 'direct'):
        raise ValueError('input is not from design-review')
    step = message['sourceStepExecutionId']
    if not isinstance(step, str) or not ID.fullmatch(step):
        raise ValueError('invalid review execution')
    payload = message['payload']
    if payload.get('approved') is not True:
        raise ValueError('review was not approved')
    report = paths(package)[1].read_bytes()
    if payload.get('reportSha256') != sha(report):
        raise ValueError('review report digest mismatch')
    lines = report.decode('utf-8').splitlines()
    if not lines or lines[0] != 'APPROVED' or not any(x.strip() for x in lines[1:]):
        raise ValueError('review report lacks approval or rationale')
    fields = {}
    rationale = []
    for line in lines[1:]:
        match = re.fullmatch(r'(workflowExecutionId|sourceStepExecutionId|designSha256|proofSha256): ([^ ]+)', line)
        if match:
            if match[1] in fields:
                raise ValueError('duplicate signed field')
            fields[match[1]] = match[2]
        elif line.strip():
            rationale.append(line.strip())
    if not rationale:
        raise ValueError('review report lacks rationale')
    design, review, proof = paths(package)
    expected = {'workflowExecutionId': session, 'sourceStepExecutionId': step,
                'designSha256': sha(design.read_bytes()), 'proofSha256': sha(proof.read_bytes())}
    if fields != expected:
        raise ValueError('signed review does not match current inputs')
    return {str(design): expected['designSha256'], str(review): sha(report), str(proof): expected['proofSha256']}


def check_snapshot(path, expected):
    lines = path.read_text().splitlines()
    parsed = {}
    for line in lines:
        match = re.fullmatch(r'([0-9a-f]{64})  (.+)', line)
        if not match or match[2] in parsed:
            raise ValueError('invalid snapshot')
        parsed[match[2]] = match[1]
    if parsed != expected:
        raise ValueError('snapshot differs from approved inputs')


def main(argv):
    if len(argv) != 4:
        raise ValueError('expected package, mode and verifier program')
    _, package, mode, program = argv
    if program != canonical_program(package, mode):
        raise ValueError('unexpected verifier program')
    session = os.environ.get('RIELA_WORKFLOW_EXECUTION_ID', '')
    snapshot = snapshot_path(package, session)
    log = Path('.raven') / ('noko-' + package + '-' + mode + '-' + session + '.log')
    log.parent.mkdir(parents=True, exist_ok=True)
    status = 1
    base_log = log
    suffix = 0
    while True:
        try:
            output = log.open('x')
            break
        except FileExistsError:
            suffix += 1
            log = base_log.with_name(f'{base_log.stem}-{suffix}{base_log.suffix}')
    with output:
        try:
            expected = preflight(package, session, json.load(sys.stdin)) if mode == 'record' else None
            result = subprocess.run(['/bin/sh', '-ec', program], stdout=output, stderr=output, check=False)
            status = result.returncode if result.returncode >= 0 else 128 - result.returncode
            if status == 0 and expected is not None:
                check_snapshot(snapshot, expected)
        except (ValueError, KeyError, TypeError, OSError, UnicodeError) as exc:
            print(str(exc), file=output)
            status = 1
        restart = package in LINEAR or mode == 'recheck' or os.path.lexists(snapshot)
        if status != 0:
            print(json.dumps({'restartRevision': restart, 'package': package, 'mode': mode,
                              'workflowExecutionId': session, 'accepted': False,
                              'passed': False, 'log': str(log)}), file=output)
        print('exit status:', status, file=output)
    if status == 0:
        print(json.dumps({'approved': True, 'passed': True, 'log': str(log)}))
    else:
        print(json.dumps({'passed': False, 'accepted': False, 'restartRevision': restart, 'log': str(log), 'workflowExecutionId': session, 'gate': mode}))
        return status if package in LINEAR else 0
    return status


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv))
    except (ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(2)
