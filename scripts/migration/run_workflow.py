#!/usr/bin/env python3
"""Run a bundled workflow and restart proof handoffs in fresh sessions."""
import argparse
import hashlib
import json
import re
from pathlib import Path
import subprocess
import sys
import uuid


LINEAR = frozenset('noko-adapter noko-aicli noko-cliargs noko-flowgraph noko-pdfcli'.split())


def linear_failure(events, workflow, status):
    start = events[0]
    sid = start.get('sessionId')
    if (start.get('type') != 'session_started' or start.get('workflowId') != workflow
            or not isinstance(sid, str) or not re.fullmatch(r'[A-Za-z0-9._-]+', sid)
            or status <= 0):
        raise ValueError('invalid linear session or exit status')
    ends = [e for e in events if e.get('type') == 'session_completed']
    if len(ends) != 1:
        raise ValueError('missing terminal session')
    end = ends[0]
    gates = {'verify-design': 'record', 'verify-proof': 'recheck'} if workflow == 'noko-cliargs' else {'proof-gate': 'record', 'proof-recheck': 'recheck'}
    step = end.get('currentStepId')
    mode = gates.get(step)
    if (not mode or end.get('workflowId') != workflow or end.get('sessionId') != sid
            or end.get('status') != 'failed' or end.get('exitCode') != status):
        raise ValueError('terminal failure is not the matching proof gate')
    starts = [e for e in events if e.get('type') == 'step_started'
              and e.get('currentStepId') == step and e.get('sessionId', sid) == sid
              and isinstance(e.get('executionId'), str) and e.get('executionId')]
    if len(starts) != 1 or events.index(starts[0]) >= events.index(end):
        raise ValueError('missing matching gate execution')
    last = events[-1]
    child = last.get('childExitCode')
    if (last.get('type') is not None or last.get('sessionId') != sid
            or last.get('target') != workflow or last.get('status') != 'failed'
            or last.get('exitCode') != status or status != 1
            or last.get('failureKind') != 'adapterFailure'
            or not isinstance(child, int) or isinstance(child, bool) or child <= 0):
        raise ValueError('unmatched final failure')
    package = workflow.removeprefix('noko-')
    expected = Path('.raven') / f'noko-{package}-{mode}-{sid}.log'
    if not expected.is_file():
        raise ValueError('missing proof log')
    lines = expected.read_text().splitlines()
    if not lines or lines[-1] != f'exit status: {child}':
        raise ValueError('proof log exit status mismatch')
    markers = []
    for line in lines[:-1]:
        try:
            marker = json.loads(line)
        except ValueError:
            continue
        if isinstance(marker, dict) and marker.get('restartRevision') is True:
            markers.append(marker)
    if markers != [{'restartRevision': True, 'package': package, 'mode': mode,
                    'workflowExecutionId': sid, 'accepted': False, 'passed': False,
                    'log': str(expected)}]:
        raise ValueError('missing matching proof marker')
    return sid, expected


def validate_handoff(workflow, sid, output, existing_logs):
    name = output.get('log')
    gate = output.get('gate')
    pkg = workflow.removeprefix('noko-')
    if not isinstance(name, str) or gate not in ('record', 'recheck', 'verify'):
        raise ValueError('invalid handoff log')
    pattern = (rf'\.raven/noko-{re.escape(pkg)}-verify-{re.escape(sid)}-[0-9a-f]{{32}}\.log'
               if gate == 'verify' else
               rf'\.raven/noko-{re.escape(pkg)}-{gate}-{re.escape(sid)}(?:-[1-9][0-9]*)?\.log')
    path = Path(name)
    if not re.fullmatch(pattern, name) or path in existing_logs or path.is_symlink():
        raise ValueError('stale or unbound handoff log')
    data = path.read_bytes()
    if not data.endswith(b'\n') or hashlib.sha256(data).hexdigest() != output.get('logSha256'):
        raise ValueError('handoff log digest mismatch')
    lines = data.decode('utf-8').splitlines()
    if gate == 'verify':
        marker = json.loads(lines[-1])
        command = ['mise', 'exec', '--', 'sh', 'scripts/verify-design.sh', pkg, 'recheck']
        code = marker.get('exitCode')
        if (marker != dict(package=pkg, workflowExecutionId=sid, gate='verify', command=command, exitCode=code)
                or not ((isinstance(code, int) and not isinstance(code, bool) and code != 0) or code == 'launch error')
                or len(lines) < 3 or lines[-2] != ('exit: launch error' if code == 'launch error' else 'exit ' + str(code))
                or '$ ' + ' '.join(command) not in lines[:-2]):
            raise ValueError('invalid failed audit evidence')
    else:
        marker = json.loads(lines[-2])
        if (marker != dict(restartRevision=True, package=pkg, mode=gate, workflowExecutionId=sid,
                           accepted=False, passed=False, log=name)
                or not re.fullmatch(r'exit status: [1-9][0-9]*', lines[-1])):
            raise ValueError('invalid proof evidence')
    return path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('workflow', choices=['noko-flowapi', 'noko-flowrun', *sorted(LINEAR)])
    parser.add_argument('--entry-step', choices=['design-revision'])
    parser.add_argument('--previous-log', type=Path)
    parser.add_argument('--mock-scenario', type=Path)
    args = parser.parse_args()
    if bool(args.entry_step) != bool(args.previous_log):
        parser.error('--entry-step design-revision and --previous-log must be supplied together')
    if args.previous_log and not args.previous_log.is_file():
        parser.error('previous log must exist')
    base = Path('.raven') / 'workflow-runs'
    base.mkdir(parents=True, exist_ok=True)
    previous = args.previous_log
    seen = set()
    snapshots = {}
    if args.workflow in LINEAR and previous:
        try:
            prior = [json.loads(line) for line in previous.read_text().splitlines()]
            end = next(e for e in prior if e.get('type') == 'session_completed')
            prior_sid, previous = linear_failure(prior, args.workflow, end['exitCode'])
            seen.add(prior_sid)
            prior_snapshot = Path('.raven') / f'design-{args.workflow.removeprefix("noko-")}-{prior_sid}.sha256'
            if prior_snapshot.exists():
                snapshots[prior_snapshot] = prior_snapshot.read_bytes()
        except (ValueError, KeyError, TypeError, StopIteration, OSError) as exc:
            parser.error(f'invalid previous workflow log: {exc}')
    for _ in range(10):
        log = base / (args.workflow + '-' + uuid.uuid4().hex + '.jsonl')
        # Same limits and absolute definition directory as the durable queue
        # runner, so long proof-recovery sessions are not cut by Riela defaults.
        command = ['riela', 'workflow', 'run', args.workflow, '--workflow-definition-dir',
                   str(Path('.riela/workflows').resolve()), '--max-steps', '800',
                   '--max-loop-iterations', '200', '--output', 'jsonl']
        if previous:
            command += ['--entry-step', 'design-revision', '--variables',
                        json.dumps({'previousLog': str(previous)})]
        if args.mock_scenario:
            command += ['--mock-scenario', str(args.mock_scenario)]
        existing_logs = set(Path('.raven').glob('noko-*.log'))
        with log.open('x') as out:
            result = subprocess.run(command, stdout=out, stderr=subprocess.STDOUT, check=False)
        print('workflow log:', log, 'exit status:', result.returncode, flush=True)
        try:
            with log.open() as stream:
                events = [json.loads(line) for line in stream]
            start, last = events[0], events[-1]
            if any(not path.is_file() or path.read_bytes() != data for path, data in snapshots.items()):
                raise ValueError('previous snapshot changed')
            if args.workflow in LINEAR and result.returncode != 0:
                sid, gate_log = linear_failure(events, args.workflow, result.returncode)
                if gate_log in existing_logs:
                    raise ValueError('proof log was not new')
                if sid in seen:
                    raise ValueError('repeated session')
                seen.add(sid)
                snapshot = Path('.raven') / f'design-{args.workflow.removeprefix("noko-")}-{sid}.sha256'
                if snapshot.exists():
                    snapshots[snapshot] = snapshot.read_bytes()
                previous = gate_log
                continue
            if any(not path.is_file() or path.read_bytes() != data for path, data in snapshots.items()):
                raise ValueError('previous snapshot changed')
            sid = start['sessionId']
            info = last['result']
            if (start['type'] != 'session_started' or start['workflowId'] != args.workflow
                    or not isinstance(sid, str) or not sid or sid in seen
                    or last['type'] != 'run_result' or info['workflowId'] != args.workflow):
                raise ValueError('unbound or repeated session')
            seen.add(sid)
            if info.get('status') == 'cancelled':
                raise ValueError('workflow cancelled')
            output = info.get('rootOutput', {})
            if result.returncode == 0 and info.get('status') == 'completed' and info.get('exitCode') == 0:
                if (output.get('accepted') is True and not output.get('restartRevision')
                        and (args.workflow not in LINEAR or
                             (output.get('verdict') == 'APPROVED'))):
                    if args.workflow in LINEAR:
                        reviews = [e for e in events if e.get('type') == 'step_completed'
                                   and e.get('currentStepId') == 'review'
                                   and e.get('sessionId') == sid
                                   and e.get('workflowId') == args.workflow]
                        if not reviews:
                            raise ValueError('missing final review completion')
                        package = args.workflow.removeprefix('noko-')
                        snapshot = Path('.raven') / f'design-{package}-{sid}.sha256'
                        for mode in ('record', 'recheck'):
                            proof_log = Path('.raven') / f'noko-{package}-{mode}-{sid}.log'
                            if not proof_log.is_file() or not proof_log.read_text().splitlines() or proof_log.read_text().splitlines()[-1] != 'exit status: 0':
                                raise ValueError('missing successful proof ' + mode)
                        if not snapshot.is_file():
                            raise ValueError('missing reviewed snapshot')
                    return 0
                gate_log = output.get('log')
                if (args.workflow not in LINEAR and output.get('accepted') is False and output.get('restartRevision') is True
                        and output.get('workflowExecutionId') == sid
                        and output.get('gate') in ('record', 'recheck', 'verify', 'proof-gate', 'proof-recheck')
                        and isinstance(gate_log, str)):
                    previous = validate_handoff(args.workflow, sid, output, existing_logs)
                    continue
            raise ValueError('workflow did not produce an accepted result or valid proof handoff')
        except (ValueError, KeyError, TypeError, IndexError, OSError) as exc:
            print(f'{exc}; inspect {log}', file=sys.stderr)
            return 1
    print('proof restart limit reached', file=sys.stderr)
    return 1


if __name__ == '__main__':
    sys.exit(main())
