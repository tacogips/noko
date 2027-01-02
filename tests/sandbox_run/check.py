"""Gate for `noko sandbox run` (docs/migration/noko-sandbox.md, section 11).

usage: check.py model <replay> <dir>
       check.py run <program> <dir> [prefix words]

`run` without prefix words expects the driver of tests/sandbox_run/driver; with
`sandbox run` it expects noko. Every case has its own HOME below <dir>, so the
real ~/.noko is never touched. Expected values are written by hand from the
design and the Rust tests. The only network is a listener on 127.0.0.1.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import time
import traceback

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PROCESS_LIMIT = 1800
WORKERS = 3
CLEANUP_GRACE = 5
WORKER_LIMIT = 5 * PROCESS_LIMIT + 30
USAGE = ("Usage: noko sandbox run [--backend auto|seatbelt|bubblewrap|container] [--working-dir PATH] "
         "[--read-path PATH]... [--write-path PATH]... [--credential-path PATH]... [--env NAME]... "
         "[--allow-network] [--timeout-ms N] [--container-image IMAGE] [--options TEXT] "
         "-- <executable> [arguments...]\n")


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def private(path):
    """A directory of mode 0700 whatever the umask is."""
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return path


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def remaining(deadline):
    return max(0, deadline - time.monotonic())


def read_pid(stream, seconds=20):
    deadline = time.monotonic() + seconds
    line = bytearray()
    while len(line) < 32 and select.select([stream], [], [], remaining(deadline))[0]:
        byte = os.read(stream.fileno(), 1)
        if byte == b"\n":
            require(line.isdigit() and int(line) > 1, "invalid PID announcement")
            return int(line)
        if not byte:
            break
        line.extend(byte)
    raise AssertionError("no complete PID announcement")


def session_groups(deadline):
    session = os.getpid()
    listing = subprocess.run(["/bin/ps", "-axo", "pid=,pgid="], stdout=subprocess.PIPE,
                             check=True, timeout=remaining(deadline))
    groups = set()
    for row in listing.stdout.splitlines():
        pid, group = map(int, row.split())
        if pid <= 1 or group <= 1 or pid == session or group == session:
            continue
        try:
            if os.getsid(pid) == session:
                groups.add(group)
        except ProcessLookupError:
            continue
    return groups


GROUP_SIGNAL = """import os, signal, sys
session, group, sig = map(int, sys.argv[1:])
if os.getsid(0) != session or os.getpgrp() != group:
    raise SystemExit(2)
if sig == signal.SIGTERM:
    signal.signal(sig, signal.SIG_IGN)
os.kill(0, sig)
"""


def signal_group(group, sig, deadline):
    # The kernel admits the helper only to a group in its own session.
    # Once admitted the helper pins membership and signals its own group.
    require(group > 1 and group != os.getpgrp(), "refusing the worker group")
    try:
        helper = subprocess.Popen([sys.executable, "-B", "-c", GROUP_SIGNAL,
                                   str(os.getpid()), str(group), str(int(sig))],
                                  process_group=group, close_fds=True, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (ProcessLookupError, PermissionError):
        return False
    try:
        code = helper.wait(timeout=max(0, remaining(deadline) - 0.25))
    except subprocess.TimeoutExpired:
        helper.kill()
        helper.wait(timeout=remaining(deadline))
        raise
    equal(code, 0 if sig == signal.SIGTERM else -signal.SIGKILL, "group signal helper")
    return True


class Case:
    def __init__(self, program, prefix, directory, name):
        self.program, self.prefix = program, prefix
        self.dir = private(directory / name)
        self.home = private(self.dir / "home")
        self.work = private(self.dir / "work")
        self.tmp = private(self.dir / "tmp")
        self.app = self.home / ".noko" / "nokoapp"
        self.processes = []

    def folder(self, name):
        """A folder beside the working directory, so not readable by itself."""
        return private(self.dir / name)

    def make_app(self):
        private(self.home / ".noko")
        private(self.app)

    def environment(self, extra=None):
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp)}
        env.update(extra or {})
        return env

    def start(self, args, env=None, launcher=(), **streams):
        return self.spawn([*launcher, str(self.program), *self.prefix, *map(str, args)], env, **streams)

    def spawn(self, command, env=None, **streams):
        streams.setdefault("stdin", subprocess.DEVNULL)
        streams.setdefault("stdout", subprocess.PIPE)
        streams.setdefault("stderr", subprocess.PIPE)
        process = subprocess.Popen(command, cwd=self.work, env=self.environment(env),
                                   process_group=0, **streams)
        self.processes.append(process)
        return process

    def run(self, *args, env=None, data=None):
        process = self.start(args, env, stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL)
        out, err = process.communicate(data, timeout=PROCESS_LIMIT)
        return process.returncode, out, err.decode("utf-8", "replace")

    def shell(self, script, *args, options=(), env=None):
        return self.run(*options, "--", "/bin/sh", "-c", script, "sh", *args, env=env)

    def private_folders(self):
        return [p.name for p in self.app.iterdir() if p.name.startswith("sandbox-run-")]

    def polite_stop(self, failed, grace):
        for process in self.processes:
            if failed and process.poll() is None:
                process.terminate()
        for process in self.processes:
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None:
                    stream.close()

        # First let direct wrappers run their own stop and reap loop.
        while failed and any(p.poll() is None for p in self.processes) and remaining(grace) > 0.5:
            time.sleep(0.02)
        groups = session_groups(grace)
        unexpected = groups if not failed else set()
        signalled = set()
        while groups and remaining(grace) > 0.5:
            for group in sorted(groups - signalled):
                if remaining(grace) <= 0.5:
                    break
                if signal_group(group, signal.SIGTERM, grace):
                    signalled.add(group)
            time.sleep(0.02)
            groups = session_groups(grace)
            signalled.intersection_update(groups)
        return unexpected

    def forced_stop(self, forced):
        while True:
            groups = session_groups(forced)
            direct_live = any(p.poll() is None for p in self.processes)
            if not groups and not direct_live:
                # Check again after reaping direct children. A member can
                # fork or go away between ps and the session lookup.
                groups = session_groups(forced)
                if not groups:
                    return
            require(remaining(forced) > 0, f"session groups survived cleanup: {groups}")
            for group in sorted(groups):
                signal_group(group, signal.SIGKILL, forced)
            time.sleep(0.02)

    def emergency_reap(self, deadline):
        for process in self.processes:
            if process.returncode is None:
                process.kill()
        for process in self.processes:
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None and not stream.closed:
                    stream.close()
            process.wait(timeout=remaining(deadline))

    def repair_folders(self):
        # The verdict is in. A folder that a mutant kept may hold a directory without
        # any mode bits, which the owner of the output directory could not remove.
        for parent, names, _ in os.walk(self.app):
            for name in names:
                path = os.path.join(parent, name)
                if not os.path.islink(path):
                    os.chmod(path, 0o700)

    def __enter__(self):
        return self

    def __exit__(self, _kind, failure, _trace):
        errors = []
        try:
            unexpected = self.polite_stop(failure is not None, time.monotonic() + CLEANUP_GRACE)
            require(not unexpected, f"session groups outlived a successful case: {unexpected}")
        except Exception as error:
            errors.append(error)
        forced = time.monotonic() + CLEANUP_GRACE
        try:
            self.forced_stop(forced - 0.5)
        except Exception as error:
            errors.append(error)
            try:
                self.emergency_reap(forced)
            except Exception as emergency:
                errors.append(emergency)
        try:
            self.repair_folders()
        except Exception as error:
            errors.append(error)
        if failure is not None:
            for error in errors:
                failure.add_note(f"case cleanup: {error!r}")
        elif errors:
            raise ExceptionGroup("case cleanup", errors)


def confined(code, what):
    """The command ran and failed by itself, not by a refusal or bad usage."""
    require(code not in (0, 2, 125), f"{what}: exit {code}")


def writes_need_a_grant(c):
    granted = c.folder("write")
    code, _, err = c.shell('echo test > "$1"', granted / "output", options=("--write-path", granted))
    equal(code, 0, "write grant: " + err)
    equal((granted / "output").read_text(), "test\n", "written text")
    refused = [("--read-path", c.folder("read")), ("--credential-path", c.folder("credential")), (None, c.work)]
    for flag, path in refused:
        output = path / "output"
        code, _, err = c.shell('echo test > "$1"', output, options=(flag, path) if flag else ())
        confined(code, f"write below {flag}")
        require(not output.exists(), f"a file appeared below {flag}")
        require("Operation not permitted" in err, f"stderr below {flag}: {err!r}")


def reads_need_a_grant(c):
    folder = c.folder("files")
    (folder / "a").write_text("granted\n")
    (folder / "b").write_text("hidden\n")
    code, out, err = c.run("--read-path", folder / "a", "--", "/bin/cat", folder / "a")
    equal((code, out), (0, b"granted\n"), "granted file: " + err)
    code, out, err = c.run("--read-path", folder / "a", "--", "/bin/cat", folder / "b")
    confined(code, "file beside the grant")
    equal(out, b"", "file beside the grant")


def exec_from_writable(c):
    script = "#!/bin/sh\necho ran\n"
    readable, writable = c.folder("read"), c.folder("write")
    for folder in (readable, writable):
        (folder / "s").write_text(script)
        (folder / "s").chmod(0o700)
    code, out, err = c.shell('exec "$1"', readable / "s", options=("--read-path", readable))
    equal((code, out), (0, b"ran\n"), "script in a read grant: " + err)
    code, out, err = c.shell('exec "$1"', writable / "s", options=("--write-path", writable))
    confined(code, "script in a write grant")
    equal(out, b"", "script in a write grant")
    code, out, err = c.run("--write-path", writable, "--", "/bin/cat", writable / "s")
    equal((code, out), (0, script.encode()), "reading it: " + err)


def network(c):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(4)
        listener.setblocking(False)
        probe = ("--", "/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", str(listener.getsockname()[1]))
        code, _, _ = c.run(*probe)
        confined(code, "connection without the option")
        try:
            listener.accept()[0].close()
            raise AssertionError("a connection arrived without --allow-network")
        except BlockingIOError:
            pass
        code, _, err = c.run("--allow-network", *probe)
        equal(code, 0, "connection with the option: " + err)


def environment(c):
    script = 'printf "%s|%s|%s|%s" "$KEPT" "${HIDDEN-unset}" "$HOME" "$TMPDIR"'
    code, out, err = c.shell(script, options=("--env", "KEPT", "--env", "NOT_SET_ANYWHERE"),
                             env={"KEPT": "present", "HIDDEN": "secret"})
    equal(code, 0, err)
    kept, hidden, home, tmp = out.decode().split("|")
    equal((kept, hidden), ("present", "unset"), "variables")
    folder = re.escape(str(c.app)) + r"/sandbox-run-[0-9a-f]{16}"
    require(re.fullmatch(folder + "/home", home), "HOME is " + home)
    require(re.fullmatch(folder + "/tmp", tmp), "TMPDIR is " + tmp)


def environment_names(c):
    for name in ("LD_PRELOAD", "NOKO_SANDBOX_X"):
        code, out, err = c.run("--env", name, "--", "/usr/bin/true", env={name: "/nonexistent"})
        equal((code, out), (125, b""), f"--env {name}: {err}")


def reserved_refused(c):
    c.make_app()
    credentials = private(c.app / "credentials")
    for flag, path in (("--read-path", c.home), ("--working-dir", c.home), ("--read-path", credentials)):
        code, out, err = c.run(flag, path, "--", "/usr/bin/true")
        equal((code, out), (125, b""), f"{flag} {path}: {err}")
        require(str(path) in err, f"the path is not named: {err!r}")


def credential_overlap(c):
    writable = c.folder("write")
    credential = private(writable / "c")
    code, _, err = c.run("--write-path", writable, "--credential-path", credential, "--", "/usr/bin/true")
    equal(code, 125, "credential inside a write grant: " + err)


def exit_codes(c):
    equal(c.shell("exit 17")[0], 17, "exit 17")
    equal(c.shell("kill -TERM $$")[0], 143, "SIGTERM")


def time_limit(c):
    start = time.monotonic()
    code, out, err = c.shell("printf started; exec /bin/sleep 30", options=("--timeout-ms", "5000"))
    equal((code, out), (125, b"started"), "time limit: " + err)
    equal(err, "sandbox error: the command passed its 5000 ms limit\n", "stderr")
    require(time.monotonic() - start < 25, "the limit did not stop the command")


def background_child(c):
    code, out, err = c.shell("/bin/sleep 300 & echo $!; exit 0")
    equal(code, 0, err)
    pid = int(out)
    require(not alive(pid), "the background child is still running")


def cancelled(c):
    process = c.start(("--", "/bin/sh", "-c", "echo $$; exec /bin/sleep 30"))
    pid = read_pid(process.stdout)
    process.send_signal(signal.SIGINT)
    _, err = process.communicate(timeout=PROCESS_LIMIT)
    equal((process.returncode, err), (1, b"sandbox error: cancelled\n"), "cancel")
    require(not alive(pid), "the command is still running")


def slow_reader(c):
    data = bytes(range(256)) * 1172  # 300032 bytes
    (c.work / "big").write_bytes(data)
    process = c.start(("--", "/bin/cat", "big"))
    time.sleep(1.5)
    out, err = process.communicate(timeout=PROCESS_LIMIT)
    equal(process.returncode, 0, err.decode("utf-8", "replace"))
    require(out == data, f"{len(out)} of {len(data)} bytes arrived")


def closed_reader(c):
    (c.work / "big").write_bytes(b"x" * 1_000_000)
    for stream, script in (("stdout", "/bin/cat big; exit 7"), ("stderr", "/bin/cat big >&2; exit 7")):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            streams = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL, stream: writer}
            process = c.start(("--timeout-ms", "20000", "--", "/bin/sh", "-c", script), **streams)
        finally:
            os.close(writer)
        equal(process.wait(timeout=PROCESS_LIMIT), 7, f"closed {stream}")


def unwritable_output(c):
    """A sink that refuses the write: one warning, and the command's status."""
    blocked = c.work / "read-only"
    blocked.write_bytes(b"")
    with blocked.open("rb") as stdout:
        process = c.start(("--", "/bin/sh", "-c", "echo lost; exit 7"), stdout=stdout)
        _, err = process.communicate(timeout=PROCESS_LIMIT)
    equal((process.returncode, err), (7, b"sandbox warning: some output was lost\n"), "unwritable output")
    equal(blocked.read_bytes(), b"", "the sink")


# Replaces itself with its arguments, two signals ignored.
IGNORING = ("import os, signal, sys\n"
            "for s in (signal.SIGCHLD, signal.SIGHUP): signal.signal(s, signal.SIG_IGN)\n"
            "os.execv(sys.argv[1], sys.argv[1:])")


def inherited_signals(c):
    process = c.start(("--", "/bin/sh", "-c", "echo $$; /bin/sleep 1; exit 7"),
                      launcher=(sys.executable, "-B", "-c", IGNORING))
    read_pid(process.stdout)
    process.send_signal(signal.SIGHUP)
    _, err = process.communicate(timeout=PROCESS_LIMIT)
    equal((process.returncode, err), (7, b""), "ignored SIGCHLD and SIGHUP")


def empty_input(c):
    code, out, err = c.run("--", "/bin/cat", data=b"data")
    equal((code, out), (0, b""), "standard input: " + err)


def folder_removed(c):
    script = ('cd "$TMPDIR" || exit 3; i=0; while [ $i -lt 100 ]; do /bin/mkdir d && cd d || exit 4; '
              'i=$((i+1)); done; /bin/mkdir "$TMPDIR/locked" && /bin/chmod 000 "$TMPDIR/locked"')
    code, _, err = c.shell(script)
    equal((code, err), (0, ""), "deep tree")
    equal(c.private_folders(), [], "private folders left")


def refused_backends(c):
    for options in (("--backend", "bubblewrap"), ("--backend", "container"), ("--container-image", "x")):
        code, out, err = c.run(*options, "--", "/bin/echo", "must-not-run")
        equal((code, out), (125, b""), f"{options}: {err}")
    require(not (c.home / ".noko").exists(), "~/.noko was created")


def usage(c):
    code, out, _ = c.run("--help")
    equal((code, out), (0, USAGE.encode()), "help")
    code, _, err = c.run("--env", "A=b", "--", "/usr/bin/true")
    equal(code, 2, "--env A=b: " + err)


def plugin_caller(c):
    """The library as the plugin launcher would use it. Driver only."""
    c.make_app()
    root, project = c.folder("plugin"), c.folder("project")
    program = root / "run.sh"
    program.write_text('#!/bin/sh\n/bin/cat\nprintf "%s\\n" "$NOKO_PLUGIN_ROOT"\necho made > made\n'
                       'echo no > "$NOKO_PLUGIN_ROOT/bad"\nexit 3\n')
    program.chmod(0o700)
    data = c.dir / "input"
    data.write_text("from the caller\n")
    process = c.spawn(
        [str(c.program), "plugin", str(c.app), str(c.home), str(root), str(project), str(program), str(data)])
    out, err = process.communicate(timeout=PROCESS_LIMIT)
    equal(process.returncode, 3, err.decode("utf-8", "replace"))
    equal(out.decode(), f"from the caller\n{root}\n", "output")
    equal((project / "made").read_text(), "made\n", "file in the project")
    require(not (root / "bad").exists(), "a file appeared in the plugin folder")


CASES = [writes_need_a_grant, reads_need_a_grant, exec_from_writable, network, environment, environment_names,
         reserved_refused, credential_overlap, exit_codes, time_limit, background_child, cancelled, slow_reader,
         closed_reader, unwritable_output, inherited_signals, empty_input, folder_removed, refused_backends, usage,
         plugin_caller]


HELD = """import os, signal, sys, time
from pathlib import Path
def term(*_):
    Path('term').touch()
signal.signal(signal.SIGTERM, term)
print(os.getpid(), flush=True)
Path('ready').touch()
deadline = time.monotonic() + 20
while time.monotonic() < deadline and not Path('release').exists():
    time.sleep(0.02)
"""

WRAPPER = """import subprocess, sys, time
from pathlib import Path
mode, held = sys.argv[1:]
args = [sys.executable, '-B', '-c', held]
if mode == 'leader-exited':
    leader = '''import subprocess, sys, time
from pathlib import Path
subprocess.Popen(sys.argv[1:])
deadline = time.monotonic() + 5
while time.monotonic() < deadline and not Path('ready').exists():
    time.sleep(0.02)
'''
    p = subprocess.Popen([sys.executable, '-B', '-c', leader, *args], process_group=0)
    p.wait(timeout=6)
else:
    p = subprocess.Popen(args, process_group=0)
if mode == 'live':
    p.wait(timeout=21)
"""


def wait_absent(pid, deadline):
    while alive(pid) and remaining(deadline) > 0:
        time.sleep(0.02)
    require(not alive(pid), f"PID {pid} still present")


def cleanup_controls(directory):
    for mode in ("live", "exited", "leader-exited"):
        case = Case(sys.executable, (), directory, mode)
        pid = None
        began = time.monotonic()
        timeout = None
        try:
            try:
                with case:
                    wrapper = case.spawn([sys.executable, "-B", "-c", WRAPPER, mode, HELD])
                    pid = read_pid(wrapper.stdout, seconds=5)
                    group = os.getpgid(pid)
                    require(group != wrapper.pid and os.getsid(pid) == os.getpid(), "wrong fixture group")
                    if mode == "live":
                        require(wrapper.poll() is None, "wrapper exited early")
                    else:
                        equal(wrapper.wait(timeout=7), 0, "wrapper exit")
                    if mode == "leader-exited":
                        require(pid != group and not alive(group), "group leader did not exit")
                    try:
                        wrapper.communicate(timeout=0.1)
                    except subprocess.TimeoutExpired as error:
                        timeout = error
                        raise
                    raise AssertionError("the held pipe did not time out")
            except subprocess.TimeoutExpired as error:
                require(error is timeout and not getattr(error, "__notes__", ()), "timeout lost or cleanup failed")
            require(timeout is not None, "expected a communicate timeout")
            require((case.work / "term").exists(), "held process did not receive TERM before escalation")
            require(not alive(pid) and not (case.work / "release").exists(), "forced cleanup left a member")
            equal(wrapper.returncode, -signal.SIGTERM if mode == "live" else 0, "collected wrapper")
            require(all(stream.closed for stream in (wrapper.stdout, wrapper.stderr)), "wrapper pipe stayed open")
            require(time.monotonic() - began < 18, "cleanup was not bounded")
        finally:
            (case.work / "release").touch()
            if pid is not None:
                wait_absent(pid, time.monotonic() + 5)
        print(f"cleanup control {mode}: timeout preserved, TERM survived, member gone after KILL", flush=True)

    # A group outside this session must not be joinable, whether its leader
    # is still alive or has already been collected.
    sibling = subprocess.Popen([sys.executable, "-B", "-c", "import time; time.sleep(20)"],
                               stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        with subprocess.Popen([sys.executable, "-B", "-c", "pass"], process_group=0) as released:
            try:
                equal(released.wait(timeout=5), 0, "released group leader")
            except subprocess.TimeoutExpired:
                released.kill()
                released.wait(timeout=5)
                raise
        for candidate in (released.pid, sibling.pid):
            for sig in (signal.SIGTERM, signal.SIGKILL):
                require(not signal_group(candidate, sig, time.monotonic() + 2),
                        "helper joined a stale or foreign group")
        require(sibling.poll() is None, "protected sibling was signalled")
    finally:
        sibling.terminate()
        sibling.wait(timeout=5)
    print("cleanup control rejected stale and foreign groups", flush=True)


def case_worker(name, program, directory, prefix):
    require(os.getpid() == os.getsid(0) == os.getpgrp(), "case worker must lead a fresh session")
    directory = Path(directory)
    if name == "cleanup-controls":
        cleanup_controls(private(directory / name))
    else:
        function = {case.__name__: case for case in CASES}[name]
        with Case(Path(program), prefix, directory, name) as case:
            function(case)


def run_cases(program, prefix, directory, controls=False):
    """Runs every case; returns the failures by name."""
    program = Path(program).resolve()
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    # Seatbelt cannot be applied inside another sandbox.
    probe = subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
                           capture_output=True, timeout=PROCESS_LIMIT)
    require(probe.returncode == 0,
            f"this check cannot run inside another sandbox: {probe.stderr.decode('utf-8', 'replace')}")
    chosen = [case for case in CASES if not (prefix and case is plugin_caller)]

    def one(name):
        start = time.monotonic()
        error = None
        try:
            worker = subprocess.run([sys.executable, "-B", __file__, "case-worker", name,
                                     str(program), str(directory), *prefix], start_new_session=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, timeout=WORKER_LIMIT)
            if worker.returncode:
                error = worker.stdout
            elif worker.stdout:
                print(worker.stdout, end="", flush=True)
        except Exception:  # every failure is reported by name
            error = traceback.format_exc()
        print(f"{'ok  ' if error is None else 'FAIL'} {name} {time.monotonic() - start:.1f}s",
              flush=True)
        return name, error

    failed = {}
    if controls:
        name, error = one("cleanup-controls")
        if error is not None:
            failed[name] = error
    with ThreadPoolExecutor(WORKERS) as pool:
        failed.update((case, failure) for case, failure in pool.map(one, [func.__name__ for func in chosen])
                      if failure is not None)
    return failed


WITNESSES = ["exit_run", "background_run", "timeout_polite_run", "timeout_forced_run", "cancel_run",
             "late_fork_run", "exiting_member_run", "lost_run", "lost_exiting_run", "drain_limit_run"]
MODEL = ROOT / "odin/sandbox/machine.qnt"
# The rule, its seeded defect and the invariant that must see it.
MODEL_MUTANTS = [
    ('val killDone: bool = exited and group != "live"', "val killDone: bool = exited", "reapedLast"),
    ('val confirmed: bool = group == "gone"', 'val confirmed: bool = group != "live"', "cleanResult"),
]


def quint(directory, *args, check=True):
    return subprocess.run(["quint", *args], cwd=directory, timeout=PROCESS_LIMIT, check=check,
                          capture_output=not check)


def model(replay, directory):
    faults = fault_controls.wanted("verify:sandbox-run", [
        (f"model rule {index}", MODEL, rule) for index, (rule, *_) in enumerate(MODEL_MUTANTS)
    ])
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    quint(directory, "test", str(MODEL), "--match", "_run$", "--backend", "rust", "--seed=12345",
          "--out-itf", str(directory / "{test}.itf.json"))
    quint(directory, "run", str(MODEL), "--invariant=safe", "--max-samples=5000", "--max-steps=30",
          "--seed=12345", "--backend", "rust", "--verbosity=1")
    for seed in range(20):
        quint(directory, "run", str(MODEL), "--max-samples=1", "--max-steps=30", f"--seed={seed + 1}",
              "--backend", "rust", "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json"))
    traces = sorted(str(p) for p in directory.glob("*.itf.json"))
    equal(len(traces), len(WITNESSES) + 20, "traces")
    for name in WITNESSES:
        require((directory / f"{name}.itf.json").stat().st_size > 0, "missing witness " + name)
    subprocess.run([str(Path(replay).resolve()), *traces], check=True, timeout=PROCESS_LIMIT)

    text = MODEL.read_text()
    for index, (rule, defect, invariant) in enumerate(MODEL_MUTANTS) if faults else ():
        equal(text.count(rule), 1, "the rule to replace")
        folder = private(directory / f"mutant-{index}")
        mutant = folder / "machine.qnt"
        mutant.write_text(text.replace(rule, defect))
        broken = quint(folder, "run", str(mutant), f"--invariant={invariant}", "--max-samples=20000",
                       "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1", check=False)
        require(broken.returncode != 0 and b"violation" in (broken.stdout + broken.stderr).lower(),
                f"the model did not see the defect through {invariant}")
    if faults:
        print("model: traces replayed and both seeded defects violate their invariant", flush=True)


def main():
    mode, *args = sys.argv[1:]
    if mode == "case-worker":
        name, program, directory, *prefix = args
        case_worker(name, program, directory, prefix)
        return
    if mode == "model":
        model(*args)
        return
    require(mode == "run", "usage: check.py model|run")
    program, directory, *prefix = args
    failed = run_cases(program, prefix, directory, controls=True)
    for name, error in failed.items():
        print(f"--- {name}\n{error}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
