"""Supplement the Riela proof, package tests and 1,000 public API replays."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "odin/runstore"
TESTS = PACKAGE / "tests"
sys.path.insert(0, str(ROOT / "odin/runhost"))
sys.path.insert(0, str(PACKAGE))
sys.path.insert(0, str(TESTS))
from scratch import active_run, fixture_cwd
import contention
import cuts
import mutations
import publication_link
import replay_control
import replay_records
import replay_stage
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
DIRECTED = {
    "finish": "acquire contend create beforeSelect reserve stale dispatch late complete inspect",
    "interrupted": "acquire create loseAck resolve takeover dispatch complete",
    "replace": "acquire create reserve close takeover dispatch close takeover inspect",
    "terminal": "acquire create reserve dispatch complete close takeover damage inspect",
    "missed": "acquire create loseAckMiss resolve takeover reserve dispatch completeOk inspect",
    "succeeded": "acquire create reserve dispatch completeOk inspect",
    "cleanup": "acquire create lateFail dispatch close takeover close",
    "pending_cleanup": "acquire create beforeSelect lateFail dispatch close takeover close"
}


def statfs_binding(source):
    """True when arm64 binds the plain fstatfs, every other target the 64-bit
    inode symbol, and nothing else in `source` binds either."""
    choice = re.search(r"^when ODIN_ARCH == \.arm64 \{\n(.*?)^\} else \{\n(.*?)^\}", source, re.M | re.S)
    symbol = re.compile(r'link_name="(fstatfs[^"]*)"')
    return (choice is not None and symbol.findall(choice[1]) == ["fstatfs"] and
            symbol.findall(choice[2]) == ["fstatfs$INODE64"] and len(symbol.findall(source)) == 2)


def statfs_controls():
    """The binding, and that the guard refuses the unconditional symbol and the
    swapped choice."""
    source = (PACKAGE / "io_darwin.odin").read_text()
    if not statfs_binding(source):
        raise ValueError("the fstatfs symbol is not chosen by target")
    unconditional = re.sub(r"^when ODIN_ARCH == \.arm64 \{\n.*?^\} else \{\n.*?^\}",
                           'foreign libc {\n @(link_name="fstatfs") io_fstatfs :: proc "c" () ---\n}',
                           source, flags=re.M | re.S)
    swapped = source.replace("ODIN_ARCH == .arm64", "ODIN_ARCH != .arm64")
    for what, control in (("unconditional", unconditional), ("swapped", swapped)):
        if control == source or statfs_binding(control):
            raise ValueError("the %s fstatfs binding passes" % what)


def deferred_clear(source, name):
    """Whether a `defer` statement in Odin `source` assigns the variable `name`.
    Such an assignment to a named result runs after the result was copied and
    changes nothing. Writing through a pointer or to a field is not one."""
    code = re.sub(r'//[^\n]*|"(?:\\.|[^"\\\n])*"|`[^`]*`', "", source)
    assigns = re.compile(r"(?<![.&^\w])%s\b\s*(?:,[^=:\n]*)?=(?!=)" % re.escape(name))
    for found in re.finditer(r"\bdefer\b", code):
        depth, end = 0, found.end()
        while end < len(code) and (depth or code[end] != "\n"):
            depth += {"(": 1, "[": 1, "{": 1, ")": -1, "]": -1, "}": -1}.get(code[end], 0)
            end += 1
        if assigns.search(code[found.end():end]):
            return True
    return False


# The forms that were removed, each with the name it assigned, and forms that
# must stay allowed.
DEFERRED_CLEARS = (
    ("successor", "defer if result.status.reason != .None {\n  // why\n  successor = {}\n  wipe(scratch)\n }\n"),
    ("successor", "defer if reason != .None && scratch != nil {\n  mem.zero_explicit(scratch, 1)\n  successor = {}\n }\n"),
    ("successor", "defer if x != (Stamp{}) {successor = {}}\n"),
    ("successor", "defer successor, reason = {}, .IO\n"),
    ("stamp", "defer if result.status.reason != .None && out != nil {\n  mem.zero_explicit(out, 1)\n  stamp = {}\n }\n"),
    ("out", "defer if reason != .None {\n  out = {}\n  wipe(a)\n }\n"),
    ("head", "defer if status.reason != .None {\n  head = nil\n  stamp = {}\n }\n"),
    ("chain", "defer if status.reason != .None {head = nil\n  chain = {}}\n"),
    ("summary", "defer if status.reason != .None {summary = {}}\n"),
)
PERMITTED_SOURCES = (
    "defer if result.status.reason != .None {mem.zero_explicit(scratch, 1)}\n successor = installed\n",
    "defer if successor == (Stamp{}) {wipe()}\n",
    "defer close(fd) // successor = {}\n successor = {}\n",
    "defer if stamp != (Stamp{}) && head == nil {wipe(out)}\n head, stamp = candidate, installed\n",
    "defer if !moved {\n  local.head = nil\n  head, ok := f()\n  release(&local)\n }\n",
    "defer if reason != .None {out^ = {}}\n",
)
# The named results of each procedure that once cleared them in a defer.
CLEARED = {
    "append_darwin.odin": ("successor",),
    "recover_darwin.odin": ("successor",),
    "window_darwin.odin": ("successor",),
    "reconcile_darwin.odin": ("successor",),
    "family_darwin.odin": ("successor", "stamp"),
    "create_darwin.odin": ("stamp",),
    "prompt_store_darwin.odin": ("successor", "stamp", "out", "head", "chain", "summary"),
    "review_store_darwin.odin": ("successor", "stamp", "head", "summary"),
}


def successor_controls():
    names = {name for name, _ in DEFERRED_CLEARS}
    if (not all(deferred_clear(source, name) for name, source in DEFERRED_CLEARS) or
            any(deferred_clear(source, name) for source in PERMITTED_SOURCES for name in names)):
        raise ValueError("the deferred result control judges its own examples wrongly")
    for file, cleared in CLEARED.items():
        source = (PACKAGE / file).read_text()
        for name in cleared:
            if deferred_clear(source, name):
                raise ValueError("%s assigns %s in a defer" % (file, name))


# The one result line of `quint run` in Quint 0.35, without terminal colours.
SAMPLED_OK = re.compile(r"\[ok\] No violation found \(\d+ms at \d+ traces/second\)\.")


def sampled_safe(output):
    """Require exactly one whole positive result line and no other verdict or
    error, in a complete output. The caller refuses a nonzero exit."""
    lines = re.sub(r"\x1b\[[0-9;]*m", "", output).split("\n")
    mentions = [line for line in lines if "No violation found" in line]
    verdicts = [line for line in lines if re.match(r"\s*(\[[a-z]+\]|error:)", line)]
    if (lines[-1] != "" or len(mentions) != 1 or verdicts != mentions or
            not SAMPLED_OK.fullmatch(mentions[0])):
        raise ValueError(f"publication invariant result: {output[-600:]!r}")


def sampled_controls():
    ok = "[ok] No violation found (25696ms at 39 traces/second).\n"
    hints = "Trace length statistics: max=61, min=61, average=61.00\nUse --verbosity to produce more (or less) output.\n"
    sampled_safe(ok + hints)
    sampled_safe("\x1b[32m[ok]\x1b[39m No violation found \x1b[90m(12ms at 9 traces/second).\x1b[39m\n" + hints)
    for bad in ("", "No violation found\n", 'error: expected "[ok] No violation found (1ms at 1 traces/second)."\n',
                "  detail: " + ok, ok[:-1], ok[:ok.index("traces")] + "\n", ok + ok,
                ok + "[violation] Found an issue (3ms at 2 traces/second).\n", ok + "error: Invariant violated\n",
                "[error] Runtime error (3ms at 2 traces/second).\n" + ok,
                "[warning] No violation found, but no trace reached x (1ms at 1 traces/second).\n",
                "[ok] No violation found (5ms).\n"):
        try:
            sampled_safe(bad)
        except ValueError:
            continue
        raise ValueError(f"the sampled invariant control accepted {bad!r}")


def main():
    os.chdir(ROOT)
    statfs_controls()
    successor_controls()
    # The readers of the steps below refuse their synthetic transcripts before
    # anything is built.
    replay_records.controls()
    replay_control.controls()
    cuts.controls()
    sampled_controls()
    contention.controls()
    publication_link.controls()
    mutations.controls()
    evidence = Path(tempfile.mkdtemp(prefix="runstore-check.", dir=ROOT / ".raven"))
    print(evidence, flush=True)
    scratch = active_run()
    binaries = Path(tempfile.mkdtemp(prefix="runstore-bin-", dir=scratch)) if scratch else evidence

    def run(name, *args, cwd=None, **extra):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run(args, stdout=output, stderr=subprocess.STDOUT,
                                    timeout=900, env=dict(os.environ, **extra), cwd=cwd or ROOT)
        print(name, "exit", result.returncode, "log", log, flush=True)
        if result.returncode:
            raise RuntimeError(log.read_text()[-1200:])
        return log.read_text()

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    for name in ("production", "replay", "consumer"):
        package = PACKAGE if name == "production" else PACKAGE / name
        required = "odin/runstate" if name == "production" else "odin/runstore"
        rule = ["--require", "vendor/raven/quint-odin"] if name == "replay" else ["--forbid", "vendor/raven"]
        run(name + "-deps", sys.executable, "-B", deps, package, "--require", required,
            "--forbid", "odin/flowapi", "--forbid", "odin/cmd", *rule)

    pub = PACKAGE / "publication.qnt"
    run("publication-types", "quint", "typecheck", pub)
    witnesses = evidence / "publication.log"
    publication_link.witnessed(run("publication", "quint", "test", pub, "--backend", "rust", "--match", "_run$"))
    bounds = run("publication-samples", "quint", "run", pub, "--backend", "rust",
                 "--invariant", "safe", "--max-steps", "60", "--max-samples", "1000", "--seed", "12345")
    sampled_safe(bounds)

    named = evidence / "named"
    named.mkdir()
    run("directed", "quint", "test", PACKAGE / "model.qnt", "--backend", "rust",
        "--match", "_run$", "--out-itf", named / "{test}-{seq}.itf.json")
    traces = {}
    for key, sequence in DIRECTED.items():
        path, = named.glob(key + "_run-*.itf.json")
        states = json.loads(path.read_text())["states"]
        require([s["inp"]["op"] for s in states] == ["init", *sequence.split()], key)
        traces[key] = path

    lean = run("lean-path", "mise", "which", "lean").strip()
    proofs = PACKAGE / "proofs"
    run("compile", lean, "-R", proofs, "-o", evidence / "Runstore.olean", proofs / "Runstore.lean")
    sizes = run("sizes", lean, "--run", proofs / "Vectors/Sizes.lean", LEAN_PATH=str(evidence)).splitlines()
    require(len(sizes) == 4102 and len(set(sizes)) == len(sizes), "size oracle incomplete")
    # lateFail needs a failed release, which only an instrumented copy injects.
    staged = replay_stage.stage(evidence / "replay-armed")
    for mode in check_modes.select(("none", "speed")):
        def build(name, suffix="", *defines, package=None):
            output = binaries / (name + suffix + "-" + mode)
            run("build-" + output.name, "odin", "build", package or PACKAGE / name,
                "-vet", "-o:" + mode, "-out:" + str(output), *defines)
            return output

        consumer = build("consumer")
        pausing = build("consumer", "-cut", "-define:RUNSTORE_CUT_PAUSE=true")
        native = run("sizes-" + mode, consumer, "vectors").splitlines()
        require(native == sizes, mode + " size differential")
        raced = run("contention-" + mode, sys.executable, "-B", TESTS / "contention.py", consumer, evidence)
        contention.judged(raced)
        # The one cuts run of this mode; publication_link.py judges its log.
        run("cuts-" + mode, sys.executable, "-B", TESTS / "cuts.py", consumer, evidence, pausing)
        linked = run("publication-link-" + mode, sys.executable, "-B", TESTS / "publication_link.py", consumer, evidence,
                     witnesses, evidence / ("cuts-" + mode + ".log"), evidence / ("contention-" + mode + ".log"))
        publication_link.transcript(linked)
        runner = build("replay", package=staged)
        replayed = run("directed-" + mode, runner, *traces.values(), cwd=fixture_cwd())
        require(replay_records.passed(0, replayed, len(traces)), "missing replay")
        controls = run("controls-" + mode, sys.executable, "-B", PACKAGE / "replay_control.py",
                       runner, traces["finish"], evidence / ("controls-" + mode))
        require(controls.splitlines() == ["control %s ok" % name for name in replay_control.NAMES],
                "missing control")

    if fault_controls.wanted("test:runstore", [
            ("unarmed replay", PACKAGE / "replay/main.odin", replay_stage.ARM[0])]):
        # With the injected failure suppressed, both cleanup traces must be refused.
        unarmed = binaries / "replay-unarmed"
        run("build-replay-unarmed", "odin", "build", replay_stage.unarmed(evidence / "replay-unarmed-tree"),
            "-vet", *check_modes.plain(), "-out:" + str(unarmed))
        for key, step in (("cleanup", 3), ("pending_cleanup", 4)):
            command = [str(unarmed), str(traces[key])]
            refused = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, timeout=900, cwd=fixture_cwd())
            (evidence / ("unarmed-" + key + ".log")).write_text(refused.stdout)
            require(replay_records.failed(refused.returncode, refused.stdout, *command, step, "lateFail", "ACTION_REJECTED"),
                    "the %s trace passes without its failed release" % key)

    mutated = run("mutation", sys.executable, "-B", TESTS / "mutations.py",
                  evidence / "mutations", traces["replace"])
    lines = mutated.splitlines()
    if check_modes.controls():
        expected = [f"{test}-{phase} ok" for _, _, _, test in mutations.CASES for phase in mutations.PHASES]
    else:
        notice = (f"test:runstore: {len(mutations.CLEAN_CASES)} fault controls left out; run them with "
                  "ODIN_CHECK_CONTROLS=1 mise run test:runstore")
        require(lines.count(notice) == 1, "missing or repeated fault control notice")
        lines.remove(notice)
        print(notice, flush=True)
        expected = [f"{test}-clean ok" for test in mutations.CLEAN_CASES]
    require(lines == expected, "missing mutation evidence")
    print("Runstore format sizes, directed replays, contention and mutation controls passed")


if __name__ == "__main__":
    main()
