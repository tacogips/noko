"""Read-only acceptance of the individual formal.py store contract.

run(argv, *, outputs=None, reason=None) takes the exact formal.py argument
tail from the checkout root. If supplied, outputs is the empty directory
already named by --out-itf. reason adds wrapper metadata. The result is a
JSON-safe receipt; a rejected invocation raises ValueError with its log path.

revalidate(receipt) returns None if the inputs and immutable evidence still
match. Consumers must pin the full receipt in their own acceptance manifest.
Invocation journals live under direct-receipts in the configured formal store.
"""

import argparse
from contextlib import ExitStack, contextmanager, nullcontext
from dataclasses import dataclass
import fcntl
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from types import FunctionType, SimpleNamespace
import uuid

import formal
import formal_evidence as evidence
import formal_transcripts as transcripts


PINS = {
    "formal.py": "d079d6929af0cb878fb16436017d59003aa992e69f6d3949cfa83e980bc975cd",
    "formal_evidence.py": "4c0cb948242ae2e3409add6e5ea904b633ffa84252f92bd0fc50fee8d3aaaed2",
    "formal_toolhash.py": "34806574147625e533bb623e858cf7f5ab4579271ff21869547b6d08c7fba074",
    "formal_transcripts.py": "d32a799f3342c0b6299eddc459df8eac2c6d20337c09530ef2c046a81b01c40d",
}
KILL_DRIVERS = (
    PINS,
    dict(PINS, **{
        "formal_transcripts.py": "7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49",
    }),
    dict(PINS, **{
        "formal.py": "cec84cad4e71b1d42fae3dc265cf670af9e7bb36131783c7455d8d610a3745d0",
        "formal_transcripts.py": "7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49",
    }),
    {
        "formal.py": "2e1d00eb5ab76a5a92fa828e01d04b06a5beb582700bbc664d7e36f19d7ccda7",
        "formal_evidence.py": PINS["formal_evidence.py"],
        "formal_toolhash.py": PINS["formal_toolhash.py"],
    },
)
KILLS = (-9, 137)
TOKEN = re.compile(r"(?:^|\n)formal-origin:[0-9a-f]{32}\Z")
RECORD_ERRORS = (OSError, TypeError, KeyError, ValueError, IndexError, AttributeError, RecursionError)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def same(left, right):
    # JSON identities distinguish booleans and numbers, unlike dict equality.
    return evidence.key(left) == evidence.key(right)


def private_directory(path, *, create=False):
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and path.resolve() == path
            and info.st_uid == os.getuid() and not info.st_mode & 0o077,
            f"expected private evidence directory: {path}")


@dataclass
class Request:
    options: object
    command: list
    source: Path
    raven: Path
    owner: Path
    argv: list
    target: Path | None
    actual: dict
    generated: bool
    action: str | None
    arguments: dict | None
    search: str | None
    fresh: bool

    def attempt_argv(self, attempt):
        argv = self.argv.copy()
        if self.target is not None:
            argv[argv.index("--out-itf") + 1] = str(attempt / self.target.name)
        return argv

    def verdict(self, log):
        return self.search is None or formal.verdict(log, self.action, self.arguments["properties"])


class ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError(message)


def request(tail, outputs, reason):
    require(isinstance(tail, (list, tuple)) and all(isinstance(arg, str) and "\0" not in arg for arg in tail),
            "formal argv must be a sequence of strings")
    require(reason is None or isinstance(reason, str) and "\0" not in reason, "invalid formal reason")
    parser = ArgumentParser(add_help=False)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--reason", default="")
    parser.add_argument("--input", action="append", type=Path, default=[])
    parser.add_argument("--stdout", action="store_true")
    parser.add_argument("--reuse-only", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    opts = parser.parse_args(tail)
    require(opts.seconds >= 1 and (opts.seconds <= 180 or (reason or "").strip() or opts.reason.strip()),
            "use 1..180 seconds or document a longer search")
    cmd = opts.command
    require(cmd, "expected an individual formal command")
    raven, owner = formal.selected_raven()
    if cmd[0] == "bin/raven" and not raven.is_file():
        raven = formal.ROOT / "bin/raven"

    fresh = formal.mandatory_fresh()
    if Path(cmd[0]).name == "lean":
        spec, executable, generated = formal.eval_command(cmd, opts.input)
        require(executable is not None, "pinned Lean executable is unavailable")
        require(outputs is None, "Lean evaluation has no trace destination")
        return Request(opts, cmd, spec, raven, owner, [executable, *cmd[1:]], None,
                       formal.file_input(Path(executable)), generated, None, None, None, fresh)

    raw = cmd[0] == "quint"
    require(len(cmd) >= 3 and cmd[0] in ("raven", ".raven/raven", "bin/raven", "quint"),
            "expected an individual Raven or Rust Quint command")
    if raw:
        require(cmd[1] in ("run", "test") and formal.flag_values(cmd, "--backend") == ["rust"],
                "standalone Quint is for Rust simulation and named tests only")
        actual = formal.tool_input("quint")
        executable = shutil.which("quint")
        require(executable and actual == {"invocation": str(Path(executable).absolute()),
                                         **formal.file_input(Path(executable))},
                "fingerprinted Quint differs from the PATH executable")
    else:
        require(cmd[1:3] in (["lean", "prove"], ["quint", "check"], ["quint", "verify"], ["quint", "refute"]),
                "expected a replay-independent Raven action")
        actual = formal.file_input(raven)
    specs = [Path(arg) for arg in cmd if arg.endswith((".lean", ".qnt"))]
    require(len(specs) == 1, "provide one source file")
    spec = specs[0]
    action = cmd[2] if not raw and cmd[1:3] in (["quint", "verify"], ["quint", "refute"]) else None
    arguments = formal.search_arguments(action, cmd[4:]) if action else None
    search = formal.search_identity(spec, action, arguments, opts.seconds) if action else None
    argv = cmd.copy() if raw else [str(raven), *cmd[1:]]
    normalized = cmd.copy()
    target = None
    require(not any(arg.startswith(("--out=", "--out-itf=")) or arg == "--out" for arg in cmd),
            "unmanaged formal output")
    values = formal.flag_values(cmd, "--out-itf")
    require(len(values) <= 1, "ambiguous ITF output")
    if values:
        position = cmd.index("--out-itf") + 1
        operand = Path(cmd[position])
        parent = operand.parent.absolute()
        require(parent.is_dir() and parent.resolve() == parent and operand.name.endswith(".itf.json"),
                "expected a canonical ITF output directory and template")
        require(outputs is None or isinstance(outputs, Path) and outputs.absolute() == parent,
                "outputs must name the directory already specified by --out-itf")
        target = parent / operand.name
        normalized[position] = "{traces}/" + target.name
    else:
        require(outputs is None, "outputs requires a separate --out-itf operand")
    return Request(opts, normalized if raw else normalized[1:], spec, raven, owner, argv, target,
                   actual, False, action, arguments, search, fresh)


def bound(function, scope):
    local = FunctionType(function.__code__, scope, function.__name__, function.__defaults__)
    local.__kwdefaults__ = function.__kwdefaults__
    return local


def existing_seal(folder):
    try:
        private_directory(folder)
        secret = formal.toolhash.read_private(folder / "seal.key")
        if len(secret) == 32:
            return secret
    except (OSError, ValueError):
        pass
    return None


def fingerprint(req):
    require(formal.drivers() == PINS, "unreviewed formal store implementation")
    # Bind the pinned fingerprint and installed-tool scanner to a read-only
    # view. Sealed hints are optional and atomically replaced by formal.py.
    # The scanner still checks file membership and stat identity around hashing.
    toolhash = formal.toolhash
    tools = dict(vars(toolhash), evidence_folder=lambda store: store / "installed-tools-v1",
                 authentication_key=existing_seal,
                 receipt=lambda path, secret, slot: toolhash.receipt(path, secret, slot) if secret else None,
                 locked=lambda _: nullcontext(),
                 manifest=lambda _, row: {"format": toolhash.VERSION, "sha256": evidence.key(row)},
                 atomic=lambda *_: None)
    scope = dict(vars(formal), toolhash=SimpleNamespace(capture=bound(toolhash.capture, tools)))
    for name in ("installed_tree_input", "veil_inputs", "evaluator_inputs", "fingerprint"):
        scope[name] = bound(getattr(formal, name), scope)
    key, inputs = scope["fingerprint"](
        req.command, req.source, req.options.seconds, req.raven, formal.selected_revision(req.owner),
        req.options.input, stream="separate" if req.options.stdout else "merged",
        actual=req.actual, generated=req.generated)
    require(inputs["version"] == 3 and inputs["drivers"] == PINS and evidence.key(inputs) == key,
            "unreviewed formal input record")
    return key, inputs


def file_record(path):
    require(path.is_absolute() and path.parent.resolve() == path.parent,
            f"noncanonical evidence path: {path}")
    return evidence.describe(path)


def read_record(desc):
    path = Path(desc["path"])
    require(evidence.intact(desc, path.parent), f"changed evidence: {path}")
    row = evidence.read(path)
    require(isinstance(row, dict) and evidence.intact(desc, path.parent), f"invalid evidence: {path}")
    return row


def placement(req, inputs):
    argv = inputs["argv"]
    tool = inputs["tools"]["raven"]
    root = formal.ROOT
    if (inputs["cwd"] != "." or len(argv) != 3 or argv[:2] not in (["lean", "prove"], ["quint", "check"])
            or req.search is not None or req.options.input or req.target is not None or req.generated
            or not isinstance(tool, str) or not tool.startswith("sources:") or tool != inputs["executable"]
            or req.owner != root / "vendor/raven"
            or "NOKO_FORMAL_RAVEN" in os.environ or "RAVEN_OUTPUT_DIR" in os.environ
            or req.argv[1:3] != argv[:2] or req.argv[3:] not in ([argv[2]], [f"{root}/{argv[2]}"])):
        return None
    try:
        raven = req.raven
        if raven.resolve(strict=True) != raven or not raven.is_file():
            return None
        sha256 = evidence.digest(raven)
        bootstrap = evidence.read(root / "bin/.raven-bootstrap.json")
        if (bootstrap["checkout"] != str(root) or bootstrap["pin"] != inputs["raven"]
                or bootstrap["executable"] != sha256 or evidence.digest(root / "bin/raven") != sha256
                or formal.raven_identity(raven, inputs["raven"]) != tool):
            return None
        common = Path(formal.git(root, "rev-parse", "--path-format=absolute", "--git-common-dir"))
        if not common.is_absolute() or not common.is_dir():
            return None
        worktrees = formal.git(root, "worktree", "list", "--porcelain", "-z")
        for entry in worktrees.split("\0\0"):
            name, *flags = entry.split("\0")
            if name == f"worktree {root}" and not any(flag.partition(" ")[0] == "prunable" for flag in flags):
                return dict(root=str(root), common=str(common.resolve(strict=True)), worktree=str(root),
                            raven=dict(path=str(raven), sha256=sha256), operand=req.argv[3], bootstrap=bootstrap)
    except (*RECORD_ERRORS, subprocess.SubprocessError):
        return None
    return None


def manifest_at(path, folder):
    require(path.name == "result.json" and path.parent.parent == folder,
            f"attempt outside formal store: {path}")
    private_directory(path.parent)
    return file_record(path)


def attempt_row(desc, folder):
    path = Path(desc["path"])
    require(manifest_at(path, folder) == desc, f"changed attempt: {path}")
    row = read_record(desc)
    key = row["key"]
    require(key == evidence.key(row["inputs"]) and row["inputs"]["version"] == 3
            and path.parent.name.startswith(key[:12] + "."), f"invalid attempt key: {path}")
    return row, path.parent


def index_snapshot(folder, key):
    index = folder / (key + ".json")
    if not os.path.lexists(index):
        return None
    record = file_record(index)
    identity = formal.toolhash.identity(index.lstat())
    pointer = read_record(record)
    origin = evidence.origin(index, folder)
    require(set(pointer) == {"manifest"} and origin is not None, f"invalid formal index: {index}")
    manifest = pointer["manifest"]
    row, attempt = attempt_row(manifest, folder)
    require(origin == (row, attempt) and row["key"] == key and file_record(index) == record
            and formal.toolhash.identity(index.lstat()) == identity, f"formal index changed: {index}")
    return {"file": record, "identity": list(identity), "manifest": manifest}


@contextmanager
def operation_lock(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(fd, "rb") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and os.path.samestat(info, path.lstat()),
                f"invalid formal lock: {path}")
        yield
        require(os.path.samestat(info, path.lstat()), f"formal lock was replaced: {path}")


@contextmanager
def locked(folder, key, history):
    with ExitStack() as stack:
        if history is not None:
            stack.enter_context(operation_lock(history.with_suffix(".lock")))
        stack.enter_context(operation_lock(folder / (key + ".lock")))
        yield


def history_snapshot(path, folder):
    if path is None or not os.path.lexists(path):
        return None
    desc = file_record(path)
    row = read_record(desc)
    if row.get("state") != "running":
        require(same(formal.history_status(path), row) and evidence.intact(desc, path.parent),
                "search history changed during selection")
    log = Path(row.get("log", ""))
    manifest = None
    if log.name == "output.log" and log.parent.parent == folder:
        result = log.with_name("result.json")
        if os.path.lexists(result):
            manifest = manifest_at(result, folder)
    return {"file": desc, "row": row, "manifest": manifest}


def token_attempts(folder, key, reason):
    matches = []
    for manifest in sorted(folder.glob(key[:12] + ".*/result.json")):
        desc = manifest_at(manifest, folder)
        row = read_record(desc)
        if row.get("key") == key and row.get("reason") == reason:
            matches.append(desc)
    return matches


def streams(row, attempt, separate):
    names = {"stdout": "output.log"}
    if separate:
        names["stderr"] = "stderr.log"
    found = row["streams"]
    require(found == {name: file_record(attempt / file) for name, file in names.items()},
            "formal attempt stream set or bytes differ")
    return found


def outputs_at(req, row, attempt):
    target = req.target
    if target is None:
        require(row["products"] == [], "unexpected formal products")
        return []
    original = formal.trace_products(attempt, target, row["argv"])
    require(row["products"] == original and all(item["length"] > 0 for item in original),
            "immutable formal trace products differ")
    restored = [file_record(path) for path in sorted(target.parent.iterdir())]
    require(restored == [dict(item, path=str(target.parent / Path(item["path"]).name)) for item in original],
            "restored formal products differ")
    return restored


def passed(req, desc, folder, inputs, *, reviewed=False, expected_argv=None):
    row, attempt = attempt_row(desc, folder)
    if expected_argv is None:
        expected_argv = req.attempt_argv(attempt)
    require(same(row["inputs"], inputs) and row["argv"] == expected_argv
            and row["cleanup"] == "complete" and type(row["retry"]) is bool
            and type(row["processExit"]) is int and row["processExit"] == 0
            and type(row["exit"]) is int
            and (row["result"], row["exit"]) == (("unexpected verdict", 1) if reviewed else ("passed", 0)),
            "formal attempt did not receive the required verdict for these inputs")
    found = streams(row, attempt, req.options.stdout)
    require(req.verdict(Path(found["stdout"]["path"])), "original search verdict does not match")
    if inputs["distributions"] or "evaluator" in inputs["tools"]:
        private_directory(folder / "installed-tools-v1")
    for ref in inputs["distributions"].values():
        references = [ref] if "format" in ref else ref.values()
        for reference in references:
            formal.toolhash.read_manifest(folder, reference)
    if "evaluator" in inputs["tools"]:
        formal.toolhash.read_manifest(folder, inputs["tools"]["evaluator"])
    return row, outputs_at(req, row, attempt)


def matching_history(snapshot, row, desc):
    require(snapshot is not None and snapshot["manifest"] == desc, "missing matching search history")
    history = snapshot["row"]
    require(history["state"] == "complete" and type(history["exit"]) is int
            and type(history["retry"]) is bool and type(history.get("retryUsed", history["retry"])) is bool
            and history["exit"] == row["processExit"] and history["log"] == row["streams"]["stdout"]["path"]
            and all(same(history[name], row[name]) for name in ("streams", "started", "retry"))
            and (not row["retry"] or history.get("retryUsed", True)), "search history disagrees with attempt")
    return history


def killed(req, desc, folder):
    row, attempt = attempt_row(desc, folder)
    require(row["cleanup"] == "complete" and row["result"] == "killed"
            and type(row["exit"]) is int and type(row["processExit"]) is int
            and row["exit"] == row["processExit"] and row["exit"] in KILLS and row["retry"] is False
            and row["products"] == [], "missing initial system-kill attempt")
    recorded = row["inputs"]
    argv = row["argv"]
    require(argv[1:3] == ["quint", req.action] and recorded["argv"] == argv[1:]
            and recorded["seconds"] == req.options.seconds and recorded["cwd"] == str(formal.ROOT)
            and recorded["stream"] in ("merged", "separate")
            and recorded["drivers"] in KILL_DRIVERS,
            "killed attempt belongs to another search")
    spec = Path(argv[3])
    sources = {}
    formal.sources(spec, sources)
    require(all(recorded["files"].get(name) == value for name, value in sources.items())
            and formal.search_identity(spec, req.action, formal.search_arguments(req.action, argv[4:]),
                                       recorded["seconds"]) == req.search,
            "killed attempt has different search inputs")
    streams(row, attempt, recorded["stream"] == "separate")
    return row


def reviewed_record(req, current, desc, folder, history, row):
    recorded = matching_history(history, row, desc)
    # This is the read-only equivalent of the pinned review_combined
    # predicate. The actual CLI must already have published this exact review.
    require(req.argv[1:3] == ["quint", "verify"] and "--invariants" in req.argv
            and req.target is None and not req.options.stdout and recorded["exit"] == 0,
            "unsupported combined transcript review")
    log = Path(row["streams"]["stdout"]["path"])
    old_rows = re.findall(r"(?m)^(holds|violated) ([^:\s]+): [^\r\n]+$", log.read_text())
    require(sorted(old_rows) != sorted(("holds", name) for name in req.arguments["properties"]),
            "historical transcript was not rejected by the pinned old parser")
    review = dict(verdict="verified from combined transcript", source=desc,
                  inputs=current, key=evidence.key(current), streams=row["streams"])
    path = folder / ("review-" + evidence.key(review) + ".json")
    record = file_record(path)
    require(same(read_record(record), review), "combined review record differs")
    return record


def diagnostic(prefix, log):
    return (prefix + log + "\n").encode("utf-8", "surrogateescape")


def wrapper_call(tail, command_length, invocation_reason, env, directory):
    # Insert at the wrapper boundary, preserving the exact command tail.
    boundary = len(tail) - command_length
    argv = [sys.executable, "-B", str(Path(formal.__file__).resolve()),
            *tail[:boundary], "--reason", invocation_reason, *tail[boundary:]]
    with (directory / "stdout.log").open("xb", buffering=0) as stdout, (
            directory / "stderr.log").open("xb", buffering=0) as stderr:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                                env=env, cwd=formal.ROOT, check=False)
        os.fsync(stdout.fileno())
        os.fsync(stderr.fileno())
    return {"argv": argv, "exit": result.returncode, "reason": invocation_reason,
            "stdout": file_record(directory / "stdout.log"), "stderr": file_record(directory / "stderr.log")}


def retry_path(directory, desc):
    return directory / ("retry-" + desc["sha256"] + ".json")


def retry_proof(req, desc, row, folder, proof):
    first_desc = proof["first"]
    first = killed(req, first_desc, folder)
    require(first_desc != desc and first["finished"] <= row["started"], "invalid system-kill attempt order")
    prior = proof["prior"]
    if prior is not None:
        previous = matching_history(prior, first, first_desc)
        require(not previous.get("retryUsed", previous["retry"]), "isolated retry already consumed")
        before = proof["before"]
        invocation = proof["invocation"]
        require(Path(before["path"]).parent == wrapper_directory(invocation, folder)
                and same(read_record(before)["history"], prior)
                and TOKEN.search(invocation["reason"]) and row["reason"] == invocation["reason"],
                "resumed retry lacks its original pre-invocation history")
        check_forwarded(invocation, row, b"")
    else:
        token = TOKEN.search(row.get("reason") or "")
        require(token is not None and first.get("reason") == row["reason"]
                and first["key"] == row["key"], "retry lacks an independent prior attempt")
    return first


def check_forwarded(invocation, row, prefix):
    for channel in ("stdout", "stderr"):
        desc = invocation[channel]
        path = Path(desc["path"])
        require(path.name == channel + ".log" and evidence.intact(desc, path.parent),
                "wrapper log changed")
        stream = row["streams"].get(channel)
        head = prefix if channel == "stderr" else b""
        with path.open("rb") as forwarded:
            matches = forwarded.read(len(head)) == head
            if stream is not None:
                source = Path(stream["path"])
                require(evidence.intact(stream, source.parent), "formal stream changed")
                with source.open("rb") as original:
                    for block in iter(lambda: original.read(65536), b""):
                        if forwarded.read(len(block)) != block:
                            matches = False
                            break
                require(evidence.intact(stream, source.parent), "formal stream changed while forwarding")
            require(matches and not forwarded.read(1) and evidence.intact(desc, path.parent),
                    f"wrapper {channel} does not match its formal origin")
    require(type(invocation["exit"]) is int and invocation["exit"] == 0, "invalid wrapper exit")


def wrapper_directory(invocation, folder):
    directory = Path(invocation["stdout"]["path"]).parent
    require(directory.parent == folder / "direct-receipts" and directory.name.startswith("invocation.")
            and Path(invocation["stderr"]["path"]).parent == directory
            and same(read_record(file_record(directory / "invocation.json")), invocation),
            "missing original wrapper invocation record")
    return directory


def check_retry(req, row, desc, folder, proof):
    if row["retry"]:
        require(req.search is not None and proof is not None, "missing system-kill retry evidence")
        return retry_proof(req, desc, row, folder, proof)
    require(proof is None, "unexpected retry replay")
    return None


def recover_retry(req, row, desc, folder, directory):
    if not row["retry"]:
        return None
    archive = retry_path(directory, desc)
    if os.path.lexists(archive):
        return read_record(file_record(archive))
    reason = row.get("reason") or ""
    require(TOKEN.search(reason), "legacy retry lacks independently retained prior history")
    found = token_attempts(folder, row["key"], reason)
    require(len(found) == 2 and desc in found, "could not recover a unique original retry chain")
    return {"first": next(item for item in found if item != desc), "prior": None}


def private_record(path):
    private_directory(path.parent)
    require(path.lstat().st_uid == os.getuid(), f"expected owner-private evidence: {path}")
    return file_record(path)


def receipt_record(desc, directory):
    path = Path(desc["path"])
    require(path.name == "receipt.json" and path.parent.parent == directory
            and path.parent.name.startswith("invocation.") and same(private_record(path), desc),
            "invalid original receipt descriptor")
    return read_record(desc), path.parent


def witness_path(directory, manifest):
    return directory / ("portable-" + manifest["sha256"] + ".json")


def bootstrap_identity(bootstrap):
    odin = bootstrap["odin"]
    require(isinstance(odin, list) and len(odin) == 3
            and all(isinstance(part, str) and part for part in odin), "invalid bootstrap compiler")
    return dict({name: value for name, value in bootstrap.items() if name not in ("checkout", "executable")},
                odin=odin[1:])


def durable_index(snapshot, path):
    require(isinstance(snapshot, dict) and set(snapshot) == {"file", "identity", "manifest"},
            "invalid portable origin journal")
    file = snapshot["file"]
    identity = snapshot["identity"]
    require(isinstance(file, dict) and set(file) == {"path", "length", "sha256"}
            and file["path"] == str(path) and type(file["length"]) is int and file["length"] > 0
            and isinstance(file["sha256"], str) and re.fullmatch("[0-9a-f]{64}", file["sha256"])
            and isinstance(identity, list) and len(identity) == 6
            and all(type(value) is int for value in identity)
            and identity[3] == file["length"] and (identity[5] & ~0o7777) == stat.S_IFREG,
            "invalid portable origin journal")
    # Device, inode and ctime identify the index within an invocation. The
    # witness keeps comparing the bytes, manifest, size, mtime and mode across runs.
    return file, snapshot["manifest"], identity[3:]


def indexed_witness(path, manifest, row, folder, consumer, index=None):
    desc = private_record(path)
    witness = read_record(desc)
    require(set(witness) == {"version", "manifest", "receipt", "placement"}
            and same(witness["version"], 1) and same(witness["manifest"], manifest), "wrong portable witness")
    origin = witness["placement"]
    root = origin["root"]
    raven = origin["raven"]
    bootstrap = origin["bootstrap"]
    require(set(origin) == set(consumer) and origin["common"] == consumer["common"]
            and origin["worktree"] == root and bootstrap["checkout"] == root
            and set(raven) == {"path", "sha256"} and bootstrap["executable"] == raven["sha256"]
            and re.fullmatch("[0-9a-f]{64}", raven["sha256"])
            and same(bootstrap_identity(bootstrap), bootstrap_identity(consumer["bootstrap"])),
            "portable witness placement differs")
    for name in (root, raven["path"]):
        location = Path(name)
        require(location.is_absolute() and str(location) == name and ".." not in location.parts,
                "invalid portable witness path")
    action, verb, logical = row["inputs"]["argv"]
    operand = origin["operand"]
    require(operand in (logical, f"{root}/{logical}") and row["argv"] == [raven["path"], action, verb, operand],
            "portable witness argv differs")
    original, journal = receipt_record(witness["receipt"], path.parent)
    require(same(original["version"], 1) and original["mode"] == "executed"
            and same(original["manifest"], manifest)
            and original["requestedKey"] == original["originKey"] == row["key"]
            and same(original["inputs"], row["inputs"]) and same(original["originInputs"], row["inputs"])
            and same(original["streams"], row["streams"]) and original["products"] == []
            and original["retry"] is original["review"] is original["search"] is original["history"] is None
            and same(original["attempts"], [attempt_summary(manifest, row)]) and "portable" not in original
            and original["store"] == str(folder), "invalid portable origin receipt")
    invocation = original["invocation"]
    require(invocation["argv"][2] == f"{root}/scripts/migration/formal.py"
            and TOKEN.search(invocation["reason"]) and invocation["reason"] == row["reason"]
            and wrapper_directory(invocation, folder) == journal, "invalid portable origin invocation")
    before = read_record(file_record(journal / "before.json"))
    after = read_record(file_record(journal / "after.json"))
    snapshot = after["index"]
    index_path = folder / (row["key"] + ".json")
    durable = durable_index(snapshot, index_path)
    require(same(before, dict(inputs=row["inputs"], key=row["key"], prior=None, index=None, history=None))
            and same(snapshot["manifest"], manifest)
            and (index is None or same(durable, durable_index(index, index_path)))
            and same(after, dict(index=snapshot, history=None, prior=None, attempts=[manifest])),
            "invalid portable origin journal")
    check_forwarded(invocation, row, b"")
    return {"witness": desc, "consumer": consumer}


def own_request(key, argv, req, reason, place):
    boundary = len(argv) - len(req.argv)
    tail = [arg for arg in argv[:boundary] if arg != "--reuse-only"] + list(argv[boundary:])
    return dict(version=1, key=key, argv=tail, reason=reason, placement=place)


def find_own_receipt(directory, expected):
    prefix = "own-" + evidence.key(expected) + "-"
    for path in sorted(directory.glob(prefix + "*.json")):
        try:
            desc = private_record(path)
            pointer = read_record(desc)
            manifest = pointer["manifest"]
            require(set(pointer) == {"version", "request", "manifest", "receipt"}
                    and same(pointer["version"], 1) and same(pointer["request"], expected)
                    and path.name == prefix + manifest["sha256"] + ".json", "invalid fresh receipt pointer")
            receipt, journal = receipt_record(pointer["receipt"], directory)
            require(receipt["mode"] == "executed" and same(receipt["manifest"], manifest)
                    and same(receipt["argv"], expected["argv"]) and receipt["reason"] == expected["reason"]
                    and receipt["requestedKey"] == expected["key"]
                    and receipt["search"] is receipt["retry"] is receipt["review"] is None
                    and receipt["invocation"]["argv"][2] == f"{expected['placement']['root']}/scripts/migration/formal.py",
                    "invalid explicit fresh receipt")
            before = read_record(file_record(journal / "before.json"))
            after = read_record(file_record(journal / "after.json"))
            require(same(before["explicitFresh"], expected) and same(before["index"], after["index"])
                    and same(after["attempts"], [manifest]), "missing explicit fresh execution journal")
            revalidate(receipt)
            return receipt, desc
        except RECORD_ERRORS:
            continue
    return None


def choose(req, key, inputs, folder, directory, before, after, invocation, previous, prior_index, own):
    reason = invocation["reason"]
    matches = after["attempts"]
    current_index = after["index"]
    old_index = before["index"]
    history = after["history"]
    archived = None
    proof = None
    review = None
    portable = None
    prefix = b""
    if matches:
        require(not req.options.reuse_only and len(matches) <= 2, "ambiguous formal invocation attempts")
        candidates = [(item, attempt_row(item, folder)[0]) for item in matches]
        passes = [item for item, row in candidates if row["result"] == "passed"]
        require(len(passes) == 1, "wrapper did not publish a unique pass")
        manifest = passes[0]
        row, products = passed(req, manifest, folder, inputs)
        mode = "executed"
        old_history = before["history"]
        if req.search is not None:
            final = matching_history(history, row, manifest)
            prior_history = old_history["row"] if old_history is not None else {}
            require(not prior_history.get("retryUsed", prior_history.get("retry", False))
                    or final.get("retryUsed", final["retry"]), "search history reset its consumed retry")
        if row["retry"]:
            require(req.search is not None, "unexpected non-search retry")
            if len(matches) == 2:
                first = next(item for item in matches if item != manifest)
                proof = {"first": first, "prior": None}
                prefix = diagnostic("system kill: retry once alone, first log ",
                                    str(Path(first["path"]).with_name("output.log")))
            else:
                require(old_history is not None and old_history["manifest"] is not None,
                        "resumed retry has no pre-invocation kill evidence")
                before_record = file_record(wrapper_directory(invocation, folder) / "before.json")
                proof = {"first": old_history["manifest"], "prior": old_history,
                         "before": before_record, "invocation": invocation}
            archived = retry_path(directory, manifest)
        else:
            require(len(matches) == 1, "more than one attempt without an isolated retry")
        # The Lean evaluation branch passes reusable=True even under fresh
        # policy, so its fresh execution still publishes an index.
        if req.fresh and Path(req.argv[0]).name != "lean":
            require(current_index == old_index, "fresh formal invocation changed the reusable index")
        else:
            require(current_index is not None and current_index["manifest"] == manifest,
                    "new formal pass disagrees with the published index")
            require(req.fresh or row["retry"] or old_index is None,
                    "formal execution replaced an existing reusable index")
    else:
        require(not req.fresh, "fresh formal invocation has no new attempt")
        if current_index is not None:
            require(old_index is None or current_index == old_index, "current formal index was replaced")
            manifest = current_index["manifest"]
            if own is not None:
                indexed, _ = attempt_row(manifest, folder)
                row, products = passed(req, manifest, folder, inputs, expected_argv=indexed["argv"])
                check_retry(req, row, manifest, folder, None)
                check_forwarded(invocation, row, b"")
                path = witness_path(directory, manifest)
                refusal = None
                if os.path.lexists(path):
                    try:
                        portable = indexed_witness(path, manifest, row, folder, own["placement"], current_index)
                    except RECORD_ERRORS as error:
                        refusal = f"invalid portable witness: {error}"
                elif row["argv"] != req.argv:
                    refusal = "missing portable witness (the origin adapter may still be publishing; repeat normally first)"
                if refusal is not None:
                    recovered = find_own_receipt(directory, own)
                    require(recovered is not None, f"{refusal}; missing or invalid explicit fresh receipt pointer")
                    return recovered
            else:
                row, products = passed(req, manifest, folder, inputs)
                require(inputs["cwd"] != "." or not os.path.lexists(witness_path(directory, manifest)),
                        "invalid portable witness placement; missing or invalid explicit fresh receipt pointer")
            mode = "indexed"
        elif prior_index is not None:
            require(old_index is None, "current formal index disappeared")
            manifest = prior_index["manifest"]
            row, products = passed(req, manifest, folder, previous)
            mode = "previous_pass"
            prefix = diagnostic(f"reused verified input {row['key']}: ", row["streams"]["stdout"]["path"])
        else:
            require(old_index is None and previous is not None and history is not None
                    and history == before["history"] and history["manifest"] is not None,
                    "formal invocation has no unambiguous origin")
            manifest = history["manifest"]
            row, products = passed(req, manifest, folder, previous, reviewed=True)
            mode = "review_combined"
            review = reviewed_record(req, inputs, manifest, folder, history, row)
            prefix = diagnostic("rechecked Raven transcript: ", row["streams"]["stdout"]["path"])
        proof = recover_retry(req, row, manifest, folder, directory)
    first = check_retry(req, row, manifest, folder, proof)
    if mode != "indexed" or own is None:
        check_forwarded(invocation, row, prefix)
    if archived is not None:
        try:
            evidence.write(archived, proof)
        except FileExistsError:
            require(same(read_record(file_record(archived)), proof), "conflicting original retry proof")
    receipt = dict(mode=mode, requestedKey=key, originKey=row["key"], inputs=inputs, manifest=manifest,
                   originInputs=row["inputs"], streams=row["streams"], products=products, review=review,
                   attempts=([attempt_summary(proof["first"], first)] if first is not None else [])
                   + [attempt_summary(manifest, row)], retry=proof, search=req.search)
    if portable is not None:
        receipt["portable"] = portable
    return receipt, None


def attempt_summary(manifest, row):
    return {"manifest": manifest, **{name: row[name] for name in ("processExit", "exit", "streams", "retry")}}


def run(argv, *, outputs=None, reason=None):
    """Run one foreground formal wrapper and return its validated receipt."""
    require(Path.cwd().resolve() == formal.ROOT, "call formal_origin from the checkout root")
    req = request(argv, outputs, reason)
    require(req.target is None or not any(req.target.parent.iterdir()), "ITF destination is not empty")
    env = os.environ.copy()
    folder = formal.store_path()
    private_directory(folder, create=True)
    directory = folder / "direct-receipts"
    private_directory(directory, create=True)
    journal = Path(tempfile.mkdtemp(prefix="invocation.", dir=directory))
    history = None
    if req.search is not None:
        authority = formal.checks.slot_directory().resolve() / "formal-search"
        private_directory(authority, create=True)
        history = authority / f"search-{req.search}.json"
    explanations = [value for value in (req.options.reason, reason) if value]
    invocation_reason = "\n".join([*explanations, "formal-origin:" + uuid.uuid4().hex])
    try:
        key, inputs = fingerprint(req)
        place = placement(req, inputs)
        own = own_request(key, argv, req, reason, place) if place is not None else None
        explicit_fresh = own is not None and env.get("RAVEN_VERIFY_FRESH") == "1"
        previous = transcripts.prior_inputs(inputs)
        old_key = evidence.key(previous) if previous is not None else None
        prior_before = None
        if old_key is not None:
            with locked(folder, old_key, None):
                prior_before = index_snapshot(folder, old_key)
        with locked(folder, key, history):
            before = dict(index=index_snapshot(folder, key), history=history_snapshot(history, folder))
        before_record = dict(inputs=inputs, key=key, prior=prior_before, **before)
        if explicit_fresh:
            # Bind the exit to explicit policy, independently of the later pointer.
            before_record["explicitFresh"] = own
        evidence.write(journal / "before.json", before_record)

        require(env == os.environ, "formal environment changed before invocation")
        invocation = wrapper_call(list(argv), len(req.argv), invocation_reason, env, journal)
        evidence.write(journal / "invocation.json", invocation)
        prior_after = None
        if old_key is not None:
            with locked(folder, old_key, None):
                prior_after = index_snapshot(folder, old_key)
        with locked(folder, key, history):
            after = dict(index=index_snapshot(folder, key), history=history_snapshot(history, folder),
                         attempts=token_attempts(folder, key, invocation_reason))
            evidence.write(journal / "after.json", dict(prior=prior_after, **after))
            require(type(invocation["exit"]) is int and invocation["exit"] == 0,
                    f"formal wrapper exited {invocation['exit']}")
            current = request(argv, outputs, reason)
            require(env == os.environ and formal.store_path() == folder and req == current
                    and same(fingerprint(current), (key, inputs)), "formal inputs changed during invocation")
            require(same(placement(current, inputs), place), "formal placement changed during invocation")
            require(prior_before is None or prior_before == prior_after, "prior formal index was replaced")
            receipt, pointer = choose(req, key, inputs, folder, directory, before, after, invocation,
                                      previous, prior_after, own)
            if pointer is not None:
                evidence.write(journal / "accepted.json", {"pointer": pointer})
                return receipt
            receipt.update(version=1, argv=list(argv), reason=reason, store=str(folder), invocation=invocation,
                           history=after["history"] if receipt["mode"] in ("executed", "review_combined") else None)
            published = journal / "receipt.json"
            evidence.write(published, receipt)
            if own is not None and receipt["mode"] == "executed" and receipt["retry"] is receipt["review"] is None:
                manifest = receipt["manifest"]
                if explicit_fresh and after["index"] == before["index"]:
                    path = directory / f"own-{evidence.key(own)}-{manifest['sha256']}.json"
                    evidence.write(path, dict(version=1, request=own, manifest=manifest,
                                              receipt=file_record(published)))
                elif not req.fresh and before["index"] is None and after["index"]["manifest"] == manifest:
                    evidence.write(witness_path(directory, manifest), dict(version=1, manifest=manifest,
                                   receipt=file_record(published), placement=place))
            return receipt
    except (OSError, TypeError, KeyError, ValueError, subprocess.SubprocessError, UnicodeError) as error:
        evidence.write(journal / "failure.json", {"error": str(error)})
        raise ValueError(f"{error}; invocation evidence: {journal}") from error


def revalidate(receipt):
    """Recheck the current inputs and every immutable origin and output."""
    try:
        require(Path.cwd().resolve() == formal.ROOT and receipt["version"] == 1,
                "invalid formal receipt context")
        req = request(receipt["argv"], None, receipt["reason"])
        key, inputs = fingerprint(req)
        require(key == receipt["requestedKey"] and same(inputs, receipt["inputs"])
                and req.search == receipt["search"], "formal receipt inputs changed")
        folder = Path(receipt["store"])
        require(folder == formal.store_path(), "formal receipt store changed")
        private_directory(folder)
        mode = receipt["mode"]
        require(mode in ("executed", "indexed", "previous_pass", "review_combined"), "invalid formal origin mode")
        prior = mode in ("previous_pass", "review_combined")
        origin_inputs = transcripts.prior_inputs(inputs) if prior else inputs
        require(origin_inputs is not None and same(origin_inputs, receipt["originInputs"]),
                "unreviewed formal receipt origin inputs")
        manifest = receipt["manifest"]
        expected_argv = None
        if "portable" in receipt:
            portable = receipt["portable"]
            place = placement(req, inputs)
            require(mode == "indexed" and place is not None and same(portable["consumer"], place),
                    "invalid portable receipt placement")
            indexed, _ = attempt_row(manifest, folder)
            expected_argv = indexed["argv"]
        row, products = passed(req, manifest, folder, origin_inputs, reviewed=mode == "review_combined",
                               expected_argv=expected_argv)
        if "portable" in receipt:
            checked = indexed_witness(witness_path(folder / "direct-receipts", manifest), manifest, row, folder, place)
            require(same(checked, portable), "portable receipt witness differs")
        require(row["key"] == receipt["originKey"] and row["streams"] == receipt["streams"]
                and products == receipt["products"], "formal receipt origin or products differ")
        proof = receipt["retry"]
        first = check_retry(req, row, manifest, folder, proof)
        require(same(receipt["attempts"], ([attempt_summary(proof["first"], first)] if first is not None else [])
                     + [attempt_summary(manifest, row)]), "formal receipt attempt chain differs")
        prefix = b""
        invocation = receipt["invocation"]
        invocation_dir = wrapper_directory(invocation, folder)
        review = None
        if mode == "review_combined":
            review = reviewed_record(req, inputs, manifest, folder, receipt["history"], row)
            prefix = diagnostic("rechecked Raven transcript: ", row["streams"]["stdout"]["path"])
        if mode == "previous_pass":
            prefix = diagnostic(f"reused verified input {row['key']}: ", row["streams"]["stdout"]["path"])
        if mode == "executed":
            require(TOKEN.search(invocation["reason"]) and row["reason"] == invocation["reason"],
                    "formal receipt belongs to another invocation")
            if req.search is not None:
                matching_history(receipt["history"], row, manifest)
            if proof is not None and proof["prior"] is None:
                prefix = diagnostic("system kill: retry once alone, first log ", first["streams"]["stdout"]["path"])
        require(receipt["review"] == review, "formal receipt review differs")
        check_forwarded(invocation, row, prefix)
        require(same(read_record(file_record(invocation_dir / "receipt.json")), receipt),
                "receipt differs from the published invocation receipt")
    except (OSError, TypeError, KeyError, IndexError, AttributeError, RecursionError, subprocess.SubprocessError) as error:
        raise ValueError(f"could not revalidate formal receipt: {error}") from error
