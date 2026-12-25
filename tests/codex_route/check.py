#!/usr/bin/env python3
"""Exercise the actual Noko binary against a local synthetic app-server."""
import json
import fcntl
import errno
import os
from pathlib import Path
import signal
import select
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


def full_pipe():
    read_fd, write_fd = os.pipe()
    flags = fcntl.fcntl(write_fd, fcntl.F_GETFL)
    fcntl.fcntl(write_fd, fcntl.F_SETFL, flags | os.O_NONBLOCK)
    try:
        while True:
            os.write(write_fd, b'x' * 4096)
    except BlockingIOError:
        pass
    fcntl.fcntl(write_fd, fcntl.F_SETFL, flags)
    return read_fd, write_fd


def backpressure_cases(binary, fixture, tmp):
    for case in ('selection', 'filesystem', 'stdin-invalid', 'stdin-deadline',
                 'stdin-cancel', 'turn-deadline', 'turn-cancel', 'stdout', 'partial'):
        base = Path(tmp) / ('pressure-' + case)
        scenario = 'ignore-interrupt' if case == 'turn-cancel' else 'turn-timeout' if case == 'turn-deadline' else 'partial' if case == 'partial' else 'medium'
        work = base / scenario
        home = work / 'home'
        home.mkdir(parents=True, mode=0o700)
        work.chmod(0o700)
        args = [str(binary), 'ai', 'run', '--authorize-launch', '--codex', str(fixture),
                '--trusted-profile', '--workdir', str(work), '--home', str(home),
                '--model', 'gpt-test-1']
        if case == 'selection':
            args.remove('--authorize-launch')
        if case == 'filesystem':
            work.chmod(0o755)
        if case in ('stdin-deadline', 'turn-deadline'):
            args += ['--deadline-ms', '10000' if case == 'turn-deadline' else '500']
        if case.startswith('stdin-'):
            args += ['--prompt-stdin']
        else:
            args += ['--', 'hello']
        err_read, err_write = full_pipe() if case not in ('stdout', 'partial') else os.pipe()
        out_read, out_write = full_pipe() if case == 'stdout' else os.pipe()
        p = subprocess.Popen(args, stdin=subprocess.PIPE if case.startswith('stdin-') else subprocess.DEVNULL,
                             stdout=out_write, stderr=err_write,
                             env={'PATH': '/usr/bin:/bin', 'HOME': str(base / 'canary')})
        os.close(out_write)
        os.close(err_write)
        try:
            if case == 'stdin-invalid':
                p.stdin.write(b'   ')
                p.stdin.close()
            if case == 'turn-cancel':
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if (base / 'events').exists() and '"turn"' in (base / 'events').read_text():
                        break
                    if p.poll() is not None:
                        break
                    time.sleep(0.01)
                else:
                    raise AssertionError('turn did not start')
                p.send_signal(signal.SIGINT)
            elif case == 'stdin-cancel':
                time.sleep(0.2)
                p.send_signal(signal.SIGINT)
            if case == 'partial':
                ready, _, _ = select.select([out_read], [], [], 5)
                assert ready, 'partial: no published prefix'
                p.send_signal(signal.SIGINT)
            try:
                p.wait(timeout=20)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
                raise AssertionError(f'{case}: CLI did not exit under backpressure')
            expected = 2 if case in ('selection', 'filesystem', 'stdin-invalid') else 124 if case.endswith('deadline') else 130 if case.endswith('cancel') else 1
            assert p.returncode == expected, (case, p.returncode)
            if case not in ('stdout', 'partial'):
                assert os.read(out_read, 4096) == b'', case
            if case == 'partial':
                prefix = b''
                while True:
                    chunk = os.read(out_read, 65536)
                    if not chunk:
                        break
                    prefix += chunk
                assert 0 < len(prefix) < 131072 and prefix == b'P' * len(prefix), len(prefix)
            events = [json.loads(x) for x in (base / 'events').read_text().splitlines()] if (base / 'events').exists() else []
            launches = [x for x in events if 'launch' in x]
            turns = [x for x in events if 'turn' in x]
            assert len(launches) == (1 if case in ('turn-deadline', 'turn-cancel', 'stdout', 'partial') else 0), (case, events)
            assert len(turns) == len(launches), (case, events)
            for launch in launches:
                try:
                    os.kill(launch['launch'], 0)
                except ProcessLookupError:
                    pass
                else:
                    raise AssertionError(f"{case}: child {launch['launch']} survived")
            if case in ('stdout', 'partial'):
                status = os.read(err_read, 8192)
                assert (b'publication=partial' if case == 'partial' else b'publication=failed') in status, status
                assert b'unknown_outcome=false' in status and b'cleanup=Succeeded' in status, status
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
            if p.stdin and not p.stdin.closed:
                p.stdin.close()
            os.close(out_read)
            os.close(err_read)
            work.chmod(0o700)


def build_binary(tmp):
    binary = Path(tmp) / 'noko'
    subprocess.run(['odin', 'build', 'odin/cmd/noko', '-vet',
                    '-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun',
                    check_modes.tool(), f'-out:{binary}'], cwd=ROOT, check=True)
    return binary


def main():
    with tempfile.TemporaryDirectory(prefix='run.', dir=os.environ['RAVEN_RUN_DIR']) as tmp:
        binary = build_binary(tmp)
        fixture = Path(tmp) / 'fixture'
        fixture.write_text('#!' + sys.executable + '\n' + (ROOT / 'tests/codex_route/fixture.py').read_text().split('\n', 1)[1])
        fixture.chmod(0o755)
        backpressure_cases(binary, fixture, tmp)
        model_work = Path(tmp) / 'model'
        model_home = model_work / 'home'
        model_home.mkdir(parents=True, mode=0o700)
        model_work.chmod(0o500)
        # The wrapper becomes the pinned fixture itself. Its short-lived pipe
        # reader records complete inbound frames without changing the protocol.
        events_path = Path(tmp) / 'model-events'
        wrapper = Path(tmp) / 'model-fixture'
        pinned = Path(os.environ['RAVEN_RUN_DIR']) / 'codex-fixture'
        wrapper.write_text(f"#!{sys.executable}\n" + r"""import json, os, sys
log = %r
pinned = %r
def record(event):
    fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.write(fd, (json.dumps(event) + '\n').encode())
    finally:
        os.close(fd)
read_fd, write_fd = os.pipe()
pid = os.fork()
if pid == 0:
    os.close(read_fd)
    pending = b''
    try:
        while True:
            data = os.read(0, 4096)
            if not data:
                break
            pending += data
            while b'\n' in pending:
                line, pending = pending.split(b'\n', 1)
                try:
                    frame = json.loads(line)
                    if frame.get('method') == 'turn/start':
                        record({'turn': os.getppid()})
                except (ValueError, AttributeError):
                    pass
            view = memoryview(data)
            while view:
                view = view[os.write(write_fd, view):]
    except BrokenPipeError:
        pass
    finally:
        os.close(write_fd)
    os._exit(0)
os.close(write_fd)
os.dup2(read_fd, 0)
os.close(read_fd)
record({'launch': os.getpid()})
# The Python launcher and macOS may add these variables at interpreter startup.
# Strip them before exec; reject all other unexpected environment entries.
unexpected = set(os.environ) - {'HOME', 'CODEX_HOME', 'TMPDIR', 'LANG', 'LC_ALL', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING', '__PYVENV_LAUNCHER__', 'PYTHONUTF8', 'PYTHONCOERCECLOCALE'}
if unexpected:
    record({'unexpected_env': sorted(unexpected)})
    os._exit(96)
fixture_env = {key: os.environ[key] for key in ('HOME', 'CODEX_HOME', 'TMPDIR', 'LANG', 'LC_ALL') if key in os.environ}
os.execve(pinned, [pinned] + sys.argv[1:], fixture_env)
""" % (str(events_path), str(pinned)))
        wrapper.chmod(0o755)
        try:
            model = subprocess.run(
                [str(binary), 'ai', 'run', '--authorize-launch', '--codex',
                 str(wrapper), '--trusted-profile',
                 '--workdir', str(model_work), '--home', str(model_home), '--model', 'gpt-test-1',
                 '--effort', 'high', '--', 'hello'],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=8)
            events = [json.loads(line) for line in events_path.read_text().splitlines()]
            launches = [event['launch'] for event in events if 'launch' in event]
            turns = [event['turn'] for event in events if 'turn' in event]
            assert len(launches) == 1 and turns == launches, (events, model.returncode, model.stdout, model.stderr)
            try:
                os.kill(launches[0], 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError(f'pinned fixture {launches[0]} survived')
            assert model.returncode == 0 and model.stdout == b'Hello\n', (model.returncode, model.stdout, model.stderr)
            assert b'noko codex status ' in model.stderr, model.stderr
        finally:
            model_work.chmod(0o700)
        # Exercise publication and status when both sinks are regular files.
        file_base = Path(tmp) / 'file-sinks'
        file_work = file_base / 'medium'
        file_home = file_work / 'home'
        file_home.mkdir(parents=True, mode=0o700)
        file_work.chmod(0o700)
        with (file_base / 'out').open('wb') as out, (file_base / 'err').open('wb') as err:
            result = subprocess.run(
                [str(binary), 'ai', 'run', '--authorize-launch', '--codex', str(fixture),
                 '--trusted-profile', '--workdir', str(file_work), '--home', str(file_home),
                 '--model', 'gpt-test-1', '--', 'hello'], stdout=out, stderr=err,
                env={'PATH': '/usr/bin:/bin', 'HOME': str(file_base / 'canary')}, timeout=8)
        output = (file_base / 'out').read_bytes()
        status = (file_base / 'err').read_bytes()
        assert result.returncode == 0 and output == b'Hello\n', (result.returncode, output, status)
        assert status.endswith(b'\n') and b'noko codex status ' in status, status
        assert b'publication=complete' in status and b'cleanup=Succeeded' in status, status
        # Rejections must happen before the synthetic executable can record a launch.
        for case in ('unsupported-provider', 'claude-effort', 'duplicate-route', 'duplicate-model', 'conflicting-effort', 'missing-route', 'missing-consent', 'missing-trust', 'empty-model', 'missing-workdir', 'missing-home', 'invalid-model', 'conflict',
                     'bad-effort', 'relative-executable', 'relative-home', 'relative-workdir',
                     'nonprivate', 'nonsearchable-work', 'nonsearchable-home', 'nonempty-home', 'many-home-entries',
                     'missing-executable', 'missing-executable-value', 'directory-executable', 'nonexecutable', 'unclean-executable', 'blank-prompt', 'missing-prompt',
                     'stdin-invalid-utf8', 'stdin-too-large', 'home-sibling', 'home-symlink', 'invalid-utf8-executable', 'invalid-utf8-workdir', 'invalid-utf8-home'):
            base = Path(tmp) / case
            work = base / 'work'
            home = work / 'home'
            home.mkdir(parents=True, mode=0o700)
            work.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--codex', str(fixture),
                    '--trusted-profile', '--workdir', str(work), '--home', str(home),
                    '--model', 'gpt-test-1']
            if case == 'unsupported-provider':
                args[args.index('--codex')] = '--unsupported-provider'
            elif case == 'claude-effort':
                args[args.index('--codex')] = '--claude'
                args.remove('--trusted-profile')
                args += ['--effort', 'high']
            elif case == 'duplicate-route':
                args += ['--codex', str(fixture)]
            elif case == 'duplicate-model':
                args += ['--model', 'gpt-test-1']
            elif case == 'conflicting-effort':
                args += ['--effort', 'low', '--effort', 'high']
            elif case == 'missing-route':
                args[args.index('--codex'):args.index('--codex') + 2] = []
            elif case == 'missing-consent':
                args.remove('--authorize-launch')
            elif case == 'empty-model':
                args[args.index('--model') + 1] = ''
            elif case == 'missing-workdir':
                args[args.index('--workdir'):args.index('--workdir') + 2] = []
            elif case == 'missing-home':
                args[args.index('--home'):args.index('--home') + 2] = []
            elif case == 'missing-trust':
                args.remove('--trusted-profile')
            elif case == 'invalid-model':
                args[args.index('--model') + 1] = 'invalid model'
            elif case == 'conflict':
                args += ['--claude', str(fixture)]
            elif case == 'bad-effort':
                args += ['--effort', 'invalid']
            elif case == 'relative-executable':
                args[args.index('--codex') + 1] = 'relative'
            elif case == 'relative-home':
                args[args.index('--home') + 1] = 'relative'
            elif case == 'relative-workdir':
                args[args.index('--workdir') + 1] = 'relative'
            elif case == 'nonprivate':
                work.chmod(0o755)
            elif case == 'nonsearchable-work':
                work.chmod(0o600)
            elif case == 'nonsearchable-home':
                home.chmod(0o600)
            elif case == 'missing-executable':
                args[args.index('--codex') + 1] = str(base / 'missing')
            elif case == 'missing-executable-value':
                args.remove(str(fixture))
            elif case == 'directory-executable':
                args[args.index('--codex') + 1] = str(work)
            elif case == 'nonexecutable':
                nonexe = base / 'nonexe'
                nonexe.write_text('no')
                nonexe.chmod(0o600)
                args[args.index('--codex') + 1] = str(nonexe)
            elif case == 'unclean-executable':
                args[args.index('--codex') + 1] = str(fixture.parent) + '/./' + fixture.name
            elif case.startswith('invalid-utf8-'):
                bad = os.fsencode(base) + b'/bad-\xff'
                bad_home = os.fsencode(work) + b'/bad-\xff'
                try:
                    if case == 'invalid-utf8-executable':
                        os.link(os.fsencode(fixture), bad)
                    else:
                        os.mkdir(bad, 0o700)
                        if case == 'invalid-utf8-workdir':
                            os.mkdir(bad + b'/home', 0o700)
                        else:
                            os.rename(bad, bad_home)
                except OSError as error:
                    # Some filesystems reject non-UTF-8 names. Still pass the
                    # invalid bytes to the real CLI and assert rejection.
                    if error.errno != errno.EILSEQ:
                        raise
                if case == 'invalid-utf8-executable':
                    args[args.index('--codex') + 1] = os.fsdecode(bad)
                elif case == 'invalid-utf8-workdir':
                    args[args.index('--workdir') + 1] = os.fsdecode(bad)
                    args[args.index('--home') + 1] = os.fsdecode(bad + b'/home')
                else:
                    args[args.index('--home') + 1] = os.fsdecode(bad_home)
            elif case == 'nonempty-home':
                (home / '.hidden').write_text('occupied')
            elif case == 'many-home-entries':
                for i in range(2048):
                    (home / f'.entry-{i}').touch()
            elif case == 'home-sibling':
                sibling = base / 'sibling'
                sibling.mkdir(mode=0o700)
                args[args.index('--home') + 1] = str(sibling)
            elif case == 'home-symlink':
                sibling = base / 'sibling'
                sibling.mkdir(mode=0o700)
                link = work / 'link'
                link.symlink_to(sibling, target_is_directory=True)
                args[args.index('--home') + 1] = str(link)
            stdin_data = None
            if case in ('stdin-invalid-utf8', 'stdin-too-large'):
                args += ['--prompt-stdin']
                stdin_data = b'\xff' if case == 'stdin-invalid-utf8' else b'a' * 1048577
            elif case != 'missing-prompt':
                args += ['--', '   ' if case == 'blank-prompt' else 'hello']
            result = subprocess.run(args, input=stdin_data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env={'PATH': '/usr/bin:/bin', 'HOME': str(base / 'canary')},
                                    timeout=8)
            work.chmod(0o700)
            home.chmod(0o700)
            assert result.returncode == 2, (case, result.returncode, result.stdout, result.stderr)
            assert result.stdout == b'', (case, result.stdout, result.stderr)
            if case == 'unsupported-provider':
                assert b'unknown option' in result.stderr, result.stderr
            assert not (base / 'events').exists(), case

        for scenario in ('none', 'low', 'high', 'xhigh', 'max', 'medium', 'failed', 'interrupted', 'startup-timeout', 'turn-timeout', 'interrupt', 'ignore-interrupt', 'deadline-interrupt', 'unnamed'):
            base = Path(tmp) / scenario
            cwd = base / scenario
            home = cwd / 'home'
            home.mkdir(parents=True, mode=0o700)
            cwd.chmod(0o700)
            args = [str(binary), 'ai', 'run', '--authorize-launch', '--codex', str(fixture), '--trusted-profile', '--workdir', str(cwd), '--home', str(home), '--model', 'gpt-test-1']
            if scenario == 'unnamed':
                del args[args.index('--model'):args.index('--model') + 2]
            if scenario in ('none', 'low', 'high', 'xhigh', 'max'):
                args += ['--effort', scenario]
            if scenario.endswith('timeout') or scenario == 'deadline-interrupt':
                args += ['--deadline-ms', '500' if scenario == 'startup-timeout' else '3000']
            args += ['--', 'hello']
            p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={'PATH': '/usr/bin:/bin', 'HOME': str(base / 'canary')})
            try:
                if scenario in ('interrupt', 'ignore-interrupt'):
                    progress = b''
                    cutoff = time.monotonic() + 5
                    while not progress.endswith(b'\n') and len(progress) < 256:
                        remaining = cutoff - time.monotonic()
                        assert remaining > 0, (scenario, progress)
                        ready, _, _ = select.select([p.stderr], [], [], remaining)
                        assert ready, (scenario, progress)
                        chunk = os.read(p.stderr.fileno(), 1)
                        assert chunk, (scenario, progress)
                        progress += chunk
                    assert progress == b'noko codex progress\n', (scenario, progress)
                    assert p.poll() is None, f'{scenario}: exited before cancellation'
                    p.send_signal(signal.SIGINT)
                out, err = p.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                p.kill()
                p.communicate()
                raise AssertionError(f'{scenario}: CLI did not exit')
            except BaseException:
                if p.poll() is None:
                    p.kill()
                p.communicate()
                raise
            expected = 0 if scenario in ('none', 'low', 'medium', 'high', 'xhigh', 'max', 'unnamed') else 1 if scenario == 'failed' else 124 if scenario.endswith('timeout') or scenario == 'deadline-interrupt' else 130
            assert p.returncode == expected, (scenario, p.returncode, out, err)
            assert out == (b'Hello\n' if expected == 0 else b''), (scenario, out, err)
            assert err.endswith(b'\n'), (scenario, err)
            statuses = [line for line in err.split(b'\n') if line.startswith(b'noko codex status ')]
            assert len(statuses) == 1, (scenario, err)
            status = dict(field.split(b'=', 1) for field in statuses[0].split()[3:])
            assert {b'stop', b'turn', b'publication', b'reason', b'kind', b'code',
                    b'unknown_outcome', b'cleanup', b'cleanup_kind', b'cleanup_code'} <= status.keys(), (scenario, status)
            if expected == 0:
                assert b'noko codex progress\n' in err, (scenario, err)
                assert status[b'unknown_outcome'] == b'false', (scenario, status)
                assert status[b'publication'] == b'complete', (scenario, status)
                assert status[b'turn'] != b'none', (scenario, status)
            else:
                assert status[b'publication'] == b'skipped', (scenario, status)
            if scenario == 'startup-timeout':
                assert status[b'turn'] == b'none', (scenario, status)
                assert status[b'cleanup'] == b'Unobserved', (scenario, status)
            if scenario == 'failed':
                assert status[b'unknown_outcome'] == b'false', (scenario, status)
                assert status[b'cleanup'] == b'Succeeded', (scenario, status)
            if scenario in ('interrupt', 'interrupted'):
                assert status[b'reason'] == b'Cancelled', (scenario, status)
                assert status[b'cleanup'] == b'Succeeded', (scenario, status)
                assert status[b'unknown_outcome'] == b'false', (scenario, status)
            if scenario == 'ignore-interrupt':
                assert status[b'unknown_outcome'] == b'true', (scenario, status)
            if scenario == 'deadline-interrupt':
                assert status[b'reason'] == b'Timed_Out', (scenario, status)
                assert status[b'unknown_outcome'] == b'false', (scenario, status)
                assert status[b'cleanup'] == b'Succeeded', (scenario, status)
            events = [json.loads(x) for x in (base / 'events').read_text().splitlines()]
            assert len([x for x in events if 'launch' in x]) == 1, events
            assert len([x for x in events if 'turn' in x]) == (0 if scenario == 'startup-timeout' else 1), events
            if scenario in ('interrupt', 'deadline-interrupt'):
                assert len([x for x in events if 'interrupt' in x]) == 1, events
            pid = events[0]['launch']
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError(f'{scenario}: child {pid} survived')
    print('Codex route integration checks passed')

if __name__ == '__main__':
    main()
