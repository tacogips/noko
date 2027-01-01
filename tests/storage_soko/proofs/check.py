#!/usr/bin/env python3
"""Gate for the pure decisions of `noko storage` (docs/migration/noko-storage-soko.md).

Run through `.raven/raven builds run -- python -B tests/storage_soko/proofs/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary and import scan, the Lean proof with axiom and hole checks and
three negative controls, unit tests with a counted total, Quint typecheck, named
witnesses with an exact count, each witness held to its own ordered inputs and
observations and coverage read from the traces, the invariant, simulation, ITF
replay through the production decision with its report read back, trace negative
controls and compiled mutants, each held to its own first divergence. A mutant
that does not build fails the gate, and so does a command that times out or
leaves no complete log. Standard
library only, no network, no desktop, no live S3 and no account.
"""
import collections
import contextlib
import io
import json
import os
from pathlib import Path
import copy
import re
import shlex
import signal
import subprocess
import sys
import time
import tomllib

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin" / "storage"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
from test_completion import problem  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from holes import find_hole  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
# Each command has its own process group, so an ended gate has to end it. While a
# command is owned, Interrupts takes over and the owner ends it.
for number in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(number, lambda got, _: sys.exit(128 + got))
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

faults = fault_controls.wanted("verify:storage-soko", [
    *fault_controls.defines("ST_MUTANT", DEFINE_MUTANTS, PKG / "replay"),
    *((name, PKG / "storage.odin", old) for name, (old, _, _) in SOURCE_MUTANTS.items()),
])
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


def unit_problems(text, count, status=0):
    """Requires one complete summary of `count` tests, every one of them successful."""
    found = problem(TERMINAL_CODES.sub("", text), count, status)
    return [found] if found else []


def task_problems(script):
    """The enclosing task leaves the clean storage suite to this gate, which runs it once."""
    again = re.findall(r"^.*\bodin test odin/storage(?![\w/-]).*$", script, re.M)
    return [f"the storage suite is run a second time: {line.strip()}" for line in again]


def unit_controls(script):
    """Both readers against saved text, without a compiler."""
    good = "[INFO ] starting\nFinished 23 tests in 1.2ms. All tests were successful.\n"
    require(unit_problems(good, 23) == [], "unit control: a complete summary was refused")
    require(unit_problems(good.replace("successful.", "\x1b[32msuccessful.\x1b[0m"), 23) == [],
            "unit control: a colored summary was refused")
    refused = {
        "absent": "",
        "incomplete": "Finished 23 tests in 1.2ms.\n",
        "fewer": good.replace("23", "22"),
        "more": good.replace("23", "24"),
        "skipped": "Finished 22 tests in 1.2ms. 1 test was left undone.\n",
        "failed": "Finished 23 tests in 1.2ms. 1 test failed.\n",
        "doubled": good + good,
        "prefixed": good.replace("Finished", "note: Finished"),
        "quoted": good.replace("Finished", '"Finished').replace("successful.", 'successful."'),
        "opening quote": good.replace("Finished", '"Finished'),
        "cut count": "Finished 23 tests",
        "second cut count": good + "Finished 23 tests",
        "wrong noun": good.replace("23 tests", "23 test"),
        "contradicted": good + "1 test failed.\n",
        "second count": good + good.replace("23 tests", "2 tests"),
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
    # Read over the whole output: the body of a located info or warning would
    # otherwise hide an error header that follows it.
    if re.search(r"^error\b", out, re.M):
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
    harmless = intended + place + "info: a note\n"
    require(control_problems(name, source, 1, harmless) == [], "diagnostic control: a located note was refused")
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
        "an unlocated error after a located note": (1, intended + place + "info: a note\nerror: something else\n"),
        "an unlocated error after a located warning": (1, intended + place +
                                                       "warning: unused variable\nerror: something else\n"),
        "another file": (1, intended.replace(f"{name}.lean", "Effect.lean")),
        "a second error": (1, intended + place + "error: unsolved goals\n"),
        "a warning only": (1, intended.replace(": error: ", ": warning: ")),
    }
    for label, (code, text) in refused.items():
        require(control_problems(name, source, code, text) != [], f"diagnostic control: {label} was accepted")


def replay_problems(out, count):
    """A clean replay prints run_cli's one report line and nothing else: `count`
    traces, no leak and no bad free. Exit 0 alone does not say what ran."""
    wanted = f"Replayed {count} traces (storage) leaks=0 bad_frees=0\n"
    return [] if out == wanted else [f"not the one complete report of {count} traces"]


def replay_controls():
    """The report reader against saved text, without a replay build."""
    for count in (17, 100, 1):
        good = f"Replayed {count} traces (storage) leaks=0 bad_frees=0\n"
        require(replay_problems(good, count) == [], f"replay control: the report of {count} traces was refused")
        refused = {
            "empty": "",
            "another count": good.replace(f"Replayed {count} ", f"Replayed {count + 1} "),
            "duplicate": good + good,
            "truncated": good[:-1],
            "cut short": good[:-12],
            "another driver": good.replace("(storage)", "(other)"),
            "a leak": good.replace("leaks=0", "leaks=1"),
            "a bad free": good.replace("bad_frees=0", "bad_frees=1"),
            "extra text": good + "memory error: 1 leaked allocations, 0 bad frees\n",
        }
        for name, text in refused.items():
            require(replay_problems(text, count) != [], f"replay control: {name} was accepted for {count} traces")
    one = "Replayed 1 traces (storage) leaks=0 bad_frees=0\n"
    require(replay_problems(one, 100) != [], "replay control: one simulated trace passed for a hundred")


MARKER = "SYNTHETIC-STORAGE-MARKER"
MISMATCHED = "implementation state differs from the model"


def differs(step, action, *fields):
    return step, action, "STATE_MISMATCH", MISMATCHED, fields


def undecoded(step, action, detail):
    return step, action, "DECODE", detail, ()


def admitted(step, reason, generation=1):
    """A start that the model refuses and a damaged decision admits: the decision
    and everything an admitted start changes."""
    return differs(step, "start", ("accepted", "false", "true"), ("dec", reason, "Allow"), ("phase", "Open", "Started"),
                   ("starts", "0", "1"), ("startGen", "0", str(generation)))


# The first divergence of each damaged trace: zero-based step, action, kind,
# detail and the fields as (name, value in the trace, value of the replay).
DAMAGED = {
    "m-dec.json": differs(3, "start", ("dec", "Not_Live", "Allow")),
    "m-starts.json": differs(3, "start", ("starts", "2", "1")),
    "m-outcome.json": differs(5, "complete", ("outcome", "Success", "Suppressed")),
    "m-accepted.json": differs(3, "start", ("accepted", "true", "false")),
    "m-gen.json": differs(1, "issue", ("gGen", "5", "1")),
    "m-op.json": undecoded(1, "?", "action: Type_Mismatch: unknown op (offset 0)"),
    "m-key.json": undecoded(2, "?", "action: Type_Mismatch: unknown key (offset 0)"),
    "m-len.json": undecoded(2, "?", "action: Type_Mismatch: length outside the model alphabet (offset 0)"),
    # The schema is checked when the trace is loaded, before any step.
    "m-missing.json": undecoded(0, "-", "Missing_Field: outcome (offset 0)"),
    "m-extra.json": undecoded(0, "-", "Unexpected_Field: extra (offset 0)"),
}
# The same for each compiled mutant at its witness.
MUTANT_DIVERGENCES = {
    "prefix": admitted(3, "Outside_Prefix"),
    "effect": admitted(3, "Verb_Denied"),
    "excess": admitted(5, "Too_Large"),
    "generation": admitted(7, "Wrong_Generation", generation=2),
    "late": differs(5, "complete", ("outcome", "Suppressed", "Success")),
}


def divergence_problems(expected, runner, trace, code, out):
    """Exit 1 and exactly one failure as print_failure writes it, for this trace,
    step, action, kind, detail and fields. Only the trace and action lines of the
    failure are not compared. No problem quotes the output."""
    step, action, kind, detail, fields = expected
    bad = [] if code == 1 else [f"exit {code}, not 1"]
    if MARKER in out:
        bad.append("the output repeats marker data")
    lines = out.split("\n")
    if lines.pop() != "":
        bad.append("an unfinished last line")
    if lines[:1] != [f"{trace} step {step} action {action} kind {kind}"]:
        bad.append(f"not a {kind} of {action} at step {step}")
    rest = lines[1:]
    for prefix in ("  trace: ", "  action: "):
        if rest and rest[0].startswith(prefix):
            rest = rest[1:]
    wanted = [f"  detail: {detail}"]
    wanted += [f"  field {name}: expected {want} actual {got}" for name, want, got in fields]
    wanted.append(f"  replay: {runner} {trace}")
    if rest != wanted:
        bad.append("another detail, field list or replay line")
    return bad


def divergence_controls():
    """The divergence reader against saved diagnostics, without a replay build."""
    runner, trace = "/scratch/replay", "/scratch/m-dec.json"
    expected = DAMAGED["m-dec.json"]
    head = f"{trace} step 3 action start kind STATE_MISMATCH\n"
    context = "  trace: source=model.qnt state_index=3\n  action: Action{op = Start}\n"
    detail = f"  detail: {MISMATCHED}\n"
    field = "  field dec: expected Not_Live actual Allow\n"
    replay = f"  replay: {runner} {trace}\n"
    good = head + context + detail + field + replay
    require(divergence_problems(expected, runner, trace, 1, good) == [], "divergence control: the failure was refused")
    require(divergence_problems(expected, runner, trace, 1, head + detail + field + replay) == [],
            "divergence control: the failure without context lines was refused")
    starts = "  field starts: expected 2 actual 1\n"
    refused = {
        "exit 0": (0, good),
        "a memory error": (3, good + "memory error: 1 leaked allocations, 0 bad frees\n"),
        "no output": (1, ""),
        "a mismatch at init": (1, good.replace("step 3 action start", "step 0 action init")),
        "reversed values": (1, good.replace("expected Not_Live actual Allow", "expected Allow actual Not_Live")),
        "a starts-only difference": (1, good.replace(field, starts)),
        "an added field": (1, good.replace(field, field + starts)),
        "mixed failures": (1, good + good),
        "another kind": (1, good.replace("STATE_MISMATCH", "DECODE")),
        "another trace": (1, good.replace("m-dec.json", "m-starts.json")),
        "a field name only in a path": (1, "/scratch/STATE_MISMATCH-dec step 0 action init kind READ\n"),
        "no replay line": (1, head + detail + field),
        "cut short": (1, good[:-1]),
        "marker data": (1, good.replace("Action{op = Start}", MARKER)),
    }
    for name, (code, text) in refused.items():
        require(divergence_problems(expected, runner, trace, code, text) != [],
                f"divergence control: {name} was accepted")


# The last exit status of each stage.
EXIT_CODES = {}


# How long a killed command may take to be reaped.
CLEANUP_GRACE = 30


class Outcome:
    """What one command left: its exit status (None when its end was never
    confirmed), its output, its log and what went wrong besides the status. live
    says that the command was started and may still run."""

    def __init__(self, status, output, log, problems, live=False):
        self.status, self.output, self.log, self.problems, self.live = status, output, log, problems, live

    def counts(self, expect):
        """A timeout or missing evidence is fatal, whatever status followed."""
        return not self.problems and self.status in expect

    def shown(self):
        return "unconfirmed" if self.status is None else self.status


def end_group(child):
    """Kills the command and what it started, which share its process group."""
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass  # it ended by itself


SIGNALS = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)


def interruption(number):
    """What a signal raises, as it does outside an owned command."""
    return KeyboardInterrupt() if number == signal.SIGINT else SystemExit(128 + number)


class Interrupts:
    """SIGTERM, SIGHUP and SIGINT while one command is owned. Each is recorded and
    raised only out of a wait, so that none can lose the child or cut its log."""

    def __enter__(self):
        self.got, self.armed = [], False
        self.previous = [(number, signal.signal(number, self.note)) for number in SIGNALS]
        return self

    def __exit__(self, *_):
        for number, handler in self.previous:
            signal.signal(number, handler)

    def note(self, number, _):
        self.got.append(number)
        if self.armed:
            self.armed = False
            raise interruption(number)

    def wait(self, child, timeout, first=False):
        """child.wait that a signal ends. The first wait of a command is also
        ended by one that arrived before it."""
        self.armed = True
        try:
            if first and self.got:
                raise interruption(self.got[0])
            return child.wait(timeout=timeout)
        finally:
            self.armed = False


# Interrupted waits of one cleanup before the end counts as unconfirmed.
CLEANUP_TRIES = 8


def settle(start, limit, end, grace, signals):
    """Starts the command and waits at most `limit` seconds. After a timeout or an
    ended wait it ends the group and waits, whether or not the signal was taken,
    at most `grace` seconds in all. Returns (the status or None, what went wrong,
    the interruption or wait error still to raise, whether the command may run)."""
    problems, child, stop = [], None, None
    try:
        child = start()
        return signals.wait(child, limit, first=True), problems, None, False
    except subprocess.TimeoutExpired:
        problems.append(f"timed out after {limit} s")
    except BaseException as error:
        if child is None and isinstance(error, OSError):
            return None, [f"not started: {type(error).__name__}"], None, False
        stop = error
        problems.append(f"{'start' if child is None else 'wait'} ended by {type(error).__name__}")
    if child is None:
        return None, problems, stop, False
    try:
        end(child)
    except BaseException as error:
        problems.append(f"signal refused: {type(error).__name__}")
        if stop is None and not isinstance(error, Exception):
            stop = error
    deadline = time.monotonic() + grace
    for _ in range(CLEANUP_TRIES):
        try:
            return signals.wait(child, max(deadline - time.monotonic(), 0)), problems, stop, False
        except subprocess.TimeoutExpired:
            break
        except BaseException as error:
            problems.append(f"cleanup wait ended by {type(error).__name__}")
            if isinstance(error, Exception):
                break
            stop = stop or error
    problems.append("exit unconfirmed")
    return None, problems, stop, True


def execute(label, cmd, limit, into=None, spawn=subprocess.Popen, end=end_group, grace=CLEANUP_GRACE, opener=open,
            counter=COUNTER, capture=True, reader=open):
    """The one owner of a command in this gate. It runs in the foreground and
    writes straight into its own log, between its command line and its status.
    Without a log nothing is started. An interruption or a failed wait is raised
    again, after the command was ended and the log finished. The output is read
    back only on request and only after a confirmed exit; the log always holds it."""
    counter[0] += 1
    log = (into or RUN) / f"{counter[0]:02d}-{label}.log"
    outcome, stop = Outcome(None, b"", log, []), None
    problems = outcome.problems
    with Interrupts() as signals:
        try:
            with opener(log, "w+b") as sink:
                sink.write(f"$ {shlex.join(cmd)}\n".encode())
                sink.flush()
                begun = sink.tell()

                def start():
                    return spawn(cmd, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=sink, stderr=subprocess.STDOUT,
                                 process_group=0)

                outcome.status, late, stop, outcome.live = settle(start, limit, end, grace, signals)
                problems += late
                # A reader of its own: the offset of the sink is also the offset
                # of a command that may still write.
                if capture and outcome.status is not None:
                    try:
                        with reader(log, "rb") as back:
                            back.seek(begun)
                            outcome.output = back.read()
                    except OSError as exc:
                        problems.append(f"log read: {type(exc).__name__}")
                sink.write(f"\n[exit {outcome.shown()}] log: {log}\n".encode())
                sink.flush()
        except OSError as exc:
            problems.append(f"log evidence: {type(exc).__name__}")
    if stop is None and signals.got:
        stop = interruption(signals.got[0])
    if stop is not None:
        print(f"FAIL {label}: exit {outcome.shown()}; {'; '.join(problems)}; log: {log}", flush=True)
        raise stop
    return outcome


def run(label, cmd, expect=(0,), timeout=1800, owner=execute, read=False):
    """One stage. Its output is returned only with read."""
    started = time.monotonic()
    result = owner(label, [str(c) for c in cmd], timeout, capture=read)
    ok = result.counts(expect)
    EXIT_CODES[label] = result.status
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {result.shown()} in {time.monotonic() - started:.1f}s "
          f"log: {result.log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: {'; '.join([f'exit {result.shown()}', *result.problems])}, log {result.log}")
    if result.live:
        sys.exit(f"{label}: the command may still run, so no further stage starts. log: {result.log}")
    return ok, result.output.decode("utf-8", "replace")


def owner_controls():
    """The command owner against scripted children, without a process. A wait is
    a status, None for a wait that times out, or the exception it raises."""
    said = b"saved output\n"
    events = []

    class Scripted:
        def __init__(self, sink, waits, payload):
            sink.write(payload)
            sink.flush()
            self.waits = list(waits)

        def wait(self, timeout=None):
            events.append(("wait", timeout))
            answer = self.waits.pop(0)
            if answer is None:
                raise subprocess.TimeoutExpired("scripted", timeout)
            if isinstance(answer, BaseException):
                raise answer
            return answer

    def footer_opener(footer):
        """A log whose status line meets footer() first."""
        class Log:
            def __init__(self, path, mode):
                self.file = open(path, mode)

            def __enter__(self):
                return self

            def __exit__(self, *_):
                self.file.close()

            def __getattr__(self, name):
                return getattr(self.file, name)

            def write(self, data):
                if b"[exit " in data:
                    footer()
                return self.file.write(data)

        return Log

    def unwritable():
        raise OSError("scripted")

    class Unclosable(footer_opener(lambda: None)):
        def __exit__(self, *_):
            self.file.close()
            raise OSError("scripted close")

    def signalled(number):
        """The handler that is installed now, called as the signal would."""
        return lambda: signal.getsignal(number)(number, None)

    def taken(_):
        events.append("signal")

    def refuse(_):
        events.append("signal")
        raise PermissionError("scripted")

    into = RUN / "owner-controls"
    into.mkdir()
    spawned = []
    # The scripted rows number their own logs; the gate's sequence does not move.
    sequence = [0]
    real = COUNTER[0]
    COUNTER[0] = seeded = real + 7

    def script(*waits, before=lambda: None, payload=said):
        def spawn(cmd, stdout, **_):
            spawned.append(cmd)
            before()
            return Scripted(stdout, waits, payload)
        return spawn

    def owned(name, waits, end=taken, before=lambda: None, payload=said, **more):
        events.clear()
        more.setdefault("into", into)
        more.setdefault("counter", sequence)
        return execute(name, ["scripted", name], 1, spawn=script(*waits, before=before, payload=payload),
                       end=end, grace=1, **more)

    def retained(log, status, payload=said):
        lines = f"$ scripted {log.stem.split('-', 1)[1]}\n".encode()
        return log.read_bytes() == lines + payload + f"\n[exit {status}] log: {log}\n".encode()

    def waited(first=1):
        """One wait, the signal, then one wait within the grace."""
        return (len(events) == 3 and events[0] == ("wait", first) and events[1] == "signal"
                and events[2][0] == "wait" and 0 <= events[2][1] <= 1)

    def propagated(name, waits, expected, status, **more):
        """The interruption comes out of the owner, after the log was finished."""
        before, printed = len(spawned), io.StringIO()
        log = into / f"{sequence[0] + 1:02d}-{name}.log"
        raised = None
        with contextlib.redirect_stdout(printed):
            try:
                owned(name, waits, **more)
                owned("after-" + name, (0,))
            except BaseException as error:
                raised = error
        kept = raised is expected if isinstance(expected, BaseException) else (
            type(raised) is SystemExit and raised.code == expected)
        require(kept, f"owner control {name}: {raised!r} left the owner")
        require(len(spawned) == before + 1, f"owner control {name}: another command started")
        require(retained(log, status), f"owner control {name}: the log is not complete")
        require(f"exit {status};" in printed.getvalue() and f"log: {log}" in printed.getvalue(),
                f"owner control {name}: status and path were not reported")
        return printed.getvalue()

    late = owned("late", (None, 0))
    require(late.status == 0 and not late.counts((0,)) and retained(late.log, 0) and waited(),
            "owner control: a late exit 0 counted")
    refused = owned("refused", (None, None), end=refuse)
    require(refused.status is None and refused.live and not refused.counts((0, 1, -9))
            and retained(refused.log, "unconfirmed") and waited()
            and any("signal refused" in p for p in refused.problems), "owner control: a refused cleanup counted")

    for kind, first in (("exit", SystemExit(143)), ("error", OSError("scripted wait"))):
        for signal_name, end in (("taken", taken), ("refused", refuse)):
            for after_name, after, status, secondary in (
                    ("late", 0, 0, None), ("grace", None, "unconfirmed", "exit unconfirmed"),
                    ("failed", OSError("scripted cleanup"), "unconfirmed", "cleanup wait ended by OSError")):
                name = f"{kind}-{signal_name}-{after_name}"
                report = propagated(name, (first, after), first, status, end=end)
                require(waited(), f"owner control {name}: {events}")
                require(secondary is None or secondary in report, f"owner control {name}: {secondary} not reported")
                require(("signal refused: PermissionError" in report) == (end is refuse),
                        f"owner control {name}: the signal is reported wrongly")

    propagated("twice", (SystemExit(143), SystemExit(129), 0), 143, 0)
    propagated("at-footer", (0,), 143, 0, opener=footer_opener(signalled(signal.SIGTERM)))
    propagated("at-spawn", (0,), 129, 0, before=signalled(signal.SIGHUP))
    require(events[:1] == ["signal"], "owner control: a signal at the start did not end the command first")
    closing = SystemExit(143)
    report = propagated("at-close", (closing, 0), closing, 0, opener=Unclosable)
    require("log evidence: OSError" in report, "owner control: a failed close was not reported")

    before = len(spawned)
    missing = owned("missing", (1,), into=into / "absent")
    require(not missing.counts((1,)) and len(spawned) == before, "owner control: a command ran without a log")
    failed = owned("failed", (1,), opener=footer_opener(unwritable))
    require(failed.status == 1 and not failed.counts((1,)) and str(failed.log) not in failed.log.read_text(),
            "owner control: a failed log counted")
    clean = owned("clean", (1,))
    require(clean.status == 1 and clean.counts((1,)) and clean.output == said and retained(clean.log, 1),
            "owner control: a clean expected failure did not count")

    kept, codes, aborted = len(FAILURES), dict(EXIT_CODES), False
    with contextlib.redirect_stdout(io.StringIO()):
        try:
            run("live", ["scripted"],
                owner=lambda *_, **__: Outcome(None, b"", into / "live.log", ["exit unconfirmed"], True))
        except SystemExit:
            aborted = True
    del FAILURES[kept:]
    EXIT_CODES.clear()
    EXIT_CODES.update(codes)
    require(aborted, "owner control: a stage may follow a command that still runs")

    reads = []

    def spy(path, mode):
        reads.append(path)
        return open(path, mode)

    def stage(name, waits, payload=said, **more):
        """run() over the owner with scripted children."""
        def owner(label, cmd, _, capture):
            return owned(label, waits, capture=capture, reader=spy, payload=payload)

        with contextlib.redirect_stdout(io.StringIO()):
            return run(name, ["scripted", name], owner=owner, **more)

    # More than several buffers of output, as a verbose build writes.
    verbose = b"".join(b"%06d verbose build output\n" % line for line in range(2000))
    ok, out = stage("status-only", (0,), payload=verbose)
    log = into / f"{sequence[0]:02d}-status-only.log"
    require(ok and out == "" and reads == [] and retained(log, 0, verbose),
            "owner control: a status-only stage read its log back, or lost it")
    refused = owned("unconfirmed-read", (None, None), end=refuse, reader=spy)
    require(reads == [] and refused.output == b"" and retained(refused.log, "unconfirmed"),
            "owner control: an unconfirmed exit read its log back, or lost it")
    ok, out = stage("negative", (1,), expect=(1,), read=True)
    require(ok and out == said.decode() and reads == [into / f"{sequence[0]:02d}-negative.log"],
            "owner control: a confirmed diagnostic was not read")
    EXIT_CODES.clear()
    EXIT_CODES.update(codes)

    require(COUNTER[0] == seeded, "owner control: scripted rows moved the gate's log sequence")
    following = execute("sequence", ["scripted", "sequence"], 1, into=into, spawn=script(0), end=taken, grace=1)
    require(following.log.name == f"{seeded + 1:02d}-sequence.log", "owner control: the next log is not consecutive")
    COUNTER[0] = real


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) else v


DECODED = []
SOURCE_OPENS = collections.Counter()


def count_opens(paths):
    """Counts every open of one of paths by this process from here on."""
    watched = {str(path) for path in paths}

    def note(event, args):
        if event == "open" and str(args[0]) in watched:
            SOURCE_OPENS[str(args[0])] += 1

    sys.addaudithook(note)


def load_document(path):
    """One whole trace document, metadata included."""
    text = path.read_text()
    DECODED.append(path)
    return json.loads(text)


# What one state of a witness shows: its action, the inputs of the action and the
# observations that decide it.
def observed(s):
    op = s["op"]
    if op == "issue":
        return op, (num(s["gMask"]), num(s["gMax"])), (num(s["gGen"]),)
    if op == "begin":
        return (op, (s["rVerb"], s["rKey"], s["rBucket"], num(s["rOwner"]), num(s["rGen"]), num(s["rLen"]),
                     num(s["rLimit"])), (s["accepted"], s["phase"]))
    if op == "start":
        return op, (), (s["accepted"], s["dec"], num(s["starts"]), s["phase"])
    if op == "cancel":
        return op, (), (s["accepted"], s["outcome"], s["stopped"], s["phase"])
    if op == "complete":
        return op, (s["inOk"],), (s["accepted"], s["outcome"], s["phase"])
    if op == "revoke":
        return op, (), (s["accepted"], s["gLive"])
    return op, (), (s["accepted"], s["phase"])


def issue(mask, bound, generation=1):
    return "issue", (mask, bound), (generation,)


def begin(verb, key, length=0, limit=0, bucket="b", owner=7, generation=1):
    return "begin", (verb, key, bucket, owner, generation, length, limit), (True, "Open")


ALLOWED = "start", (), (True, "Allow", 1, "Started")


def denied(reason, starts=0, phase="Open"):
    return "start", (), (False, reason, starts, phase)


def cancel(accepted, stopped, phase, outcome="None"):
    return "cancel", (), (accepted, outcome, stopped, phase)


def complete(ok, outcome, accepted=True, phase="Done"):
    return "complete", (ok,), (accepted, outcome, phase)


def revoke(accepted):
    return "revoke", (), (accepted, False)


# The runs of model.qnt, written out by hand, each after its init state.
WITNESSES = {
    "put": [issue(31, 5), begin("put", "a/x", 5), ALLOWED, complete(True, "Success")],
    "get": [issue(31, 5), begin("get", "a/x/y"), ALLOWED, complete(True, "Success")],
    "head": [issue(4, 5), begin("head", "a/x"), ALLOWED, complete(True, "Success")],
    "list": [issue(8, 5), begin("list", "a/b/", limit=100), ALLOWED, complete(True, "Success"),
             begin("list", "a/", limit=1), ALLOWED],
    "delete": [issue(16, 5), begin("delete", "a/x"), ALLOWED, complete(True, "Success")],
    "sibling": [issue(31, 5), begin("get", "ab/x"), denied("Outside_Prefix"), begin("get", "a"),
                denied("Outside_Prefix"), begin("get", "b/x"), denied("Outside_Prefix"),
                begin("list", "ab/", limit=1), denied("Outside_Prefix")],
    "denials": [issue(2, 5),
                begin("put", "a/x", 1), denied("Verb_Denied"),
                begin("get", "a/x", bucket="c"), denied("Wrong_Bucket"),
                begin("get", "a/x", owner=8), denied("Wrong_Owner"),
                begin("get", "a/../b"), denied("Bad_Name"),
                begin("get", "a/.soko"), denied("Bad_Name"),
                begin("get", "a/"), denied("Bad_Name"),
                begin("get", "a/x", 1), denied("Bad_Length"),
                begin("get", "a/x", limit=1), denied("Bad_Limit")],
    "exact_bound": [issue(31, 5), begin("put", "a/x", 5), ALLOWED, begin("put", "a/x", 6), denied("Too_Large"),
                    begin("put", "a/x", -1), denied("Bad_Length"), issue(31, 2000000, generation=2),
                    begin("put", "a/x", 1048576, generation=2), ALLOWED,
                    begin("put", "a/x", 1048577, generation=2), denied("Too_Large")],
    "limit": [issue(8, 5), begin("list", "a/", limit=101), denied("Bad_Limit"), begin("list", "a/"),
              denied("Bad_Limit"), begin("list", "a/", limit=100), ALLOWED],
    "revoke_before_start": [issue(31, 5), begin("get", "a/x"), revoke(True), denied("Not_Live"), revoke(False)],
    "cancel_before_start": [issue(31, 5), begin("get", "a/x"), cancel(True, True, "Stopped"),
                            denied("Stopped", phase="Stopped")],
    "cancel_after_start": [issue(31, 5), begin("put", "a/x", 5), ALLOWED, cancel(True, True, "Stopped"),
                           complete(True, "Suppressed"), denied("Stopped", starts=1, phase="Done")],
    "double_start": [issue(31, 5), begin("get", "a/x"), ALLOWED, denied("Already_Started", starts=1, phase="Started")],
    "stale_after_renewal": [issue(31, 5), begin("put", "a/x", 5), ALLOWED, issue(31, 5, generation=2),
                            complete(True, "Suppressed"), begin("put", "a/x", 5), denied("Wrong_Generation")],
    "failed_completion": [issue(31, 5), begin("get", "a/x"), ALLOWED, complete(False, "Failed"),
                          complete(True, "Failed", accepted=False), cancel(False, False, "Done", "Failed")],
    "revoke_after_start": [issue(31, 5), begin("get", "a/x"), ALLOWED, revoke(True), complete(True, "Suppressed")],
    "idle": [denied("None", phase="None"), cancel(False, False, "None"),
             complete(True, "None", accepted=False, phase="None")],
}


def witness_problems(name, states):
    """The witness is its own run: every state, in order."""
    want = [("init", (), (True, "None")), *WITNESSES[name]]
    got = [observed(s) for s in states]
    bad = [] if len(got) == len(want) else [f"{len(got)} states, not {len(want)}"]
    wrong = [i for i, (g, w) in enumerate(zip(got, want)) if g != w]
    if wrong:
        bad.append(f"state {wrong[0]} is {got[wrong[0]]}, not {want[wrong[0]]}")
    return bad


def witness_controls(loaded):
    """Damaged copies of the traces that were just checked and accepted."""
    failed = loaded["failed_completion"]
    changed = copy.deepcopy(failed)
    changed[-2]["outcome"] = "Success"
    cancelled = copy.deepcopy(failed)
    cancelled[-1]["outcome"] = "Success"
    refused = {
        "init alone": ("failed_completion", failed[:1]),
        "no second completion": ("failed_completion", failed[:5] + failed[6:]),
        "a changed rejected completion": ("failed_completion", changed),
        "a changed outcome at the cancel": ("failed_completion", cancelled),
        "switched names, put": ("put", loaded["get"]),
        "switched names, get": ("get", loaded["put"]),
    }
    for label, (name, states) in refused.items():
        require(witness_problems(name, states) != [], f"witness control: {label} was accepted")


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
ok, out = run("lean-axioms", [".raven/raven", "lean", "prove", controls / "Axioms.lean"], read=True)
if ok:
    problems = axiom_problems(out, theorems)
    require(not problems, "; ".join(problems))
owner_controls()
axiom_controls()
control_controls(base)
replay_controls()
divergence_controls()
for name in LEAN_CONTROLS:
    source = control_source(base, name)
    (controls / f"{name}.lean").write_text(source)
    label = f"lean-control-{name.lower()}"
    ok, out = run(label, [".raven/raven", "lean", "prove", controls / f"{name}.lean"], expect=(1,), read=True)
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
    ok, out = run(f"unit-{mode}", command, read=True)
    problems = unit_problems(out, STORAGE_TESTS, EXIT_CODES[f"unit-{mode}"])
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
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "40", "12345"],
               read=True)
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
require(sorted(WITNESSES) == sorted(NAMED), "the witness table does not name the 17 witnesses")
steps = []
documents, loaded = {}, {}
if all(p.is_file() for p in named):
    count_opens(named)
    documents = {name: load_document(p) for name, p in zip(NAMED, named)}
    pristine = {name: json.dumps(document) for name, document in documents.items()}
    loaded = {name: document["states"] for name, document in documents.items()}
    drifted = False
    for name, states in loaded.items():
        for i, state in enumerate(states):
            same = sorted(k for k in state if k != "#meta") == sorted(model_vars)
            drifted = not require(same, f"schema drift in {name}_run state {i}") or drifted
            steps.append(state)
    if not drifted:
        intact = True
        for name, states in loaded.items():
            problems = witness_problems(name, states)
            intact = require(not problems, f"{name}_run is not its run: {'; '.join(problems)}") and intact
        if intact:
            witness_controls(loaded)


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
    return [(s["rVerb"], s["rKey"], s["dec"]) for s in loaded.get(witness, []) if s["op"] == "start"]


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
    def replayed(label, files):
        ok, out = run(label, [exe, *files], read=True)
        problems = replay_problems(out, len(files))
        require(ok and not problems, f"{label}: {'; '.join(problems) or 'the command failed'}")

    replayed("replay-named", named)
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        replayed("replay-simulated", files)

    def mutate(witness, name, edit):
        data = copy.deepcopy(documents[witness])
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def diverges(label, program, trace, expected):
        ok, out = run(label, [program, trace], expect=(1,), read=True)
        problems = divergence_problems(expected, program, trace, EXIT_CODES[label], out)
        require(ok and not problems, f"{label} was not rejected as expected: {'; '.join(problems)}")

    def reject(path):
        diverges(f"reject-{path.stem}", exe, path, DAMAGED[path.name])

    big = lambda n: {"#bigint": str(n)}

    def on(op, **kv):
        return lambda states: [s.update(kv) for s in states if s["op"] == op]

    reject(mutate("put", "m-dec.json", on("start", dec="Not_Live")))
    reject(mutate("put", "m-starts.json", on("start", starts=big(2))))
    reject(mutate("stale_after_renewal", "m-outcome.json", on("complete", outcome="Success")))
    reject(mutate("sibling", "m-accepted.json", on("start", accepted=True)))
    reject(mutate("put", "m-gen.json", on("issue", gGen=big(5))))
    reject(mutate("put", "m-op.json", lambda s: s[1].__setitem__("op", MARKER)))
    reject(mutate("put", "m-key.json", on("begin", rKey="a/y")))
    reject(mutate("put", "m-len.json", on("begin", rLen=big(10 ** 9))))
    reject(mutate("put", "m-missing.json", lambda s: s[1].pop("outcome")))
    reject(mutate("put", "m-extra.json", lambda s: s[1].__setitem__("extra", True)))
    # One open and one decode per witness served the checks and all ten copies.
    opens = [SOURCE_OPENS[str(p)] for p in named]
    require(opens == [1] * len(NAMED) and DECODED == named,
            f"witness documents were read {opens} times and decoded {len(DECODED)} times")
    require(all(json.dumps(documents[name]) == text for name, text in pristine.items()),
            "a damaged copy changed its original")
    replayed("replay-restored", [traces / "put_run.itf.json"])

    # Compiled mutants. A build error fails the gate. Each must diverge at its named witness.
    if faults:
        def expect_divergence(mutant, mexe, witness):
            diverges(f"mutant-{mutant}-run", mexe, traces / f"{witness}.itf.json", MUTANT_DIVERGENCES[mutant])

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
