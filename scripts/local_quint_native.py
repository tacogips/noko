"""Bounded Quint cases for the shared formal evidence executor."""

from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, replace
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import threading
import time

NATIVE_SECONDS = 180
SEED = 42
SAMPLES = 20000
NAMES = ("bounded_used", "bounded_init", "bounded_step")
IDENT = r"[A-Za-z_][A-Za-z_0-9]*"
WEAK_FACT = " and (s.head.exists implies s.head.gen != s.sh.gen)"
RESULT = re.compile(rf"(holds|violated) ({IDENT}): (veil|rust)(?:, ([1-9][0-9]*) states)?(?:, seed ([0-9]+))?")
STATE = re.compile(r"^\[State ([0-9]+)\][ \t]*", re.M)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def json_unique(text):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"duplicate JSON key {key}")
            result[key] = value
        return result

    return json.loads(text, object_pairs_hook=unique)


def model_tokens(text):
    # Keep offsets, quoted imports and multiline declarations. Ignore comments
    # and do not mistake record labels or string contents for declarations.
    return [m for m in re.finditer(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'
                                    + IDENT + r"|[^\s]", text)
            if not m.group().startswith(("//", "/*"))]


def original_variables(source, module):
    tokens = [m.group() for m in model_tokens(source.read_text())]
    if tokens.count("module") != 1 or tokens[:2] != ["module", module]:
        raise ValueError(f"expected a single {module} module in {source}")
    return tuple(right for left, right in zip(tokens, tokens[1:]) if left == "var")


@dataclass(frozen=True)
class Staged:
    root: Path
    source: Path
    harness: Path
    files: dict
    originals: dict

    def check(self):
        for paths in (self.files, self.originals):
            for path, digest in paths.items():
                if sha(path) != digest:
                    raise ValueError(f"bounded source changed: {path}")


def stage(source, original, root, source_root, module, init, step, depth):
    source_root = source_root.resolve()
    original = original.resolve(strict=True)
    source = source.resolve(strict=True)
    if source.name == "bounded.qnt" or (source != original and source.name != "weak.qnt"):
        raise ValueError("invalid bounded source name")
    if source != original:
        data = original.read_bytes()
        needle = WEAK_FACT.encode()
        if data.count(needle) != 1 or source.read_bytes() != data.replace(needle, b""):
            raise ValueError("weak source must delete exactly the reviewed conjunct")
    else:
        data = original.read_bytes()

    rel = original.relative_to(source_root).with_name(source.name)
    files = {}
    originals = {original: hashlib.sha256(data).hexdigest()}
    if source != original:
        originals[source] = hashlib.sha256(data.replace(needle, b"")).hexdigest()

    def copy(current, logical, imports_from):
        target = root / logical
        if target in files:
            if files[target] != originals.get(current, files[target]):
                raise ValueError(f"two sources map to {logical}")
            return
        content = current.read_bytes()
        digest = hashlib.sha256(content).hexdigest()
        if originals.setdefault(current, digest) != digest:
            raise ValueError(f"source changed during staging: {current}")
        tokens = [m.group() for m in model_tokens(content.decode())]
        for left, right in zip(tokens, tokens[1:]):
            if left in {"var", "val", "def", "action", "run", "type", "const", "module", "as"} and right in NAMES:
                raise ValueError(f"reserved harness name {right} in {current}")
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with target.open("xb") as stream:
            stream.write(content)
        files[target] = digest
        for left, right in zip(tokens, tokens[1:]):
            if left != "from" or not right.startswith('"'):
                continue
            imported = Path(json.loads(right))
            if imported.is_absolute():
                raise ValueError(f"absolute Quint import in {current}")
            if imported.suffix != ".qnt":
                imported = Path(str(imported) + ".qnt")
            # Preserve lexical import paths, including the names of contained
            # symlinks. Read bytes only from contained source files.
            next_logical = Path(os.path.normpath(logical.parent / imported))
            if next_logical.parts[0] == "..":
                raise ValueError(f"escaping Quint import in {current}")
            next_origin = imports_from / imported
            dependency = next_origin.resolve(strict=True)
            dependency.relative_to(source_root)
            if next_origin != dependency:
                # Preserve this path to catch a changed symlink target.
                originals[next_origin] = sha(dependency)
            copy(dependency, next_logical, dependency.parent)

    copy(source, rel, original.parent)
    staged_source = root / rel
    harness = staged_source.with_name("bounded.qnt")
    with harness.open("x") as out:
        out.write(f'module bounded {{\n'
                  f'  import {module}.* from "./{rel.stem}"\n'
                  f'  var bounded_used: int\n'
                  f"  action bounded_init = all {{ {init}, bounded_used' = 0 }}\n"
                  f"  action bounded_step = all {{ bounded_used < {depth}, {step}, bounded_used' = bounded_used + 1 }}\n"
                  f'}}\n')
    files[harness] = sha(harness)
    staged = Staged(root, staged_source, harness, files, originals)
    staged.check()
    return staged


def integer(value):
    if type(value) is int:
        return value
    if isinstance(value, dict) and set(value) == {"#bigint"}:
        digits = value["#bigint"]
        if isinstance(digits, str) and re.fullmatch(r"-?(?:0|[1-9][0-9]*)", digits):
            return int(digits)
    raise ValueError("expected an exact Quint integer")


def itf_value(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if type(value) in (bool, str):
        return value
    if isinstance(value, list):
        return [itf_value(item) for item in value]
    if isinstance(value, dict):
        if "#bigint" in value:
            return {"#bigint": str(integer(value))}
        return {key: itf_value(item) for key, item in value.items()}
    raise ValueError("value has no lossless ITF representation")


def printed_state(text):
    """Decode JSON/ITF and the plain Quint record syntax used for states."""
    try:
        return json_unique(text)
    except json.JSONDecodeError:
        pass
    token = re.compile(r'\s*("(?:\\.|[^"\\])*"|-?[0-9]+|' + IDENT + r'|[{}\[\](),:])')
    parts = []
    pos = 0
    while text[pos:].strip():
        match = token.match(text, pos)
        if not match:
            raise ValueError("unsupported Quint state syntax")
        parts.append(match[1])
        pos = match.end()
    tokens = iter(parts)
    current = next(tokens, None)

    def take(expected=None):
        nonlocal current
        value = current
        if value is None or (expected is not None and expected != value):
            raise ValueError("incomplete Quint state")
        current = next(tokens, None)
        return value

    def parse():
        start = take()
        if start == "{":
            result = {}
            while current != "}":
                key = take()
                key = json.loads(key) if key.startswith('"') else key
                if key in result:
                    raise ValueError("duplicate Quint field")
                take(":")
                result[key] = parse()
                if current == "}":
                    break
                take(",")
            take("}")
            return result
        if start in ("[", "List"):
            stop = "]" if start == "[" else ")"
            if start == "List":
                take("(")
            result = []
            while current != stop:
                result.append(parse())
                if current == stop:
                    break
                take(",")
            take(stop)
            return result
        if start in ("true", "false"):
            return start == "true"
        if start.startswith('"'):
            return json.loads(start)
        if re.fullmatch(r"-?[0-9]+", start):
            return int(start)
        raise ValueError("unsupported Quint value")

    state = parse()
    if current is not None:
        raise ValueError("trailing state data")
    return state


def witness(text, depth, variables, *, allow_projection=False):
    matches = list(STATE.finditer(text))
    if not matches or any(match[1] != str(i) for i, match in enumerate(matches)):
        raise ValueError("missing or unordered witness states")
    if len(matches) - 1 > depth:
        raise ValueError("witness exceeds the requested bound")
    states = []
    for i, match in enumerate(matches):
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        state = printed_state(text[match.end():end].strip())
        if not isinstance(state, dict):
            raise ValueError("witness state must be a record")
        fields = set(state) - {"#meta"}
        if (fields != {*variables, "bounded_used"} and
                not (allow_projection and "bounded_used" in fields and fields <= {*variables, "bounded_used"})):
            raise ValueError("witness state does not match the model variables")
        if integer(state["bounded_used"]) != i:
            raise ValueError("witness counter did not start at zero and increment consecutively")
        states.append(state)
    return states


def control_states(states, variables):
    if len(states) != 2 or any(set(s) - {"#meta"} != set(variables) for s in states):
        raise ValueError("control requires exactly two complete projected states")
    if any(not (isinstance(state["cur"], dict) and isinstance(state["prev"], dict)
                and isinstance(state["inp"], dict) and isinstance(state["inp"].get("op"), str)
                and isinstance(state["status"], str)) for state in states):
        raise ValueError("control states do not match the original variable types")
    first, second = states
    cur = first["cur"]
    if second["prev"] != cur:
        raise ValueError("control endpoint did not retain its actual predecessor")
    if not (first["inp"]["op"] == "init" and first["status"] == "Ok" and first["prev"] == cur
            and cur["head"]["exists"] is True and cur["sh"]["on"] is True
            and integer(cur["head"]["gen"]) == integer(cur["sh"]["gen"])):
        raise ValueError("control did not start in the weakened frame")


def project_control(states, variables, target):
    projected = [{key: value for key, value in state.items() if key != "bounded_used"} for state in states]
    normalized = [
        {key: value if key == "#meta" else itf_value(value) for key, value in state.items()}
        for state in projected
    ]
    control_states(normalized, variables)
    data = json.dumps({"vars": list(variables), "states": normalized}, ensure_ascii=False) + "\n"
    if json_unique(data)["states"] != normalized:
        raise ValueError("control trace did not round-trip")
    with target.open("x") as out:
        out.write(data)


@dataclass(frozen=True)
class Case:
    suite: str
    step: str
    invariant: str
    depth: int
    expect: str
    init: str
    action: str
    staged: Staged
    logical_source: str
    variables: tuple
    argv: tuple
    preflight: tuple
    runner: object
    artifact: Path | None = None
    seconds: int = NATIVE_SECONDS
    reason: str = ""
    purpose: str = "suite"
    reservation: object = None
    endpoint: str | None = None
    parent_attempt: dict | None = None
    prepare_env: object = None
    installation: dict | None = None
    check_installation: object = None

    def __post_init__(self):
        if self.purpose != "fallback":
            if self.seconds != NATIVE_SECONDS or self.reason:
                raise ValueError("native searches require 180 seconds")
            return
        from local_quint_fallback import FALLBACK_LIMITS
        limit = FALLBACK_LIMITS.get(self.step) if self.suite == "search-index" else None
        if (not self.reason.strip() or not self.parent_attempt or not self.installation or not self.endpoint
                or (limit is None and self.seconds != NATIVE_SECONDS)
                or (limit is not None and ((self.seconds, self.reason) != limit
                                          or self.init != "anywhere" or self.depth != 1))):
            raise ValueError("invalid authorized fallback limit or context")

    def inputs(self):
        self.staged.check()
        if self.check_installation:
            self.check_installation()
        return {
            "source": self.logical_source,
            "files": {str(path.relative_to(self.staged.root)): sha(path) for path in self.staged.files},
            "original": next(iter(self.staged.originals.values())),
            "argv": self.normalized_argv(self.argv),
            "preflight": [self.normalized_argv(argv) for argv in self.preflight],
            "suite": self.suite, "step": self.step, "init": self.init, "action": self.action,
            "depth": self.depth, "invariant": self.invariant, "expect": self.expect,
            "seconds": self.seconds, "reason": self.reason, "purpose": self.purpose,
            "artifact": self.artifact.name if self.artifact else None,
            "implementation": {name: sha(Path(__file__).with_name(name)) for name in
                               ("local_quint.py", "local_quint_native.py", "local_quint_fallback.py")},
            "native_attempt": self.parent_attempt, "installation": self.installation,
        }

    def normalized_argv(self, command):
        def normalize(arg):
            if Path(arg).is_relative_to(self.staged.root):
                return "<stage>/" + str(Path(arg).relative_to(self.staged.root))
            if self.endpoint and arg == self.endpoint:
                return "<endpoint>"
            if self.artifact and arg == str(self.artifact):
                return "<artifact>/" + self.artifact.name
            return arg

        return [normalize(arg) for arg in command]

    def command(self, cwd):
        argv = list(self.argv)
        if "--out-itf" in argv:
            name = "induction-control.raw.itf.json" if self.purpose == "control-artifact" else self.artifact.name
            argv[argv.index("--out-itf") + 1] = str(cwd / name)
        return argv

    def judge(self, execution, cwd):
        if self.purpose == "fallback":
            from local_quint_fallback import judge
            return judge(self, execution, cwd)
        if self.purpose == "control-artifact":
            return judge_rust_artifact(self, execution, cwd)
        return judge_native(self, execution, cwd)


def check_endpoint(case, states):
    if case.init == "init":
        first = states[0]
        input_name, status_name = ("input", "decision") if case.suite == "web-fetch" else ("inp", "status")
        if first[input_name]["op"] != "init" or first[status_name] != "Ok" or first["prev"] != first["cur"]:
            raise ValueError("witness did not begin at the original initializer")
    if case.suite not in ("retrieval", "search-operator") or case.expect != "reachable":
        return
    state = states[-1]
    op, status = state["inp"]["op"], state["status"]
    goal = case.invariant
    if goal == "neverPublish":
        violated = op == "publish" and status == "Ok"
    elif goal == "neverReturn":
        violated = op == "search" and status == "Ok" and len(state["cur"]["shown"]) > 0
    elif goal == "neverBoth":
        violated = op == "publish" and status == "Ok" and len(state["cur"]["shown"]) == 3
    elif goal == "neverInterrupted" and case.suite == "retrieval":
        violated = op == "publish" and status == "Interrupted"
    else:
        expected_status = {"neverRevoked": "Denied", "neverBusy": "Busy", "neverDenied": "Denied",
                           "neverStale": "Stale", "neverSource": "Source", "neverInterrupted": "Interrupted"}
        violated = status == expected_status[goal]
    if not violated:
        raise ValueError("witness endpoint does not violate the named property")


def verdict(result, why):
    return dict(result=result, accepted=result == "passed", verdict=why, engine=None,
                seed=None, state_count=None, witness_depth=None, artifacts={})


def judge_native(case, execution, cwd):
    """Judge the separated, closed logs and record the raw status independently."""
    if execution["launch_error"] or execution["cleanup"] != "complete" or execution.get("cancelled"):
        return verdict("failed", "launch, cleanup or cancellation failure")
    try:
        stdout = Path(execution["stdout"]).read_text()
        stderr = Path(execution["stderr"]).read_text()
    except (OSError, UnicodeError) as error:
        return verdict("failed", f"cannot read complete native logs: {error}")
    if not stdout.endswith("\n") and stdout:
        return verdict("failed", "truncated stdout")
    lines = stdout.splitlines()
    result_lines = [line for line in lines if re.match(r"^\s*(holds|violated)\b", line)]
    if re.search(r"(?m)^\s*(holds|violated)\b", stderr):
        return verdict("failed", "result on stderr")
    # Definedness and runtime failures cannot establish an expected verdict,
    # even if a partial search printed a familiar result.
    if re.search(r"(?im)^\s*(?:error[: ]|panic[: ]|fatal[: ]|traceback\b)|"
                 r"\bundefined (?:value|operator|expression)|partial operator.{0,90}(?:fail|undefined)|"
                 r"segmentation fault|command not found|not installed", stderr):
        return verdict("failed", "native engine reported a failure")
    if execution["timeout"]:
        return verdict("failed" if result_lines else "no verdict", "native timeout")
    code = execution["exit"]
    if code == -9 and not result_lines:
        return verdict("killed", "native process killed")
    if code == 3 and not result_lines and re.search(r"\b(?:veil|rust)\b", stderr, re.I):
        return verdict("no verdict", "native engine returned no verdict")
    result = RESULT.fullmatch(lines[-1]) if lines and len(result_lines) == 1 else None
    if result is None or (code not in (0, 1)):
        return verdict("failed", "missing matching final native result")
    polarity, invariant, engine, count, result_seed = result.groups()
    if (invariant != case.invariant or (polarity == "holds" and (engine != "veil" or not count))
            or (engine == "veil" and (not count or result_seed is not None))):
        return verdict("failed", "wrong native property, engine or count")
    diagnostics = [line for line in stderr.splitlines() if re.search(r"\b(?:veil|rust)\b", line, re.I)]
    if not diagnostics or not any(re.search(rf"\b{engine}\b", line, re.I) for line in diagnostics):
        return verdict("failed", "missing matching engine diagnostic")
    if engine == "rust" and any(re.search(r"\bveil\b", line, re.I) for line in diagnostics):
        return verdict("failed", "Veil ran alongside a Rust witness")
    prefix = "\n".join(lines[:-1])
    if re.search(r"(?im)^\s*(?:error[: ]|panic[: ]|fatal[: ]|traceback\b)|"
                 r"segmentation fault|partial operator.{0,90}(?:fail|undefined)", prefix):
        return verdict("failed", "native stdout reported a failure")
    if case.expect == "safe" and any(re.search(r"\brust\b", line, re.I) for line in diagnostics):
        return verdict("failed", "Rust diagnostic in an automatic Veil verification")
    seeds = re.findall(r"\bseed\s*[:=]?\s*([0-9]+)\b", prefix + "\n" + stderr, re.I)
    if result_seed:
        seeds.append(result_seed)
    if engine == "rust" and (not seeds or set(seeds) != {str(SEED)}):
        return verdict("failed", "missing or mismatched Rust seed")
    expected = "holds" if case.expect == "safe" else "violated"
    if (polarity == expected) != (code == 0):
        return verdict("failed", "native status disagrees with result")

    depth = None
    artifacts = {}
    status = "passed" if code == 0 else "failed"
    try:
        if polarity == "violated":
            states = witness(prefix, case.depth, case.variables, allow_projection=bool(case.artifact))
            depth = len(states) - 1
            if case.artifact and code == 0:
                if depth != 1:
                    raise ValueError("control endpoint must be one transition from the initial frame")
                if any(set(case.variables) - state.keys() for state in states):
                    status = "artifact needed"
                else:
                    target = cwd / case.artifact.name
                    project_control(states, case.variables, target)
                    artifacts[target.name] = str(target)
            else:
                check_endpoint(case, states)
        elif STATE.search(prefix):
            raise ValueError("unexpected states alongside holds")
    except (ValueError, KeyError, TypeError, OSError) as error:
        return verdict("failed", str(error))

    out = verdict(status, f"{polarity} {invariant}")
    return dict(out, engine=engine, seed=SEED if engine == "rust" else None,
                state_count=int(count) if count else None, witness_depth=depth, artifacts=artifacts)


def judge_rust_artifact(case, execution, cwd):
    from local_quint import ANSI, COUNTEREXAMPLE, FAILED_NAME, VIOLATION

    if (execution["exit"] != 1 or execution["timeout"] or execution["launch_error"]
            or execution["cleanup"] != "complete" or execution.get("cancelled")):
        return verdict("failed", "Rust artifact did not exit with a genuine violation")
    try:
        stdout = ANSI.sub("", Path(execution["stdout"]).read_text()).splitlines()
        stderr = ANSI.sub("", Path(execution["stderr"]).read_text()).splitlines()
        results = [line for line in stdout if line.startswith(("[ok]", "[violation]"))]
        names = [match[1] for line in stdout if (match := FAILED_NAME.fullmatch(line))]
        errors = [line.strip() for line in (*stdout, *stderr) if line.lstrip().startswith("error")]
        if (len(results) != 1 or not VIOLATION.fullmatch(results[0]) or names != [case.invariant]
                or errors != [COUNTEREXAMPLE] or not STATE.search("\n".join(stdout))):
            raise ValueError("Rust artifact is missing the named violating verdict")
        raw = cwd / "induction-control.raw.itf.json"
        trace = json_unique(raw.read_text())
        if (set(trace["vars"]) != {*case.variables, "bounded_used"}
                or len(trace["vars"]) != len(case.variables) + 1):
            raise ValueError("Rust artifact used the wrong variable schema")
        states = trace["states"]
        if len(states) != 2 or any(integer(state["bounded_used"]) != i for i, state in enumerate(states)):
            raise ValueError("Rust artifact must contain two consecutive bounded states")
        target = cwd / case.artifact.name
        project_control(states, case.variables, target)
    except (OSError, ValueError, KeyError, TypeError) as error:
        return verdict("failed", str(error))
    return dict(verdict("passed", "Rust emitted the named induction control witness"),
                engine="rust", seed=SEED, witness_depth=1,
                artifacts={target.name: str(target), raw.name: str(raw)})


def supervise(argv, cwd, stdout, stderr, seconds, env=None):
    # Use the existing owned-group cleanup and signal guard.
    import local_quint as legacy

    started = time.monotonic()
    process = None
    code = None
    launch_error = None
    timed_out = False
    cleanup = "complete"
    cancelled = None
    main = threading.current_thread() is threading.main_thread()
    guard = main and not legacy._HELD.is_set()
    if guard:
        legacy._HELD.set()
    try:
        with Path(stdout).open("xb") as out, Path(stderr).open("xb") as err:
            if not legacy._STOPPED:
                try:
                    process = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                               stdout=out, stderr=err, start_new_session=True, shell=False)
                except OSError as error:
                    launch_error = str(error)
            if process is not None:
                deadline = time.monotonic() + seconds
                try:
                    while not legacy._STOPPED:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            timed_out = process.poll() is None
                            break
                        try:
                            process.wait(timeout=min(legacy.POLL, remaining))
                            break
                        except subprocess.TimeoutExpired:
                            continue
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    cleanup = f"process supervision failed: {error}"
                finally:
                    try:
                        gone = legacy._wait_group(process, legacy.POLL)
                    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                        cleanup = f"process group inspection failed: {error}"
                        gone = False
                    if not gone:
                        try:
                            legacy._end_group(process)
                        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                            cleanup = f"process group cleanup failed: {error}"
                    code = process.poll()
            cancelled = legacy._STOPPED[0] if legacy._STOPPED else None
    except OSError as error:
        cleanup = f"log open or close failed: {error}"
    finally:
        if guard:
            legacy._HELD.clear()
    return dict(exit=code, signal=-code if code is not None and code < 0 else None,
                timeout=timed_out, cancelled=cancelled, launch_error=launch_error,
                cleanup=cleanup, pgid=process.pid if process else None, started=started,
                ended=time.monotonic(), stdout=str(stdout), stderr=str(stderr))


@contextmanager
def pair_reservations(checks, *, seconds=NATIVE_SECONDS):
    """Reserve both global slots without entering from an inherited task slot."""
    if os.environ.get("NOKO_CHECK_IN_SLOT"):
        raise ValueError("overlap requires both slots outside a single-slot task")
    with ExitStack() as slots:
        with checks.pool.Control() as control:
            deadline = threading.Timer(seconds, control.stopping.set)
            deadline.start()
            try:
                lock = slots.enter_context((checks.slot_directory().resolve() / "overlap.lock").open("a"))
                checks.wait_for_lock(control, lock.fileno())
                first = slots.enter_context(checks.take_slot(control))
                second = slots.enter_context(checks.take_slot(control))
                # Same shared reservation as heavy_lock(), with bounded,
                # cancellable acquisition alongside the two slot waits.
                heavy = slots.enter_context((checks.slot_directory() / "heavy.lock").open("a"))
                while not control.stopping.is_set():
                    try:
                        fcntl.flock(heavy, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        control.stopping.wait(0.2)
                else:
                    raise checks.pool.Stopped()
            except checks.pool.Stopped:
                if control.received:
                    raise SystemExit(128 + control.received[0])
                raise
            finally:
                deadline.cancel()
                deadline.join()
        yield first, second


def fallback_case(case, **changes):
    return replace(case, purpose="fallback", preflight=(), reservation=None, **changes)
