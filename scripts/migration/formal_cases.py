"""Supervised bounded cases in the shared formal evidence store."""

from contextlib import ExitStack, contextmanager, nullcontext
from dataclasses import replace
import fcntl
import os
from pathlib import Path
import re
import shutil
import tempfile
import threading
import time

import formal_evidence as store
import formal_toolhash as toolhash
import local_quint

LIMIT = 180
LOGS = ("stdout", "stderr", "combined")
ACTIVE_RESERVATIONS = set()
RESERVATION_LOCK = threading.Lock()


def hash_name(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value)


def private_paths(work_root, evidence):
    run = os.environ.get("RAVEN_RUN_DIR")
    work = Path(work_root).resolve(strict=True)
    output = Path(evidence).resolve(strict=True)
    if not run or not Path(run).is_absolute() or not work.is_relative_to(Path(run).resolve()):
        raise ValueError("formal case requires work inside private RAVEN_RUN_DIR")
    if not work.is_dir() or not output.is_dir():
        raise ValueError("formal case requires existing work and evidence directories")
    return work, output


def quint_argv(case, argv):
    normalized = case.normalized_argv(argv)
    if case.purpose == "fallback":
        for original in case.staged.originals:
            if normalized[2] == str(original):
                normalized[2] = "<original>/" + original.name
                break
    return normalized


def inputs(formal, case):
    logical = case.inputs()
    raven, owner = formal.selected_raven()
    executable = Path(case.argv[0])
    raw = case.purpose in {"fallback", "control-artifact"}
    actual = formal.tool_input("quint") if raw else formal.file_input(raven)
    if (not executable.is_absolute() or actual is None
            or executable.resolve(strict=True) != (formal.ROOT / actual["resolved"]).resolve(strict=True)):
        raise ValueError("formal case executable differs from the selected tool")
    if any(Path(argv[0]).resolve(strict=True) != raven.resolve(strict=True) for argv in case.preflight):
        raise ValueError("preflight executable differs from the selected Raven")
    if case.preflight:
        expected = [("veil", "install", "--check"), ("quint", "check", str(case.staged.source)),
                    ("quint", "check", str(case.staged.harness))]
        if raw or [tuple(argv[1:]) for argv in case.preflight] != expected:
            raise ValueError("preflight must check readiness and both staged sources in order")
    if not raw and (case.endpoint or case.prepare_env):
        raise ValueError("native searches require an endpoint-free launch")
    argv = quint_argv(case, case.argv)
    logical["argv"] = argv
    logical["variables"] = list(case.variables)
    expected_sources = set(case.staged.files)
    if (set(case.staged.root.rglob("*.qnt")) != expected_sources
            or any(path.resolve() != path for path in expected_sources)):
        raise ValueError("staged Quint source membership changed")
    spec = case.staged.source if case.purpose == "fallback" else case.staged.harness
    # A direct Java fallback starts with "verify". Prefixing "quint" would
    # classify it as a Raven Veil search. Keep the Rust artifact fingerprint.
    action = ["quint", *argv[1:]] if case.purpose == "control-artifact" else argv[1:]
    _, common = formal.fingerprint(action, spec, case.seconds, raven, formal.selected_revision(owner),
                                   stream="separate", actual=actual, bounded_veil=not raw)
    # The staged closure is already recorded by logical filename and bytes.
    # Keep installed distribution inputs from fingerprint, without capture paths.
    common["files"] = {
        name: record for name, record in common["files"].items()
        if not (formal.ROOT / name).is_relative_to(case.staged.root)
    }
    common["cwd"] = "<private-attempt>"
    common["drivers"] = formal.drivers(Path(__file__))
    common["env"].pop("QUINT_HOME", None)
    if not raw:
        common["tools"]["veil"] = formal.tool_input("veil")
    if case.purpose == "fallback":
        common["fallbackEnvironment"] = {
            "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
            "JAVA_TOOL_OPTIONS": "-Duser.language=en -Duser.country=US",
        }
    return dict(version=1, case=logical, execution=common)


def history_key(case, record):
    logical = record["case"]
    identity = {field: logical[field] for field in
                ("files", "original", "init", "action", "depth", "invariant", "expect", "seconds")}
    # Different display labels, tools, wrapper versions and fresh requests do
    # not authorize the same search after a timeout. Overlap has its own purpose.
    identity.update(version=1, argv=logical["argv"][1:], purpose=case.purpose)
    if case.purpose == "fallback":
        identity.update(authorization=logical["native_attempt"], reason=logical["reason"])
    return store.key(identity)


class Deadline:
    """The slot library's stopping event also observes the suite signal guard."""

    def __init__(self, *, cancel=True):
        self.cancel = cancel
        self.stopping = self
        self.until = time.monotonic() + LIMIT

    def is_set(self):
        return (self.cancel and bool(local_quint._STOPPED)) or time.monotonic() >= self.until

    def wait(self, seconds):
        time.sleep(max(0, min(seconds, self.until - time.monotonic())))
        return self.is_set()


@contextmanager
def lock(path, deadline, *, exclusive=True):
    flags = os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags, 0o600), "a") as handle:
        if not store.regular(path) or not os.path.samestat(os.fstat(handle.fileno()), path.lstat()):
            raise ValueError(f"invalid formal lock: {path}")
        mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        while not deadline.is_set():
            try:
                fcntl.flock(handle, mode | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                deadline.wait(0.2)
        else:
            raise ValueError(f"formal lock wait stopped: {path}")
        yield


@contextmanager
def budget(formal, case, deadline, alone):
    checks = formal.checks
    inherited = os.environ.get("NOKO_CHECK_IN_SLOT") == "1"
    if case.reservation is not None:
        if inherited or alone or not case.purpose.startswith("overlap-") or case.reservation.closed:
            raise ValueError("reserved search requires an independent live overlap slot")
        # The overlap supervisor owns the slot and shared heavy lock.
        handle = case.reservation
        matches = [path for number in range(checks.SLOTS)
                   if (path := checks.slot_directory() / f"{number}.lock").is_file()
                   and os.path.samestat(os.fstat(handle.fileno()), path.stat())]
        if len(matches) != 1:
            raise ValueError("overlap reservation is not a coordinator slot")
        slot = matches[0].resolve()
        with RESERVATION_LOCK:
            if slot in ACTIVE_RESERVATIONS:
                raise ValueError("overlap reservation is already in use")
            ACTIVE_RESERVATIONS.add(slot)
        try:
            yield
        finally:
            with RESERVATION_LOCK:
                ACTIVE_RESERVATIONS.remove(slot)
        return
    if case.purpose.startswith("overlap-") or (alone and inherited):
        raise ValueError("formal case requires an independently owned slot")
    with ExitStack() as resources:
        if inherited:
            run = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
            resources.enter_context(lock(run / "formal-case-slot.lock", deadline))
        else:
            try:
                resources.enter_context(checks.take_slot(deadline))
            except checks.pool.Stopped as error:
                raise ValueError("formal slot wait stopped") from error
        resources.enter_context(lock(checks.slot_directory() / "heavy.lock", deadline, exclusive=alone))
        yield


def copy(source, target, expected=None):
    entry = store.describe(source)
    if expected is not None and entry != expected:
        raise ValueError(f"formal evidence changed: {source}")
    with source.open("rb") as data, target.open("xb") as out:
        try:
            shutil.copyfileobj(data, out)
            out.flush()
            os.fsync(out.fileno())
            if store.digest(target) != entry["sha256"]:
                raise ValueError(f"formal copy differs: {target}")
        except BaseException:
            target.unlink()
            raise
    return store.describe(target)


def closed_logs(scratch, durable, row, error=None):
    entries = {}
    for name in LOGS[:2]:
        src = scratch / (name + ".log")
        if src.exists() or src.is_symlink():
            entries[name] = copy(src, durable / src.name)
        row[name] = entries.get(name, {}).get("path")
    combined = durable / "output.log"
    with combined.open("xb") as stream:
        for name in LOGS[:2]:
            if name in entries:
                with Path(entries[name]["path"]).open("rb") as source:
                    shutil.copyfileobj(source, stream)
                if name == "stdout" and "stderr" in entries:
                    stream.write(b"\n")
        if error:
            stream.write(("\nformal case: " + str(error) + "\n").encode())
        stream.flush()
        os.fsync(stream.fileno())
    entries["combined"] = store.describe(combined)
    row.update(streams=entries, logPath=str(combined), logHash=entries["combined"]["sha256"],
               logComplete=error is None and len(entries) == len(LOGS)
               and row["cleanup"] == "complete" and type(row["exit"]) is int)
    return row


def raw_row(argv, cwd, seconds):
    return dict(argv=argv, cwd=str(cwd) if cwd else None, seconds=seconds, exit=None, signal=None,
                timeout=False, launch_error=None, cancelled=None, cleanup="not started",
                pgid=None, started=None, ended=None, stdout=None, stderr=None)


def run_phase(case, argv, cwd, durable, seconds, env):
    row = raw_row(argv, cwd, seconds)
    error = None
    try:
        if local_quint._STOPPED:
            row["cancelled"] = local_quint._STOPPED[0]
            raise ValueError("formal case cancelled before launch")
        raw = case.runner(argv, cwd, cwd / "stdout.log", cwd / "stderr.log", seconds, env)
        for name in ("exit", "signal", "timeout", "launch_error", "cancelled", "cleanup", "pgid", "started", "ended"):
            row[name] = raw[name]
        if (raw["stdout"], raw["stderr"]) != (str(cwd / "stdout.log"), str(cwd / "stderr.log")):
            raise ValueError("runner reported unexpected log locations")
        if row["exit"] is not None:
            if type(row["exit"]) is not int or row["signal"] != (-row["exit"] if row["exit"] < 0 else None):
                raise ValueError("runner reported an inconsistent exit and signal")
    except (OSError, RuntimeError, ValueError, KeyError, TypeError) as failure:
        error = failure
        row["launch_error"] = str(failure)
        row["cleanup"] = "supervision failed"
    try:
        return closed_logs(cwd, durable, row, error)
    except (OSError, ValueError) as failure:
        row["cleanup"] = f"failed to preserve process logs: {failure}"
        # Preserve the raw process status and any stream already closed even
        # if the combined transcript cannot be published.
        entries = {}
        for name in LOGS[:2]:
            path = durable / (name + ".log")
            if path.is_file() and store.regular(path):
                entries[name] = store.describe(path)
                row[name] = str(path)
        return dict(row, streams=entries, logPath=None, logHash=None, logComplete=False)


def failure(why):
    return dict(result="failed", accepted=False, verdict=str(why), engine=None, seed=None,
                state_count=None, witness_depth=None, artifacts={})


def good_process(row):
    return row["logComplete"] and not row["launch_error"] and not row["cancelled"]


def descriptors_intact(entries, directory):
    return all(store.intact(entry, directory) for entry in entries.values())


def complete_logs(row, directory):
    streams = row["streams"]
    return (row["logComplete"] and set(streams) == set(LOGS)
            and descriptors_intact(streams, directory)
            and row["logPath"] == streams["combined"]["path"]
            and row["logHash"] == streams["combined"]["sha256"]
            and all(row[name] == streams[name]["path"] for name in LOGS[:2])
            and all(complete_logs(phase, directory / f"preflight-{number}")
                    for number, phase in enumerate(row.get("preflight", ()), 1)))


def safe_name(name):
    return isinstance(name, str) and Path(name).name == name and name not in {"", ".", ".."}


def copy_apalache(path, destination):
    """Keep actual Java products for later legacy rejudgement."""
    if not path.exists() and not path.is_symlink():
        return {}
    if path.is_symlink() or not path.is_dir():
        raise ValueError("invalid Apalache output directory")
    destination.mkdir()
    entries = {}
    for item in sorted(path.rglob("*")):
        target = destination / item.relative_to(path)
        if not item.is_symlink() and item.is_dir():
            target.mkdir()
        else:
            entries[str(item.relative_to(path))] = copy(item, target)
    return entries


def allowed_products(case):
    if not case.artifact:
        return set()
    names = {case.artifact.name}
    if case.purpose == "control-artifact":
        names.add("induction-control.raw.itf.json")
    return names


def save_products(case, products, cwd, durable):
    if set(products) != allowed_products(case):
        raise ValueError("incorrect formal artifact inventory")
    if not products:
        return {}
    directory = durable / "products"
    directory.mkdir()
    entries = {}
    for name, source in products.items():
        if not safe_name(name) or Path(source) != cwd / name or (cwd / name).resolve() != cwd / name:
            raise ValueError("formal artifact escaped the attempt directory")
        entries[name] = copy(Path(source), directory / name)
    return entries


def restore(case, products):
    if case.artifact:
        entry = products[case.artifact.name]
        copy(Path(entry["path"]), case.artifact, entry)


def verdict(case, raw, cwd):
    if not good_process(raw):
        return failure(raw["launch_error"] or "incomplete formal process or logs")
    judged = case.judge(raw, cwd)
    # Cancellation-induced kills and a kill during timeout cleanup never
    # reserve the isolated system-kill retry.
    if raw["exit"] == -9 and not raw["timeout"] and judged["result"] == "failed":
        if case.purpose == "control-artifact":
            return dict(failure("Rust artifact process killed"), result="killed")
    return judged


def check_preflight(row):
    if not good_process(row) or row["exit"] != 0 or row["timeout"]:
        raise ValueError("formal preflight failed")
    if tuple(row["argv"][1:]) == ("veil", "install", "--check"):
        text = Path(row["stdout"]).read_text() + "\n" + Path(row["stderr"]).read_text()
        if not re.search(r"^ready\b", text, re.M):
            raise ValueError("Raven Veil not ready")


def rejudge(case, row, directory, work):
    try:
        if not complete_logs(row, directory) or len(row["preflight"]) != len(case.preflight):
            return False
        for phase in row["preflight"]:
            check_preflight(phase)
        products = row["products"]
        if set(products) != allowed_products(case) and row["accepted"]:
            return False
        if not descriptors_intact(products, directory / "products"):
            return False
        with tempfile.TemporaryDirectory(prefix="case-rejudge.", dir=work) as scratch:
            cwd = Path(scratch)
            if case.purpose == "fallback":
                if not row["endpoint"]:
                    return False
                case = replace(case, endpoint=row["endpoint"])
                target = cwd / "_apalache-out"
                target.mkdir()
                for name, entry in row["apalache"].items():
                    rel = Path(name)
                    if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                        return False
                    dest = target / rel
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    src = directory / "_apalache-out" / rel
                    copy(src, dest, entry)
            for name, entry in products.items():
                if not safe_name(name) or entry["path"] != str(directory / "products" / name):
                    return False
                if case.purpose in {"fallback", "control-artifact"} and (
                        case.purpose == "fallback" or name == "induction-control.raw.itf.json"):
                    copy(Path(entry["path"]), cwd / name, entry)
            judged = verdict(case, row, cwd)
            return (all(row[name] == value for name, value in judged.items() if name != "artifacts")
                    and set(judged["artifacts"]) == set(products)
                    and all(Path(path) == cwd / name and store.digest(Path(path)) == products[name]["sha256"]
                            for name, path in judged["artifacts"].items())
                    and complete_logs(row, directory))
    except (KeyError, TypeError, OSError, ValueError, RuntimeError):
        return False


def receipt_path(root, directory, key):
    return root / "keys" / key / (directory.parent.name + "-" + directory.name + ".json")


def receipt(root, directory, row):
    key = row["key"]
    target = receipt_path(root, directory, key)
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    record = {"manifest": store.describe(directory / "result.json")}
    if target.exists():
        if store.read(target) != record:
            raise ValueError("immutable formal receipt changed")
    else:
        store.write(target, record)
    return {**record, "key": key, "receipt": str(target)}


def native_origin(root, index, history):
    ref = store.read_index(index)
    if ref is None:
        return None
    origin = store.origin(index, history)
    if origin is None:
        return None
    row, directory = origin
    key = row["key"]
    if (not hash_name(key) or not re.fullmatch(r"[0-9]{8}", directory.name)
            or index != receipt_path(root, directory, key)
            or ref != {"manifest": store.describe(directory / "result.json")}
            or store.key(row["inputs"]) != key):
        return None
    intent = store.read(directory / "intent.json")
    if any(row[name] != intent[name] for name in ("key", "retry", "endpoint")):
        return None
    return origin


def native_origin_case(formal, case, row, directory, *, parent=False):
    """Bind the old command without consulting its disposable staging directory."""
    from local_quint_native import SAMPLES, SEED

    case.staged.check()
    logical = row["inputs"]["case"]
    execution = row["inputs"]["execution"]
    raven, _ = formal.selected_raven()
    tool = formal.file_input(raven)
    source = case.staged.source.relative_to(case.staged.root)
    harness = source.with_name("bounded.qnt")
    if (not raven.is_absolute() or tool != execution["tools"]["raven"]
            or tool != execution["executable"] or source.as_posix() != case.logical_source
            or case.staged.root / harness != case.staged.harness
            or not {case.staged.source, case.staged.harness} <= case.staged.files.keys()
            or row["searchStarted"] is not True or row["endpoint"] is not None or logical["reason"] != ""
            or logical["native_attempt"] is not None or logical["installation"] is not None
            or any(type(seconds) is not int or seconds != LIMIT
                   for seconds in (logical["seconds"], execution["seconds"], row["seconds"]))):
        raise ValueError("inconsistent native origin identity")

    binary = str(raven)
    stage_harness = "<stage>/" + harness.as_posix()
    common = ["--main", "bounded", "--init", "bounded_init", "--step", "bounded_step"]
    if case.expect == "safe":
        request = [binary, "quint", "verify", stage_harness, *common, "--invariant", case.invariant]
    elif case.expect == "reachable":
        request = [binary, "quint", "refute", stage_harness, case.invariant, *common,
                   "--seed", str(SEED), "--sim-samples", str(SAMPLES), "--sim-steps", str(case.depth)]
    else:
        raise ValueError("unexpected native case expectation")
    if (logical["argv"] != request or execution["argv"] != request[1:]
            or logical["purpose"] != ("suite" if parent else case.purpose)
            or (not parent and case.normalized_argv(case.argv) != request)):
        raise ValueError("recorded native request differs from its case")

    argv = row["argv"]
    if (not isinstance(argv, list) or len(argv) != len(request)
            or any(not isinstance(arg, str) for arg in argv)):
        raise ValueError("missing or malformed native origin argv")
    old_harness = argv[3]
    suffix = "/" + harness.as_posix()
    old_root = old_harness.removesuffix(suffix)
    if (old_root == old_harness or not old_root or not Path(old_harness).is_absolute()
            or str(Path(old_harness)) != old_harness or os.path.normpath(old_harness) != old_harness
            or old_harness.startswith("//")):
        raise ValueError("invalid original native harness path")
    physical = request.copy()
    physical[3] = old_root + suffix
    if argv != physical:
        raise ValueError("recorded native argv differs from its request")

    preflight = logical["preflight"]
    expected = [[binary, "veil", "install", "--check"],
                [binary, "quint", "check", "<stage>/" + source.as_posix()],
                [binary, "quint", "check", stage_harness]]
    if (preflight not in ([], expected)
            or (not parent and preflight != [case.normalized_argv(phase) for phase in case.preflight])):
        raise ValueError("invalid original native preflight request")
    phases = [[binary, "veil", "install", "--check"],
              [binary, "quint", "check", old_root + "/" + source.as_posix()],
              [binary, "quint", "check", old_harness]] if preflight else []
    if ([phase["argv"] for phase in row["preflight"]] != phases
            or any(type(phase["seconds"]) is not int or phase["seconds"] != LIMIT
                   or phase["cleanup"] != "complete" or phase["signal"] is not None
                   or phase["timeout"] is not False or type(phase["exit"]) is not int
                   for phase in row["preflight"])):
        raise ValueError("recorded native preflight differs from its request")

    bound = replace(case, argv=tuple(physical), preflight=tuple(map(tuple, phases)),
                    purpose=logical["purpose"], endpoint=None, seconds=LIMIT, reason="",
                    parent_attempt=None, installation=None, prepare_env=None,
                    check_installation=None, reservation=None)
    if directory.parent.name != history_key(bound, row["inputs"]):
        raise ValueError("native origin does not belong to its recorded history")
    return bound


def reusable(formal, case, root, index, history, row, directory, record, work):
    if row["inputs"] != record:
        return False
    if case.purpose in {"fallback", "control-artifact"}:
        return store.origin(index, history) == (row, directory) and rejudge(case, row, directory, work)
    try:
        if native_origin(root, index, history) != (row, directory):
            return False
        bound = native_origin_case(formal, case, row, directory)
        return rejudge(bound, row, directory, work)
    except (KeyError, TypeError, OSError, ValueError, RuntimeError):
        return False


def prior_rows(folder):
    rows = []
    for directory in sorted(folder.iterdir()):
        if not re.fullmatch(r"[0-9]{8}", directory.name) or directory.resolve() != directory:
            raise ValueError(f"invalid case history entry: {directory}")
        intent = store.read(directory / "intent.json")
        if not hash_name(intent.get("key")):
            raise ValueError(f"invalid case history intent: {directory}")
        manifest = directory / "result.json"
        if not manifest.exists():
            raise ValueError(f"formal attempt interrupted with unknown outcome: {directory}")
        row = store.read(manifest)
        if (row["key"], row["retry"], row["endpoint"]) != (intent["key"], intent["retry"], intent["endpoint"]):
            raise ValueError(f"formal attempt differs from its durable intent: {directory}")
        rows.append((directory, row))
    return rows


def parent_row(root, case, record):
    parent = case.parent_attempt
    if (not isinstance(parent, dict) or not hash_name(parent.get("key"))
            or not hash_name(parent.get("logHash"))):
        raise ValueError("formal continuation requires a native attempt reference")
    matches = []
    for index in (root / "keys" / parent["key"]).glob("*.json"):
        ref = store.read_index(index)
        if not ref:
            continue
        manifest = Path(ref["manifest"]["path"])
        history = manifest.parent.parent
        if history.parent != root / "history" or not hash_name(history.name):
            continue
        origin = native_origin(root, index, history)
        if origin and (origin[0]["key"], origin[0]["logHash"]) == (parent["key"], parent["logHash"]):
            matches.append(origin)
    if len(matches) != 1:
        raise ValueError("missing or ambiguous native continuation receipt")
    row, directory = matches[0]
    prior = row["inputs"]["case"]
    current = record["case"]
    fields = ("source", "files", "original", "suite", "step", "init", "action",
              "depth", "invariant", "expect", "artifact", "variables", "implementation")
    if (prior["purpose"] != "suite" or any(prior[name] != current[name] for name in fields)
            or row["accepted"] or not row["searchStarted"] or not good_process(row)
            or not complete_logs(row, directory)):
        raise ValueError("native continuation does not match its complete originating case")
    for name in ("raven", "tools"):
        before, after = row["inputs"]["execution"][name], record["execution"][name]
        if name == "tools":
            before = {key: value for key, value in before.items() if key != "veil"}
            if row["inputs"]["execution"]["version"] == 2:
                # A compact fingerprint invalidates pass reuse, but an intact
                # legacy no-verdict or artifact-needed transcript can still
                # authorize its original continuation with the same tools.
                manifest = toolhash.read_manifest(root.parent, after["evaluator"])
                after = dict(after, evaluator={path: {"resolved": resolved, "sha256": sha}
                                               for path, (resolved, sha) in manifest["files"].items()})
        if before != after:
            raise ValueError("selected tools changed since the native attempt")
    return row, directory


def continuation(formal, root, case, record, work):
    if case.purpose not in {"fallback", "control-artifact"}:
        return
    row, directory = parent_row(root, case, record)
    native_case = native_origin_case(formal, case, row, directory, parent=True)
    if not rejudge(native_case, row, directory, work):
        raise ValueError("native continuation transcript failed rejudgement")
    if case.purpose == "control-artifact":
        if row["result"] != "artifact needed" or row["exit"] != 0 or row["timeout"]:
            raise ValueError("Rust artifact requires a decisive native violation with missing projection")
        return
    # The pinned exit-3 unknown-status report cannot distinguish exhaustion
    # from malformed status. Only a confirmed timeout can authorize dispatch.
    if (row["result"] != "no verdict" or row["timeout"] is not True
            or Path(row["stdout"]).read_bytes() != b""):
        raise ValueError("Java fallback requires a confirmed native search timeout")
    from local_quint_fallback import authorization, installation

    auth = Path(os.environ.get("NOKO_FALLBACK_AUTHORIZATION") or "")
    if not auth.is_absolute() or case.prepare_env is None:
        raise ValueError("Java fallback requires offline case-specific authorization")
    entry = store.read(auth).get(case.suite, {}).get(case.step, {})
    if authorization(case, row, entry) != (case.seconds, case.reason, case.parent_attempt):
        raise ValueError("Java authorization changed before dispatch")
    if installation(entry, os.environ)[2] != case.installation:
        raise ValueError("Java installation changed before dispatch")
    endpoint = re.fullmatch(r"127\.0\.0\.1:([0-9]+)", case.endpoint or "")
    if (not endpoint or not 0 < int(endpoint[1]) <= 65535
            or int(endpoint[1]) == local_quint.DEFAULT_APALACHE_PORT):
        raise ValueError("Java fallback requires its own loopback endpoint")
    source = case.staged.source if case.artifact else next(iter(case.staged.originals))
    expected = local_quint.build_argv(source, case.invariant, case.depth, int(endpoint[1]))[1:]
    if case.init == "anywhere":
        expected.extend(("--init", "anywhere"))
    if case.artifact:
        expected.extend(("--out-itf", str(case.artifact)))
    if list(case.argv[1:]) != expected:
        raise ValueError("Java command differs from the reviewed bounded fallback")


def run_attempt(formal, case, work, directory, record, key, alone):
    raw = raw_row(list(case.argv), None, case.seconds)
    preflight = []
    products, apalache = {}, {}
    search_started = False
    cwd = None
    try:
        cwd = Path(tempfile.mkdtemp(prefix=f"{case.step}-search.", dir=work))
        argv = list(case.command(cwd))
        raw = raw_row(argv, cwd, case.seconds)
        if case.artifact and (case.artifact.exists() or case.artifact.is_symlink()):
            raise ValueError("formal control artifact destination already exists")
        for number, command in enumerate(case.preflight, 1):
            phase = f"preflight-{number}"
            scratch, durable = cwd / phase, directory / phase
            scratch.mkdir()
            durable.mkdir()
            before = run_phase(case, list(command), scratch, durable, LIMIT, None)
            preflight.append(before)
            check_preflight(before)
        if local_quint._STOPPED:
            raise ValueError("formal case cancelled before search")
        if case.prepare_env:
            env = case.prepare_env(cwd)
        else:
            tmp = cwd / "tmp"
            tmp.mkdir()
            env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
        if inputs(formal, case) != record:
            raise ValueError("formal inputs changed before search")
        search_started = True
        raw = run_phase(case, argv, cwd, directory, case.seconds, env)
        if case.purpose == "fallback":
            apalache = copy_apalache(cwd / "_apalache-out", directory / "_apalache-out")
        judged = verdict(case, raw, cwd)
        if local_quint._STOPPED:
            raw["cancelled"] = local_quint._STOPPED[0]
            raise ValueError("formal case cancelled")
        if inputs(formal, case) != record:
            raise ValueError("formal inputs changed during execution")
        if judged["accepted"]:
            if case.purpose == "fallback" and not apalache:
                raise ValueError("missing durable Apalache products")
            products = save_products(case, judged["artifacts"], cwd, directory)
            restore(case, products)
    except (OSError, RuntimeError, ValueError, KeyError, TypeError) as error:
        judged = failure(error)
        if not search_started:
            raw["launch_error"] = str(error)
        if local_quint._STOPPED:
            raw["cancelled"] = local_quint._STOPPED[0]
        if "streams" not in raw:
            raw = closed_logs(directory, directory, raw, error)
    diagnostics = {}
    if cwd and not judged["accepted"]:
        for name in allowed_products(case):
            path = cwd / name
            if path.exists() or path.is_symlink():
                try:
                    diagnostics[name] = copy(path, directory / ("diagnostic-" + name))
                except (OSError, ValueError) as error:
                    diagnostics[name] = {"error": str(error)}
    judged["artifacts"] = {name: entry["path"] for name, entry in products.items()}
    return dict(raw | judged, diagnostics=diagnostics, key=key, inputs=record, retry=alone, endpoint=case.endpoint,
                preflight=preflight, products=products, apalache=apalache, searchStarted=search_started,
                reuse=False)


def blocked(rows, case):
    """Limits depend on historical execution, even after evidence is lost."""
    attempts = [(directory, row) for directory, row in rows if row["searchStarted"]]
    for directory, row in rows:
        if ((row["searchStarted"] and (row["timeout"] or row["result"] == "no verdict"
                                       or (case.purpose != "fallback" and row["exit"] == 3)))
                or row["retry"]):
            return directory, row
    if case.purpose == "fallback" and attempts:
        first, last = attempts[0][1], attempts[-1]
        if (len(attempts) >= 2 or first["result"] != "bind conflict"
                or case.endpoint == first["endpoint"]):
            return last
    return None


class Publication:
    def __init__(self, output, step, callback):
        self.output = output
        self.step = step
        self.callback = callback
        self.references = []

    def emit(self, row, reference):
        with lock(self.output / f"{self.step}.publication.lock", Deadline(cancel=False)):
            number = 1
            while True:
                prefix = f"{self.step}-attempt{number}"
                log = self.output / (prefix + ".log")
                sidecar = self.output / (prefix + ".ref.json")
                if not sidecar.exists():
                    break
                previous = store.read(sidecar)
                if previous["reference"] == reference:
                    if reference not in self.references:
                        self.references.append(reference)
                    return row
                number += 1
            combined = row["streams"].get("combined")
            if combined and store.intact(combined, Path(combined["path"]).parent):
                copy(Path(combined["path"]), log, combined)
            else:
                with log.open("x") as stream:
                    stream.write("Formal transcript missing or damaged. Consult the durable attempt receipt.\n")
            published = dict(row, attempt=number, publishedLog=str(log), attemptReference=reference)
            store.write(sidecar, {"reference": reference, "published": store.describe(log)})
            if reference not in self.references:
                self.references.append(reference)
            self.callback(published)
            return published


def historical(row, directory):
    if not complete_logs(row, directory):
        return row | failure("incomplete or damaged historical formal evidence") | {
            "reuse": False, "logComplete": False,
        }
    if row["accepted"]:
        return row | failure("historical pass is outside the current acceptance")
    return row


def result_for(formal, case, root, work, record, key, history, publication):
    alone = False
    while True:
        deadline = Deadline()
        with budget(formal, case, deadline, alone), lock(history.with_suffix(".lock"), deadline):
            if inputs(formal, case) != record:
                raise ValueError("formal inputs changed while waiting")
            history.mkdir(mode=0o700, exist_ok=True)
            store.sync_dir(history.parent)
            rows = prior_rows(history)
            matching = [(directory, row) for directory, row in rows if row["key"] == key]
            newest = matching[-1] if matching else None
            stopped = blocked(rows, case)
            continuation(formal, root, case, record, work)
            terminal = None
            if case.reservation is not None and rows:
                raise ValueError("overlap execution purpose has already been used for this case")
            fresh = formal.mandatory_fresh()
            if newest and ((newest[1]["accepted"] and not fresh)
                           or newest[1]["result"] == "artifact needed"):
                directory, row = newest
                index = receipt_path(root, directory, key)
                if reusable(formal, case, root, index, history, row, directory, record, work):
                    if local_quint._STOPPED:
                        raise ValueError("formal case cancelled during rejudgement")
                    if row["accepted"]:
                        restore(case, row["products"])
                    terminal = directory, dict(row, reuse=row["accepted"])
                elif row["result"] == "artifact needed":
                    terminal = directory, historical(row, directory) | failure(
                        "native artifact continuation requires intact origin evidence")
            if terminal is None and stopped:
                directory, row = stopped
                row = historical(row, directory)
                if row["key"] != key or row["accepted"] or (
                        case.purpose == "fallback" and row["result"] == "bind conflict"):
                    row = row | failure("formal search or endpoint retry remains exhausted")
                terminal = directory, row
            if terminal is None and case.purpose == "fallback":
                # With no terminal result, the only prior search allowed by
                # blocked() is the first bind conflict on a different port.
                first_bind = next(((directory, row) for directory, row in rows if row["searchStarted"]), None)
                if first_bind:
                    directory, row = first_bind
                    index = receipt_path(root, directory, row["key"])
                    if (row["inputs"] != record or store.origin(index, history) != (row, directory)
                            or not rejudge(case, row, directory, work)):
                        terminal = directory, historical(row, directory) | failure(
                            "endpoint retry requires intact bind conflict evidence for the same inputs")
            killed = next(((directory, row) for directory, row in reversed(rows)
                           if row["result"] == "killed"), None)
            requires_retry = bool(killed and not any(row["retry"] for _, row in rows))
            if terminal is None and killed and (
                    os.environ.get("NOKO_CHECK_IN_SLOT") == "1" or case.reservation is not None):
                directory, row = killed
                terminal = directory, historical(row, directory)
            if terminal is None and requires_retry != alone:
                alone = requires_retry
                continue
            # Historical attempts precede the terminal attempt in the sink.
            # A continuation in the same evidence directory already exposed its first bind.
            if terminal:
                terminal_directory, terminal_row = terminal
            exposed = [(directory, row) for directory, row in rows
                       if terminal is None or directory != terminal_directory]
            for directory, row in exposed:
                publication.emit(historical(row, directory), receipt(root, directory, row))
            if terminal:
                original = store.read(terminal_directory / "result.json")
                return publication.emit(terminal_row, receipt(root, terminal_directory, original))
            directory = history / f"{len(rows) + 1:08d}"
            directory.mkdir(mode=0o700)
            store.sync_dir(history)
            store.write(directory / "intent.json", dict(key=key, retry=alone, endpoint=case.endpoint,
                                                        recordedAt=time.time()))
            row = run_attempt(formal, case, work, directory, record, key, alone)
            store.write(directory / "result.json", row)
            published = publication.emit(row, receipt(root, directory, row))
            if (row["result"] != "killed" or alone or case.reservation is not None
                    or os.environ.get("NOKO_CHECK_IN_SLOT") == "1"):
                return published
        # Drop both the operation lock and shared heavy reservation first.
        alone = True


def execute_case(formal, case, *, work_root, evidence, on_attempt):
    if not re.fullmatch(r"[\w-]+", case.step):
        raise ValueError("invalid formal case step label")
    work, output = private_paths(work_root, evidence)
    root = formal.store_path() / "cases"
    (root / "history").mkdir(mode=0o700, parents=True, exist_ok=True)
    publisher = Publication(output, case.step, on_attempt)
    record, key = None, None
    guard = threading.current_thread() is threading.main_thread() and not local_quint._HELD.is_set()
    with local_quint.stop_on_signal(), (local_quint._defer_signal_exit() if guard else nullcontext()):
        try:
            if case.artifact and (case.artifact.parent != output or not case.artifact.name.endswith(".itf.json")):
                raise ValueError("formal artifact must be an ITF file in the evidence directory")
            record = inputs(formal, case)
            key = store.key(record)
            history = root / "history" / history_key(case, record)
            row = result_for(formal, case, root, work, record, key, history, publisher)
        except (OSError, RuntimeError, ValueError, KeyError, TypeError) as error:
            directory = Path(tempfile.mkdtemp(prefix="setup.", dir=root))
            raw = raw_row(list(case.argv), None, case.seconds)
            raw["launch_error"] = str(error)
            raw["cancelled"] = local_quint._STOPPED[0] if local_quint._STOPPED else None
            raw = closed_logs(directory, directory, raw, error)
            row = dict(raw, **failure(error), key=key, inputs=record, retry=False,
                       endpoint=case.endpoint, preflight=[], products={}, apalache={}, searchStarted=False, reuse=False)
            manifest = directory / "result.json"
            store.write(manifest, row)
            row = publisher.emit(row, {"key": key, "manifest": store.describe(manifest)})
    return row, publisher.references
