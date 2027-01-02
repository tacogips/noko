"""Stage the current Darwin Inbox proof dispatch and retain private evidence."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

import check_modes
import native_tests
import proof_dispatch as dispatch
from odin_paths import build_dir

import inventory as ledger
import history


ITF_ENV = "NOKO_INBOXPROOF_ITF"
MUTANT_ENV = "NOKO_INBOXPROOF_MUTANT"
HISTORY_ENV = "NOKO_INBOXPROOF_HISTORY"
PREFIX_ENV = "NOKO_INBOXPROOF_PREFIXES"
FIXTURE_FAILURE = r".*(?:inboxproof relay fixture:|relay fixture:|inboxproof control survived).*"
CORPUS_LINE = r"inboxproof (?:inventory|replay)\b.*"
VERDICT_LINE = r"inboxproof checked mutant .*"
ODIN_ROOT = ROOT / "odin/cmd/noko"
RUNNER_TIME = r"\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]"
RUNNER_INFO = rf"\[INFO \] --- {RUNNER_TIME} "
REPLAY_SITE = "events_inboxproof_darwin_test.odin", "inboxproof_replay"
MUTANT_SITES = {
    "duplicate_send": ("events_inboxproof_reply_observe_darwin_test.odin", "inboxproof_reply_compare"),
    "early_promotion": ("events_inboxproof_reply_observe_darwin_test.odin", "inboxproof_reply_compare"),
    "dropped_pending": ("events_inboxproof_relay_replay_darwin_test.odin", "relay_proof_observe"),
    "nonexistent": REPLAY_SITE,
}


def require(condition, message):
    if not condition:
        raise dispatch.Rejected(message)


def git(*args):
    return subprocess.check_output(("git", *args), cwd=ROOT, timeout=30, text=True).strip()


def check_declarations(root):
    rows = ledger.trace_rows()
    require(len(rows) == len({path for path, _ in rows}) == ledger.FILE_COUNT
            and sum(count for _, count in rows) == ledger.ROW_COUNT, "Inbox corpus ledger drift")
    for model in ledger.MODELS:
        source = (root / model.path).read_text()
        names = tuple(re.findall(r"^\s*run\s+(\w+)\s*=", source, re.M))
        retention = (ledger.RETENTION,) if model.stem == "reply" else ()
        require(names == (*(name for name, _ in model.named), *retention, *model.directed),
                f"unexpected ordered run declarations in {model.path}")
        predicates = tuple(re.findall(r"^\s*val\s+(no[A-Z]\w+)\s*=", source, re.M))
        # The other no* values in Reply describe local directed-test assertions.
        helpers = ("noAttempt", "noIssuedAttempt") if model.stem == "reply" else ()
        require(predicates == (*model.refute, *helpers), f"unexpected refutation roster in {model.path}")

    roster = {}
    for _, source, _, names in ledger.NATIVE:
        roster.setdefault(source, []).extend(names)
    roster["events_inboxproof_darwin"].extend((ledger.REPLAY, ledger.INVENTORY, ledger.HISTORY))
    roster["gmail_draft_workflow_darwin"].insert(0, "gmail_draft_loopback_workflow")
    for source, expected in roster.items():
        path = root / f"odin/cmd/noko/{source}_test.odin"
        actual = re.findall(r"@\(test\)\s+(\w+)\s*::\s*proc\(", path.read_text())
        require(actual == expected, f"unexpected ordered native declarations in {path}")
    # Files without tests are allowed, but a new opt-in test needs a reviewed selection.
    for path in (root / "odin/cmd/noko").glob("events_inboxproof_*_test.odin"):
        if path.name.removesuffix("_test.odin") not in roster:
            require(not re.search(r"@\(test\)", path.read_text()), f"unaccounted native tests in {path}")
    source = (root / "odin/cmd/noko/events_inboxproof_darwin_test.odin").read_text()
    native_table = re.search(r"INBOXPROOF_NAMED := .*?\{\s*(.*?)\n\s*\}", source, re.S)
    require(native_table is not None and re.findall(r'"(\w+_run)"', native_table[1])
            == [name for model in ledger.MODELS for name, _ in model.named],
            "Odin inventory no longer agrees with the frozen Inbox ledger")


def corpus_lines(kind):
    return (*tuple(f"inboxproof {kind} {path} {rows}" for path, rows in ledger.trace_rows()),
            f"inboxproof {kind} complete {ledger.FILE_COUNT} {ledger.ROW_COUNT}")


def formal_transcript(producer, raw):
    argv = producer.argv
    if argv[0] != "quint":
        return
    require(raw.endswith(b"\n"), f"incomplete Rust transcript: {producer.label}")
    output = re.sub(r"\x1b\[[0-9;]*m", "", raw.decode())
    if argv[1] == "run":
        verdicts = re.findall(r"^\[(?:ok|violation)\].*$", output, re.M)
        require(len(verdicts) == 1 and re.fullmatch(r"\[ok\] No violation found \(.+\)\.", verdicts[0]),
                f"missing safe Rust simulation result: {producer.label}")
        return

    model = next(model for model in ledger.MODELS if model.path == argv[2])
    expected = {
        f"{model.stem}-named": tuple(name for name, _ in model.named),
        f"{model.stem}-directed": model.directed,
        "reply-retention": (ledger.RETENTION,),
        ledger.HISTORY_ORIGIN: (ledger.HISTORY_RUN,),
    }[producer.label]
    passed = re.findall(r"^ +ok (\w+) passed [1-9][0-9]* test\(s\) *$", output, re.M)
    totals = re.findall(r"^ *(\d+) passing(?: \(.+\))? *$", output, re.M)
    require(sorted(passed) == sorted(expected) and totals == [str(len(expected))]
            and not re.search(r"^ *\d+ (?:failed|failing)\b|^ *\d+\) \w+ failed\b", output, re.M),
            f"missing, repeated or failed Rust directed case: {producer.label}")
    if producer.label == ledger.HISTORY_ORIGIN:
        require(re.findall(r"^ +ok \w+ passed (\d+) test\(s\) *$", output, re.M) == ["1"],
                "Inbox history origin did not report one passing test")


def negative_log(selector, status, output):
    """Check the runner states, live failures and any terminal echo."""
    name = f"main.{ledger.REPLAY}"
    native_tests.failed_only(name, status, output)
    raw = re.sub(r"\x1b\[[0-9;]*m", "", output)
    require(raw.endswith("\n") and "\r" not in raw and "\0" not in raw,
            "incomplete Inbox negative transcript")
    mutant = next((item for item in ledger.MUTANTS if item[0] == selector), None)
    require(mutant is not None, "unplanned Inbox mutant")
    _, difference, target = mutant

    def error_line(site, message):
        # The location can move when the Odin source changes.
        file, proc = site
        return (rf"\[ERROR\] --- {RUNNER_TIME} \[{re.escape(file)}:[1-9][0-9]*:"
                rf"{re.escape(proc)}\(\)\] {re.escape(message)}\n")

    header = (
        rf"{RUNNER_INFO}Starting test runner with 1 thread\.\n"
        rf"{RUNNER_INFO}The random seed sent to every test is: [0-9]+\. Set with -define:ODIN_TEST_RANDOM_SEED=n\.\n"
        rf"{RUNNER_INFO}Memory tracking is enabled\. Tests will log their memory usage if there's an issue\.\n"
        rf"{RUNNER_INFO}< Final Mem/ Total Mem> <  Peak Mem> \(#Free/Alloc\) :: \[package\.test_name\]\n"
    )
    started = rf"{RUNNER_INFO}Test #(?P<test>[0-9]+) {re.escape(name)} changed state to Running\.\n"
    failed = rf"{RUNNER_INFO}Test #(?P=test) {re.escape(name)} changed state to Failed\.\n"
    if not check_modes.controls():
        raise ValueError("Inbox negative transcript requires controls")
    diagnostics = error_line(MUTANT_SITES[selector], difference)
    if target:
        diagnostics += error_line(REPLAY_SITE, f"inboxproof replay failed at {target}")
    # Reply setup can print its synthetic workflow ID during the selected test.
    fixture = r"(?:chat-test\n)?" if target and target.startswith("reply/") else ""
    bodies = [f"{started}{fixture}{diagnostics}"]
    if selector == "nonexistent":
        # Odin timestamps worker diagnostics at emission and state notices when
        # the runner handles the event, then sorts the logs by timestamp. The
        # pinned unknown-selector capture has its sole error before Running.
        bodies.append(f"{diagnostics}{started}")
    finished = rf"\n*Finished 1 test in {native_tests._ELAPSED}\. The test failed\.[ \t]*\n"
    # Odin's footer repeats the first error. The live diagnostic is mandatory
    # even when the runner includes this exact terminal copy.
    footer = re.escape(f" - {name} \t{difference}\n")
    require(any(re.fullmatch(rf"(?:{header})?{body}{failed}{finished}(?:{footer})?\n*", raw) for body in bodies),
            f"wrong Inbox negative transcript for {selector}")


def mutant_child(selector, argv):
    """Retain the raw testing transcript and an exact diagnostic verdict."""
    if not check_modes.controls():
        raise ValueError("Inbox mutant child requires controls")
    require(selector in {item[0] for item in ledger.MUTANTS} and os.environ.get(MUTANT_ENV) == selector,
            "unplanned Inbox mutant")
    result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
    sys.stdout.buffer.write(result.stdout)
    sys.stdout.buffer.flush()
    negative_log(selector, result.returncode, result.stdout.decode())
    print(f"inboxproof checked mutant {selector}", flush=True)
    return result.returncode


def native_environment(work):
    home, tmp = work / "home", work / "tmp"
    home.mkdir(mode=0o700, parents=True)
    tmp.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp),
           "PATH": os.defpath, "LC_ALL": "C", "NO_COLOR": "1", "OTEL_SDK_DISABLED": "true"}
    for kind in ("CONFIG", "DATA", "CACHE", "STATE"):
        folder = home / kind.lower()
        folder.mkdir(mode=0o700)
        env[f"XDG_{kind}_HOME"] = str(folder)
    return env


def native_plan(directory, scratch, modes, odin, build_env):
    products = directory / "products/T"
    alternate = directory / "products/history"
    prefixes = directory.parent / "prefixes"
    uses = tuple(dispatch.Use(f"{model.stem}-{kind}", root=products)
                 for model in ledger.MODELS for kind in ("named", "sim"))
    commands, mutations = [], []
    for mode in modes:
        output = directory.parent / mode
        binary = output / "inbox-tests"
        graph = output / "dependencies.json"
        seal = output / "inputs.json"
        build = (
            str(odin), "build", "odin/cmd/noko", "-build-mode:test", f"-o:{mode}", "-vet",
            "-vet-packages:main", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
            "-custom-attribute:raven_checked,raven_wrap", "-define:NOKO_INBOXPROOF=true",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            native_tests.STATE_LOG, f"-out:{binary}", "-export-dependencies:json",
            f"-export-dependencies-file:{graph}",
        )
        commands.append(dispatch.Command(f"{mode}-build", build, ROOT, tuple(build_env.items()), (),
                                         1800, outputs=(binary, graph), mode=mode))

        def command(label, names, peer="", *, kind="", mutant="", archive=False):
            work = scratch / mode / label
            env = native_environment(work)
            tests = tuple(f"main.{name}" for name in names)
            child = (str(binary), "-tests:" + ",".join(tests))
            if peer == "transport":
                child = (sys.executable, "-B", str(ROOT / "tests/eventrelay/loopback.py"), "--", *child)
            elif peer:
                replay = ("--replay",) if peer == "replay" else ()
                child = (sys.executable, "-B", str(HERE / "loopback.py"), *replay, "--", *child)
            if kind:
                env[ITF_ENV] = str(products)
            select = f"{FIXTURE_FAILURE}|{CORPUS_LINE}|{VERDICT_LINE}"
            lines = corpus_lines(kind) if kind else ()
            if mutant and check_modes.controls():
                env[MUTANT_ENV] = mutant
                child = (sys.executable, "-B", str(HERE / "check.py"), "--mutant-child", mutant, *child)
                lines = (f"inboxproof checked mutant {mutant}",)
            # Dispatch requires a nonempty selection of expected lines. Plain
            # runs are already covered by the exact native transcript oracle.
            inputs = (binary, graph, seal)
            products_used = uses if kind else ()
            if kind:
                inputs += (directory.parent / "corpus.json",)
            if archive:
                env.update({HISTORY_ENV: str(alternate), PREFIX_ENV: str(prefixes)})
                select = history.HISTORY_SELECT
                lines = history.completions("history", ledger.HISTORY_FILES, total=True)
                inputs += (directory.parent / "alignment.json",
                           *(prefixes / name for name, _ in ledger.HISTORY_FILES[1:]))
                products_used = (dispatch.Use(ledger.HISTORY_ORIGIN, root=alternate),)
            return dispatch.Command(f"{mode}-{label}", child, work, tuple(env.items()),
                                    inputs, 300, products=products_used,
                                    mode=mode, exit=int(bool(mutant)), tests=tests,
                                    select=select if lines else "", lines=lines)

        for label, _, peer, names in ledger.NATIVE:
            commands.append(command(label, names, peer))
        commands.append(command("inventory", (ledger.INVENTORY,), kind="inventory"))
        commands.append(command("history", (ledger.HISTORY,), archive=True))
        baseline = command("baseline", (ledger.REPLAY,), "replay", kind="replay")
        if check_modes.controls():
            negative = tuple(command(selector, (ledger.REPLAY,), "replay", kind="replay", mutant=selector)
                             for selector, _, _ in ledger.MUTANTS)
            restored = command("restored", (ledger.REPLAY,), "replay", kind="replay")
            commands.extend((baseline, *negative, restored))
            mutations.append(dispatch.Mutation(f"{mode}-comparators", (baseline.label,),
                                              tuple(entry.label for entry in negative),
                                              (restored.label,), env_key=MUTANT_ENV))
        else:
            commands.append(baseline)
    return tuple(commands), tuple(mutations)


def build_closure(output):
    graph = output / "dependencies.json"
    data = dispatch._decode(dispatch._read(graph, data=True, limit=16 * 1024 * 1024)[1])
    require(type(data) is dict, "missing compiler dependency graph")
    paths = set()
    for key in ("source_files", "load_files"):
        require(type(data.get(key)) is list, f"missing compiler dependency vector: {key}")
        for value in data[key]:
            require(type(value) is str and "\0" not in value, f"invalid compiler dependency: {value!r}")
            path = Path(value)
            require(path.is_absolute() and ".." not in path.parts, f"invalid compiler input: {path}")
            paths.add(path)
    resolved = {path.resolve(strict=True) for path in paths}
    for source in ("events_inboxproof_darwin_test.odin", "events_inboxproof_reply_replay_darwin_test.odin",
                   "events_inboxproof_relay_replay_darwin_test.odin", "events_relay_darwin.odin"):
        require((ODIN_ROOT / source).resolve() in resolved,
                f"missing required compiler input: {source}")
    paths.add(ROOT / "vendor/hako/lib/libhako_sqlite.a")
    return [dispatch._resolved(path) for path in sorted(paths)]


class InboxDispatch(dispatch.Dispatch):
    """Add Odin's concrete dependency closure to the command evidence."""

    def __init__(self, *args, bundle, **kwargs):
        self.bundle = bundle
        self.closures = {}
        self.corpus = None
        self.alignment = None
        super().__init__(*args, **kwargs)

    def produce(self, label):
        super().produce(label)
        producer = self._producers[label]
        if producer.argv[0] == "quint":
            origin = self._done["producers"][label]["origin"]
            log = origin["streams"]["stdout"]
            try:
                formal_transcript(producer, dispatch._intact(log, data=True))
            except ValueError as error:
                raise dispatch.Rejected(f"{error}; complete Rust log: {log['path']}") from error

    def corpus_body(self):
        sources, rows = [], []
        root = self.directory / "products"
        dispatch._directory(root, ("T", "history"))
        dispatch._directory(root / "T", ("reply", "relay"))
        product_labels = {label for label, record in self._done["producers"].items() if record["products"]}
        expected = {f"{model.stem}-{kind}" for model in ledger.MODELS for kind in ("named", "sim")}
        require(product_labels == expected | {ledger.HISTORY_ORIGIN}, "unaccounted Inbox product lanes")
        for label, producer in self._done["producers"].items():
            if label not in expected:
                continue
            sources.append({key: producer[key] for key in ("label", "origin", "tracePlan", "inputs")})
            for item in producer["products"]:
                relative = Path(item["file"]["path"]).relative_to(root / "T")
                rows.append((relative.as_posix(), item["rows"], item["file"]))
        require(tuple((name, count) for name, count, _ in rows) == ledger.trace_rows(),
                "restored Inbox corpus disagrees with the frozen row ledger")
        return {"sources": sources, "products": rows}

    def freeze_corpus(self):
        self.corpus = dispatch._write(self.directory.parent / "corpus.json",
                                      dispatch._json(self.corpus_body()))

    def history_body(self, *, create=False):
        self.bundle.revalidate()
        corpus = self.corpus_body()
        require(dispatch._intact(self.corpus, private=True, data=True) == dispatch._json(corpus),
                "stale Inbox corpus evidence")
        producer = self._done["producers"][ledger.HISTORY_ORIGIN]
        alternate, = producer["products"]
        alternate_name, alternate_rows = ledger.HISTORY_FILES[0]
        root = self.directory / "products/history"
        dispatch._directory(root, (alternate_name,))
        require((alternate["name"], alternate["run"], alternate["rows"], alternate["file"]["path"])
                == (alternate_name, ledger.HISTORY_RUN, alternate_rows, str(root / alternate_name)),
                "wrong managed Inbox alternate product")
        named = {name: entry for name, _, entry in corpus["products"] if name.startswith("reply/named/")}
        compared, derived = self.bundle.align(named, alternate["file"])
        prefixes = self.directory.parent / "prefixes"
        if create:
            dispatch._mkdir(prefixes)
        products = []
        for name, (rows, raw) in derived.items():
            path = prefixes / name
            if create:
                descriptor = dispatch._write(path, raw)
            else:
                descriptor, content = dispatch._read(path, data=True, limit=ledger.MAX_TRACE_BYTES, private=True)
                require(content == raw, f"stale or forged Inbox prefix: {name}")
            products.append({"name": name, "rows": rows, "source": history.PREFIX_SOURCES[name], "file": descriptor})
        history.closed_tree(prefixes, derived, private=True)
        self.bundle.revalidate()
        return {"comparisons": compared, "prefixes": products, "origin": producer,
                "manifest": self.bundle.copies["manifest.json"], "audit": self.bundle.copies["audit.json"]}

    def freeze_history(self):
        self.alignment = dispatch._write(self.directory.parent / "alignment.json",
                                         dispatch._json(self.history_body(create=True)))

    def check_history(self):
        body = self.history_body()
        require(dispatch._intact(self.alignment, private=True, data=True) == dispatch._json(body),
                "stale Inbox alignment evidence")

    def invoke(self, label):
        mode, action = label.split("-", 1)
        output = self.directory.parent / mode
        if action == "build":
            super().invoke(label)
            inputs = build_closure(output)
            self.closures[mode] = dispatch._write(output / "inputs.json", dispatch._json(inputs))
        else:
            traces = self._commands[label].products
            if traces:
                dispatch._intact(self.corpus, private=True)
            if action == "history":
                self.check_history()
            self.check_closure(mode)
            super().invoke(label)
            self.check_closure(mode)
            if action == "history":
                self.check_history()
                result = self._done["commands"][label]
                history.history_log(dispatch._intact(result["log"], private=True, data=True), result["exit"])
            if traces:
                dispatch._intact(self.corpus, private=True)

    def check_closure(self, mode):
        require(dispatch._intact(self.closures[mode], private=True, data=True)
                == dispatch._json(build_closure(self.directory.parent / mode)),
                f"stale Inbox compiler dependency closure: {mode}")


def output_root(raven):
    output = os.environ.get("RAVEN_OUTPUT_DIR")
    if output is None:
        output = subprocess.check_output((str(raven), "home"), cwd=ROOT, timeout=30, text=True).strip()
    require(output and Path(output).is_absolute(), "an absolute Raven output root is required")
    return Path(output).resolve(strict=True)


def veil_ready(raven, evidence, env):
    path = evidence / "readiness"
    dispatch._mkdir(path)
    command = dispatch.Command("veil-ready", (str(raven), "veil", "install", "--check"), ROOT,
                               tuple(env.items()), (raven,), 180)
    tool = dispatch._resolved(raven)
    result = dispatch._foreground(command, path)
    return {"result": result, "outcome": dispatch._describe(path / "outcome.json", private=True),
            "argv": command.argv, "tool": tool,
            "environment": {key: dispatch._digest(value.encode()) for key, value in env.items()}}


def check_readiness(readiness, raven, evidence, env):
    require(readiness is not None, "missing Veil readiness")
    result = readiness["result"]
    require(readiness["argv"] == (str(raven), "veil", "install", "--check")
            and readiness["tool"] == dispatch._resolved(raven)
            and readiness["environment"] == {key: dispatch._digest(value.encode()) for key, value in env.items()}
            and result["log"]["path"] == str(evidence / "readiness/child.log")
            and readiness["outcome"]["path"] == str(evidence / "readiness/outcome.json")
            and dispatch._intact(readiness["outcome"], private=True, data=True) == dispatch._json(result),
            "wrong Veil readiness invocation or outcome")
    log = dispatch._intact(result["log"], private=True, data=True)
    require(result["state"] == "exited" and type(result["exit"]) is int and result["exit"] == 0
            and log.endswith(b"\n") and re.search(rb"^ready\b", log, re.M),
            f"Veil readiness failed ({result['exit']}): {result['log']['path']}")


def aggregate(run, completion, readiness, raven, ready_env, policy, revision):
    require(dispatch._policy() == policy, "Inbox policy changed during dispatch")
    current = dispatch.revalidate(completion, checkout=ROOT, owner=run.owner, revision=revision)
    check_readiness(readiness, raven, run.directory.parent, ready_env)
    run.check_history()
    required = {phase: list(planned) for phase, planned in (
        ("producers", run._producers), ("commands", run._commands), ("mutations", run._mutations))}
    require(current["plan"] == required and current["policy"] == policy, "wrong Inbox aggregate plan")
    for phase, labels in required.items():
        require(dispatch._json(current[phase]) == dispatch._json([run._done[phase][label] for label in labels]),
                f"stale Inbox {phase} evidence")
    for producer in current["producers"]:
        if run._producers[producer["label"]].argv[0] == "quint":
            raw = dispatch._intact(producer["origin"]["streams"]["stdout"], data=True)
            formal_transcript(run._producers[producer["label"]], raw)

    records = {entry["label"]: entry for entry in current["commands"]}
    witnesses = {}
    for mode in policy["modes"]:
        run.check_closure(mode)
        witnesses[mode] = {}
    for label, command in run._commands.items():
        outcome = records[label]
        if command.tests:
            raw = dispatch._intact(outcome["log"], private=True, data=True)
            require(raw.endswith(b"\n"), f"incomplete native transcript: {label}")
            dispatch._check_output(command, outcome["exit"], raw.decode(errors="replace"))
        action = label.split("-", 1)[1]
        if action == "history":
            history.history_log(raw, outcome["exit"])
            witnesses[command.mode][action] = outcome["log"]
        if action in {selector for selector, _, _ in ledger.MUTANTS}:
            receipt = f"inboxproof checked mutant {action}\n".encode()
            require(raw.endswith(receipt), f"incomplete Inbox mutant receipt: {label}")
            negative_log(action, outcome["exit"], raw[:-len(receipt)].decode())
        if action in ("baseline", "restored"):
            named = [line for line in raw.decode(errors="replace").splitlines() if line.startswith("inboxproof replay reply/named/")]
            require(tuple(named) == history.completions("replay", history.REPLY_NAMED),
                    f"missing current named Inbox history completions: {label}")
            witnesses[command.mode][action] = {"log": outcome["log"], "completions": named}
    for witness in witnesses.values():
        require(witness.keys() == {"history", "baseline", "restored"}, "incomplete Inbox history execution")
    return {"version": 1, "status": "complete", "revision": revision, "policy": policy,
            "current": completion, "readiness": readiness, "closures": run.closures,
            "corpus": run.corpus, "alignment": run.alignment, "history": witnesses,
            "manifest": run.bundle.copies["manifest.json"], "audit": run.bundle.copies["audit.json"],
            "required": required, "blocked": []}


def publish(evidence, body, recheck):
    """Publish a synced complete file exclusively, then verify its visible bytes."""
    path = evidence / "stage.json"
    pending = evidence / ".stage.pending"
    raw = history.canonical(body)
    stream = dispatch._open_new(pending)
    linked = False
    try:
        with stream:
            stream.write(raw)
            dispatch._sync(stream)
        fd = os.open(evidence, os.O_RDONLY | os.O_DIRECTORY)
        try:
            recheck()
            os.link(pending, path)
            linked = True
            pending.unlink()
            os.fsync(fd)
            _, reread = dispatch._read(path, data=True, private=True, limit=len(raw))
            require(reread == raw, f"invalid published Inbox aggregate: {path}")
            published = history.canonical_document(reread)
            require(published["version"] == 1 and published["status"] == "complete" and published["blocked"] == [],
                    f"incomplete published Inbox aggregate: {path}")
        except BaseException:
            if linked:
                path.unlink()
                os.fsync(fd)
            raise
        finally:
            os.close(fd)
    finally:
        pending.unlink(missing_ok=True)


def stage():
    require(sys.platform == "darwin", "Inbox differential replay requires Darwin")
    os.chdir(ROOT)
    require(not git("status", "--porcelain", "--untracked-files=all"), "Inbox dispatch requires a clean candidate")
    revision = git("rev-parse", "HEAD")
    check_declarations(ROOT)
    require(history.hex_id(ledger.AUDIT_SHA256), "independent Inbox history audit is not pinned")
    formal = dispatch._origin().formal
    raven, owner = formal.selected_raven()
    require(formal.selected_revision(owner) == ledger.CURRENT_RAVEN_PIN,
            "Inbox requires the reviewed Raven revision")
    odin = shutil.which("odin")
    require(odin is not None, "prepared Odin compiler is unavailable")
    openssl = shutil.which("openssl", path=os.defpath)
    require(openssl is not None, "system OpenSSL is unavailable for loopback TLS")
    evidence = Path(tempfile.mkdtemp(prefix="inboxproof-", dir=output_root(raven)))
    print(f"Inbox proof evidence: {evidence}", flush=True)
    policy = dispatch._policy()
    modes = policy["modes"]
    producers = ledger.formal_plan()
    bundle = history.Bundle(HERE / "regressions/v1", evidence / "archive")
    with tempfile.TemporaryDirectory(prefix="run.", dir=build_dir(ROOT)) as raw:
        scratch = Path(raw)
        build_env = native_environment(scratch / "compiler")
        for key in ("PATH", "ODIN_ROOT", "SDKROOT", "DEVELOPER_DIR", "MACOSX_DEPLOYMENT_TARGET"):
            if key in os.environ:
                build_env[key] = os.environ[key]
        for mode in modes:
            dispatch._mkdir(evidence / mode)
        directory = evidence / "current"
        commands, mutations = native_plan(directory, scratch, modes, Path(odin).absolute(), build_env)
        inputs = (
            HERE / "inventory.py", HERE / "check.py", HERE / "history.py", HERE / "loopback.py",
            ROOT / "docs/migration/inboxproof-history.md", ROOT / "docs/migration/proof-dispatch-integration.md",
            ROOT / "tests/eventrelay/loopback.py", Path(sys.executable).absolute(),
            Path(openssl), raven, *bundle.inputs(),
        )
        run = InboxDispatch(directory, checkout=ROOT, owner="inboxproof-current", revision=revision,
                            inputs=inputs, producers=producers, commands=commands, mutations=mutations,
                            bundle=bundle)
        ready_env = dict(os.environ, TMPDIR=raw, TMP=raw, TEMP=raw)
        readiness = None
        for producer in producers:
            if readiness is None and producer.argv[:3] == ("raven", "quint", "verify"):
                readiness = veil_ready(raven, evidence, ready_env)
                check_readiness(readiness, raven, evidence, ready_env)
            print(f"Inbox formal {producer.label}", flush=True)
            run.produce(producer.label)
        run.freeze_corpus()
        run.freeze_history()
        for mode in modes:
            mutation = next(item for item in mutations if item.label == f"{mode}-comparators")
            for command in commands:
                if command.mode == mode and command.label not in (*mutation.baseline, *mutation.mutant, *mutation.restored):
                    print(f"Inbox native {command.label}", flush=True)
                    run.invoke(command.label)
            print(f"Inbox native {mutation.label}", flush=True)
            run.mutate(mutation.label)
        completion = run.finish()

    def recheck():
        require(dispatch._policy() == policy and git("rev-parse", "HEAD") == revision
                and not git("status", "--porcelain", "--untracked-files=all"),
                "Inbox candidate or policy changed during dispatch")

    body = aggregate(run, completion, readiness, raven, ready_env, policy, revision)
    publish(evidence, body, recheck)
    print(f"Inbox gate complete: {evidence / 'stage.json'}", flush=True)
    return 0


def main(argv):
    try:
        if len(argv) > 2 and argv[0] == "--mutant-child":
            return mutant_child(argv[1], argv[2:])
        require(not argv, "usage: python3 -B tests/inboxproof/check.py")
        return stage()
    except (OSError, ValueError, TypeError, KeyError, RecursionError, native_tests.Rejected,
            subprocess.SubprocessError) as error:
        print(f"Inbox proof: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
