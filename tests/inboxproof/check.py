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
sys.path.insert(0, str(ROOT / "tests"))

import native_tests
import proof_dispatch as dispatch
from odin_paths import build_dir

import inventory as ledger


ITF_ENV = "NOKO_INBOXPROOF_ITF"
MUTANT_ENV = "NOKO_INBOXPROOF_MUTANT"
FIXTURE_FAILURE = r".*(?:inboxproof relay fixture:|relay fixture:|inboxproof control survived).*"
CORPUS_LINE = r"inboxproof (?:inventory|replay)\b.*"
VERDICT_LINE = r"inboxproof checked mutant .*"
ODIN_ROOT = ROOT / "odin/cmd/noko"
HISTORY_BLOCKERS = (
    "iprun1: original prune_run and both original streams, archived probe and full comparison log",
    "iprun3: original reply/sim/0 and log, archived probe, and current production replay of the paired 61-row input stream",
)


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
    roster["events_inboxproof_darwin"].extend((ledger.REPLAY, ledger.INVENTORY))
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
    }[producer.label]
    passed = re.findall(r"^ +ok (\w+) passed [1-9][0-9]* test\(s\) *$", output, re.M)
    totals = re.findall(r"^ *(\d+) passing(?: \(.+\))? *$", output, re.M)
    require(sorted(passed) == sorted(expected) and totals == [str(len(expected))]
            and not re.search(r"^ *\d+ (?:failed|failing)\b|^ *\d+\) \w+ failed\b", output, re.M),
            f"missing, repeated or failed Rust directed case: {producer.label}")


def negative_log(selector, status, output):
    """Check the first scalar difference before emitting a stable receipt line."""
    native_tests.failed_only(f"main.{ledger.REPLAY}", status, output)
    raw = re.sub(r"\x1b\[[0-9;]*m", "", output)
    require(raw.endswith("\n"), "incomplete Inbox negative transcript")
    require(not re.search(FIXTURE_FAILURE, raw, re.M) and not re.search(f"^{CORPUS_LINE}", raw, re.M)
            and not re.search(f"^{VERDICT_LINE}", raw, re.M), "unexpected Inbox negative output")
    _, difference, target = next(item for item in ledger.MUTANTS if item[0] == selector)
    markers = tuple(
        re.findall(r"(?:\b(?:reply|relay)/\S+\.itf\.json row \d+\b.*"
                   r"|\binboxproof replay failed at .*|\bunknown inboxproof mutant\b.*)$", raw, re.M)
    )
    wanted = (difference, f"inboxproof replay failed at {target}") if target else (difference,)
    require(markers == wanted, f"wrong first Inbox difference for {selector}: {markers!r}")


def mutant_child(selector, argv):
    """Retain the raw testing transcript and an exact diagnostic verdict."""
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
    products = directory / "products"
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

        def command(label, names, peer="", *, kind="", mutant=""):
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
            if mutant:
                env[MUTANT_ENV] = mutant
                child = (sys.executable, "-B", str(HERE / "check.py"), "--mutant-child", mutant, *child)
                lines = (f"inboxproof checked mutant {mutant}",)
            # Dispatch requires a nonempty selection of expected lines. Plain
            # runs are already covered by the exact native transcript oracle.
            inputs = (binary, graph, seal)
            if kind:
                inputs += (directory.parent / "corpus.json",)
            return dispatch.Command(f"{mode}-{label}", child, work, tuple(env.items()),
                                    inputs, 300, products=uses if kind else (),
                                    mode=mode, exit=int(bool(mutant)), tests=tests,
                                    select=select if lines else "", lines=lines)

        for label, _, peer, names in ledger.NATIVE:
            commands.append(command(label, names, peer))
        commands.append(command("inventory", (ledger.INVENTORY,), kind="inventory"))
        baseline = command("baseline", (ledger.REPLAY,), "replay", kind="replay")
        negative = tuple(command(selector, (ledger.REPLAY,), "replay", kind="replay", mutant=selector)
                         for selector, _, _ in ledger.MUTANTS)
        restored = command("restored", (ledger.REPLAY,), "replay", kind="replay")
        commands.extend((baseline, *negative, restored))
        mutations.append(dispatch.Mutation(f"{mode}-comparators", (baseline.label,),
                                          tuple(entry.label for entry in negative),
                                          (restored.label,), env_key=MUTANT_ENV))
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
    paths.add(ROOT / "vendor/hako/.raven/libhako_sqlite.a")
    return [dispatch._resolved(path) for path in sorted(paths)]


class InboxDispatch(dispatch.Dispatch):
    """Add Odin's concrete dependency closure to the command evidence."""

    def __init__(self, *args, **kwargs):
        self.closures = {}
        self.corpus = None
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

    def freeze_corpus(self):
        sources, rows = [], []
        for producer in self._done["producers"].values():
            if not producer["products"]:
                continue
            sources.append({key: producer[key] for key in ("label", "origin", "tracePlan", "inputs")})
            for item in producer["products"]:
                relative = Path(item["file"]["path"]).relative_to(self.directory / "products")
                rows.append((relative.as_posix(), item["rows"], item["file"]))
        require(tuple((name, count) for name, count, _ in rows) == ledger.trace_rows(),
                "restored Inbox corpus disagrees with the frozen row ledger")
        self.corpus = dispatch._write(self.directory.parent / "corpus.json",
                                      dispatch._json({"sources": sources, "products": rows}))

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
            self.check_closure(mode)
            super().invoke(label)
            self.check_closure(mode)
            if traces:
                dispatch._intact(self.corpus, private=True)

    def check_closure(self, mode):
        inputs = dispatch._decode(dispatch._intact(self.closures[mode], private=True, data=True))
        for entry in inputs:
            dispatch._check_input(entry)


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
    result = dispatch._foreground(command, path)
    log = dispatch._intact(result["log"], private=True, data=True)
    require(result["exit"] == 0 and log.endswith(b"\n") and re.search(rb"^ready\b", log, re.M),
            f"Veil readiness failed ({result['exit']}): {result['log']['path']}")
    return result


def stage():
    require(sys.platform == "darwin", "Inbox differential replay requires Darwin")
    os.chdir(ROOT)
    require(not git("status", "--porcelain", "--untracked-files=all"), "Inbox dispatch requires a clean candidate")
    revision = git("rev-parse", "HEAD")
    check_declarations(ROOT)
    formal = dispatch._origin().formal
    raven, owner = formal.selected_raven()
    require(formal.selected_revision(owner) == ledger.RAVEN_PIN, "Inbox requires the reviewed Raven revision")
    odin = shutil.which("odin")
    require(odin is not None, "prepared Odin compiler is unavailable")
    openssl = shutil.which("openssl", path=os.defpath)
    require(openssl is not None, "system OpenSSL is unavailable for loopback TLS")
    evidence = Path(tempfile.mkdtemp(prefix="inboxproof-", dir=output_root(raven)))
    print(f"Inbox proof evidence: {evidence}", flush=True)
    modes = dispatch.check_modes.select(("none", "speed"))
    producers = ledger.formal_plan()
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
            HERE / "inventory.py", HERE / "check.py", HERE / "loopback.py",
            ROOT / "tests/eventrelay/loopback.py", Path(sys.executable).absolute(),
            Path(openssl), raven,
        )
        run = InboxDispatch(directory, checkout=ROOT, owner="inboxproof-current", revision=revision,
                            inputs=inputs, producers=producers, commands=commands, mutations=mutations)
        readiness = None
        for producer in producers:
            if readiness is None and producer.argv[:3] == ("raven", "quint", "verify"):
                readiness = veil_ready(raven, evidence, dict(os.environ, TMPDIR=raw, TMP=raw, TEMP=raw))
            print(f"Inbox formal {producer.label}", flush=True)
            run.produce(producer.label)
        run.freeze_corpus()
        for mode in modes:
            mutation = next(item for item in mutations if item.label == f"{mode}-comparators")
            for command in commands:
                if command.mode == mode and command.label not in (*mutation.baseline, *mutation.mutant, *mutation.restored):
                    print(f"Inbox native {command.label}", flush=True)
                    run.invoke(command.label)
            print(f"Inbox native {mutation.label}", flush=True)
            run.mutate(mutation.label)
        require(git("rev-parse", "HEAD") == revision and not git("status", "--porcelain", "--untracked-files=all"),
                "Inbox candidate changed during dispatch")
        completion = run.finish()
        dispatch.revalidate(completion, checkout=ROOT, owner="inboxproof-current", revision=revision)
        for mode in modes:
            run.check_closure(mode)

        # The reviewed historical probes and original bytes are in external
        # coordinator custody. Current products cannot stand in for either.
        dispatch._write(evidence / "stage.json", dispatch._json({
            "status": "incomplete", "revision": revision, "current": completion,
            "readiness": readiness, "closures": run.closures, "corpus": run.corpus, "blocked": HISTORY_BLOCKERS,
            "archivePins": {"iprun3.log": ledger.HISTORICAL_LOG, "reply/sim/0.itf.json": ledger.HISTORICAL_SIM_ZERO},
        }))
    print(f"Inbox gate incomplete; current evidence and archive prerequisites: {evidence / 'stage.json'}",
          file=sys.stderr)
    return 1


def main(argv):
    try:
        if len(argv) > 2 and argv[0] == "--mutant-child":
            return mutant_child(argv[1], argv[2:])
        require(not argv, "usage: python3 -B tests/inboxproof/check.py")
        return stage()
    except (OSError, ValueError, TypeError, KeyError, native_tests.Rejected, subprocess.SubprocessError) as error:
        print(f"Inbox proof: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
