#!/usr/bin/env python3
"""Run actual CLI against isolated, offline protocol peers."""
import json
import os
import random
import select
import shlex
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
GOLDENS = {
    ('claude', 'normal'): b'noko: claude usage serial=1 input=9 output=? cached=2 total=? reasoning=? window=? cost_usd=0.250000000\n',
    ('codex', 'normal'): b'noko: codex usage serial=1 input=7 output=3 cached=0 total=42 reasoning=1 window=200000 cost_usd=?\n',
    ('claude', 'missing'): b'noko: claude usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n',
    ('codex', 'missing'): b'noko: codex usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n',
    ('claude', 'zero'): b'noko: claude usage serial=1 input=0 output=? cached=0 total=? reasoning=? window=? cost_usd=0.000000000\n',
    ('codex', 'zero'): b'noko: codex usage serial=1 input=0 output=0 cached=0 total=0 reasoning=0 window=0 cost_usd=?\n',
    ('claude', 'sparse'): b'noko: claude usage serial=1 input=? output=0 cached=? total=? reasoning=? window=? cost_usd=?\n',
    ('codex', 'sparse'): b'noko: codex usage serial=1 input=? output=? cached=? total=0 reasoning=? window=? cost_usd=?\n',
}

CODEX_STATUS = (b'\nnoko codex status stop=Completed turn=Completed publication=complete '
                b'reason=None kind=None code=0 unknown_outcome=false cleanup=Succeeded '
                b'cleanup_kind=None cleanup_code=0 cleanup_failed=false\n')

def assert_golden(stderr, golden, enabled, suffix=b''):
    assert stderr == ((golden if enabled else b'') + suffix), stderr


def check_mutations(stderr, golden, suffix=b''):
    # Each oracle mutation must fail independently against an unmodified run.
    fields = golden.rstrip(b'\n').split(b' ')
    mutations = [golden + b'extra output', golden.replace(b'serial=1', b'serial=2', 1)]
    assert len(mutations[1]) == len(golden)
    for field in fields:
        if b'=' not in field or field.startswith(b'serial='):
            continue
        key, value = field.split(b'=', 1)
        replacement = b'?' if value != b'?' else b'0'
        mutations.append(golden.replace(key + b'=' + value, key + b'=' + replacement, 1))
        if value != b'?':
            # A reported count changed to another count is not a missing field.
            mutations.append(golden.replace(key + b'=' + value, key + b'=' + value + b'1', 1))
    for left, right in zip(fields[3:-1], fields[4:]):
        mutations.append(golden.replace(left + b' ' + right, right + b' ' + left, 1))
    # Reproducible ordering exercises every field and adjacent ordering control.
    random.Random(5162887).shuffle(mutations)
    assert_golden(stderr, golden, True, suffix)
    for corrupt in mutations:
        assert corrupt != golden
        try:
            assert_golden(stderr, corrupt, True, suffix)
        except AssertionError:
            continue
        raise AssertionError(('mutated golden accepted', corrupt))
    assert_golden(stderr, golden, True, suffix)


def check_rejections(binary, fixture, base):
    case = base / 'rejections'
    work = case / 'claude-normal'
    home = work / 'home'
    home.mkdir(parents=True, mode=0o700)
    work.chmod(0o700)
    common = ['ai', 'run', '--authorize-launch', '--claude', str(fixture),
              '--workdir', str(work), '--home', str(home)]
    cases = [
        (['ai', 'run', '--help'], 0),
        (common + ['--usage', '--usage', '--', 'hello'], 2),
        (common + ['--usage=true', '--', 'hello'], 2),
        (['ai', 'unknown'], 2),
        (['ai', 'run', '--claude', str(fixture), '--workdir', str(work),
          '--home', str(home), '--', 'hello'], 2),
        (common + ['--codex', str(fixture), '--', 'hello'], 2),
        (['ai', 'run', '--authorize-launch', '--codex', str(fixture),
          '--workdir', str(work), '--home', str(home), '--', 'hello'], 2),
    ]
    for args, expected in cases:
        result = subprocess.run([str(binary), *args], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                'HOME': str(case / 'ambient-secret')}, timeout=15)
        assert result.returncode == expected, (args, result.returncode, result.stderr)
        assert not (case / 'events').exists(), (args, 'unexpected provider launch')


def main():
    base = Path(tempfile.mkdtemp(prefix='usage-route-', dir=os.environ['RAVEN_RUN_DIR']))
    fixture = base / 'provider'
    # The shell synthesizes PWD and SHLVL even when the adapter omits them.
    fixture.write_text('#!/bin/sh\nexec /usr/bin/env -u PWD -u SHLVL ' + shlex.quote(sys.executable) + ' ' +
                       shlex.quote(str(ROOT / 'tests/usage_route/provider.py')) + ' "$@"\n')
    fixture.chmod(0o755)
    for mode in check_modes.select(('none', 'speed')):
        binary = base / ('noko-' + mode)
        subprocess.run(['python', '-IB', str(ROOT / 'scripts/noko_artifact.py'), 'build', '--', 'odin', 'build', 'odin/cmd/noko', '-vet', '-o:' + mode, '-out:' + str(binary)], cwd=ROOT, check=True)
        fault_binary = base / ('noko-close-fault-' + mode)
        subprocess.run(['odin', 'build', 'odin/cmd/noko', '-vet', '-o:' + mode,
                        '-define:NOKO_USAGE_CLOSE_FAULT=true', '-out:' + str(fault_binary)],
                       cwd=ROOT, check=True)
        for provider in ('claude', 'codex'):
            for fault, executable in ((False, binary), (True, fault_binary)):
                case = base / f'{mode}-{provider}-close-fault-{fault}'
                work = case / f'{provider}-normal'
                home = work / 'home'
                home.mkdir(parents=True, mode=0o700)
                work.chmod(0o700)
                args = [str(executable), 'ai', 'run', '--authorize-launch', '--' + provider,
                        str(fixture), '--workdir', str(work), '--home', str(home), '--usage']
                if provider == 'codex':
                    args += ['--trusted-profile', '--model', 'gpt-test-1']
                result = subprocess.run(args + ['--', 'hello'], stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                        'HOME': str(case / 'ambient-secret')}, timeout=15)
                if not fault:
                    expected = (0, b'ok\n', GOLDENS[provider, 'normal'] +
                                (CODEX_STATUS if provider == 'codex' else b''))
                elif provider == 'claude':
                    expected = (1, b'', b'noko: error: session cleanup failed\n'
                                b'noko: detail: reason=Cleanup_Failed kind=CloseTimeout code=9 unknown_outcome=false retry_safe=false\n')
                else:
                    expected = (1, b'', b'\nnoko codex status stop=Run_Failed turn=Completed publication=skipped '
                                b'reason=Cleanup_Failed kind=CloseTimeout code=9 unknown_outcome=false cleanup=Failed '
                                b'cleanup_kind=CloseTimeout cleanup_code=9 cleanup_failed=true\n')
                assert (result.returncode, result.stdout, result.stderr) == expected, (provider, fault, result)
                events = [json.loads(line) for line in (case / 'events').read_text().splitlines()]
                assert len(events) == 1, events
                try:
                    os.kill(events[0]['pid'], 0)
                except ProcessLookupError:
                    pass
                else:
                    raise AssertionError(('provider survived cleanup', events))
        check_rejections(binary, fixture, base / mode)
        for scenario, expected, enabled in (('failure', 1, True), ('failure', 1, False), ('timeout', 124, True), ('timeout', 124, False)):
            case = base / f'{mode}-claude-{scenario}-{enabled}'
            work = case / f'claude-{scenario}'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--claude', str(fixture),
                    '--workdir', str(work), '--home', str(home)]
            if enabled:
                args.append('--usage')
            if scenario == 'timeout':
                args += ['--deadline-ms', '500']
            result = subprocess.run(args + ['--', 'hello'], stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                    'HOME': str(case / 'ambient-secret')}, timeout=15)
            failure_stderr = (b'noko: error: agent process failed\n'
                              b'noko: detail: reason=Process_Failed kind=Process code=1 unknown_outcome=true retry_safe=false\n')
            timeout_stderr = (b'noko: error: deadline expired\n'
                              b'noko: detail: reason=Timed_Out kind=Cancelled code=0 unknown_outcome=true retry_safe=false\n')
            assert (result.returncode, result.stdout, result.stderr) == (expected, b'', failure_stderr if scenario == 'failure' else timeout_stderr), (scenario, result.returncode, result.stdout, result.stderr)
            events = [json.loads(line) for line in (case / 'events').read_text().splitlines()]
            assert len(events) == 1, events
            # Cleanup must reap the launched provider before the CLI returns.
            try:
                os.kill(events[0]['pid'], 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError(('provider survived cleanup', events))
        # Exercise cancellation only after the provider has received its request.
        for provider in ('claude', 'codex'):
            # Ignoring TERM exercises escalation; it does not induce cleanup failure.
            for scenario in ('timeout', 'signal', 'ignore-term'):
                case = base / f'{mode}-{provider}-active-{scenario}'
                work = case / f'{provider}-{scenario}'
                home = work / 'home'
                home.mkdir(parents=True, mode=0o700)
                work.chmod(0o700)
                args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider,
                        str(fixture), '--workdir', str(work), '--home', str(home), '--usage']
                if provider == 'codex':
                    args += ['--trusted-profile', '--model', 'gpt-test-1']
                if scenario != 'signal':
                    args += ['--deadline-ms', '3000']
                proc = subprocess.Popen(args + ['--', 'hello'], stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                        'HOME': str(case / 'ambient-secret')})
                try:
                    deadline = time.monotonic() + 10
                    while not (case / 'active').exists():
                        assert proc.poll() is None and time.monotonic() < deadline, (provider, scenario)
                        time.sleep(0.01)
                    if scenario == 'signal':
                        proc.send_signal(signal.SIGINT)
                    stdout, stderr = proc.communicate(timeout=15)
                except BaseException:
                    if proc.poll() is None:
                        proc.kill()
                    proc.communicate(timeout=10)
                    raise
                events = [json.loads(line) for line in (case / 'events').read_text().splitlines()]
                assert len(events) == 1, events
                deadline = time.monotonic() + 5
                while True:
                    try:
                        os.kill(events[0]['pid'], 0)
                    except ProcessLookupError:
                        break
                    assert time.monotonic() < deadline, ('provider survived cleanup', events)
                    time.sleep(0.01)
                assert stdout == b'', (provider, scenario, stdout)
                assert b'noko: ' + provider.encode() + b' usage ' not in stderr, stderr
                assert proc.returncode == (130 if scenario == 'signal' else 124), (provider, scenario, proc.returncode, stderr)
                if provider == 'claude':
                    reason = 'Cancelled' if scenario == 'signal' else 'Timed_Out'
                    message = 'cancelled by the host' if scenario == 'signal' else 'deadline expired'
                    expected = (f'noko: error: {message}\n'
                                f'noko: detail: reason={reason} kind=Cancelled code=0 unknown_outcome=true retry_safe=false\n').encode()
                    assert stderr == expected, (scenario, stderr)
                else:
                    reason = 'Cancelled' if scenario == 'signal' else 'Timed_Out'
                    expected = (f'\nnoko codex status stop={reason} turn=Cancelled publication=skipped '
                                f'reason={reason} kind=Cancelled code=0 unknown_outcome=true cleanup=Succeeded '
                                f'cleanup_kind=None cleanup_code=0 cleanup_failed=false\n').encode()
                    assert stderr == expected, (scenario, stderr)
        # A synthetic child fills stdout while its reader stays open and stalled.
        for enabled in (False, True):
            case = base / f'{mode}-blocked_stdout-{enabled}'
            work = case / 'claude-stalled'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--claude', str(fixture),
                    '--workdir', str(work), '--home', str(home)]
            if enabled:
                args.append('--usage')
            args += ['--', 'hello']
            proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env={'PATH': '/usr/bin:/bin', 'HOME': str(case / 'ambient-secret')})
            if enabled:
                assert select.select([proc.stderr], [], [], 15)[0], 'usage line was not published'
                assert proc.stderr.readline() == GOLDENS['claude', 'normal']
            assert select.select([proc.stdout], [], [], 15)[0], 'answer did not start'
            time.sleep(0.2)
            assert proc.poll() is None, 'answer did not stall'
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=10)
            assert proc.returncode == 1, proc.returncode
            trailing = proc.stderr.read()
            assert trailing == b'noko: error: writing the result failed\n', trailing
            assert len((case / 'events').read_text().splitlines()) == 1
        # Closing the reader forces publication to fail after a successful seal.
        # The usage line is still attempted exactly once, before the failure status.
        for provider in ('claude', 'codex'):
            case = base / f'{mode}-{provider}-broken-output'
            work = case / f'{provider}-normal'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider,
                    str(fixture), '--workdir', str(work), '--home', str(home), '--usage']
            if provider == 'codex':
                args += ['--trusted-profile', '--model', 'gpt-test-1']
            proc = subprocess.Popen(args + ['--', 'hello'], stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                    'HOME': str(case / 'ambient-secret')})
            proc.stdout.close()
            proc.stdout = None
            _, stderr = proc.communicate(timeout=15)
            suffix = (b'\nnoko codex status stop=Output_Failed turn=Completed publication=failed '
                      b'reason=None kind=None code=0 unknown_outcome=false cleanup=Succeeded '
                      b'cleanup_kind=None cleanup_code=0 cleanup_failed=false\n' if provider == 'codex'
                      else b'noko: error: writing the result failed\n')
            assert (proc.returncode, stderr) == (1, GOLDENS[provider, 'normal'] + suffix), (proc.returncode, stderr)
            assert len((case / 'events').read_text().splitlines()) == 1
        for provider in ('claude', 'codex'):
            for scenario in (('normal', 'missing', 'zero', 'sparse', 'overflow') if provider == 'claude' else ('normal', 'missing', 'zero', 'sparse')):
                for enabled in (False, True):
                    case = base / f'{mode}-{provider}-{scenario}-{enabled}'
                    work = case / f'{provider}-{scenario}'
                    home = work / 'home'
                    home.mkdir(parents=True, mode=0o700)
                    work.chmod(0o700)
                    args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider, str(fixture), '--workdir', str(work), '--home', str(home)]
                    if provider == 'codex':
                        args += ['--trusted-profile', '--model', 'gpt-test-1']
                    if enabled:
                        args.append('--usage')
                    args += ['--', 'hello']
                    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin', 'HOME': str(case / 'ambient-secret')}, timeout=15)
                    if scenario == 'overflow':
                        assert (result.returncode, result.stdout, result.stderr) == (
                            1, b'', b'noko: error: completion could not be verified\n'
                            b'noko: detail: reason=None kind=None code=0 unknown_outcome=false retry_safe=false\n'
                        ), (result.returncode, result.stdout, result.stderr)
                        assert len((case / 'events').read_text().splitlines()) == 1
                        continue
                    assert result.returncode == 0 and result.stdout == b'ok\n', (args, result.returncode, result.stdout, result.stderr)
                    golden = GOLDENS[provider, scenario]
                    suffix = CODEX_STATUS if provider == 'codex' else b''
                    assert_golden(result.stderr, golden, enabled, suffix)
                    if enabled:
                        check_mutations(result.stderr, golden, suffix)
                        # Repeat the real invocation after the controls, using a fresh fixture.
                        rerun_work = case / 'rerun' / work.name
                        rerun_home = rerun_work / 'home'
                        rerun_home.mkdir(parents=True, mode=0o700)
                        rerun_work.chmod(0o700)
                        rerun_args = [str(rerun_work) if arg == str(work) else str(rerun_home) if arg == str(home) else arg for arg in args]
                        rerun = subprocess.run(rerun_args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                               env={'PATH': '/usr/bin:/bin', 'HOME': str(case / 'ambient-secret')}, timeout=15)
                        assert rerun.returncode == 0 and rerun.stdout == b'ok\n', (args, rerun.stderr)
                        assert_golden(rerun.stderr, golden, True, suffix)
                        assert rerun.stderr == result.stderr, (result.stderr, rerun.stderr)
                    assert b'provider-stderr-canary' not in result.stderr
                    assert b'private-session' not in result.stderr and b'private-thread' not in result.stderr and b'ambient-secret' not in result.stderr
                    events = [json.loads(line) for line in (case / 'events').read_text().splitlines()]
                    if enabled:
                        events += [json.loads(line) for line in (case / 'rerun' / 'events').read_text().splitlines()]
                    assert len(events) == (2 if enabled else 1), events
                    for event in events:
                        try:
                            os.kill(event['pid'], 0)
                        except ProcessLookupError:
                            pass
                        else:
                            raise AssertionError(('child survived', events))
            # Malformed counts and terminals fail closed; Claude rejects duplicate
            # terminals, while Codex settles on the first terminal.
            for scenario in ('malformed-count', 'malformed-terminal', 'repeat-terminal'):
                for enabled in (False, True):
                    case = base / f'{mode}-{provider}-{scenario}-{enabled}'
                    work = case / f'{provider}-{scenario}'
                    home = work / 'home'
                    home.mkdir(parents=True, mode=0o700)
                    work.chmod(0o700)
                    args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider,
                            str(fixture), '--workdir', str(work), '--home', str(home)]
                    if provider == 'codex':
                        args += ['--trusted-profile', '--model', 'gpt-test-1']
                    if enabled:
                        args.append('--usage')
                    result = subprocess.run(args + ['--', 'hello'], stdout=subprocess.PIPE,
                                            stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                            'HOME': str(case / 'ambient-secret')}, timeout=15)
                    if provider == 'codex' and scenario == 'repeat-terminal':
                        expected = (0, b'ok\n', (GOLDENS[provider, 'normal'] if enabled else b'') + CODEX_STATUS)
                    elif provider == 'claude':
                        code, unknown = {'malformed-count': (13, 'true'), 'malformed-terminal': (10, 'true'), 'repeat-terminal': (8, 'false')}[scenario]
                        expected = (1, b'', (f'noko: error: agent protocol failure\n'
                                    f'noko: detail: reason=Protocol_Failed kind=Protocol code={code} unknown_outcome={unknown} retry_safe=false\n').encode())
                    else:
                        code = 10 if scenario == 'malformed-count' else 0
                        expected = (1, b'', (f'\nnoko codex status stop=Run_Failed turn=Protocol publication=skipped '
                                    f'reason=Protocol_Failed kind=Protocol code={code} unknown_outcome=true cleanup=Succeeded '
                                    f'cleanup_kind=None cleanup_code=0 cleanup_failed=false\n').encode())
                    assert (result.returncode, result.stdout, result.stderr) == expected, (provider, scenario, enabled, result.returncode, result.stdout, result.stderr)
                    events = [json.loads(line) for line in (case / 'events').read_text().splitlines()]
                    assert len(events) == 1, events
                    try:
                        os.kill(events[0]['pid'], 0)
                    except ProcessLookupError:
                        pass
                    else:
                        raise AssertionError(('child survived', events))
            # The option terminator makes this text a prompt, not an opt-in.
            case = base / f'{mode}-{provider}-literal'
            work = case / f'{provider}-normal'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider,
                    str(fixture), '--workdir', str(work), '--home', str(home)]
            if provider == 'codex':
                args += ['--trusted-profile', '--model', 'gpt-test-1']
            result = subprocess.run(args + ['--', '--usage'], stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin',
                                    'HOME': str(case / 'ambient-secret')}, timeout=15)
            assert result.returncode == 0 and result.stdout == b'ok\n', (result.returncode, result.stderr)
            assert result.stderr == (CODEX_STATUS if provider == 'codex' else b''), result.stderr
            assert b'private-' not in result.stderr and b'ambient-secret' not in result.stderr
            events = (case / 'events').read_text().splitlines()
            assert len(events) == 1, events
            # Stdin is also opaque prompt data and cannot grant usage consent.
            case = base / f'{mode}-{provider}-stdin-literal'
            work = case / f'{provider}-normal'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--' + provider,
                    str(fixture), '--workdir', str(work), '--home', str(home)]
            if provider == 'codex':
                args += ['--trusted-profile', '--model', 'gpt-test-1']
            result = subprocess.run(args + ['--prompt-stdin'], input=b'--usage',
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env={'PATH': '/usr/bin:/bin', 'HOME': str(case / 'ambient-secret')}, timeout=15)
            assert (result.returncode, result.stdout, result.stderr) == (0, b'ok\n', CODEX_STATUS if provider == 'codex' else b''), (result.returncode, result.stdout, result.stderr)
            assert len((case / 'events').read_text().splitlines()) == 1
    print('offline usage route checks passed')

if __name__ == '__main__':
    main()
