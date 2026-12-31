"""Run the Darwin Flowproof consumers against a verified, private corpus snapshot."""

from contextlib import ExitStack, suppress
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]

import check_modes
import native_tests
from odin_paths import build_dir

# The independently verified pair in flowprod3.log. Hash the current model
# bytes as well so this evidence cannot be used after a model change.
RETAINED = {
    "selection": (
        "19d2b3f5524a7779796873d5ba72878d958adbb72ae15ab3caa783e78d3f551f",
        "b4eda9c06215e9f74820c588f1ed04c85bddb7000d574236bf329975b34d159c",
    ),
    "publication": (
        "9cb02358a1e813d9321d35adcd66bd77f9153de6e735f6f9a9f4104ac3985dab",
        "887a982006c83f8eac896a7b6459b990c3d16e1524e2bb284cab9a6014b60019",
    ),
}
VARS = {
    "selection": {"inp", "saved", "lowered", "preview", "observed", "draftBeforeSend", "previousExact"},
    "publication": {"inp", "st", "answer"},
}
VET = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
       "-custom-attribute:raven_checked,raven_wrap")
UNIT = ("-build-mode:test", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG)
SELECTOR_TESTS = (
    "selection.selection_saved_rows_and_selector_matrix",
    "selection.selection_worker_guard_rejects_each_missing_requirement",
    "selection.selection_scope_comparator_rejects_changed_observation",
    "selection.selection_itf_number_and_duplicate_key_validation",
    "selection.selection_catalog_binds_and_checks_committed_ticket",
    "selection.selection_itf_compares_entire_initial_state",
)
RUNHOST_TESTS = (
    "runhost.flowproof_selector_matrix",
    "runhost.flowproof_preparation_matrix",
    "runhost.flowproof_catalog_fresh_bind_and_receipt",
    "runhost.flowproof_selection_itf",
)
PUBLICATION_TESTS = ("publication.draft_publication_binds_physical_identity_and_approval_clock",)
SANDBOX = ("/usr/bin/sandbox-exec", "-p")
OFFLINE = "(version 1) (allow default) (deny network*)"
MANIFEST_LIMIT = 1024 * 1024
TRACE_LIMIT = {"selection": 256 * 1024, "publication": 32 * 1024 * 1024}
CORPUS_LIMIT = 128 * 1024 * 1024


class CommandFailed(ValueError):
    pass


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    result = {}
    for name, value in pairs:
        require(name not in result, f"duplicate JSON key: {name}")
        result[name] = value
    return result


def invalid_number(value):
    raise ValueError(f"invalid JSON number: {value}")


def decode(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid_number)


def write(path, data):
    with path.open("xb") as output:
        output.write(data)
        output.flush()
        os.fsync(output.fileno())


def write_json(path, value):
    write(path, (json.dumps(value, indent=2) + "\n").encode())


def flush_log(output, code, timeout=False):
    if timeout:
        output.write(b"\ntimeout=true\n")
    output.write(f"\nexit={code}\n".encode())
    output.flush()
    os.fsync(output.fileno())


def file_digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def run_logged(argv, log, *, cwd=ROOT, env=None, check=False, timeout=None):
    argv = [os.fspath(arg) for arg in argv]
    timed_out = False
    with log.open("xb") as output:
        try:
            child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                     stdout=output, stderr=subprocess.STDOUT, process_group=0)
        except OSError as error:
            output.write(f"\n{error}\n".encode())
            code = 127
        else:
            with child:
                try:
                    code = child.wait(timeout)
                except subprocess.TimeoutExpired:
                    timed_out = True
                    with suppress(ProcessLookupError):
                        os.killpg(child.pid, signal.SIGKILL)
                    code = child.wait()
                except BaseException:
                    with suppress(ProcessLookupError):
                        os.killpg(child.pid, signal.SIGKILL)
                    flush_log(output, child.wait())
                    raise
        flush_log(output, code, timed_out)

    result = {"argv": argv, "cwd": str(cwd), "log": str(log), "sha256": file_digest(log),
              "exit": code, "timedOut": timed_out}
    if check and (code != 0 or timed_out):
        raise CommandFailed(f"exit {code} from {argv[0]}: {log}")
    return result


def corpus_sources(inventory):
    return {name: digest((HERE / f"{name}.qnt").read_bytes()) for name in inventory}


def corpus_directory(path, expected):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
            and info.st_uid == os.geteuid(), f"expected an owned private directory: {path}")
    require({entry.name for entry in path.iterdir()} == set(expected), f"unexpected inventory: {path}")


def read_product(path, limit):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
                and stat.S_IMODE(info.st_mode) == 0o600 and 0 < info.st_size <= limit,
                f"invalid private product: {path}")
        data = stream.read(info.st_size + 1)
        after = os.fstat(stream.fileno())
        require(len(data) == info.st_size and info.st_mtime_ns == after.st_mtime_ns
                and info.st_ctime_ns == after.st_ctime_ns and os.path.samestat(after, path.lstat()),
                f"product changed while it was read: {path}")
    return data


def require_source_pin(scope, sources):
    require(scope.is_absolute() and scope == scope.resolve(strict=True),
            "--replay requires a canonical absolute verified corpus directory")
    require(sources == {name: pair[0] for name, pair in RETAINED.items()},
            "retained evidence is stale for the current Flowproof models")
    corpus_directory(scope, RETAINED)
    for name, (_, expected) in RETAINED.items():
        folder = scope / name
        corpus_directory(folder, ("manifest.json", "named", "random"))
        require(digest(read_product(folder / "manifest.json", MANIFEST_LIMIT)) == expected,
                f"unverified retained manifest: {folder}")


def trace_document(data, model, kind, stem, path):
    doc = decode(data)
    require(type(doc) is dict and set(doc) == {"#meta", "vars", "states"}, f"invalid ITF envelope: {path}")
    meta, names, rows = doc["#meta"], doc["vars"], doc["states"]
    source = f"tests/flowproof/{model}.qnt"
    allowed_sources = {source}
    if kind == "named":
        allowed_sources.update((source + "::" + stem, source + " " + stem))
    require(type(meta) is dict and meta.get("format") == "ITF" and meta.get("status") == "ok"
            and type(meta.get("source")) is str and meta["source"] in allowed_sources,
            f"invalid ITF producer or source: {path}")
    require(type(names) is list and len(names) == len(VARS[model])
            and all(type(name) is str for name in names) and set(names) == VARS[model],
            f"invalid ITF variables: {path}")
    require(type(rows) is list and 1 <= len(rows) <= 61, f"invalid ITF state count: {path}")
    for index, row in enumerate(rows):
        location = f"{path} step {index}"
        require(type(row) is dict and row.keys() == VARS[model] | {"#meta"}, f"invalid ITF row: {location}")
        info, inputs = row["#meta"], row["inp"]
        require(type(info) is dict and info.keys() == {"index"} and type(info["index"]) is int
                and info["index"] == index, f"invalid ITF index: {location}")
        require(type(inputs) is dict and type(inputs.get("op")) is str and inputs["op"]
                and (inputs["op"] == "init") == (index == 0), f"invalid ITF input: {location}")
    return doc


def snapshot(scope, destination, inventory, retained):
    """Copy only manifest-matching bytes into a new owner-private tree."""
    corpus_directory(scope, inventory)
    destination.mkdir(mode=0o700)
    products = {}
    for model, witnesses in inventory.items():
        source = scope / model
        target = destination / model
        corpus_directory(source, ("manifest.json", "named", "random"))
        target.mkdir(mode=0o700)
        raw = read_product(source / "manifest.json", MANIFEST_LIMIT)
        manifest_hash = digest(raw)
        if retained:
            require(manifest_hash == RETAINED[model][1], f"retained {model} manifest changed")
        manifest = decode(raw)
        require(type(manifest) is dict and manifest.keys() == {"schema", "module", "model", "named", "random"}
                and type(manifest["schema"]) is int and manifest["schema"] == 1 and manifest["module"] == model
                and manifest["model"] == f"tests/flowproof/{model}.qnt", f"invalid {model} manifest")
        paths = {}
        budget = CORPUS_LIMIT
        counts = {"named": 0, "random": 0, "rows": 0}
        for kind, stems in (("named", [f"{name}_run" for name in witnesses]), ("random", list(map(str, range(100))))):
            names = [f"{stem}.itf.json" for stem in stems]
            corpus_directory(source / kind, names)
            (target / kind).mkdir(mode=0o700)
            entries = manifest[kind]
            require(type(entries) is list and len(entries) == len(names), f"invalid {model} {kind} count")
            for stem, name, entry in zip(stems, names, entries, strict=True):
                relative = f"{kind}/{name}"
                path = source / relative
                data = read_product(path, min(budget, TRACE_LIMIT[model]))
                budget -= len(data)
                require(type(entry) is dict and type(entry.get("bytes")) is int
                        and entry == {"path": relative, "bytes": len(data), "sha256": digest(data)},
                        f"manifest entry does not match {path}")
                doc = trace_document(data, model, kind, stem, path)
                counts["rows"] += len(doc["states"])
                counts[kind] += 1
                replica = target / relative
                write(replica, data)
                paths[relative] = replica
        write(target / "manifest.json", raw)
        products[model] = {"manifest": manifest_hash, "counts": counts, "paths": paths}
    return products


def executable(path):
    require(path.is_absolute() and path == path.resolve(strict=True), f"noncanonical executable path: {path}")
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and os.access(path, os.X_OK) and info.st_size > 0,
            f"invalid executable: {path}")
    with path.open("rb") as binary:
        require(os.path.samestat(info, os.fstat(binary.fileno())), f"executable changed: {path}")
        sha = hashlib.file_digest(binary, "sha256").hexdigest()
    after = path.lstat()
    require(os.path.samestat(info, after) and info.st_size == after.st_size
            and info.st_ctime_ns == after.st_ctime_ns and info.st_mtime_ns == after.st_mtime_ns,
            f"executable changed: {path}")
    return {"path": str(path), "sha256": sha, "bytes": info.st_size, "device": info.st_dev, "inode": info.st_ino}


def isolate(home, tmp):
    home.mkdir(mode=0o700)
    tmp.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp),
           "PATH": "/usr/bin:/bin", "LC_ALL": "C", "NO_COLOR": "1", "OTEL_SDK_DISABLED": "true"}
    for name in ("CONFIG", "CACHE", "DATA", "STATE"):
        folder = home / name.lower()
        folder.mkdir(mode=0o700)
        env[f"XDG_{name}_HOME"] = str(folder)
    return env


GMAIL_BUILD = """\
import os, runpy, sys
from pathlib import Path
script, source, binary, log = map(Path, sys.argv[1:])
runpy.run_path(str(script))["compile_fixture"](source, binary, log, dict(os.environ))
"""


class Mode:
    def __init__(self, output, scratch, label):
        self.output = output
        self.scratch = scratch
        self.label = label
        self.commands = []
        self.failures = []
        self.binaries = {}
        self.prerequisites = {}
        self.output.mkdir(mode=0o700)
        self.scratch.mkdir(mode=0o700)
        self.env = isolate(scratch / "home", scratch / "tmp")
        # Compiler resolution and dependency setup use the outer HOME.
        self.setup = dict(os.environ, TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])
        self.setup.pop("PYTHONOPTIMIZE", None)
        if label == "none":
            self.setup.pop(check_modes.VARIABLE, None)
        self.odin = shutil.which("odin")
        require(self.odin is not None, "the prepared Odin compiler must be on PATH")
        self.odin = str(Path(self.odin).absolute())

    def run(self, label, argv, *, setup=False, timeout=None):
        log = self.output / f"{label}.log"
        result = run_logged(argv, log, cwd=ROOT if setup else self.scratch,
                            env=self.setup if setup else self.env, timeout=timeout)
        self.commands.append(result)
        return result

    def expect(self, label, argv, *, setup=False, timeout=None):
        result = self.run(label, argv, setup=setup, timeout=timeout)
        require(result["exit"] == 0 and not result["timedOut"], f"exit {result['exit']}: {result['log']}")
        return Path(result["log"]).read_text(errors="replace")

    def build(self, label, package, *flags):
        path = self.output / label
        self.expect("build-" + label, [self.odin, "build", package, f"-o:{self.label}", *VET,
                                      *flags, f"-out:{path}"], setup=True, timeout=180)
        return path

    def record(self, name, path):
        self.binaries[name] = executable(path)

    def binary(self, name):
        return Path(self.binaries[name]["path"])

    def check_binaries(self):
        current = {name: executable(self.binary(name)) for name in self.binaries}
        require(current == self.binaries, f"prepared {self.label} executables changed")
        identities = {(item["device"], item["inode"]) for item in current.values()}
        hashes = {item["sha256"] for item in current.values()}
        require(len(identities) == len(hashes) == len(current), "prepared executable roles share a file or digest")

    def prepare(self):
        self.expect("odin-version", [self.odin, "version"], setup=True, timeout=30)
        self.record("replay", self.build("replay", HERE / "replay"))

    def seal(self, lane):
        self.check_binaries()
        write_json(self.output / f"{lane}-binaries.json",
                   {"prepared": self.binaries, "prerequisites": self.prerequisites})

    def prepare_publication(self):
        if self.label == check_modes.last():
            ordinary = check_modes.noko()
            for role, original in (("noko", ordinary), ("noko-storage", ordinary.with_name("noko-storage"))):
                source = original.parent.resolve(strict=True) / original.name
                identity = executable(source)
                copy = self.output / role
                shutil.copyfile(source, copy)
                copy.chmod(0o700)
                require(executable(source) == identity and executable(copy)["sha256"] == identity["sha256"],
                        f"prepared {role} changed during copying")
                self.record(role, copy)
                self.prerequisites[role] = identity
        else:
            # The release prerequisite supplies the speed CLI and storage worker.
            self.record("noko", self.build("noko", "odin/cmd/noko"))
            self.record("noko-storage", self.build("noko-storage", "odin/cmd/noko-storage"))
        self.record("service", self.build("service", "odin/cmd/noko", "-define:RUNHOST_DRIVER=true",
                                          "-define:NOKO_WRIKE_OFFLINE=true", "-define:NOKO_RESEND_FIXTURE=true"))
        self.record("noko-test", self.build("noko-test", "odin/cmd/noko", *UNIT, "-define:RUNHOST_DRIVER=true"))
        self.record("gmail-driver", self.build("gmail-driver", "tests/gmail_read/driver"))
        action = self.output / "gmail-action"
        self.expect("build-gmail-action", [sys.executable, "-B", "-c", GMAIL_BUILD,
                    ROOT / "tests/productivitynative/gmail_action/journey.py", self.scratch / "gmail-source",
                    action, self.output / "gmail-action-compiler.log"], setup=True)
        self.record("gmail-action", action)
        self.record("publication", self.build("publication-tests", HERE / "replay/publication", *UNIT))

    def reject(self, label, error):
        self.failures.append({"check": label, "detail": str(error)})
        print(f"flowproof {self.label} {label}: {error}", file=sys.stderr, flush=True)

    def attempt(self, label, check):
        try:
            check()
        except (OSError, ValueError, native_tests.Rejected) as error:
            self.reject(label, error)

    def units(self, role, names):
        output = self.expect("test-" + role, [*SANDBOX, OFFLINE, self.binary(role), "-tests:" + ",".join(names)],
                             timeout=native_tests.LIMIT)
        native_tests.clean(names, 0, output)

    def selection(self, paths):
        self.record("runhost", self.build("runhost-tests", "odin/runhost", *UNIT,
                                          "-define:NOKO_FLOWPROOF_REPLAY=true"))
        self.record("selection", self.build("selection-tests", HERE / "replay/selection", *UNIT))
        self.seal("selection")
        self.env["FLOWPROOF_SELECTION_DIR"] = str(next(iter(paths.values())).parents[1])
        self.attempt("runhost", lambda: self.units("runhost", RUNHOST_TESTS))
        self.attempt("selection-tests", lambda: self.units("selection", SELECTOR_TESTS))
        for name, path in paths.items():
            self.attempt(f"selection/{name}", lambda: self.replay_selection("selection-" + trace_label(name), path))
        self.attempt("scope-sensitivity", lambda: self.scope_control(paths["named/scope_run.itf.json"]))

    def replay_selection(self, label, path):
        self.expect(label, [*SANDBOX, OFFLINE, self.binary("replay"), "selection", path], timeout=180)

    def scope_control(self, path):
        doc = decode(path.read_bytes())
        row = doc["states"][2]
        require(row["inp"]["op"] == "select" and row["preview"]["service"] is True
                and row["preview"]["gmail"] is False, "scope witness has no separate send preview at step 2")
        row["preview"]["gmail"] = True
        mutation = self.output / "scope-mutant.itf.json"
        write_json(mutation, doc)
        result = self.run("scope-mutant", [*SANDBOX, OFFLINE, self.binary("replay"), "selection", mutation],
                          timeout=180)
        lines = Path(result["log"]).read_bytes().splitlines()
        require(result["exit"] == 1 and not result["timedOut"] and lines and
                b"step 2 preview.gmail:" in lines[0], f"incorrect scope mutation verdict: {result['log']}")
        self.replay_selection("scope-restored", path)

    def publication(self, paths):
        from publication import LOOPBACK

        self.prepare_publication()
        self.seal("publication")
        self.attempt("publication-tests", lambda: self.units("publication", PUBLICATION_TESTS))
        options = [arg for role in ("noko", "service", "noko-test", "gmail-driver", "gmail-action", "replay")
                   for arg in ("--" + role, self.binary(role))]
        for name, path in paths.items():
            label = "publication-" + trace_label(name)
            evidence = Path(self.env["TMPDIR"]) / label
            self.attempt(label, lambda: self.run_publication(label, evidence, [
                sys.executable, "-B", HERE / "publication.py", *options, "--evidence-dir", evidence, path,
            ], trace=path))
        control = Path(self.env["TMPDIR"]) / "publication-pre-dispatch"
        control.mkdir(mode=0o700)
        self.attempt("publication-pre-dispatch", lambda: self.run_publication("publication-pre-dispatch", control, [
            *SANDBOX, LOOPBACK, sys.executable, "-B", "-c", PUBLICATION_CONTROL, HERE, control,
            self.binary("service"),
        ]))

    def run_publication(self, label, evidence, argv, trace=None):
        result = self.run(label, argv)
        recorded = self.output / label
        if evidence.is_dir():
            retain_publication(evidence, recorded)
        require(result["exit"] == 0, f"exit {result['exit']}: {result['log']}")
        if trace is None:
            return
        require((recorded / "exit").read_bytes() == b"0\n"
                and (recorded / "driver.log").read_bytes().endswith(b"\nexit=0\n"),
                f"incomplete publication driver verdict: {recorded}")
        observation = decode((recorded / "observation.json").read_bytes())
        require(type(observation) is dict and observation.get("traceDigest") == file_digest(trace),
                f"publication evidence belongs to another trace: {recorded}")

    def finish(self):
        write_json(self.output / "result.json", {
            "mode": self.label, "exit": int(bool(self.failures)), "failures": self.failures, "commands": self.commands,
        })


def trace_label(relative):
    return relative.removesuffix(".itf.json").replace("/", "-")


def retain_publication(source, destination):
    destination.mkdir(mode=0o700)
    evidence = {}
    for path in source.rglob("*"):
        if path.name not in {"exit", "observation.json", "observation-mutant.json"} and path.suffix != ".log":
            continue
        if stat.S_ISREG(path.lstat().st_mode):
            relative = path.relative_to(source)
            target = destination / relative
            target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            data = path.read_bytes()
            write(target, data)
            evidence[str(relative)] = digest(data)
    write_json(destination / "digests.json", evidence)


PUBLICATION_CONTROL = """\
import sys
sys.path.insert(0, sys.argv.pop(1))
from runtime import publication_controls
publication_controls(*sys.argv[1:])
"""


def publication_controls(root, service):
    from types import SimpleNamespace
    from publication import INIT, Replay, UPDATE, WRIKE

    binaries = SimpleNamespace(service=Path(service))
    root = Path(root)
    with ExitStack() as stack:
        replay = Replay(stack, binaries, root)
        initial = replay.step(0, INIT)
        approved = replay.step(1, dict(INIT, op="approve", family=WRIKE))
        cut = replay.step(2, dict(INIT, op="attempt", contender="A", confirmation="exact",
                                  barrier="after_receipt_commit:1"))
        before = cut["st"]["journalA"]
        require(cut["answer"]["exitCode"] == 42 and before["literalReceipt"] and not before["activeKey"]["owner"]
                and not cut["st"]["claim"]["owner"] and cut["st"]["wire"]["requests"] == 0,
                "pre-dispatch cut did not leave only the literal receipt and a fresh approval")
        resumed = replay.step(3, dict(INIT, op="resume", contender="A", confirmation="exact", reply="matching_200"))
        state = resumed["st"]
        require(resumed["answer"]["exitCode"] == 0 and state["wire"]["requests"] == 1
                and state["wire"]["method"] == "POST" and state["wire"]["path"] == "/api/v4/folders/F/tasks"
                and state["wire"]["reviewedBytes"] and state["claim"]["key"] == state["journalA"]["receiptKey"]
                and state["claim"]["owner"] == "A" and state["journalA"]["cause"] == "succeeded"
                and state["journalA"]["nativeOutput"] == "completed",
                "fresh recovery after the pre-dispatch cut did not publish exactly once")
        write_json(root / "observation.json", [initial, approved, cut, resumed])
        updated = root / "matching-update"
        updated.mkdir(mode=0o700)
        replay = Replay(stack, binaries, updated)
        initial = replay.step(0, INIT)
        approved = replay.step(1, dict(INIT, op="approve", family=UPDATE, reader="original"))
        matching = replay.step(2, dict(INIT, op="attempt", contender="A", confirmation="exact",
                                       reply="matching_200", reader="original"))
        state = matching["st"]
        require(matching["answer"]["exitCode"] == 0 and state["evidence"]["familyState"] == "confirmed"
                and state["wire"]["method"] == "PATCH" and state["wire"]["reviewedBytes"]
                and state["wire"]["path"] == "/emails/scheduled-id"
                and state["wire"]["previewGets"] == state["wire"]["liveGets"] == state["wire"]["requests"] == 1
                and state["claim"]["owner"] == "A" and state["claim"]["key"] == state["journalA"]["receiptKey"],
                "fresh matching Resend update did not publish exactly one authenticated PATCH")
        write_json(updated / "observation.json", [initial, approved, matching])


def verify_native(scope, inventory, sources, group_log, focus):
    require(sys.platform == "darwin", "Flowproof native comparisons require Darwin")
    modes = check_modes.select(("none", "speed"))
    root = (scope.parent if group_log else ROOT / ".raven" / "flowproof").resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="native-", dir=root))
    print(f"flowproof native evidence: {output}", flush=True)
    mask = os.umask(0o077)
    failed = True
    try:
        products = snapshot(scope, output / "corpus", inventory, retained=group_log is None)
        commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        raven = subprocess.check_output(["git", "rev-parse", "HEAD:vendor/raven"], cwd=ROOT, text=True).strip()
        write_json(output / "inputs.json", {
            "commit": commit, "ravenGitlink": raven, "corpus": str(scope), "focus": focus, "modes": modes,
            "formalGroup": {"log": str(group_log), "sha256": file_digest(group_log), "exit": 0}
            if group_log else None,
            "retainedEvidence": "flowprod3.log" if group_log is None else None,
            "simulationRecipe": {"engine": "rust", "seed": 12345, "samples": 1000, "steps": 60, "traces": 100},
            "models": {name: {"source": f"tests/flowproof/{name}.qnt", "sha256": sources[name],
                              "manifest": items["manifest"], "counts": items["counts"]}
                       for name, items in products.items()},
        })
        failed = False
        with tempfile.TemporaryDirectory(prefix="run.", dir=build_dir(ROOT)) as scratch:
            for name in modes:
                lane = Mode(output / name, Path(scratch) / name, name)
                try:
                    lane.prepare()
                    if focus != "publication":
                        lane.attempt("selection setup", lambda: lane.selection(products["selection"]["paths"]))
                    if focus != "selection":
                        lane.attempt("publication setup", lambda: lane.publication(products["publication"]["paths"]))
                    lane.check_binaries()
                except (OSError, ValueError) as error:
                    lane.reject("native setup or executable integrity", error)
                finally:
                    lane.finish()
                failed |= bool(lane.failures)
        require(corpus_sources(inventory) == sources, "Flowproof model inputs changed during replay")
        if focus:
            print(f"flowproof {focus} troubleshooting only; no full verdict", flush=True)
        return int(failed)
    except BaseException:
        failed = True
        raise
    finally:
        try:
            write_json(output / "result.json", {"exit": int(failed), "full": focus is None, "modes": modes})
        finally:
            os.umask(mask)
