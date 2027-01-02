#!/usr/bin/env python3
"""Run a bundled workflow and restart proof handoffs in fresh sessions."""
import argparse
import hashlib
import json
import os
import re
import runpy
from pathlib import Path
import stat
import subprocess
import sys
import uuid


LINEAR = frozenset('noko-adapter noko-aicli noko-cliargs noko-flowgraph noko-pdfcli'.split())
SAFE_ID = re.compile(r'[A-Za-z0-9._-]+')
FAILURE_TYPE = re.compile(r'budget|loop.?guard|exhaust|cancel|fail|time.?out|max.?steps', re.I)
FAILED_STATUS = frozenset('failed cancelled canceled error timed_out timeout rejected skipped'.split())


def _reject_constant(name):
    raise ValueError('non-JSON constant ' + name)


def physical_lines(text):
    """Split on LF only (CRLF allowed); U+2028, U+2029 and U+0085 stay in a line."""
    lines = text.split('\n')
    if lines and lines[-1] == '':
        lines.pop()
    return [line[:-1] if line.endswith('\r') else line for line in lines]


def read_jsonl(path):
    """Read a complete newline-terminated UTF-8 JSON Lines file without salvage."""
    data = Path(path).read_bytes()
    if not data or not data.endswith(b'\n'):
        raise ValueError('empty or truncated JSON Lines stream')
    records = []
    for number, raw in enumerate(data.split(b'\n')[:-1], 1):
        if raw.endswith(b'\r'):
            raw = raw[:-1]
        try:
            text = raw.decode('utf-8')
            record = json.loads(text, parse_constant=_reject_constant)
        except (UnicodeDecodeError, ValueError, RecursionError) as exc:
            raise ValueError(f'invalid JSON Lines record {number}: {exc}') from None
        if not isinstance(record, dict):
            raise ValueError(f'JSON Lines record {number} is not an object')
        records.append(record)
    return records


def raven_setup(source):
    """Load the shared bootstrap only in checkouts with its pinned source layout."""
    source = source.resolve()
    script = source / "scripts/raven-setup.py"
    if not os.path.lexists(script) or not (source / ".gitmodules").is_file():
        return None
    if script.resolve() != script or not script.is_file():
        raise ValueError(f"untrusted Raven setup script: {script}")
    sys.path.insert(0, str(script.parent))
    try:
        return runpy.run_path(str(script))
    finally:
        sys.path.pop(0)


def raven_executable(source, *, bootstrap=False):
    """Select Raven from the trusted checkout, never from a target's output."""
    source = source.resolve()
    setup = raven_setup(source)
    if setup is not None:
        return setup['bootstrap'](source, build=bootstrap)
    directory = source / 'bin'
    exe = directory / 'raven'
    if os.path.lexists(directory) and (directory.is_symlink() or not directory.is_dir()):
        raise ValueError(f'{directory} must be a physical directory')
    try:
        info = exe.lstat()
    except FileNotFoundError:
        if not bootstrap:
            raise FileNotFoundError(f'Raven CLI is missing: {exe}') from None
        for name in ('.raven', '_apalache-out'):
            slot = source / name
            if os.path.lexists(slot) and (slot.is_symlink() or not slot.is_dir()):
                raise ValueError(f'cannot bootstrap Raven through unvalidated output {slot}')
        for name in ('mise.toml', 'scripts/raven-setup.py'):
            build_input = source / name
            if build_input.is_symlink() or not build_input.is_file():
                raise ValueError(f'cannot bootstrap Raven without trusted build input {build_input}')
        raven_command(['mise', 'run', 'build:cli'], source)
        return raven_executable(source)
    if not stat.S_ISREG(info.st_mode) or not os.access(exe, os.X_OK):
        raise ValueError(f'Raven CLI is not a physical executable: {exe}')
    return exe


def raven_command(command, target, *, env=None):
    try:
        done = subprocess.run(command, cwd=target, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, check=False)
    except (OSError, UnicodeError) as exc:
        raise ValueError(f'{" ".join(command)} in {target}: {exc}') from exc
    if done.returncode:
        detail = (done.stderr or done.stdout).strip()
        raise ValueError(f'{" ".join(command)} in {target} exited {done.returncode}: {detail}')
    return done.stdout


def raven_path(exe, target, *action, env=None):
    reply = raven_command([str(exe), *action], target, env=env).removesuffix('\n')
    path = Path(reply)
    if not path.is_absolute() or any(delimiter in reply for delimiter in ('\n', '\r', '\0')):
        raise ValueError(f'{exe} {" ".join(action)} in {target} returned an invalid path: {reply!r}')
    return path


def prepare_raven(source=None, *, project=None):
    """Prepare missing output with the trusted CLI and verify its active home."""
    project = Path.cwd() if project is None else Path(project).resolve(strict=True)
    raven = project / '.raven'
    paired = project / '_apalache-out'
    if (not (project / '.gitmodules').exists() and raven.is_dir() and not raven.is_symlink()
            and (not os.path.lexists(paired) or (paired.is_dir() and not paired.is_symlink()))):
        # Copied standalone tooling can use established local physical output.
        return
    if source is None:
        source = Path(__file__).resolve().parents[2]
    setup = raven_setup(source)
    if setup is not None:
        exe = setup["bootstrap"](source, build=True)
        setup["placement"](exe, project, prepare=True, local=True)
        return
    if os.path.lexists(raven):
        if not raven.is_dir():
            raise ValueError('.raven is not a directory')
        return
    exe = raven_executable(source, bootstrap=True)
    raven_command([str(exe), 'builds', 'prepare'], project)
    if not raven.is_dir():
        raise ValueError(f'Raven builds prepare in {project} did not create a .raven directory')
    home = raven_path(exe, project, 'home')
    if not home.is_dir() or not raven.samefile(home):
        raise ValueError(f'{raven} placement conflicts with the active Raven home at {home}')


def graph(workflow):
    if workflow in LINEAR:
        record, check = (('verify-design', 'verify-proof') if workflow == 'noko-cliargs'
                         else ('proof-gate', 'proof-recheck'))
        return {'design': {'design-review'}, 'design-review': {record, 'design-revision'},
                record: {'implement'}, 'implement': {'test'}, 'test': {check},
                check: {'review'}, 'review': set(), 'design-revision': {'design-review'}}
    return {'design': {'design-review'}, 'design-review': {'proof-gate', 'design-revision'},
            'proof-gate': {'implement', 'proof-handoff', 'design-revision'},
            'implement': {'test'}, 'test': {'proof-recheck'},
            'proof-recheck': {'verify', 'proof-handoff'},
            'verify': {'review', 'implement', 'proof-handoff'},
            'review': {'accepted', 'implement'}, 'accepted': set(),
            'design-revision': {'design-review'}, 'proof-handoff': set()}


def _step_ok(event):
    status = event.get('status')
    code = event.get('exitCode')
    return not (isinstance(status, str) and status.lower() in FAILED_STATUS
                or event.get('error') or event.get('skipped') is True
                or (code is not None and (isinstance(code, bool) or code != 0)))


def _decision_ok(event, workflow):
    for key in ('output', 'rootOutput', 'payload', 'result'):
        value = event.get(key)
        if isinstance(value, dict):
            if 'approved' in value and value['approved'] is not True:
                return False
            if 'accepted' in value and value['accepted'] is not True:
                return False
            if 'verdict' in value and value['verdict'] != 'APPROVED':
                return False
            if 'restartRevision' in value and value['restartRevision']:
                return False
    return True


def check_session(events, workflow, entry, goal):
    """Verify one whole Riela session; ``goal`` is 'accepted' or a handoff gate step."""
    if not events or len(events) < 3:
        raise ValueError('session events are incomplete')
    start, last = events[0], events[-1]
    sid = start.get('sessionId')
    if (start.get('type') != 'session_started' or start.get('workflowId') != workflow
            or not isinstance(sid, str) or not SAFE_ID.fullmatch(sid)):
        raise ValueError('unbound or unsafe session')
    for event in events:
        kind = event.get('type')
        if isinstance(kind, str) and FAILURE_TYPE.search(kind):
            raise ValueError('failure, budget or loop-guard event: ' + kind)
        if event.get('loopBudgetDiagnostic'):
            raise ValueError('loop budget exit recorded')
        if event.get('sessionId', sid) != sid or event.get('workflowId', workflow) != workflow:
            raise ValueError('conflicting session identity')
    kinds = [e.get('type') for e in events]
    if kinds.count('session_started') != 1 or kinds.count('session_completed') != 1 \
            or kinds.count('run_result') != 1 or last.get('type') != 'run_result':
        raise ValueError('missing or repeated session terminal records')
    end_at = kinds.index('session_completed')
    end = events[end_at]
    if end.get('exitCode') != 0 or isinstance(end.get('exitCode'), bool):
        raise ValueError('terminal exit code is not zero')
    if end.get('status') != 'completed':
        raise ValueError('session did not complete')
    info = last.get('result')
    if (not isinstance(info, dict) or info.get('workflowId') != workflow
            or info.get('sessionId', sid) != sid or info.get('status') != 'completed'
            or info.get('exitCode') != 0 or isinstance(info.get('exitCode'), bool)):
        raise ValueError('final result does not match the completed session')
    edges = graph(workflow)
    executed = []
    pending = None
    seen = set()
    for at, event in enumerate(events):
        kind = event.get('type')
        if kind not in ('step_started', 'step_completed'):
            continue
        if at > end_at:
            raise ValueError('step event after terminal completion')
        xid = event.get('executionId')
        if kind == 'step_started':
            step = event.get('currentStepId')
            if (pending is not None or not isinstance(xid, str) or not xid or xid in seen
                    or step not in edges):
                raise ValueError('unmatched, reused or unknown step execution')
            seen.add(xid)
            pending = (xid, step)
        else:
            if pending is None or xid != pending[0] or not _step_ok(event):
                raise ValueError('step completion is unmatched or unsuccessful')
            executed.append((pending[1], event))
            pending = None
    if pending is not None or not executed:
        raise ValueError('unfinished or missing step executions')
    names = [name for name, _ in executed]
    if names[0] != ('design-revision' if entry else 'design'):
        raise ValueError('session did not start at the requested entry')
    for (name, completion), following in zip(executed, names[1:] + [None]):
        if following is not None and following not in edges[name]:
            raise ValueError(f'unexpected transition {name} -> {following}')
        successor = completion.get('currentStepId')
        if following is not None and isinstance(successor, str) and successor not in (name, following):
            raise ValueError('step completion names a different successor')
    if goal == 'accepted':
        tail = (['review'] if workflow in LINEAR else
                ['implement', 'test', 'proof-recheck', 'verify', 'review', 'accepted'])
        if workflow in LINEAR:
            record, check = (('verify-design', 'verify-proof') if workflow == 'noko-cliargs'
                             else ('proof-gate', 'proof-recheck'))
            tail = ['design-review', record, 'implement', 'test', check, 'review']
        if names[-len(tail):] != tail:
            raise ValueError('final verified review and acceptance path is missing')
        review = executed[-2 if workflow not in LINEAR else -1][1]
        if not _decision_ok(review, workflow):
            raise ValueError('final review does not approve')
    else:
        if names[-1] != 'proof-handoff' or len(names) < 2 or names[-2] != goal:
            raise ValueError('proof handoff was not reached from the failed gate')
    return sid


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
    lines = physical_lines(expected.read_text(encoding='utf-8'))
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
    lines = physical_lines(data.decode('utf-8'))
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


def check_agent_profiles(base):
    """Validate local agent bindings before each launch, including a proof handoff."""
    workflow = json.loads((base / 'workflow.json').read_text())
    nodes = [json.loads((base / row['nodeFile']).read_text()) for row in workflow['nodes']]
    if any(node.get('nodeType') != 'command' for node in nodes):
        policy = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'check-workflow-roles.py'))
        policy['check_profiles'](base.name, base)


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
    try:
        prepare_raven()
        base = Path('.raven') / 'workflow-runs'
        base.mkdir(parents=True, exist_ok=True)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print(f'cannot prepare .raven: {exc}', file=sys.stderr)
        return 1
    previous = args.previous_log
    seen = set()
    snapshots = {}
    if args.workflow in LINEAR and previous:
        try:
            prior = read_jsonl(previous)
            end = next(e for e in prior if e.get('type') == 'session_completed')
            prior_sid, previous = linear_failure(prior, args.workflow, end['exitCode'])
            seen.add(prior_sid)
            prior_snapshot = Path('.raven') / f'design-{args.workflow.removeprefix("noko-")}-{prior_sid}.sha256'
            if prior_snapshot.exists():
                snapshots[prior_snapshot] = prior_snapshot.read_bytes()
        except (ValueError, KeyError, TypeError, StopIteration, OSError) as exc:
            parser.error(f'invalid previous workflow log: {exc}')
    for _ in range(10):
        check_agent_profiles(Path('.riela/workflows') / args.workflow)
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
            # Only the outer run is non-interactive; its command nodes keep their input.
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=out,
                                    stderr=subprocess.STDOUT, check=False)
        print('workflow log:', log, 'exit status:', result.returncode, flush=True)
        try:
            events = read_jsonl(log)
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
                    if output.get('approved', True) is not True:
                        raise ValueError('root output contradicts approval')
                    check_session(events, args.workflow, bool(previous), 'accepted')
                    if args.workflow in LINEAR:
                        package = args.workflow.removeprefix('noko-')
                        snapshot = Path('.raven') / f'design-{package}-{sid}.sha256'
                        for mode in ('record', 'recheck'):
                            proof_log = Path('.raven') / f'noko-{package}-{mode}-{sid}.log'
                            lines = (physical_lines(proof_log.read_text(encoding='utf-8'))
                                     if proof_log.is_file() else [])
                            if not lines or lines[-1] != 'exit status: 0':
                                raise ValueError('missing successful proof ' + mode)
                        if not snapshot.is_file():
                            raise ValueError('missing reviewed snapshot')
                    return 0
                gate_log = output.get('log')
                if (args.workflow not in LINEAR and output.get('accepted') is False and output.get('restartRevision') is True
                        and output.get('workflowExecutionId') == sid
                        and output.get('gate') in ('record', 'recheck', 'verify', 'proof-gate', 'proof-recheck')
                        and isinstance(gate_log, str)):
                    wanted = {'record': 'proof-gate', 'proof-gate': 'proof-gate',
                              'recheck': 'proof-recheck', 'proof-recheck': 'proof-recheck',
                              'verify': 'verify'}[output['gate']]
                    check_session(events, args.workflow, bool(previous), wanted)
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
