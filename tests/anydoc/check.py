"""Gate for the local Anydoc connector: package boundary, Lean proofs, unit tests in both
compile modes, a clean compiled consumer on real private files (checked, optimized and a
race-injection build), allocator faults, Quint exploration and ITF replay against the
production state machine, and negative controls that must each fail for the stated reason.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs
and a summary stay under .raven."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parent))
import seeded  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import ANSI, diverged, one_summary, replayed, scripted_report  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/anydoc"
LOCAL = PKG / "local"
TESTS = ROOT / "tests/anydoc"
SEEDS = 20
STEPS = 14
UNIT_CONTROLS = {
    # mutant: the expectation that must fail
    "group_ok": seeded.Expect(
        "boundary_vectors", None,
        'testing.expectf(t, fmt.tprint(got) == f[11], "vector %q got %v", text, got)',
        r'vector "read 0o100(?:644|660|604) 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok',
        'vector "read 0o100644 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok'),
    "cancel_beats_done": seeded.Expect(
        "advance_policies", "// Completion beats cancel even when nothing was ever admitted.",
        "testing.expect_value(t, s.phase, Phase.Done)",
        r"expected s\.phase to be Done, got Cancelled", "expected s.phase to be Done, got Cancelled"),
    "ignore_cancel": seeded.Expect(
        "advance_policies", "// Pre-cancel: nothing starts.",
        "testing.expect_value(t, s.phase, Phase.Cancelled)",
        r"expected s\.phase to be Cancelled, got Busy", "expected s.phase to be Cancelled, got Busy"),
    "no_stop": seeded.Expect(
        "advance_policies", "// Stop commits the first error and ends.",
        "testing.expect_value(t, s.phase, Phase.Stopped)",
        r"expected s\.phase to be Stopped, got Idle", "expected s.phase to be Stopped, got Idle"),
}
# The other two vector rows that the group_ok mutant breaks, and wrong rows.
UNIT_AUTHENTIC = {"group_ok": tuple(
    f'vector "read {mode} 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok' for mode in ("0o100660", "0o100604"))}
UNIT_NEAR = {"group_ok": tuple(
    f'vector "read 0o100644 {row}" got {got}' for row, got in (
        ("501 501 1 7 7 100 1000 5000 1 Not_Private", "Ok"),
        ("501 501 1 7 7 100 1000 5000 0 Not_Private", "Linked")))}
# The inputs after init: the kind of the event and its cancel flag.
POLL, CANCEL = ("Poll", False), ("Poll", True)
OK, FAIL = ("Commit_Ok", False), ("Commit_Failed", False)
# The named runs of model.qnt, listed a second time: policy, total and the
# ordered inputs of each.
WITNESSES = {
    "stop_run": ("Stop", 3, (POLL, FAIL)),
    "stop_after_ok_run": ("Stop", 3, (POLL, OK, POLL, FAIL)),
    "continue_run": ("Continue", 3, (POLL, FAIL, POLL, OK, POLL, OK)),
    "continue_all_fail_run": ("Continue", 2, (POLL, FAIL, POLL, FAIL)),
    "cancel_before_run": ("Continue", 2, (CANCEL,)),
    "cancel_before_stop_run": ("Stop", 3, (CANCEL,)),
    "cancel_after_progress_run": ("Continue", 3, (POLL, OK, CANCEL)),
    "cancel_after_failure_run": ("Continue", 3, (POLL, FAIL, CANCEL)),
    "complete_beats_cancel_run": ("Continue", 1, (POLL, OK, CANCEL)),
    "cancel_while_busy_ignored_run": ("Continue", 2, (POLL, CANCEL)),
    "terminal_absorbs_run": ("Stop", 2, (POLL, FAIL, CANCEL, OK, POLL)),
    "commit_without_item_run": ("Continue", 2, (OK,)),
    "empty_run": ("Stop", 0, (CANCEL,)),
    "single_run": ("Stop", 1, (POLL, OK)),
    "last_failure_under_stop_run": ("Stop", 1, (POLL, FAIL)),
}
# Each deliberately false invariant of model.qnt and when a state breaks it.
FALSE_INVARIANTS = {
    "neverCancelled": lambda st: st["phase"] == "Cancelled",
    "neverStopped": lambda st: st["phase"] == "Stopped",
    "failuresNeverCommit": lambda st: st["failed"] > 0,
}
# Quint 0.35's `run` report of a violated invariant.
VIOLATION = re.compile(r"\[violation\] Found an issue \([0-9]+ms(?: at (?:[0-9]+|Infinity) traces/second)?\)\.")
# A diagnostic of a model that Quint did not accept, anywhere in a report.
REJECTED_MODEL = re.compile(r"QNT[0-9]+|(?i:syntax)")
# The fields of the records `St` and `Inp` of model.qnt.
ST_FIELDS = {"phase": str, "policy": str, "total": int, "completed": int, "succeeded": int, "failed": int}
INP_FIELDS = {"kind": str, "cancel": bool, "policy": str, "total": int}
# Each private negative file: the line of its one forbidden expression and the
# compiler's diagnostic there.
NEGATIVES = {
    "private_parser": (8, r"'rtf_convert' is not exported by 'anydoc'"),
    "private_meta": (7, r"'fd_meta' is not exported by 'local'"),
    "bad_mode": (8, r"""Cannot convert untyped value '"convert"' to 'Operation' from 'untyped string'"""),
}
# The input columns of every row of proofs/vectors.txt, listed a second time, and
# the field count of each kind of row.
VECTOR_FIELDS = {"charge": 6, "read": 12, "epub_open": 3, "epub_import": 4}
VECTOR_INPUTS = (
    *("charge " + row for row in (
        "10 0 10", "10 0 11", "10 4 6", "10 4 7", "10 10 0", "10 10 1", "0 0 0", "0 0 1", "5 6 0",
        "18446744073709551615 18446744073709551615 0", "18446744073709551615 1 18446744073709551615",
        "18446744073709551615 0 18446744073709551615")),
    *(f"read {mode} 501 501 1 7 7 100 1000 5000 0" for mode in (
        "0o100600", "0o100400", "0o100200", "0o100000", "0o100644", "0o100660", "0o100604",
        "0o040700", "0o120777", "0o010600", "0o140600")),
    *("read 0o100600 " + row for row in (
        "502 501 1 7 7 100 1000 5000 0", "501 501 2 7 7 100 1000 5000 0", "501 501 0 7 7 100 1000 5000 0",
        "501 501 1 8 7 100 1000 5000 0", "501 501 1 7 7 -1 1000 5000 0", "501 501 1 7 7 0 1000 5000 0",
        "501 501 1 7 7 1000 1000 5000 0", "501 501 1 7 7 1001 1000 5000 0", "501 501 1 7 7 100 1000 5000 4900",
        "501 501 1 7 7 100 1000 5000 4901", "501 501 1 7 7 100 1000 5000 5000", "501 501 1 7 7 0 1000 5000 5000")),
    *(f"epub_open {size}" for size in (0, 1, 1000000, 1500000, 1572864, 4000000, 25000000, 256000000)),
    *("epub_import " + row for row in (
        "0 1", "1000000 1024", "4000000 1024", "4194304 0", "4194304 1", "25000000 1024")),
)
# mutant: the witness, row and action of the first difference, and the phase that
# the model expects there against the one of the seeded transition.
PHASE_CONTROLS = {
    "cancel_beats_done": ("empty_run", 1, "Poll", "Done", "Cancelled"),
    "ignore_cancel": ("cancel_before_run", 1, "Poll", "Cancelled", "Busy"),
    "no_stop": ("stop_run", 2, "Commit_Failed", "Stopped", "Idle"),
}
# A recorded input of stop_run that the model cannot produce:
# (label, row, action, field of `inp`, value).
INPUT_CONTROLS = (
    ("init-cancel", 0, "Init", "cancel", True),
    ("poll-policy", 1, "Poll", "policy", "Continue"),
    ("poll-total", 1, "Poll", "total", 2),
)
CONSUMER_OK = "anydoc consumer ok"
# The record of each seeded consumer, from tests/anydoc/consumer/main.odin.
GROUP_OK_RECORD = "FAIL: public.csv: failure None want Denied"
EARLY_LEAF_RECORD = "FAIL: reject case 0: 1 leaf stats"
GOLDEN_RECORD = ('FAIL: basic.csv: markdown "| name | value |\\n| --- | --- |\\n| alpha | 42 |"'
                 ' want "| name | value |\\n| --- | --- |\\n| `lpha | 42 |"')
FALSE_PROPOSITION = "Anydoc.charge 10 0 11 = some 11"
ALLOWED_PURE_IMPORTS = {"base:runtime", "core:unicode/utf8"}
EPUB_VENDOR = "vendor/odin-epub"
EPUB_URL = "https://github.com/tacogips/odin-epub.git"
EPUB_PIN = "3771251e21abf2e8ad1adf0c0260ea1951fbcd30"


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


# ---- judgments of one command each. `run(name, argv, env, expect)` judges the exit
# status and gives the output; no refusal repeats that output, its log has it. ----

def unit(run, label, argv, count):
    """One whole success of exactly `count` tests."""
    require(one_summary(run(label, argv), count), f"{label}: expected {count} tests to finish and pass")


def proof_controls(run, prover, source, directory):
    """Two private copies of the proof, each rejected for its own reason: a false
    example at its own line, and a use of the renamed theorem left unresolved."""
    original = source.read_text()
    seeded.false_example(run, prover, directory, original, "lean-false-theorem", "AnydocFalse.lean",
                         FALSE_PROPOSITION)
    require(original.count("theorem charge_some ") == 1, "the proof declares charge_some once")
    broken = original.replace("theorem charge_some ", "theorem charge_gone ")
    seeded.rejected_proof(run, prover, directory, original, "lean-broken-proof", "AnydocBroken.lean", broken,
                          {number for number, line in enumerate(broken.split("\n"), 1)
                           if re.search(r"\bcharge_some\b", line) and not line.lstrip().startswith("--")},
                          r"[Uu]nknown identifier [`'](?:Anydoc\.)?charge_some[`']")


def negative_caught(run, name, source):
    """Exit 1 and the mapped diagnostic at its line of the invoked file, named by
    its whole path. A source echo is indented, so only a line that starts with
    the path counts."""
    line, message = NEGATIVES[name]
    text = run("negative-" + name, ["odin", "check", source, "-file", "-vet"], expect=(1,))
    pattern = rf"(?m)^{re.escape(str(source))}\({line}:[0-9]+\) Error: {message}[ \t]*$"
    require(re.search(pattern, text) is not None, f"{name} failed for the wrong reason")


def plain_record(record):
    """One ITF record with its integers read."""
    return {key: int_of(value) if isinstance(value, dict) else value for key, value in record.items()}


def trace_int(value):
    """An ITF integer: a plain one or a decimal #bigint record."""
    if type(value) is int:
        return value
    require(type(value) is dict and value.keys() == {"#bigint"} and type(value["#bigint"]) is str
            and re.fullmatch(r"-?[0-9]+", value["#bigint"]) is not None, f"not an ITF integer: {value!r}")
    return int(value["#bigint"])


def model_record(value, fields):
    """One record of the model with exactly `fields`, each of its type."""
    require(type(value) is dict and value.keys() == fields.keys(), f"not a model record: {value!r}")
    record = {key: trace_int(value[key]) if kind is int else value[key] for key, kind in fields.items()}
    require(all(type(record[key]) is kind for key, kind in fields.items()), f"a field of another type: {value!r}")
    return record


def model_row(state):
    """(st, prev, inp, eff) of one ITF state. Other keys are ITF metadata."""
    require(type(state) is dict and type(state.get("eff")) is str, "a state without the model variables")
    return (model_record(state.get("st"), ST_FIELDS), model_record(state.get("prev"), ST_FIELDS),
            model_record(state.get("inp"), INP_FIELDS), state["eff"])


def model_step(before, kind, cancel):
    """(state, effect) after one input: `adv` of model.qnt, written here a second time."""
    if before["phase"] in ("Done", "Stopped", "Cancelled"):
        return before, "None"
    if before["phase"] == "Idle":
        if kind != "Poll":
            return before, "None"
        if before["completed"] >= before["total"]:
            return {**before, "phase": "Done"}, "Finished"
        if cancel:
            return {**before, "phase": "Cancelled"}, "Finished"
        return {**before, "phase": "Busy"}, "Start_Item"
    if kind == "Poll":
        return before, "None"
    result = "succeeded" if kind == "Commit_Ok" else "failed"
    counted = {**before, "completed": before["completed"] + 1, result: before[result] + 1}
    if kind == "Commit_Failed" and before["policy"] == "Stop":
        return {**counted, "phase": "Stopped"}, "Finished"
    if counted["completed"] >= counted["total"]:
        return {**counted, "phase": "Done"}, "Finished"
    return {**counted, "phase": "Idle"}, "Committed"


def first_violation(data, name):
    """Whether the ITF trace `data` is a run of the model from its init that
    breaks the false invariant `name` for the first time in its last row."""
    broken = FALSE_INVARIANTS[name]
    try:
        states = data["states"]
        require(type(states) is list and len(states) >= 2, "no list of two or more states")
        st, prev, inp, eff = model_row(states[0])
        policy, total = inp["policy"], inp["total"]
        fresh = {"phase": "Idle", "policy": policy, "total": total, "completed": 0, "succeeded": 0, "failed": 0}
        if (policy not in ("Stop", "Continue") or not 0 <= total <= 3 or st != fresh or prev != fresh
                or (inp["kind"], inp["cancel"], eff) != ("Init", False, "None")):
            return False
        for number, state in enumerate(states[1:], 2):
            before = st
            st, prev, inp, eff = model_row(state)
            if (inp["kind"] not in ("Poll", "Commit_Ok", "Commit_Failed") or prev != before
                    or (inp["policy"], inp["total"]) != (policy, total)
                    or (st, eff) != model_step(before, inp["kind"], inp["cancel"])
                    or broken(st) != (number == len(states))):
                return False
        return True
    except (KeyError, TypeError, ValueError):
        return False


def quint_violation(run, model, name, directory):
    """The false invariant `name`, selected alone, is violated: exit 1, the one
    verdict and a trace that this run wrote and that shows the violation."""
    witness = directory / f"{name}.itf.json"
    require(not witness.exists(), f"{name}: the trace exists before its run")
    text = run("quint-false-" + name, ["quint", "run", model, "--backend", "rust", "--invariant", name,
                                       "--max-steps", "12", "--max-samples", "2000", "--seed", "7",
                                       "--verbosity=1", "--out-itf", witness], expect=(1,))
    plain = ANSI.sub("", text)
    lines = [line.rstrip() for line in plain.splitlines()]
    verdicts = [line for line in lines if line.startswith("[")]
    require(len(verdicts) == 1 and VIOLATION.fullmatch(verdicts[0]) is not None
            and [line.strip() for line in lines if "❌" in line] in ([], [f"❌ {name}"])
            and [line for line in lines if line.startswith("error")] in ([], ["error: Invariant violated"])
            and REJECTED_MODEL.search(plain) is None,
            f"{name}: not one violation report")
    require(witness.is_file() and first_violation(json.loads(witness.read_text()), name),
            f"{name}: the trace does not show the violation")


def consumer_clean(run, name, argv):
    """Exit 0, and the clean marker once as the last line, with no failure."""
    lines = run(name, argv).rstrip("\n").split("\n")
    require(lines[-1] == CONSUMER_OK and lines.count(CONSUMER_OK) == 1
            and not any(line.startswith(("FAIL: ", "anydoc consumer: ")) for line in lines),
            f"{name}: no clean completion")


def consumer_caught(run, name, argv, record):
    """Exit 1, the mapped failure among the records, and as the last line the one
    total that counts exactly those records."""
    lines = run(name, argv, expect=(1,)).rstrip("\n").split("\n")
    failed = sum(line.startswith("FAIL: ") for line in lines)
    require(record in lines and CONSUMER_OK not in lines and lines[-1] == f"anydoc consumer: {failed} failures"
            and sum(line.startswith("anydoc consumer: ") for line in lines) == 1,
            f"{name}: the mapped failure {record!r} did not end the run")


def trace_inputs(trace):
    """(kind, cancel, policy, total) of every row of an ITF trace."""
    rows = [plain_record(state["inp"]) for state in json.loads(trace.read_text())["states"]]
    return [(row["kind"], row["cancel"], row["policy"], row["total"]) for row in rows]


def witness_traces(model, directory):
    """The one trace of each named witness. The model declares exactly these runs,
    the directory holds exactly their files and each file has the inputs of its
    own witness."""
    declared = re.findall(r"^  run (\w+) =", model.read_text(), re.M)
    require(sorted(declared) == sorted(WITNESSES), f"model.qnt declares other runs: {sorted(declared)}")
    emitted = sorted(path.name for path in directory.glob("*.itf.json"))
    require(emitted == sorted(f"{name}.itf.json" for name in WITNESSES), f"not one trace per witness: {emitted}")
    for name, (policy, total, inputs) in WITNESSES.items():
        expected = [(kind, cancel, policy, total) for kind, cancel in (("Init", False), *inputs)]
        require(trace_inputs(directory / f"{name}.itf.json") == expected, f"{name}: the trace has other inputs")
    return [directory / f"{name}.itf.json" for name in WITNESSES]


def replay_clean(run, name, binary, traces, env=None):
    """Exit 0, the one Raven success and the runner's own record, both with the
    work that these traces hold: one Init row each, every other row a step."""
    text = ANSI.sub("", run(name, [binary, *traces], env=env))
    count = len(traces)
    steps = sum(len(json.loads(trace.read_text())["states"]) - 1 for trace in traces)
    local = [line for line in text.split("\n") if "anydoc replay ok" in line]
    require(replayed(text, "anydoc", count) and local == [f"anydoc replay ok: {count} traces, {steps} steps"],
            f"{name}: not one success for {count} traces and {steps} steps")


def replay_caught(run, name, binary, trace, step, action, kind, fields=(), env=None):
    """Exit 1 and the one intended Raven report."""
    text = run(name, [binary, trace], env=env, expect=(1,))
    require(diverged(text, binary, trace, step, action, kind, fields),
            f"{name}: not the {kind} at step {step} action {action}")


def input_controls(run, binary, source, directory, env=None):
    """Each single impossible input is rejected at its row; the original replays."""
    for label, row, action, field, value in INPUT_CONTROLS:
        doc = json.loads(source.read_text())
        inp = doc["states"][row]["inp"]
        old = inp[field]
        if isinstance(old, dict):
            value = {"#bigint": str(value)}
        require(inp["kind"] == action and old != value, f"{label}: row {row} of {source.name} is not as expected")
        inp[field] = value
        changed = directory / f"{label}.itf.json"
        changed.write_text(json.dumps(doc))
        replay_caught(run, "replay-input-" + label, binary, changed, row, action, "ACTION_REJECTED", env=env)
    replay_clean(run, "replay-input-original", binary, [source], env)


def changed_expectation(run, binary, source, directory, env=None):
    """Only the final completed count of continue_run changes, from 3 to 4."""
    doc = json.loads(source.read_text())
    states = doc["states"]
    last = states[-1]["st"]["completed"]
    require(len(states) == 7 and int_of(last) == 3, "continue_run no longer ends at completed 3 after six steps")
    states[-1]["st"]["completed"] = {"#bigint": "4"} if isinstance(last, dict) else 4
    changed = directory / "changed.itf.json"
    changed.write_text(json.dumps(doc))
    replay_caught(run, "replay-changed-expectation", binary, changed, 6, "Commit_Ok", "STATE_MISMATCH",
                  (("st.completed", 4, 3),), env)


class Scripted:
    """A runner that starts nothing. `answer(argv)` gives (exit status, output);
    a status outside `expect` is refused as `run` of main refuses it."""

    def __init__(self, answer):
        self.answer = answer

    def __call__(self, name, argv, env=None, expect=(0,)):
        code, text = self.answer([str(a) for a in argv])
        if code not in expect:
            raise RuntimeError(f"{name}: exit {code}")
        return text


def refused(action, what):
    try:
        action()
    except (RuntimeError, ValueError):
        return
    require(False, f"control of the controls: {what} was accepted")


def check_unit_judgments():
    for count in (seeded.test_count(PKG), seeded.test_count(LOCAL)):
        line = f"Finished {count} tests in 1ms. All tests were successful.\n"
        unit(Scripted(lambda argv: (0, "\x1b[32m" + line + "\x1b[0m")), "unit", [], count)
        for what, code, text in (
                ("silence", 0, ""),
                ("a smaller run", 0, line.replace(f" {count} ", f" {count - 1} ")),
                ("a cut second count", 0, line + "Finished 9 tests"),
                ("a failed verdict", 0, line.replace("All tests were successful.", "1 test failed.")),
                ("an unsuccessful exit", 1, line)):
            refused(lambda: unit(Scripted(lambda argv: (code, text)), "unit", [], count), what)


def check_proof_judgments(directory):
    source = directory / "Scripted.lean"
    source.write_text("theorem charge_some : True := trivial\nexample := charge_some\n")
    good = {"AnydocFalse.lean": "/p/AnydocFalse.lean:4:60: error: Tactic `decide` proved that the proposition\n"
                                "  Anydoc.charge 10 0 11 = some 11\nis false\n",
            "AnydocBroken.lean": "/p/AnydocBroken.lean:2:11: error(lean.unknownIdentifier): "
                                 "Unknown identifier `charge_some`\n"}

    def check(reports, code=1):
        proof_controls(Scripted(lambda argv: (code, reports[Path(argv[-1]).name])), ["prove"], source, directory)

    check(good)
    original = source.read_text()
    refused(lambda: seeded.rejected_proof(Scripted(lambda argv: (1, good["AnydocFalse.lean"])), ["prove"], directory,
                                          original, "unchanged", "AnydocFalse.lean", original, {4},
                                          "Tactic"), "an unchanged private copy")
    false, broken = good["AnydocFalse.lean"], good["AnydocBroken.lean"]
    refused(lambda: check(good, -9), "a proof run ended by a signal")
    for what, name, report in (
            ("a missing file", "AnydocFalse.lean", "no such file or directory: AnydocFalse.lean\n"),
            ("another error about charge", "AnydocFalse.lean", false.replace("is false", "about charge")),
            ("the false example elsewhere", "AnydocFalse.lean", false.replace(":4:", ":1:")),
            ("swapped reports", "AnydocFalse.lean", broken),
            ("swapped reports", "AnydocBroken.lean", false),
            ("another unresolved name", "AnydocBroken.lean", broken.replace("`charge_some`", "`charge`"))):
        refused(lambda: check({**good, name: report}), what)
    source.write_text("theorem other : True := trivial\nexample := other\n")
    refused(lambda: check(good), "a proof without the theorem")


def check_consumer_judgments():
    ok = CONSUMER_OK + "\n"
    consumer_clean(Scripted(lambda argv: (0, ok)), "clean", [])
    for what, code, text in (
            ("no marker", 0, ""), ("a quoted marker", 0, "saw " + ok), ("a marker twice", 0, ok + ok),
            ("a failure beside the marker", 0, "FAIL: x\n" + ok), ("an unsuccessful exit", 1, ok)):
        refused(lambda: consumer_clean(Scripted(lambda argv: (code, text)), "clean", []), what)
    for record in (GROUP_OK_RECORD, EARLY_LEAF_RECORD, GOLDEN_RECORD):
        total = "anydoc consumer: 2 failures\n"
        good = f"{record}\nFAIL: a secondary failure\n{total}"
        consumer_caught(Scripted(lambda argv: (1, good)), "caught", [], record)
        name = record.split(":")[1]
        for what, code, text in (
                ("an unrelated failure with the same name", 1, f"FAIL:{name}: read error\nanydoc consumer: 1 failures\n"),
                ("a signal", -11, good), ("a missing total", 1, f"{record}\n"),
                ("a wrong total", 1, f"{record}\n{total}"), ("mixed success", 1, ok + good),
                ("a zero exit", 0, good)):
            refused(lambda: consumer_caught(Scripted(lambda argv: (code, text)), "caught", [], record), what)


def scripted_itf(policy, total, steps):
    """An ITF trace of one Init row and `steps`: (input, phase, completed,
    succeeded, failed, effect) of each, the counts written by hand."""
    def number(value):
        return {"#bigint": str(value)}

    def state(phase, completed, succeeded, failed):
        return {"phase": phase, "policy": policy, "total": number(total), "completed": number(completed),
                "succeeded": number(succeeded), "failed": number(failed)}

    def row(kind, cancel, before, after, effect):
        return {"st": after, "prev": before, "eff": effect,
                "inp": {"kind": kind, "cancel": cancel, "policy": policy, "total": number(total)}}

    first = state("Idle", 0, 0, 0)
    states = [row("Init", False, first, first, "None")]
    for (kind, cancel), phase, completed, succeeded, failed, effect in steps:
        states.append(row(kind, cancel, states[-1]["st"], state(phase, completed, succeeded, failed), effect))
    return {"states": states}


def check_witness_judgments(directory):
    traces = directory / "witnesses"
    traces.mkdir()
    model = directory / "scripted.qnt"
    model.write_text("".join(f"  run {name} =\n" for name in reversed(WITNESSES)))

    def emit(name, policy, total, inputs):
        doc = scripted_itf(policy, total, [(given, "Idle", 0, 0, 0, "None") for given in inputs])
        (traces / f"{name}.itf.json").write_text(json.dumps(doc))

    for name, witness in WITNESSES.items():
        emit(name, *witness)
    require(len(witness_traces(model, traces)) == 15, "the fifteen traces were refused")
    policy, total, inputs = WITNESSES["terminal_absorbs_run"]
    for what, witness in (("another witness under this name", WITNESSES["single_run"]),
                          ("a dropped final action", (policy, total, inputs[:-1])),
                          ("another policy", ("Continue", total, inputs)),
                          ("another total", (policy, total + 1, inputs)),
                          ("another order", (policy, total, (inputs[1], inputs[0], *inputs[2:])))):
        emit("terminal_absorbs_run", *witness)
        refused(lambda: witness_traces(model, traces), what)
    emit("terminal_absorbs_run", policy, total, inputs)
    taken = traces / "terminal_absorbs_run.itf.json"
    genuine = taken.read_text()
    other = traces / "single_run_copy.itf.json"
    taken.rename(other)
    refused(lambda: witness_traces(model, traces), "another name among fifteen traces")
    other.unlink()
    refused(lambda: witness_traces(model, traces), "a missing trace")
    taken.write_text(genuine)
    other.write_text(genuine)
    refused(lambda: witness_traces(model, traces), "an extra trace")
    other.unlink()
    model.write_text(model.read_text() + "  run extra_run =\n")
    refused(lambda: witness_traces(model, traces), "an undeclared witness in the list")


def check_negative_judgments():
    for name, (line, message) in NEGATIVES.items():
        plain = message.replace("\\", "")
        head = f"/a b/negative/{name}.odin({line}:6) Error: {plain} "
        genuine = f"{head}\n\t_ = x \n\t    ^~^ \n"

        def caught(code, text):
            negative_caught(Scripted(lambda argv: (code, text)), name, f"/a b/negative/{name}.odin")

        caught(1, genuine)
        swapped = next(other for other in NEGATIVES if other != name)
        for what, code, text in (
                ("a source echo", 1, f"\t{head}\n"),
                ("another string error", 1, genuine.replace(plain, "Cannot convert string to 'int'")),
                ("swapped names", 1, genuine.replace(f"{name}.odin", f"{swapped}.odin")),
                ("another line", 1, genuine.replace(f"({line}:", f"({line + 1}:")),
                ("another directory", 1, genuine.replace("/a b/negative/", "/other/")),
                ("exit 2", 2, genuine), ("a signal", -11, genuine), ("a success", 0, genuine)):
            refused(lambda: caught(code, text), f"{name}: {what}")


def check_violation_judgments(directory):
    failed = ((POLL, "Busy", 0, 0, 0, "Start_Item"), (FAIL, "Stopped", 1, 0, 1, "Finished"))
    genuine = {
        "neverCancelled": scripted_itf("Continue", 2, [(CANCEL, "Cancelled", 0, 0, 0, "Finished")]),
        "neverStopped": scripted_itf("Stop", 3, failed),
        "failuresNeverCommit": scripted_itf("Continue", 3, [failed[0], (FAIL, "Idle", 1, 0, 1, "Committed")]),
    }
    record = "[violation] Found an issue (5ms).\n"
    made = iter(range(1000))

    def judge(name, doc, code=1, said=None, stale=False):
        folder = directory / f"violation-{next(made)}"
        folder.mkdir()
        text = doc if doc is None or isinstance(doc, str) else json.dumps(doc)

        def answer(argv):
            if text is not None:
                Path(argv[-1]).write_text(text)
            return code, record + f"  ❌ {name}\nerror: Invariant violated\n" if said is None else said

        if stale:
            (folder / f"{name}.itf.json").write_text(text)
        quint_violation(Scripted(answer), "model.qnt", name, folder)

    for name, doc in genuine.items():
        judge(name, doc)
        judge(name, doc, said=record)
    # A Stop failure also commits a failure.
    judge("failuresNeverCommit", genuine["neverStopped"])
    stopped = genuine["neverStopped"]
    for what, name, doc in (
            ("no trace", "neverStopped", None),
            ("a malformed trace", "neverStopped", "{"),
            ("an empty trace", "neverStopped", {"states": []}),
            ("the trace of another invariant", "neverCancelled", stopped),
            ("a Continue failure", "neverStopped", genuine["failuresNeverCommit"]),
            ("a violation before the last row", "neverStopped", {"states": [*stopped["states"], stopped["states"][-1]]}),
            ("a transition that the model lacks", "neverStopped",
             scripted_itf("Stop", 3, [failed[0], (FAIL, "Stopped", 2, 0, 1, "Finished")])),
            ("another input", "neverStopped", scripted_itf("Stop", 3, [failed[0], (OK, *failed[1][1:])])),
            ("a cancel that was not asked for", "neverCancelled",
             scripted_itf("Continue", 2, [(POLL, "Cancelled", 0, 0, 0, "Finished")]))):
        refused(lambda: judge(name, doc), f"{name}: {what}")
    # A Boolean cancel of either value: a Busy commit does not read it.
    cancelled = json.loads(json.dumps(stopped))
    cancelled["states"][-1]["inp"]["cancel"] = True
    judge("neverStopped", cancelled)

    def missing(row):
        del row["inp"]["cancel"]

    # One field of one row of a fresh copy. The rows of a scripted trace share
    # their records, which the JSON round trip separates.
    for what, number, change in (
            ("no cancel", -1, missing),
            ("a numeric cancel", -1, lambda row: row["inp"].update(cancel=0)),
            ("a commit while Idle", 1, lambda row: row["inp"].update(kind="Commit_Ok")),
            ("an Init that is not fresh", 0, lambda row: row["st"].update(completed={"#bigint": "1"})),
            ("a broken prev link", -1, lambda row: row["prev"].update(phase="Idle"))):
        changed = json.loads(json.dumps(stopped))
        change(changed["states"][number])
        # As text: 0 equals False as a Python value.
        require(json.dumps(changed) != json.dumps(stopped), f"control of the controls: {what} changed nothing")
        refused(lambda: judge("neverStopped", changed), f"neverStopped: {what}")
    named = record + "  ❌ neverStopped\n"
    for what, code, said in (
            ("exit 2", 2, "no violation found\n"), ("no violation", 1, "[ok] No violation found (5ms).\n"),
            ("mixed verdicts", 1, "[ok] No violation found (5ms).\n" + named), ("a repeated report", 1, record + named),
            ("another invariant", 1, record + "  ❌ safe\n"), ("another error", 1, named + "error: Runtime error\n"),
            ("a signal", -9, named), ("a success", 0, named),
            ("a model code", 1, named + "QNT123: invalid input\n"),
            ("a model syntax report", 1, named + "Syntax error\n")):
        refused(lambda: judge("neverStopped", stopped, code=code, said=said), what)
    refused(lambda: judge("neverStopped", stopped, stale=True), "a trace from an earlier run")


def check_vector_judgments():
    text = (PKG / "proofs/vectors.txt").read_text()
    check_vectors(text, require)
    lines = text.splitlines()
    check_vectors("\n".join(reversed(lines)), require)
    charge = "charge 10 0 11 false 0"
    mode = "read 0o100644 501 501 1 7 7 100 1000 5000 0 Not_Private"
    for what, changed in (
            ("a word for a Boolean", text.replace(charge, "charge 10 0 11 typo 0")),
            ("an extra field", text.replace(charge, charge + " 0")),
            ("invalid digits", text.replace(charge, "charge 1_0 0 11 false 0")),
            ("a mode above u32", text.replace(mode, mode.replace("0o100644", "0o40000100644"))),
            ("no EPUB prices", "\n".join(line for line in lines if not line.startswith("epub_"))),
            ("a repeated row for another", text.replace("epub_open 1572864 56623104", "epub_open 1500000 54000000"))):
        require(changed != text, f"control of the controls: {what} changed nothing")
        refused(lambda: check_vectors(changed, require), what)


def check_replay_judgments(directory):
    traces = []
    for name, rows in (("short", 3), ("long", 5)):
        traces.append(directory / f"{name}.itf.json")
        traces[-1].write_text(json.dumps({"states": [{}] * rows}))
    raven = "Replayed 2 traces (anydoc) leaks=0 bad_frees=0\n"
    local = "anydoc replay ok: 2 traces, 6 steps\n"
    replay_clean(Scripted(lambda argv: (0, raven + local)), "clean", "/b", traces)
    for what, code, text in (
            ("no Raven record", 0, local), ("no local record", 0, raven),
            ("another trace count", 0, raven.replace(" 2 ", " 1 ") + local),
            ("another step count", 0, raven + local.replace("6 steps", "28 steps")),
            ("a duplicate", 0, raven + local + local), ("an unsuccessful exit", 1, raven + local)):
        refused(lambda: replay_clean(Scripted(lambda argv: (code, text)), "clean", "/b", traces), what)

    path = "/with space/stop_run.itf.json"
    fields = (("st.phase", "Stopped", "Idle"),)
    report = scripted_report("/b", path, 2, "Commit_Failed", "STATE_MISMATCH", fields)

    def caught(code, text):
        replay_caught(Scripted(lambda argv: (code, text)), "caught", "/b", path, 2, "Commit_Failed",
                      "STATE_MISMATCH", fields)

    caught(1, report)
    header = report.split("\n", 1)[0]
    for what, code, text in (
            ("another path", 1, report.replace(path, "/with space/other.itf.json")),
            ("swapped values", 1, report.replace("Stopped actual Idle", "Idle actual Stopped")),
            ("a quoted field", 1, report.replace("  field ", "  detail: field ")),
            ("another row", 1, report.replace("step 2 ", "step 1 ")),
            ("another kind", 1, report.replace("STATE_MISMATCH", "DECODE")),
            ("a quoted header", 1, "saw " + report),
            ("a second report", 1, report + header + "\n"),
            ("values of another report", 1, report.replace("  field st.phase: expected Stopped actual Idle\n", "")
             + "  field st.phase: expected Stopped actual Idle\n"),
            ("a memory report", 1, report + "memory error: 1 leaked allocations, 0 bad frees\n"),
            ("a memory exit", 3, report), ("a signal", -11, report), ("a success", 0, report)):
        refused(lambda: caught(code, text), what)

    # A path or runner that holds the words of a record is not a record; a real
    # success record or memory report beside the same report is still refused.
    odd_path = "/Replayed 3/memory error/stop_run.itf.json"
    odd_runner = "/memory error/Replayed 3/b"
    odd = scripted_report(odd_runner, odd_path, 2, "Commit_Failed", "STATE_MISMATCH", fields)

    def caught_odd(text):
        replay_caught(Scripted(lambda argv: (1, text)), "caught", odd_runner, odd_path, 2, "Commit_Failed",
                      "STATE_MISMATCH", fields)

    caught_odd(odd)
    refused(lambda: caught_odd(odd + "Replayed 1 traces (anydoc) leaks=0 bad_frees=0\n"), "a real success record")
    refused(lambda: caught_odd(odd + "memory error: 1 leaked allocations, 0 bad frees\n"), "a real memory report")


def check_judgments(directory):
    """Before any build: every judgment accepts its own intended result and
    refuses each single change."""
    check_unit_judgments()
    check_proof_judgments(directory)
    check_negative_judgments()
    check_violation_judgments(directory)
    check_vector_judgments()
    check_consumer_judgments()
    check_witness_judgments(directory)
    check_replay_judgments(directory)


def check_epub_pin(run, require):
    """The reader is a declared submodule at one gitlink whose checkout is that exact, clean commit."""
    modules = (ROOT / ".gitmodules").read_text()
    section = re.search(r'\[submodule "%s"\]\s+path = %s\s+url = (\S+)' % (re.escape(EPUB_VENDOR), re.escape(EPUB_VENDOR)), modules)
    require(section is not None and section.group(1) == EPUB_URL, "vendor/odin-epub is not declared with the pinned URL")
    link = run("epub-gitlink", ["git", "ls-files", "-s", "--", EPUB_VENDOR])
    require(link.split()[:2] == ["160000", EPUB_PIN], "gitlink is not the pinned commit: " + link.strip())
    head = run("epub-checkout", ["git", "-C", EPUB_VENDOR, "rev-parse", "HEAD"])
    require(head.strip() == EPUB_PIN, "checkout is not the pinned commit: " + head.strip())
    dirty = run("epub-clean", ["git", "-C", EPUB_VENDOR, "status", "--porcelain", "--ignored=no"])
    require(dirty.strip() == "", "pinned checkout has local changes:\n" + dirty)


@fault_controls.rehearsal
def check_seeded_judgments(work):
    require(len(UNIT_CONTROLS) == 4, "four pure mutants")
    seeded.check_controls(work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS, UNIT_AUTHENTIC, UNIT_NEAR)


def main():
    faults = fault_controls.wanted("verify:anydoc", [
        *fault_controls.defines("ANYDOC_MUTANT", dict.fromkeys(
            [*UNIT_CONTROLS, *PHASE_CONTROLS, "group_ok", "early_leaf"]), PKG),
        ("Lean false example", PKG / "proofs/Anydoc.lean", "end Anydoc"),
        ("Lean renamed theorem", PKG / "proofs/Anydoc.lean", "theorem charge_some "),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="anydoc-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="anydoc-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}
    sys.path.insert(0, str(TESTS))
    import fixtures

    def run(name, argv, env=None, expect_fail=False, cwd=None, timeout=1800, expect=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                        timeout=timeout, env=merged, cwd=cwd or ROOT)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(f"{name} timed out (a timeout is never a passing negative control), log {log}")
        if expect is None:
            ok = (code != 0) if expect_fail else (code == 0)
        else:
            ok, expect_fail = code in expect, 0 not in expect
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed (exit {code}), log {log}")
        return text

    def fresh_dir(label):
        d = work / label
        d.mkdir(mode=0o700)
        os.chmod(d, 0o700)
        return d

    check_judgments(fresh_dir("judgments"))

    # ---- the pinned EPUB reader: declared submodule, exact gitlink, matching checkout --------
    check_epub_pin(run, require)

    # ---- package boundary, including everything reachable transitively -------------------
    deps =ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "odin/pdfcli", "--forbid", "odin/workboard"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", LOCAL, "--forbid", "vendor",
                     "--forbid-tests-under", PKG, *shared])
    run("deps-local", [sys.executable, "-B", deps, LOCAL, "--require", PKG, "--require", "vendor/odin-pdf",
                       "--require", EPUB_VENDOR, "--forbid", "vendor/raven", "--forbid-tests-under", LOCAL, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", LOCAL, "--require", PKG,
                          "--require", EPUB_VENDOR, "--forbid", "vendor/raven",
                          "--forbid-tests-under", PKG, "--forbid-tests-under", LOCAL, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG,
                        "--require", "vendor/raven/quint-odin", "--forbid", LOCAL, "--forbid", "vendor/odin-pdf",
                        "--forbid", EPUB_VENDOR])
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in ALLOWED_PURE_IMPORTS, f"{source.name} imports {imported}")
    for source in sorted(LOCAL.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"\bcore:(os|c/libc)\b|\bcore:sys/(?!posix)", text) is None, f"{source.name} uses a wider host surface")
        for banned in ("posix.system", "posix.exec", "posix.fork", "posix.popen", "libc.system", "getenv"):
            require(banned not in text, f"{source.name} uses {banned}")

    # ---- independent evaluation of the shared boundary vectors ----------------------------
    check_vectors((PKG / "proofs/vectors.txt").read_text(), require)

    # ---- Lean: no holes, no axioms, false theorem rejected, pristine rerun -------------------
    lean = PKG / "proofs/Anydoc.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "partial"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    if faults:
        proof_controls(run, [ROOT / ".raven/raven", "lean", "prove"], lean, fresh_dir("lean-false"))

    # ---- unit tests of the pure package, both modes, bad memory fatal ------------------------
    for mode in check_modes.select(("none", "speed")):
        unit(run, "pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/pure-{mode}"], seeded.test_count(PKG))
    check_seeded_judgments(work)
    if faults:
        seeded.controls(seeded.launcher(evidence, ROOT, summary["steps"]), work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS)

    # ---- in-package seams of the local adapter: page writer, bounded allocator, reader codes --------
    # (@(test) procedures in _test.odin files; the production closure above forbids them.)
    for mode in check_modes.select(("none", "speed")):
        unit(run, "local-" + mode, ["odin", "test", LOCAL, "-vet", "-vet-packages:anydoc,anydoc_local,local",
                                    f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/local-{mode}"],
             seeded.test_count(LOCAL))

    # ---- compiled consumer on real private files -----------------------------------------------
    flavors = check_modes.select((("none", ["-debug"], []), ("speed", [], []),
               ("hooks", [], ["-define:ANYDOC_HOOKS=true"])))
    for label, extra, defines in flavors:
        mode = label if label == "none" else check_modes.last()
        binary = work / ("consumer-" + label)
        run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet",
                                        "-vet-packages:main,anydoc,local", f"-o:{mode}", *extra, *defines,
                                        f"-out:{binary}"])
        private, public = prepare(work, label, fixtures)
        consumer_clean(run, "consumer-run-" + label, [binary, private, public, TESTS])
    # The same real files with the seeded permission defect must be caught by the consumer.
    if faults:
        mutant_bin = work / "consumer-mutant"
        run("consumer-build-group_ok", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                        check_modes.tool(), "-define:ANYDOC_MUTANT=group_ok", f"-out:{mutant_bin}"])
        private, public = prepare(work, "mutant", fixtures)
        consumer_caught(run, "consumer-run-group_ok", [mutant_bin, private, public, TESTS], GROUP_OK_RECORD)

        # A stat of the first name before the batch is admitted changes neither the
        # rejection nor the empty batch; only the observer of a hook build sees it.
        early_bin = work / "consumer-early-leaf"
        run("consumer-build-early_leaf", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                          check_modes.tool(), "-define:ANYDOC_HOOKS=true", "-define:ANYDOC_MUTANT=early_leaf",
                                          f"-out:{early_bin}"])
        private, public = prepare(work, "early-leaf", fixtures)
        consumer_caught(run, "consumer-run-early_leaf", [early_bin, private, public, TESTS], EARLY_LEAF_RECORD)

    # A changed golden byte must fail the driver.
    shadow = work / "tests-shadow"
    shutil.copytree(TESTS / "golden", shadow / "golden")
    shutil.copy(TESTS / "cases.txt", shadow / "cases.txt")
    shutil.copy(TESTS / "stress_cases.txt", shadow / "stress_cases.txt")
    shutil.copy(TESTS / "office_cases.txt", shadow / "office_cases.txt")
    golden = shadow / "golden/basic.out"
    data = bytearray(golden.read_bytes())
    data[data.index(b"alpha")] ^= 0x01
    golden.write_bytes(bytes(data))
    private, public = prepare(work, "golden", fixtures)
    consumer_caught(run, "consumer-run-golden-mutation",
                    [work / f"consumer-{check_modes.last()}", private, public, shadow], GOLDEN_RECORD)

    # ---- negative compile controls: private symbols and closed tags -----------------------------
    for name in NEGATIVES:
        negative_caught(run, name, TESTS / "negative" / (name + ".odin"))
    run("negative-public-ok", ["odin", "check", TESTS / "negative/public_ok.odin", "-file", "-vet"])

    # ---- Quint: model check, named witnesses, coverage, counterexamples ---------------------------
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = witness_traces(model, evidence)
    witness_count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    coverage(traces, require)
    # Their traces stay outside the replayed inventory.
    violations = fresh_dir("violations")
    for bad in FALSE_INVARIANTS:
        quint_violation(run, model, bad, violations)

    # ---- replay through production advance; every control must fail on its field --------------------
    clean = work / "replay-clean"
    env = {"RAVEN_RUN_DIR": str(work)}
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    replay_clean(run, "replay-clean", clean, traces, env)
    input_controls(run, clean, evidence / "stop_run.itf.json", work, env)
    for mutant, (witness, step, action, wanted, got) in PHASE_CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:ANYDOC_MUTANT={mutant}", f"-out:{binary}"])
        trace = evidence / f"{witness}.itf.json"
        replay_caught(run, "control-" + mutant, binary, trace, step, action, "STATE_MISMATCH",
                      (("st.phase", wanted, got),), env)
        replay_clean(run, "replay-control-" + mutant + "-clean", clean, [trace], env)
    # A changed expectation in a real trace is rejected by the clean build.
    changed_expectation(run, clean, evidence / "continue_run.itf.json", work, env)
    if faults:
        replay_clean(run, "replay-clean-final", clean, traces, env)

    # ---- pristine rerun of the proof and the unit tests after every control -----------------------------
    if faults:
        run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
        unit(run, "pure-final", ["odin", "test", PKG, "-vet", check_modes.tool(),
                                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                 f"-out:{work}/pure-final"], seeded.test_count(PKG))
    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
    # The witnesses replay the unchanged batch state machine only. EPUB parsing, native
    # allocation, Unicode and the admission prices are held by the consumer, the in-package
    # tests and the Lean arithmetic above, never by Quint.
    require("epub" not in model.read_text().lower(), "the batch model must stay independent of EPUB")
    summary["quint_scope"] = "batch phase, policy, cancellation and counts; no format, parser or pricing"
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("anydoc check passed", (evidence / "summary.json").relative_to(ROOT))


def prepare(work, label, fixtures):
    private = work / ("fx-" + label)
    private.mkdir(mode=0o700)
    fixtures.build(private)
    public = work / ("pub-" + label)
    public.mkdir()
    os.chmod(public, 0o755)
    return private, public


def int_of(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def coverage(traces, require):
    totals, phases, policies = set(), set(), set()
    cancelled_at = set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            st = state["st"]
            totals.add(int_of(st["total"]))
            phases.add(st["phase"])
            policies.add(st["policy"])
            if st["phase"] == "Cancelled":
                cancelled_at.add(int_of(st["completed"]) > 0)
    require(totals >= {0, 1, 2, 3}, f"traces do not cover 0 to 3 items: {sorted(totals)}")
    require(phases >= {"Idle", "Busy", "Done", "Stopped", "Cancelled"}, f"phases reached: {sorted(phases)}")
    require(policies == {"Stop", "Continue"}, f"policies reached: {sorted(policies)}")
    require(cancelled_at == {True, False}, "cancellation was not witnessed both before and after progress")


def vector_number(text, bits, signed=False):
    """A decimal, or `0o` octal, number that fits its width. Anything else raises."""
    pattern = r"-?(?:0|[1-9][0-9]*)" if signed else r"0o[0-7]+|0|[1-9][0-9]*"
    require(re.fullmatch(pattern, text) is not None, "vector number " + text)
    value = int(text, 0)
    low, high = (-(1 << bits - 1), 1 << bits - 1) if signed else (0, 1 << bits)
    require(low <= value < high, "vector number out of range " + text)
    return value


def check_vectors(text, require):
    """Python evaluation of the vector file with its own bit logic, never the Odin
    code. The rows are exactly the listed inputs, in any order."""
    inputs = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = line.split()
        require(VECTOR_FIELDS.get(f[0]) == len(f), "vector fields " + line)
        if f[0] == "charge":
            cap, used, n, after = (vector_number(f[at], 64) for at in (1, 2, 3, 5))
            require(f[4] in ("true", "false"), "vector Boolean " + line)
            ok = used <= cap and n <= cap - used
            require(ok == (f[4] == "true") and (used + n if ok else used) == after, "vector " + line)
            inputs.append(" ".join(f[:4]))
        elif f[0] == "read":
            mode, uid, euid = (vector_number(f[at], 32) for at in (1, 2, 3))
            links, dev, ddev, item_cap, batch_cap, used = (vector_number(f[at], 64) for at in (4, 5, 6, 8, 9, 10))
            size = vector_number(f[7], 64, signed=True)
            kind = mode & 0o170000
            if kind != 0o100000: verdict = "Not_Regular"
            elif uid != euid: verdict = "Wrong_Owner"
            elif mode & 0o077 or not mode & 0o400: verdict = "Not_Private"
            elif links != 1: verdict = "Linked"
            elif dev != ddev: verdict = "Other_Device"
            elif size < 0: verdict = "Bad_Size"
            elif size > item_cap: verdict = "Too_Large"
            elif used > batch_cap or size > batch_cap - used: verdict = "Batch_Input"
            else: verdict = "Ok"
            require(verdict == f[11], "vector " + line + " -> " + verdict)
            inputs.append(" ".join(f[:11]))
        elif f[0] == "epub_open":
            size, price = vector_number(f[1], 64), vector_number(f[2], 64)
            require(4 * size + min(48 * 2**20, 32 * size) == price, "vector " + line)
            inputs.append(" ".join(f[:2]))
        else:
            size, occ, price = (vector_number(f[at], 64) for at in (1, 2, 3))
            require(min(128 * 2**20, 32 * size + 4096 * occ) == price, "vector " + line)
            inputs.append(" ".join(f[:3]))
    require(sorted(inputs) == sorted(VECTOR_INPUTS), "the vector rows are not the listed inputs")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
