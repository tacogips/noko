"""Bounded native Quint suites and the strict legacy Apalache judge."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import signal
import shutil
import socket
import subprocess
import tempfile
import threading
import time

DEFAULT_APALACHE_PORT = 8822
DEFAULT_TIMEOUT = 1800
DIAGNOSTIC_LIMIT = 160  # characters of an offending line kept in a verdict reason
MAX_ATTEMPTS = 2# one try plus one retry, only for an unambiguous bind conflict
HOST = "127.0.0.1"
CHECKOUT = Path(__file__).resolve().parents[1]

_USED_PORTS = set()
_LOCK = threading.Lock()
_GUARDED = threading.Event()  # the handlers are installed
_HELD = threading.Event()  # the main thread is inside _run
_STOPPED = []  # the signals that told this process to stop
POLL = 0.2  # seconds between looks at _STOPPED

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
SAFE_OK = re.compile(r"^\[ok\] No violation found \((\d+)ms\)\.$")
VIOLATION = re.compile(r"^\[violation\] Found an issue \((\d+)ms\)\.$")
FAILED_NAME = re.compile(r"^ {0,4}❌ (\S+)$")  # Quint 0.35 indents the name by two spaces
COUNTEREXAMPLE = "error: found a counterexample"
STATE = re.compile(r"^\[State \d+\]")
PID = re.compile(r"\bpid\b\D{0,24}\d+", re.I)
LAUNCH = re.compile(r"launch|start|spawn", re.I)
BIND_CONFLICT = re.compile(r"address already in use|bindexception|eaddrinuse", re.I)
EXISTING_SERVER = re.compile(r"already running|existing (apalache )?server|reusing|"
                             r"connected to (an )?(existing|running)", re.I)
# Apalache's gRPC stack prints this advisory on healthy runs; it is not a failure.
BENIGN_WARNING = re.compile(
    r"^WARNING: Vulnerable protobuf generated type in use: [\w.$]+(?: \(.*\))?$")
INFRASTRUCTURE = re.compile(
    r"connection refused|econnrefused|econnreset|failed to connect|grpc|exception|"
    r"failed to (start|launch)|"
    r"server (exited|terminated|crashed|stopped)|unexpected end|panic|deadlock|"
    r"command not found|no such file|timed out|cannot bind|failed to bind", re.I)


class LocalQuintError(RuntimeError):
    """A verification step failed; `records` holds every attempt made."""

    def __init__(self, message, records):
        super().__init__(message)
        self.records = records


def allocate_endpoint(avoid=(), sockets=None):
    """Return an unused loopback port from an OS assigned bind to port 0.

    Ports in `avoid`, the Apalache default and ports already handed out in this
    process are never returned. Never connects or scans. The probe sockets are
    closed before returning so the caller launches immediately afterwards."""
    held = []
    try:
        for _ in range(64):
            probe = (sockets or socket.socket)(socket.AF_INET, socket.SOCK_STREAM)
            held.append(probe)
            probe.bind((HOST, 0))
            port = probe.getsockname()[1]
            with _LOCK:
                if port == DEFAULT_APALACHE_PORT or port in avoid or port in _USED_PORTS:
                    continue
                _USED_PORTS.add(port)
            return port
        raise OSError("could not obtain a distinct loopback port")
    finally:
        for probe in held:
            probe.close()


def build_argv(model, invariant, depth, port):
    """Direct argv, no shell. Verbosity 4 is required for launch evidence."""
    model = Path(model)
    if not model.is_absolute():
        raise ValueError("model path must be absolute")
    return ["quint", "verify", str(model), "--invariant", invariant, "--max-steps", str(depth),
            "--server-endpoint", f"{HOST}:{port}", "--verbosity", "4"]


def classify(text, returncode, invariant, expect, port, apalache_ran, timed_out=False, launch_error=None):
    """Judge one completed attempt from its whole output. Pure.

    expect is "safe" (exit 0) or "reachable" (genuine counterexample, exit 1).
    Returns {"accepted": bool, "bind_conflict": bool, "reason": str}."""
    def verdict(accepted, reason, bind=False):
        return {"accepted": accepted, "bind_conflict": bind, "reason": reason}

    if expect not in ("safe", "reachable"):
        raise ValueError("expect must be safe or reachable")
    if launch_error:
        return verdict(False, "launch failure: " + launch_error)
    if timed_out:
        return verdict(False, "timeout")
    if returncode is None or returncode < 0:
        return verdict(False, f"terminated by signal {-returncode}" if returncode else "no exit status")
    lines = [ANSI.sub("", line).rstrip() for line in text.splitlines()]
    oks = [line for line in lines if line.startswith("[ok]")]
    violations = [line for line in lines if line.startswith("[violation]")]
    names = [line for line in lines if line.lstrip().startswith("❌")]
    has_result = bool(oks or violations)
    if BIND_CONFLICT.search("\n".join(lines)) and returncode != 0 and not has_result:
        return verdict(False, "bind conflict on the chosen endpoint", bind=True)
    for line in lines:
        stripped = line.strip()
        diagnostic = stripped[:DIAGNOSTIC_LIMIT]
        if BENIGN_WARNING.match(stripped):
            continue
        if INFRASTRUCTURE.search(line):
            return verdict(False, "infrastructure failure: " + diagnostic)
        if BIND_CONFLICT.search(line):
            return verdict(False, "bind conflict alongside a result: " + diagnostic)
        if EXISTING_SERVER.search(line):
            return verdict(False, "an existing server was reused: " + diagnostic)
    endpoint_port = re.compile(r"(?<!\d)%d(?!\d)" % port)
    launched = any(LAUNCH.search(line) and endpoint_port.search(line) for line in lines)
    if not launched:
        return verdict(False, "no launch evidence for the chosen endpoint")
    if not any(PID.search(line) for line in lines):
        return verdict(False, "no child pid evidence")
    if not apalache_ran:
        return verdict(False, "no fresh local Apalache run evidence")
    if len(oks) > 1 or len(violations) > 1:
        return verdict(False, "repeated result lines")
    if oks and violations:
        return verdict(False, "conflicting results")
    if expect == "safe":
        return _classify_safe(lines, returncode, oks, names)
    else:
        return _classify_reachable(lines, returncode, invariant, oks, violations, names)


def _verdict(accepted, reason):
    return {"accepted": accepted, "bind_conflict": False, "reason": reason}


def _classify_safe(lines, returncode, oks, names):
    """Checks specific to an expected "no violation" run."""
    if returncode != 0:
        return _verdict(False, f"unexpected exit {returncode}")
    if len(oks) != 1 or not SAFE_OK.match(oks[0]):
        return _verdict(False, "missing exact no-violation line")
    if names or any(line.strip() == COUNTEREXAMPLE or line.lstrip().startswith("error") for line in lines):
        return _verdict(False, "violation or error alongside success")
    return _verdict(True, "no violation found")


def _classify_reachable(lines, returncode, invariant, oks, violations, names):
    """Checks specific to an expected genuine counterexample run."""
    if returncode != 1:
        return _verdict(False, f"unexpected exit {returncode}")
    if oks:
        return _verdict(False, "success reported for a reachability goal")
    if len(violations) != 1 or not VIOLATION.match(violations[0]):
        return _verdict(False, "missing exact violation line")
    if len(names) != 1:
        return _verdict(False, f"expected one failed invariant name, found {len(names)}")
    found = FAILED_NAME.match(names[0])
    if not found or found.group(1) != invariant:
        return _verdict(False, "counterexample is for a different invariant: " + names[0][:80])
    if sum(1 for line in lines if line.strip() == COUNTEREXAMPLE) != 1:
        return _verdict(False, "missing counterexample message")
    if not (lines.index(violations[0]) < lines.index(names[0])):
        return _verdict(False, "violation and name out of order")
    if not any(STATE.match(line) for line in lines):
        return _verdict(False, "empty state trace")
    return _verdict(True, "counterexample to " + invariant)


def _inside(path, parent):
    path, parent = Path(path).resolve(), Path(parent).resolve()
    return path == parent or parent in path.parents


@contextmanager
def stop_on_signal():
    """End owned checkers when this process is told to stop.

    A checker runs in its own session, so a signal to this process never
    reaches it. The handler records the signal: every `_run` sees that, ends its
    group and launches nothing more. It then exits with 128 + signal, at once or,
    while the main thread itself runs a checker, when that block is left. Use it
    on the main thread around a pool that calls `verify`; `verify` uses it itself
    when it runs on the main thread."""
    if threading.current_thread() is not threading.main_thread() or _GUARDED.is_set():
        yield
        return
    previous = {}

    def stop(number, _):
        _STOPPED.append(number)
        if not _HELD.is_set():
            raise SystemExit(128 + number)

    _GUARDED.set()
    try:
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            previous[sig] = signal.signal(sig, stop)
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        _GUARDED.clear()
        if _STOPPED:
            raise SystemExit(128 + _STOPPED[0])


@contextmanager
def _defer_signal_exit():
    main = threading.current_thread() is threading.main_thread()
    if main:
        _HELD.set()
    try:
        yield
    finally:
        if main:
            _HELD.clear()
            if _STOPPED:
                raise SystemExit(128 + _STOPPED[0])


def _group_exists(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        # Darwin can report EPERM for a group that has just lost its last
        # member. Read the process table before treating the group as gone.
        groups = subprocess.run(["/bin/ps", "-axo", "pgid="], check=True, capture_output=True,
                                text=True, timeout=5).stdout.split()
        return str(pgid) in groups
    return True


def _wait_group(proc, seconds):
    end = time.monotonic() + seconds
    while True:
        proc.poll()
        if not _group_exists(proc.pid):
            proc.wait()
            return True
        if time.monotonic() >= end:
            return False
        time.sleep(POLL)


def _end_group(proc):
    for sig, grace in ((signal.SIGTERM, 2), (signal.SIGKILL, 10)):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            proc.wait(timeout=grace)
            return
        except PermissionError:
            if _group_exists(proc.pid):
                raise
            proc.wait(timeout=grace)
            return
        if _wait_group(proc, grace):
            return
    raise RuntimeError(f"checker process group {proc.pid} did not exit")


def _run(argv, cwd, log, timeout):
    """Supervise one owned process group to exit; returns (code, timed_out, error)."""
    if threading.current_thread() is not threading.main_thread():
        return _supervise(argv, cwd, log, timeout)
    _HELD.set()
    try:
        return _supervise(argv, cwd, log, timeout)
    finally:
        _HELD.clear()


def _supervise(argv, cwd, log, timeout):
    with log.open("x") as output:
        if _STOPPED:
            return None, False, "stopped by a signal before launch"
        try:
            # macOS Java otherwise follows the user's preferred language.
            # Keep diagnostics in the language required by classify.
            env = {**os.environ, "LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8",
                   "JAVA_TOOL_OPTIONS": "-Duser.language=en -Duser.country=US"}
            proc = subprocess.Popen(argv, stdout=output, stderr=subprocess.STDOUT, cwd=cwd,
                                    env=env, start_new_session=True, shell=False)
        except OSError as error:
            return None, False, f"{type(error).__name__}: {error}"
        end = time.monotonic() + timeout
        code = None
        try:
            while not _STOPPED and time.monotonic() < end:
                try:
                    code = proc.wait(timeout=max(0, min(POLL, end - time.monotonic())))
                    break
                except subprocess.TimeoutExpired:
                    continue
            # A Quint leader can exit before its solver. Preserve its verdict
            # only after the entire owned process group has disappeared.
            needs_cleanup = code is None or _STOPPED or not _wait_group(proc, POLL)
        except BaseException:
            _end_group(proc)
            raise
        if needs_cleanup:
            _end_group(proc)
        if _STOPPED:
            return None, False, "stopped by a signal"
        return code, code is None, None


def _verify_legacy_fixture(model, invariant, depth, expect, work_root, evidence, step, sink=None, timeout=DEFAULT_TIMEOUT,
           argv_builder=build_argv, allocate=allocate_endpoint, run_dir=None):
    """Run one `quint verify` and return its attempt records, or raise LocalQuintError.

    Records are appended to `sink` (e.g. a summary's step list) as each attempt
    completes and written to <evidence>/<step>.attempts.json before any raise."""
    run_dir = run_dir or os.environ.get("RAVEN_RUN_DIR")
    if not run_dir:
        raise ValueError("RAVEN_RUN_DIR must name private scratch")
    if not _inside(work_root, run_dir):
        raise ValueError("work root must be inside RAVEN_RUN_DIR")
    if not Path(model).is_absolute():
        raise ValueError("model path must be absolute")
    evidence = Path(evidence)
    records = []

    def finish(error=None):
        (evidence / f"{step}.attempts.json").write_text(json.dumps(records, indent=2))
        if error:
            raise LocalQuintError(f"{step} failed: {error}", records)

    avoided = set()
    for attempt in range(1, MAX_ATTEMPTS + 1):
        port = allocate(avoid=avoided)
        avoided.add(port)
        cwd = Path(tempfile.mkdtemp(prefix=f"quint-{step}-{attempt}.", dir=work_root))
        log = evidence / f"{step}-attempt{attempt}.log"
        started = time.monotonic()
        with stop_on_signal():
            code, timed_out, error = _run(argv_builder(model, invariant, depth, port), cwd, log, timeout)
        ended = time.monotonic()
        text = log.read_text(errors="replace")
        ran = (cwd / "_apalache-out").is_dir() and any((cwd / "_apalache-out").iterdir())
        result = classify(text, code, invariant, expect, port, ran, timed_out, error)
        record = {"step": step, "invariant": invariant, "depth": depth, "expect": expect,
                  "attempt": attempt, "endpoint": f"{HOST}:{port}", "exit": code, "timeout": timed_out,
                  "launch_error": error, "verdict": result["reason"], "accepted": result["accepted"],
                  "log": os.path.relpath(log, CHECKOUT) if _inside(log, CHECKOUT) else log.name,
                  "cwd": os.path.relpath(cwd, run_dir), "started": started, "ended": ended}
        records.append(record)
        if sink is not None:
            sink.append(record)
        if result["accepted"]:
            finish()
            return records
        if not (result["bind_conflict"] and attempt < MAX_ATTEMPTS):
            finish(result["reason"] + f" (see {record['log']})")
    finish("bind conflict persisted")  # unreachable guard


def verify(model, invariant, depth, expect, work_root, evidence, step, sink=None, *,
           suite="retrieval", module="model", init="init", action="step", original=None, artifact=None,
           argv_builder=build_argv, purpose="suite", reservation=None, search_barrier=None, run_dir=None):
    """Run a bounded native case through the shared formal executor.

    The Java argv builder is used only after case-specific authorization.
    Every native, artifact and fallback attempt is published before failure.
    """
    from migration import formal
    from local_quint_native import Case, IDENT, NATIVE_SECONDS, SAMPLES, SEED, original_variables, stage, supervise

    run_dir = run_dir or os.environ.get("RAVEN_RUN_DIR")
    work_root, evidence, model = Path(work_root).resolve(), Path(evidence).resolve(), Path(model)
    if not run_dir or not _inside(work_root, run_dir):
        raise ValueError("work root must be inside private RAVEN_RUN_DIR")
    if not model.is_absolute():
        raise ValueError("model path must be absolute")
    if (expect not in {"safe", "reachable"} or type(depth) is not int or depth < 0
            or (depth == 0 and expect == "reachable")
            or not all(re.fullmatch(IDENT, name) for name in (module, invariant, init, action))
            or not re.fullmatch(r"[\w-]+", step)):
        raise ValueError("invalid bounded Quint case")
    original = Path(original or model)
    artifact = Path(artifact).resolve() if artifact else None
    if artifact and (expect != "reachable" or suite != "search-index" or step != "quint-induction-control"
                     or original == model or depth != 1 or init != "anywhere"
                     or artifact.parent != evidence.resolve() or not artifact.name.endswith(".itf.json")):
        raise ValueError("invalid induction control artifact request")

    records = []
    manifest = evidence / f"{step}.attempts.json"
    with manifest.open("x") as file:
        file.write("[]\n")

    def on_attempt(row):
        record = dict(row, invariant=invariant, depth=depth, expect=expect, step=step,
                      attempt=len(records) + 1)
        records.append(record)
        if sink is not None:
            sink.append(record)
        pending = manifest.with_suffix(".next")
        with pending.open("x") as file:
            json.dump(records, file, indent=2)
            file.write("\n")
        pending.replace(manifest)

    try:
        with stop_on_signal(), _defer_signal_exit():
            raven, _ = formal.selected_raven()
            raven = str(raven)
            stage_dir = Path(tempfile.mkdtemp(prefix=f"{step}-stage.", dir=work_root))
            staged = stage(model, original, stage_dir, CHECKOUT, module, init, action, depth)
            logical_source = str(original.resolve().relative_to(CHECKOUT).with_name(model.name))
            common = ("--main", "bounded", "--init", "bounded_init", "--step", "bounded_step")
            if expect == "safe":
                argv = (raven, "quint", "verify", str(staged.harness), *common, "--invariant", invariant)
            else:
                argv = (raven, "quint", "refute", str(staged.harness), invariant, *common,
                        "--seed", str(SEED), "--sim-samples", str(SAMPLES), "--sim-steps", str(depth))
            preflight = ((raven, "veil", "install", "--check"),
                         (raven, "quint", "check", str(staged.source)),
                         (raven, "quint", "check", str(staged.harness)))
            variables = original_variables(staged.source, module)

            def runner(command, cwd, stdout, stderr, seconds, env=None):
                if search_barrier and tuple(command[1:3]) in (("quint", "verify"), ("quint", "refute")):
                    search_barrier.wait(timeout=NATIVE_SECONDS)
                return supervise(command, cwd, stdout, stderr, seconds, env)

            case = Case(suite, step, invariant, depth, expect, init, action, staged, logical_source,
                        variables, argv, preflight, runner, artifact, NATIVE_SECONDS,
                        purpose=purpose, reservation=reservation)
            row = _execute(formal, case, work_root, evidence, on_attempt)
            if row.get("result") == "artifact needed":
                row = _rust_control(formal, case, row, work_root, evidence, on_attempt)
            if row.get("result") == "no verdict" and purpose == "suite":
                row = _authorized_fallback(formal, case, row, work_root, evidence, on_attempt, argv_builder)
            if not row.get("accepted"):
                raise LocalQuintError(f"{step} failed: {row['verdict']}", records)
            if artifact and not artifact.is_file():
                raise LocalQuintError(f"{step} did not restore the required control artifact", records)
    except (OSError, ValueError, RuntimeError) as error:
        if isinstance(error, LocalQuintError):
            raise
        raise LocalQuintError(f"{step} failed: {error}", records) from error
    return records


def _execute(formal, case, work_root, evidence, on_attempt):
    if not hasattr(formal, "execute_case"):
        raise ValueError("the shared formal executor must provide execute_case")
    row, _attempts = formal.execute_case(case, work_root=work_root, evidence=evidence, on_attempt=on_attempt)
    return row


def _rust_control(formal, case, native, work_root, evidence, on_attempt):
    from dataclasses import replace
    from local_quint_native import SAMPLES, SEED

    quint = shutil.which("quint")
    if not quint:
        raise ValueError("Rust control artifact requires the selected Quint executable")
    argv = (quint, "run", str(case.staged.harness), "--main", "bounded", "--init", "bounded_init",
            "--step", "bounded_step", "--backend", "rust", "--invariant", case.invariant,
            "--seed", str(SEED), "--max-steps", "1", "--max-samples", str(SAMPLES),
            "--out-itf", str(case.artifact))
    rust = replace(case, argv=argv, purpose="control-artifact", preflight=(),
                   parent_attempt={key: native[key] for key in ("key", "logHash")})
    row = _execute(formal, rust, work_root, evidence, on_attempt)
    return row


def _authorized_fallback(formal, case, native, work_root, evidence, on_attempt, builder):
    from functools import partial
    from local_quint_fallback import authorization, installation, stage_environment, supervised_java
    from local_quint_native import fallback_case, json_unique

    auth_path = os.environ.get("NOKO_FALLBACK_AUTHORIZATION")
    if not auth_path:
        return native
    auth_path = Path(auth_path)
    if not auth_path.is_absolute():
        raise ValueError("NOKO_FALLBACK_AUTHORIZATION must be absolute")
    entries = json_unique(auth_path.read_text())
    entry = entries.get(case.suite, {}).get(case.step)
    if entry is None:
        return native
    seconds, reason, parent = authorization(case, native, entry)
    environment = dict(os.environ)
    dist, jdk, identities = installation(entry, environment)
    quint = shutil.which("quint")
    if not quint:
        raise ValueError("offline Apalache fallback requires the selected Quint executable")
    avoided = set()
    for _ in range(MAX_ATTEMPTS):
        if _STOPPED:
            break
        port = allocate_endpoint(avoid=avoided)
        avoided.add(port)
        source = case.staged.source if case.artifact else next(iter(case.staged.originals))
        argv = tuple(builder(source, case.invariant, case.depth, port))
        if argv[:3] != ("quint", "verify", str(source)):
            raise ValueError("fallback must verify the original or weak source with Quint")
        fallback = fallback_case(
            case, argv=(quint, *argv[1:]), endpoint=f"{HOST}:{port}", seconds=seconds, reason=reason,
            parent_attempt=parent, installation=identities, runner=supervised_java,
            check_installation=partial(installation, entry, environment),
            prepare_env=partial(stage_environment, dist=dist, jdk=jdk, identities=identities, env=environment))
        row = _execute(formal, fallback, work_root, evidence, on_attempt)
        if row.get("result") != "bind conflict":
            return row
    return row if avoided else native
