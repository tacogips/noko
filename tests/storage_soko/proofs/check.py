#!/usr/bin/env python3
"""Gate for the pure decisions of `noko storage` (docs/migration/noko-storage-soko.md).

Run through `.raven/raven builds run -- python -B tests/storage_soko/proofs/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary and import scan, the Lean proof with axiom and hole checks and
three negative controls, unit tests with a counted total, Quint typecheck, named
witnesses with an exact count and coverage read from the traces, the invariant,
simulation, ITF replay through the production decision, trace negative controls
and compiled mutants. A mutant that does not build fails the gate. Standard
library only, no network, no desktop, no live S3 and no account.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import tomllib

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin" / "storage"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
from holes import find_hole  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "storage-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SPEC = "odin/storage/model.qnt"
FAILURES = []
COUNTER = [0]

NAMED = ["put", "get", "head", "list", "delete", "sibling", "denials", "exact_bound", "limit", "revoke_before_start",
         "cancel_before_start", "cancel_after_start", "double_start", "stale_after_renewal", "failed_completion",
         "revoke_after_start", "idle"]
# Source mutants of the production decision: pattern, replacement, witness that must expose it.
SOURCE_MUTANTS = {
    "prefix": ("if !owns(g.prefix, r.name, !listing) {",
               "if !owns(g.prefix[:len(g.prefix) - 1], r.name, !listing) {", "sibling_run"),
    "effect": ("if r.verb not_in g.verbs {", "if false && r.verb not_in g.verbs {", "denials_run"),
    "generation": ("if g.generation != r.generation {", "if false && g.generation != r.generation {",
                   "stale_after_renewal_run"),
    "excess": ("if r.length > content_cap(g) {", "if r.length > content_cap(g) + 1 {", "exact_bound_run"),
}
# Runner mutants built with -define:ST_MUTANT.
DEFINE_MUTANTS = {"late": "stale_after_renewal_run"}
# name: (theorem, binders, the obligation that must fail, tactic)
LEAN_CONTROLS = {
    "Generation": ("control_generation", "(g : Grant) (r : Req) (h : admitNoGen g r = true)", "g.gen = r.gen",
                   "simpa [admitNoGen] using h"),
    "Effect": ("control_effect", "(g : Grant) (r : Req) (h : admitNoEffect g r = true)", "r.verb ∈ g.verbs",
               "simpa [admitNoEffect] using h"),
    "Bound": ("control_bound", "(g : Grant) (r : Req) (h : admitNoBound g r = true)", "r.len ≤ g.maxBytes",
              "simpa [admitNoBound] using h"),
    # Equality for every effect cannot give a get the strict ownership of a file.
    "Equal": ("control_equal", "(g : Grant) (r : Req) (h : admitEqualFiles g r = true) (hv : r.verb = 1)",
              "owns g.keyRoot r.key = true", "simpa [admitEqualFiles, hv] using h"),
}
# The start of one Lean message; it goes on until the next one.
LEAN_MESSAGE = re.compile(r"^(?:[^\n]*/)?([\w.-]+\.lean):(\d+):(\d+): (error|warning|info)(?:\([\w.]+\))?:[ \t]*",
                          re.M)
# The whole of a failed `simpa ... using`, blanks collapsed, as Lean's Simpa.lean
# and its type mismatch text write it: term, its simplified type, the goal.
MISMATCH = re.compile(r"Type mismatch: After simplification, term (.+?) has type (.+) "
                      r"but is expected to have type (.+)")
STANDARD_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# One `#print axioms` message. Lean wraps a long list over several lines. The report ends
# its line, so only blanks may follow it.
AXIOM_REPORT = re.compile(r"'([\w.'?!]+)'\s+(?:depends\s+on\s+axioms:\s*\[([^\[\]]*)\]|does\s+not\s+depend\s+on\s+any\s+axioms)"
                          r"(?=[ \t\r]*(?:\n|\Z))")
AXIOM_PHRASE = re.compile(r"depends\s+on\s+axioms|does\s+not\s+depend\s+on\s+any\s+axioms")


def axiom_problems(text, theorems):
    """Requires exactly one recognized report per theorem, then applies the allowlist."""
    # The list is None in the axiom-free form, so an empty "[]" is told apart from it.
    found = [(match[1], match[2]) for match in AXIOM_REPORT.finditer(text)]
    bad = [] if len(found) == len(AXIOM_PHRASE.findall(text)) else ["a malformed axiom report"]
    names = [name for name, _ in found]
    wanted = [f"Storage.{t}" for t in theorems]
    bad += [f"{names.count(w)} axiom reports for {w}" for w in wanted if names.count(w) != 1]
    bad += [f"a report for the unknown name {n}" for n in sorted(set(names) - set(wanted))]
    lists = [[a.strip() for a in group.split(",")] for _, group in found if group is not None]
    if not all(all(entries) for entries in lists):
        bad.append("an empty axiom entry")
    listed = {a for entries in lists for a in entries if a}
    if listed - STANDARD_AXIOMS or "sorryAx" in text:
        bad.append(f"unexpected axioms: {sorted(listed - STANDARD_AXIOMS)}")
    return bad


def axiom_controls():
    """The report parser against saved messages, without a proof build."""
    theorems = ["first", "second", "third"]
    clean = "'Storage.third' does not depend on any axioms\n"
    wrapped = "'Storage.first' depends on axioms: [propext,\n Classical.choice,\n Quot.sound]\n"
    listed = "info: x.lean:3:0: 'Storage.second' depends on axioms: [propext]\n"
    complete = clean + wrapped + listed
    require(axiom_problems(complete, theorems) == [], "axiom control: a complete reordered report was refused")
    accepted = {
        "prefixed": "".join(f"x.lean:{n}:0: " + line for n, line in enumerate((clean, wrapped, listed))),
        "CRLF": complete.replace("\n", "\r\n"),
        "trailing blank": complete.replace("\n", " \t\n"),
        "no final newline": complete[:-1],
    }
    for name, text in accepted.items():
        require(axiom_problems(text, theorems) == [], f"axiom control: the {name} report was refused")
    refused = {
        "empty": "",
        "missing": clean + wrapped,
        "duplicate": complete + listed,
        "malformed": clean + wrapped + "'Storage.second' depends on axioms: [propext\n",
        "substituted": clean + wrapped + listed.replace("Storage.second", "Storage.other"),
        "foreign axiom": complete.replace("[propext]", "[propext, Lean.ofReduceBool]"),
        "doubled separator": complete.replace("[propext]", "[propext,,Quot.sound]"),
        "leading separator": complete.replace("[propext]", "[,propext]"),
        "trailing separator": complete.replace("[propext]", "[propext,]"),
        "empty list": complete.replace("[propext]", "[]"),
        "extra bracket": complete.replace("[propext]", "[propext]]"),
        "text after a list": complete.replace("[propext]", "[propext] junk"),
        "text after no axioms": complete.replace("any axioms\n", "any axioms, mostly\n"),
        "second report on a line": complete.replace("any axioms\n", "any axioms "),
    }
    for name, text in refused.items():
        require(axiom_problems(text, theorems) != [], f"axiom control: the {name} report was accepted")


# The unit suite of odin/storage has this many tests. Stated here on its own so that a
# registration added or lost shows against it.
STORAGE_TESTS = 23
TERMINAL_CODES = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def unit_problems(text, count):
    """Requires one complete summary of `count` tests, every one of them successful."""
    summaries = re.findall(r"Finished \d+ tests? in [^\n]*", TERMINAL_CODES.sub("", text))
    if len(summaries) != 1:
        return [f"{len(summaries)} test summaries"]
    wanted = rf"Finished {count} tests? in \S+ All tests were successful\.\s*"
    return [] if re.fullmatch(wanted, summaries[0]) else [f"not {count} successful tests: {summaries[0]}"]


def task_problems(script):
    """The enclosing task leaves the clean storage suite to this gate, which runs it once."""
    again = re.findall(r"^.*\bodin test odin/storage(?![\w/-]).*$", script, re.M)
    return [f"the storage suite is run a second time: {line.strip()}" for line in again]


def unit_controls(script):
    """Both readers against saved text, without a compiler."""
    good = "[INFO ] starting\nFinished 23 tests in 1.2ms. All tests were successful.\n"
    require(unit_problems(good, 23) == [], "unit control: a complete summary was refused")
    refused = {
        "absent": "",
        "incomplete": "Finished 23 tests in 1.2ms.\n",
        "fewer": good.replace("23", "22"),
        "more": good.replace("23", "24"),
        "skipped": "Finished 22 tests in 1.2ms. 1 test was left undone.\n",
        "failed": "Finished 23 tests in 1.2ms. 1 test failed.\n",
        "doubled": good + good,
    }
    for name, text in refused.items():
        require(unit_problems(text, 23) != [], f"unit control: the {name} evidence was accepted")
    require(task_problems(script + '\nout=$(odin test odin/storage -vet -o:"$mode")') != [],
            "unit control: a second clean run was accepted")
    require(task_problems("odin test odin/storagecli -vet") == [], "unit control: the host CLI suite was refused")


def control_source(base, name):
    theorem, binders, obligation, tactic = LEAN_CONTROLS[name]
    return base + f"theorem {theorem} {binders} : {obligation} := by\n  {tactic}\nend Storage\n"


def control_problems(name, source, code, out):
    """A control counts only for its own obligation: Lean's exit 1, and nothing but
    mismatches, located in the control's theorem, of the admission hypothesis h
    against exactly that obligation."""
    theorem, _, obligation, _ = LEAN_CONTROLS[name]
    first = source[:source.index(f"theorem {theorem} ")].count("\n") + 1
    last = source.count("\n") - 1  # the line before `end Storage`
    bad = [] if code == 1 else [f"exit {code}, not 1"]
    found = list(LEAN_MESSAGE.finditer(out))
    ends = [message.start() for message in found[1:]] + [len(out)]
    errors = [(message, out[message.end():end]) for message, end in zip(found, ends) if message[4] == "error"]
    if not errors:
        bad.append("no located error")
    elif re.search(r"^error\b", out[:found[0].start()], re.M):
        bad.append("an error without a location")
    for message, body in errors:
        text = " ".join(body.split())
        if message[1] != f"{name}.lean" or not first <= int(message[2]) <= last:
            bad.append(f"an error outside the control: {message[1]}:{message[2]}")
        else:
            # Every admission keeps the live flag through simplification.
            mismatch = MISMATCH.fullmatch(text)
            if not (mismatch and mismatch[1] == "h" and "g.live = true" in mismatch[2] and mismatch[3] == obligation):
                bad.append(f"another error at line {message[2]}: {text[:120]}")
    return bad


def control_controls(base):
    """The control verdict against saved diagnostics, without a proof build."""
    name = "Generation"
    source = control_source(base, name)
    line = source.count("\n") - 1
    place = f"/scratch/lean-controls/{name}.lean:{line}:2: "
    intended = (place + "error: Type mismatch: After simplification, term\n  h\n has type\n"
                "  g.live = true ∧ owns g.keyRoot r.key = true\nbut is expected to have type\n  g.gen = r.gen\n")
    require(control_problems(name, source, 1, intended) == [], "diagnostic control: the intended failure was refused")
    refused = {
        "exit 0": (0, intended),
        "exit 2": (2, intended),
        "no output": (1, ""),
        "a bare theorem name": (1, "control_generation\n"),
        "a bare location": (1, f"{name}.lean:{line + 40}\n"),
        "a later syntax error": (1, f"{name}.lean:{line + 2}:0: error: unexpected token 'end'; expected term\n"),
        "an unknown identifier": (1, place + "error(lean.unknownIdentifier): Unknown identifier `admitNoGen`\n"),
        "an unrelated type error": (1, place + "error: Type mismatch\n  g.live\nhas type\n  Bool\n"
                                    "but is expected to have type\n  Nat\n"),
        "another obligation": (1, intended.replace("  g.gen = r.gen\n", "  g.bucket = r.bucket\n")),
        "a longer obligation": (1, intended.replace("  g.gen = r.gen\n", "  g.gen = r.gen + 1\n")),
        "another term and type": (1, intended.replace("term\n  h\n", "term\n  0\n")
                                  .replace("g.live = true ∧ owns g.keyRoot r.key = true", "Nat")),
        "text after the mismatch": (1, intended + "more evidence\n"),
        "an error without a location": (1, "error: something else\n" + intended),
        "another file": (1, intended.replace(f"{name}.lean", "Effect.lean")),
        "a second error": (1, intended + place + "error: unsolved goals\n"),
        "a warning only": (1, intended.replace(": error: ", ": warning: ")),
    }
    for label, (code, text) in refused.items():
        require(control_problems(name, source, code, text) != [], f"diagnostic control: {label} was accepted")


# The last exit status of each stage.
EXIT_CODES = {}


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    EXIT_CODES[label] = code
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) else v


def load_states(path):
    data = json.loads(Path(path).read_text())
    return data["states"], data


# 1. Boundary. The pure package imports only the standard hash and test libraries.
run("deps-pure", ["python", "-B", DEPS, "odin/storage", "--forbid", "odin/cmd", "--forbid", "odin/storagecli",
                  "--forbid", "odin/runhost", "--forbid", "odin/flowapi", "--forbid", "vendor"])
run("deps-replay", ["python", "-B", DEPS, "odin/storage/replay", "--require", "odin/storage", "--require",
                    "vendor/raven/quint-odin", "--forbid", "odin/storagecli", "--forbid", "odin/cmd",
                    "--forbid", "vendor/soko"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    allowed = {"core:crypto/sha2"} | ({"core:testing"} if source.name.endswith("_test.odin") else set())
    for imp in IMPORT.findall(source.read_text()):
        require(imp in allowed, f"{source.name} imports {imp}")

# 2. Lean. No holes, no extra axioms, and three negative controls that fail for their theorem.
proof_path = PKG / "proofs" / "Storage.lean"
proof = proof_path.read_text()
require(find_hole(proof) is None, "the proof uses a hole, an axiom or native_decide")
run("lean", [".raven/raven", "lean", "prove", "odin/storage/proofs/Storage.lean"])
controls = RUN / "lean-controls"
controls.mkdir()
base = proof.replace("end Storage\n", "")
theorems = re.findall(r"^theorem ([\w']+)", proof, re.M)
require({"admit_sound", "stop_blocks", "second_start_blocked", "start_sound", "stopped_stays", "owns_spec",
         "owns_irrefl", "ownsFor_spec", "root_only_list", "started_root_only_list"}
        <= set(theorems), "a required theorem is missing")
prints = "".join(f"#print axioms Storage.{t}\n" for t in theorems)
(controls / "Axioms.lean").write_text(base + "end Storage\n" + prints)
ok, out = run("lean-axioms", [".raven/raven", "lean", "prove", controls / "Axioms.lean"])
if ok:
    problems = axiom_problems(out, theorems)
    require(not problems, "; ".join(problems))
axiom_controls()
control_controls(base)
for name in LEAN_CONTROLS:
    source = control_source(base, name)
    (controls / f"{name}.lean").write_text(source)
    label = f"lean-control-{name.lower()}"
    ok, out = run(label, [".raven/raven", "lean", "prove", controls / f"{name}.lean"], expect=(1,))
    problems = control_problems(name, source, EXIT_CODES[label], out)
    require(ok and not problems, f"the {name} control did not fail on its obligation: {'; '.join(problems)}")

# 3. Native unit tests, the one clean compile and run of each mode, with the registrations
# and the total both held to the fixed count.
registered = sum(len(re.findall(r"^@\(test\)", p.read_text(), re.M)) for p in PKG.glob("*_test.odin"))
require(registered == STORAGE_TESTS, f"{registered} registered storage tests, not {STORAGE_TESTS}")
task = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]["verify:storage-soko"]["run"]
problems = task_problems(task)
require(not problems, "; ".join(problems))
unit_controls(task)
commands = []
for mode in check_modes.select(("none", "speed")):
    command = ["odin", "test", "odin/storage", "-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{RUN}/unit-{mode}"]
    commands.append(f"{mode}: {' '.join(command)}")
    ok, out = run(f"unit-{mode}", command)
    problems = unit_problems(out, STORAGE_TESTS)
    require(ok and not problems, f"unit-{mode}: {'; '.join(problems)}")
(RUN / "unit-commands.txt").write_text("\n".join(commands) + "\n")

# 4. Schema agreement of the model, the replay and the production decision names.
model_text = (PKG / "model.qnt").read_text()
replay_text = (PKG / "replay" / "main.odin").read_text()
model_vars = re.findall(r"^\s*var (\w+):", model_text, re.M)
listed = re.search(r"STATE_VARS := \[\?\]string \{(.*?)\}", replay_text, re.S)
replay_vars = re.findall(r'"(\w+)"', listed.group(1)) if listed else []
require(len(model_vars) == 20 and sorted(model_vars) == sorted(replay_vars), "model and replay variables differ")
enum = re.search(r"Decision :: enum u8 \{(.*?)\}", (PKG / "storage.odin").read_text(), re.S)
DECISIONS = set(re.findall(r"^\s*(\w+),", enum.group(1), re.M)) if enum else set()
require(len(DECISIONS) == 13, "the production decision set is not the 13 modelled decisions")

# 5. Model: typecheck, witnesses, invariant and simulation.
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "40", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Witness presence and coverage, read from the traces and not from the replay.
named = [traces / f"{n}_run.itf.json" for n in NAMED]
require(all(p.is_file() for p in named), "a named witness trace is missing")
require(len(list(traces.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
steps = []
if all(p.is_file() for p in named):
    for p in named:
        states, data = load_states(p)
        for i, s in enumerate(states):
            require(sorted(k for k in s if k != "#meta") == sorted(model_vars), f"schema drift in {p.name} state {i}")
            steps.append(s)
    first = [load_states(p)[0][0] for p in named]
    require(all(s["op"] == "init" for s in first), "a witness does not begin with init")


def seen(**want):
    for s in steps:
        if all((num(s[k]) if not isinstance(v, (str, bool)) else s[k]) == v for k, v in want.items()):
            return True
    return False


if steps:
    for verb in ("put", "get", "head", "list", "delete"):
        require(seen(op="start", accepted=True, dec="Allow", rVerb=verb), f"no admitted {verb} witness")
    for d in sorted(DECISIONS):
        require(seen(op="start", dec=d), f"no witness for the decision {d}")
    for key in ("ab/x", "a", "b/x", "ab/"):
        require(seen(op="start", dec="Outside_Prefix", rKey=key), f"no sibling denial for {key}")
    require(seen(op="start", accepted=True, rVerb="put", rLen=5, gMax=5), "no exact byte bound witness")
    require(seen(op="start", dec="Too_Large", rLen=6, gMax=5), "no excess byte witness")
    require(seen(op="start", accepted=True, rLen=1048576), "no exact ceiling witness")
    require(seen(op="start", dec="Too_Large", rLen=1048577), "no excess ceiling witness")
    require(seen(op="start", accepted=True, rVerb="list", rLimit=100), "no exact page bound witness")
    require(seen(op="start", dec="Not_Live", gLive=False), "no revoke before start witness")
    require(seen(op="cancel", accepted=True, starts=1), "no cancel after start witness")
    require(seen(op="complete", accepted=True, outcome="Suppressed", stopped=True), "no late result after cancel")
    require(seen(op="complete", accepted=True, outcome="Success"), "no visible success witness")
    require(any(s["op"] == "complete" and s["accepted"] and s["outcome"] == "Suppressed" and num(s["gGen"]) != num(s["rGen"])
                for s in steps), "no stale completion after renewal witness")

# The two witnesses of the grant root: a list of "a/" under the prefix "a/" is
# admitted, while its siblings, "a" among them, are refused.
def starts_of(witness):
    path = traces / f"{witness}_run.itf.json"
    if not path.is_file():
        return []
    return [(s["rVerb"], s["rKey"], s["dec"]) for s in load_states(path)[0] if s["op"] == "start"]


require(("list", "a/", "Allow") in starts_of("list"), "list_run does not admit a list of the grant root")
require(starts_of("sibling") == [(verb, key, "Outside_Prefix") for verb, key in
                                 (("get", "ab/x"), ("get", "a"), ("get", "b/x"), ("list", "ab/"))],
        "sibling_run is not the four refused requests")

# 7. Replay through production, then the controls.
def build(label, *defines, package="odin/storage/replay", extra=()):
    exe = RUN / label
    built, _ = run(f"build-{label}", ["odin", "build", package, "-vet", "-vet-packages:main,storage", ATTR,
                                      *extra, *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if built else None


exe = build("replay")
if exe and all(p.is_file() for p in named):
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def mutate(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def reject(path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-STORAGE-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}

    def on(op, **kv):
        return lambda states: [s.update(kv) for s in states if s["op"] == op]

    reject(mutate("put_run.itf.json", "m-dec.json", on("start", dec="Not_Live")), "STATE_MISMATCH", "dec")
    reject(mutate("put_run.itf.json", "m-starts.json", on("start", starts=big(2))), "STATE_MISMATCH", "starts")
    reject(mutate("stale_after_renewal_run.itf.json", "m-outcome.json", on("complete", outcome="Success")),
           "STATE_MISMATCH", "outcome")
    reject(mutate("sibling_run.itf.json", "m-accepted.json", on("start", accepted=True)), "STATE_MISMATCH", "accepted")
    reject(mutate("put_run.itf.json", "m-gen.json", on("issue", gGen=big(5))), "STATE_MISMATCH", "gGen")
    reject(mutate("put_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-STORAGE-MARKER")),
           "DECODE")
    reject(mutate("put_run.itf.json", "m-key.json", on("begin", rKey="a/y")), "DECODE")
    reject(mutate("put_run.itf.json", "m-len.json", on("begin", rLen=big(10 ** 9))), "DECODE")
    reject(mutate("put_run.itf.json", "m-missing.json", lambda s: s[1].pop("outcome")), "DECODE")
    reject(mutate("put_run.itf.json", "m-extra.json", lambda s: s[1].__setitem__("extra", True)), "DECODE")
    run("replay-restored", [exe, traces / "put_run.itf.json"])

    # Compiled mutants. A build error fails the gate. Each must diverge at its named witness.
    def expect_divergence(label, mexe, witness):
        COUNTER[0] += 1
        trace = traces / f"{witness}.itf.json"
        p = subprocess.run([str(mexe), str(trace)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-mutant-{label}.log").write_text(out)
        good = p.returncode == 1 and "STATE_MISMATCH" in out
        print(f"{'ok  ' if good else 'FAIL'} mutant {label} diverges at {witness}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"mutant {label} was not rejected at {witness}")

    for mutant, witness in DEFINE_MUTANTS.items():
        mexe = build(f"mutant-{mutant}", f"-define:ST_MUTANT={mutant}")
        if mexe:
            expect_divergence(mutant, mexe, witness)

    # Source mutants of the production decision are built from a scratch copy of the package.
    storage_src = (PKG / "storage.odin").read_text()
    for mutant, (pattern, replacement, witness) in SOURCE_MUTANTS.items():
        if not require(storage_src.count(pattern) == 1, f"mutant {mutant}: pattern is not unique in storage.odin"):
            continue
        tree = RUN / f"mutant-{mutant}-src" / "storage"
        (tree / "replay").mkdir(parents=True)
        (tree / "storage.odin").write_text(storage_src.replace(pattern, replacement))
        (tree / "wire.odin").write_text((PKG / "wire.odin").read_text())
        main_src = replay_text
        imp = 'import q "../../../vendor/raven/quint-odin"'
        if not require(main_src.count(imp) == 1, "the replay quint import line changed"):
            continue
        (tree / "replay" / "main.odin").write_text(main_src.replace(imp, 'import q "raven:quint-odin"'))
        mexe = build(f"mutant-{mutant}", package=str(tree / "replay"),
                     extra=(f"-collection:raven={ROOT / 'vendor' / 'raven'}",))
        if mexe:
            expect_divergence(mutant, mexe, witness)

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nstorage gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
