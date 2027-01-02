#!/usr/bin/env python3
"""check.py NOKO SCRATCH: the repaired cases of the plugin, cache, workflow
copy, storage and gmail gates (docs/migration/noko-faults-tools.md, section 6)
without repeating those gates. Every case runs, one line each, and any failure
exits 1. Run inside `raven builds run`: the gmail runners are built here.
"""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

TIMEOUT = 1800
# Parts that may run at once.
WORKERS = 2
PROOF = ROOT / "odin/storage/proofs/Storage.lean"
MODEL = ROOT / "odin/connectors/gmail/model.qnt"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def require(ok, detail):
    if not ok:
        raise RuntimeError(detail)


def private(scratch, name):
    path = Path(tempfile.mkdtemp(prefix=name + "-", dir=scratch))
    path.chmod(0o700)
    return path


def sh(argv, env=None, expect=0):
    done = subprocess.run([str(a) for a in argv], cwd=ROOT, capture_output=True, text=True, errors="replace",
                          timeout=TIMEOUT, env={**os.environ, **(env or {})})
    require(done.returncode == expect,
            f"{Path(str(argv[0])).name} {argv[1:4]} exit {done.returncode} want {expect}:\n"
            f"{(done.stdout + done.stderr)[-2000:]}")
    return done.stdout


def child(scratch, name, script, *args):
    """One existing check script in its own private directory, which is its TMPDIR."""
    work = private(scratch, name)
    args = [work if a is None else a for a in args]
    return sh([sys.executable, "-B", ROOT / script, *args],
              env={"TMPDIR": str(work), "TMP": str(work), "TEMP": str(work)})


def guards(noko, scratch):
    fault = load("dispatch", ROOT / "tests/plugin_owner_policy/dispatch.py").dispatch_fault
    source = (ROOT / "odin/cmd/noko/main.odin").read_text()
    found = fault(source)
    require(found is None, f"A1 {found}")
    print("ok: A1 the three plugin guards", flush=True)

    first = 'if len(args) >= 3 && args[1] == "plugin" && plugin_exec_word(args[2]) {'
    second = 'if len(args) >= 3 && args[1] == "plugin" && (args[2] == "config-dir" || args[2] == "config") {'
    third = 'if len(args) >= 3 && args[1] == "plugin" &&\n'
    call = "os.exit(pluginlocal.process_main(args[2:]))"
    for text in (first, second, third, call):
        require(source.count(text) == 1, f"A2 {text!r} found {source.count(text)} times")
    planted = {
        "first guard removed": source.replace(first, "{"),
        "first two swapped": source.replace(first, "\0").replace(second, first).replace("\0", second),
        "another if between": source.replace(third, "if len(args) > 9 {}\n\t" + third),
        "third calls the policy owner": source.replace(call, "os.exit(plugincli.process_main(args[2:]))"),
    }
    for name, text in planted.items():
        require(text != source and fault(text) is not None, f"A2 {name} was accepted")
    print("ok: A2 broken dispatch is refused", flush=True)


def holes(noko, scratch):
    find = load("holes", ROOT / "tests/storage_soko/proofs/holes.py").find_hole
    proof = PROOF.read_text()
    found = find(proof)
    require(found is None, f"A10 the proof holds {found!r}")
    for planted in ("theorem planted : True := by\n  sorry\n", "axiom planted : False\n",
                    "theorem planted : 1 = 1 := by native_decide\n", "unsafe def planted : Nat := 1\n",
                    "theorem planted : True := by\n  admit\n"):
        require(find(proof + planted) is not None, f"A10 accepted {planted!r}")
    print("ok: A10 the storage proof and five planted holes", flush=True)


def registry_family(noko, scratch):
    out = child(scratch, "registry", "tests/pluginregistry/check.py", "--only", "family", None, noko)
    require("failures=0" in out, f"A3 {out[-1000:]}")
    print("ok: A3 both plugin owners in the registry check", flush=True)


def policy_family(noko, scratch):
    module = load("owner_policy", ROOT / "tests/plugin_owner_policy/check.py")
    module.family_suite(private(scratch, "policy"), Path(noko), "focused")
    print("ok: A4 the lifecycle words beside the policy words", flush=True)


def cache_budget(noko, scratch):
    # The budget group runs no harness, so noko stands in for it.
    out = child(scratch, "cache", "tests/cache_maintenance/cli_check.py", noko, noko, None, "output_budget")
    require("cache CLI checks ok" in out, f"A5 A6 {out[-1000:]}")
    print("ok: A5 A6 the charge and the envelope bound", flush=True)


def copy_ancestor(noko, scratch):
    out = child(scratch, "copy", "tests/workflow_copy/check.py", "--only", "ancestor", noko)
    require("ok: ancestor " in out, f"A7 A8 {out[-1000:]}")
    print("ok: A7 A8 checkout below a shared and a private ancestor", flush=True)


def publisher_ancestor(noko, scratch):
    consumer = private(scratch, "consumer-bin") / "consumer"
    sh(["odin", "build", "tests/workflow_copy/consumer", "-vet", "-vet-packages:main", *check_modes.plain(),
        f"-out:{consumer}"])
    out = child(scratch, "publisher", "tests/workflow_copy/consumer_check.py", "--only", "publication",
                "--only", "ancestor", consumer)
    require("ok: publication" in out and "ok: ancestor" in out, f"A9 {out[-1000:]}")
    print("ok: A9 publisher ancestor modes", flush=True)


def gmail_runners(noko, scratch):
    faults = fault_controls.wanted("verify:known-faults-tools", fault_controls.defines(
        "GMAIL_MUTANT", ("bypass_grant",), "odin/connectors/gmail"))
    work = private(scratch, "gmail")
    env = {"RAVEN_RUN_DIR": str(work)}
    clean, bypass = work / "replay-clean", work / "replay-bypass"
    build = ["odin", "build", "odin/connectors/gmail/replay", "-vet", *check_modes.plain()]
    sh([*build, f"-out:{clean}"])
    traces = private(work, "traces")
    sh(["quint", "test", MODEL, "--backend", "rust", "--match", "^denial_run$",
        "--out-itf", str(traces / "{test}.itf.json")])
    written = sorted(traces.glob("*.itf.json"))
    require(len(written) == 1, f"A11 traces {written}")
    trace = written[0]
    data = json.loads(trace.read_text())
    require(len(data["states"]) == 4, f"A11 the trace has {len(data['states'])} states")

    out = sh([clean, trace], env=env)
    require("gmail replay runs=1 steps=3" in out.splitlines(), f"A11 {out!r}")
    print("ok: A11 the denial witness replays with three steps", flush=True)

    initial = work / "initial.itf.json"
    initial.write_text(json.dumps({**data, "states": data["states"][:1]}))
    out = sh([clean, initial], env=env)
    require("gmail replay runs=1 steps=0" in out.splitlines(), f"A12 {out!r}")
    print("ok: A12 a trace with only its first state replays cleanly", flush=True)

    sh([clean], env=env, expect=2)
    print("ok: A13 no argument is a usage fault", flush=True)

    if not faults:
        return
    sh([*build, "-define:GMAIL_MUTANT=bypass_grant", f"-out:{bypass}"])

    def denial_mismatch(witness):
        done = subprocess.run([str(bypass), str(witness)], cwd=ROOT, capture_output=True, text=True,
                              errors="replace", timeout=TIMEOUT, env={**os.environ, **env})
        text = done.stdout + done.stderr
        lines = text.splitlines()
        header = re.compile(re.escape(str(witness)) + r" step [0-9]+ action \S+ kind \S+")
        headers = [line for line in lines if header.fullmatch(line)]
        fields = [line for line in lines if line.startswith("  field ")]
        require(done.returncode == 1 and "gmail replay ownership ok" in lines
                and headers == [f"{witness} step 1 action page kind STATE_MISMATCH"]
                and any(line.startswith("  field status: expected ") for line in fields),
                f"A14 {witness} did not show the denied page mismatch (exit {done.returncode}):\n{text}")
        return fields

    full_mismatch = denial_mismatch(trace)
    minimized = work / "minimized.itf.json"
    sh([ROOT / ".raven" / "raven", "quint", "shrink", trace, minimized, "--runner", bypass],
       env={**env, "RAVEN_RUNNER_BIN": str(bypass)})
    states = json.loads(minimized.read_text())["states"]
    left = len(states)
    require(left == 2, f"A14 {left} states left")
    require(states == data["states"][:left], "A14 the minimized trace changed the original prefix")
    out = sh([clean, minimized], env=env)
    require("gmail replay runs=1 steps=1" in out.splitlines(), f"A14 {out!r}")
    require(denial_mismatch(minimized) == full_mismatch, "A14 shrinking changed the mismatch")
    print("ok: A14 the shrinker stops at the first denied action", flush=True)


def run_parts(parts, noko, scratch, executor=ThreadPoolExecutor):
    """Every part once, at most WORKERS at a time; the failures in part order."""
    def part(run):
        try:
            run(noko, scratch)
            return None
        except (Exception, SystemExit) as error:
            return f"{run.__name__}: {error!r}" if not str(error) else f"{run.__name__}: {error}"

    with executor(WORKERS) as pool:
        return [p for p in pool.map(part, parts) if p]


class RecordingExecutor:
    """A real pool that records the slots asked for and refuses a third."""

    def __init__(self, asked):
        self.asked = asked

    def __call__(self, workers):
        self.asked.append(workers)
        require(workers <= 2, f"{workers} slots asked for")
        return ThreadPoolExecutor(workers)


def scheduling_controls():
    """Both real scheduling paths, with fake jobs."""
    ran, asked = [], []

    def job(number):
        def run(noko, scratch):
            ran.append(number)
            if number == 1:
                raise RuntimeError("planted")
        run.__name__ = f"job{number}"
        return run

    problems = run_parts([job(n) for n in range(8)], None, None, RecordingExecutor(asked))
    require(sorted(ran) == list(range(8)), f"parts lost or repeated a job: {sorted(ran)}")
    require(problems == ["job1: planted"], f"parts reported {problems}")

    mutations = load("mutations", ROOT / "tests/known_faults_tools/mutations.py")
    edited = []

    def control(item):
        edited.append(item)
        return "planted" if item[0] == 1 else None

    problems = mutations.run_controls(control, "abcd", RecordingExecutor(asked))
    require(sorted(edited) == [(1, "a"), (2, "b"), (3, "c"), (4, "d")], f"controls lost or repeated a job: {edited}")
    require(problems == ["planted"], f"controls reported {problems}")
    require(asked == [2, 2], f"slots asked for: {asked}")
    print("ok: both pools hold two slots and run every job", flush=True)


def fallback_controls(scratch):
    """private_scratch with a fake command runner and a fake ancestor test."""
    module = load("private_scratch", ROOT / "tests/private_scratch.py")
    work = Path(os.path.realpath(private(scratch, "fallback")))
    preferred, found, user_tmp = work / "preferred", work / "found", work / "user-tmp"
    for directory in (preferred, found, user_tmp):
        directory.mkdir(mode=0o700)
    calls = []

    def run(argv, **options):
        calls.append((argv, options))
        out = user_tmp if argv[0] == "getconf" else found
        return subprocess.CompletedProcess(argv, 0, stdout=(str(out) + "\n").encode())

    made = module.private_scratch(preferred, run=run, unsafe=lambda path: None)
    require(not calls and made.parent == preferred, f"a safe base launched {len(calls)} commands, made {made}")

    made = module.private_scratch(preferred, run=run,
                                  unsafe=lambda path: path.parent if path.parent == preferred else None)
    require(len(calls) == 2 and made.parent == found, f"fallback: {len(calls)} commands, made {made}")
    require(all(options["timeout"] >= 1800 and options["check"] for _, options in calls),
            f"fallback limits {[options['timeout'] for _, options in calls]}")
    require(calls[1][1]["env"]["ODIN_BUILD_ROOT"] == str(user_tmp / "odin"),
            f"fallback root {calls[1][1]['env'].get('ODIN_BUILD_ROOT')}")

    before = sorted(found.iterdir())
    try:
        module.private_scratch(preferred, run=run, unsafe=lambda path: path.parent)
    except SystemExit:
        pass
    else:
        require(False, "an unsafe fallback was accepted")
    require(sorted(found.iterdir()) == before, "an unsafe fallback created a directory")
    print("ok: the scratch fallback keeps its limits and checks", flush=True)


def linked_child_controls(scratch):
    """odin_paths.py follows a linked root and refuses a linked checkout child."""
    work = Path(os.path.realpath(private(scratch, "paths")))
    checkout = os.path.realpath(ROOT)
    name = f"{Path(checkout).name}-{sha256(os.fsencode(checkout)).hexdigest()[:12]}"

    def paths(root, *args):
        return subprocess.run([sys.executable, "-B", str(ROOT / "scripts/odin_paths.py"), *args], capture_output=True,
                              text=True, timeout=TIMEOUT, env={**os.environ, "ODIN_BUILD_ROOT": str(root)})

    real, link = work / "real", work / "link"
    real.mkdir(mode=0o700)
    link.symlink_to(real)
    for turn in ("first creation", "existing child"):
        for args, want in (([], real / name), (["--logical"], link / name)):
            done = paths(link, *args)
            require(done.returncode == 0 and done.stdout == f"{want}\n",
                    f"{turn} {args}: {done.returncode} {done.stdout!r} {done.stderr!r}")
        require((real / name).is_dir() and not (real / name).is_symlink(), f"{turn}: no real child")
        require((real / name).stat().st_mode & 0o777 == 0o700, f"{turn}: child mode")

    redirected, target = work / "redirected", work / "target"
    redirected.mkdir(mode=0o700)
    target.mkdir(mode=0o700)
    (target / "sentinel").write_text("kept")
    (redirected / name).symlink_to(target)
    for args in ([], ["--logical"]):
        done = paths(redirected, *args)
        require(done.returncode == 1 and done.stdout == "",
                f"linked child {args}: {done.returncode} {done.stdout!r} {done.stderr!r}")
    require([p.name for p in target.iterdir()] == ["sentinel"] and (target / "sentinel").read_text() == "kept",
            "linked child: the target changed")
    require((redirected / name).is_symlink(), "linked child: the link was replaced")
    print("ok: a linked checkout child is refused", flush=True)


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    noko = Path(sys.argv[1]).resolve(strict=True)
    scratch = Path(os.path.realpath(sys.argv[2]))
    os.chdir(ROOT)
    # These run alone, before the pool starts.
    scheduling_controls()
    fallback_controls(scratch)
    linked_child_controls(scratch)

    parts = (guards, holes, registry_family, policy_family, cache_budget, copy_ancestor, publisher_ancestor,
             gmail_runners)
    problems = run_parts(parts, noko, scratch)
    for problem in problems:
        print("FAIL " + problem)
    print(f"known tool faults: {len(parts)} parts, {len(problems)} failed")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
