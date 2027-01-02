#!/usr/bin/env python3
"""Gate for the deletion of `noko gc`.

Run through `.raven/raven builds run -- python -B odin/gcsweep/remove/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command.
Its exit status and complete log path are printed. All stores are synthetic.
"""
import json
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import noko_children  # noqa: E402

os.chdir(ROOT)
RUN = run_dir(ROOT) / "gcdelete-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/gcsweep/remove"
SPEC = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/GcDelete.lean"
NAMED = ["report", "delete", "late_claim", "busy", "crash_before_commit", "crash_after_commit",
         "resume", "resurrect"]
CONTROLS = [("RECHECK", "liveKept"), ("FENCE", "retiredStays"), ("RECORD", "recoverable")]

faults = fault_controls.wanted("verify:gc-delete", [
    *((f"model {switch}", SPEC, f"pure val {switch} = true") for switch, _ in CONTROLS),
    ("native recheck", "odin/gcsweep/family.odin", "#config(GCSWEEP_MUTANT_RECHECK, false)"),
    ("pure member", "odin/gcsweep/family.odin", "#config(GCSWEEP_MUTANT_MEMBER, false)"),
    ("native member", "odin/gcsweep/family.odin", "#config(GCSWEEP_MUTANT_MEMBER, false)"),
    ("CLI default apply", "odin/cmd/noko/gc_darwin.odin", "#config(GC_MUTANT_DEFAULT_APPLY, false)"),
])
PURE_TESTS, NATIVE_TESTS = 13, 14
# The tables a statement of this package may change.
TABLES = {
    "workflow_nested_invocation_refs", "workflow_nested_invocations", "workflow_runtime_executions",
    "work_cancellations", "work_attempts", "workflow_runtime_snapshots", "workflow_session_claims",
    "workflow_claim_protocol", "workflow_attempt_proofs", "workflow_execution_routes",
    "workflow_execution_admissions", "workflow_execution_owners", "workflow_review_receipts",
    "workflow_review_stages", "workflow_message_payload_index", "workflow_messages",
    "workflow_runtime_payloads", "workflow_runtime_payload_refs", "session_retention_tombstones",
    "session_message_retention_tombstones",
}
SEED = "12345"
# The budget the real CLI harness shares among its children.
CLI_ENVIRONMENT = {**os.environ, noko_children.BUDGET_VARIABLE: str(noko_children.CLI_BUDGET)}
COUNTER = [0]


def run(label, cmd, expect=0, cwd=ROOT, contains=(), limit=noko_children.CHILD_LIMIT, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    status, out, problem = noko_children.supervise(cmd, log, cwd=cwd, env=env, limit=limit)
    ok = not problem and status == expect and all(needle in out for needle in contains)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {status} log: {log}", flush=True)
    if not ok:
        print(out[-6000:])
        sys.exit(f"{label} failed, complete log {log}")
    return out


# The controls of the supervision, once per gate: one of them starts a child in
# its own session, which only an unsupervised owner can always stop.
CONTROLS_RUN = RUN / "supervision"
CONTROLS_RUN.mkdir()
noko_children.check(CONTROLS_RUN)


# 1. Boundaries. Only this package deletes, and nothing below it may reach it.
forbidden = [part for name in ("odin/cmd", "odin/runhost", "odin/memory", "odin/adapter", "vendor/miko")
             for part in ("--forbid", name)]
run("deps-remove", ["python", "-B", DEPS, PACKAGE, "--require", "odin/gcsweep",
                    "--require", "odin/gcsweep/local", *forbidden])
run("deps-pure", ["python", "-B", DEPS, "odin/gcsweep", "--forbid", PACKAGE])
run("deps-reader", ["python", "-B", DEPS, "odin/gcsweep/local", "--forbid", PACKAGE])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE])

# 2. The statements that change rows name a closed set of tables.
ODIN_TEXT = re.compile(r"""//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])+'|`[^`]*`""", re.S)
SQL_TOKEN = re.compile(r"""'(?:[^']|'')*'|--[^\n]*|/\*.*?\*/|"(?:[^"]|"")*"|`[^`]*`|\[[^\]]*\]|\w+|\S""", re.S)
# The permanent fences are built from these exact lines. Their triggers only
# abort a write, so they are taken out before the scan and must stay as written.
# No other statement may create or drop a trigger.
FENCE_FILE = "fences_darwin.odin"
FENCE_LINES = (
    'for operation in ([2]string{"insert", "update"}) {',
    'verb := "INSERT" if operation == "insert" else "UPDATE"',
    'drop, drop_err := strings.concatenate({"DROP TRIGGER IF EXISTS ", name}, db.allocator)',
    'create, create_err := strings.concatenate({"CREATE TRIGGER ", name, " BEFORE ", verb, " ON ", table, '
    '" WHEN EXISTS (SELECT 1 FROM ", tombstones, " WHERE ", fence.predicate, '
    '") BEGIN SELECT RAISE(ABORT, \'", message, "\'); END"}, db.allocator)',
)
# Schema setup: the only tables this package may create.
CREATED = {"session_retention_tombstones", "session_message_retention_tombstones"}


class Rejected(Exception):
    pass


# The escapes of an interpreted Odin string that the rule reads. Any other form,
# or a code above ASCII written as one byte, is refused.
ESCAPE = re.compile(r"\\(?:x([0-9a-fA-F]{2})|u([0-9a-fA-F]{4})|U([0-9a-fA-F]{8})|(.?))", re.S)
ESCAPES = {"a": "\a", "b": "\b", "e": "\x1b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v",
           "\\": "\\", '"': '"', "'": "'"}


def odin_escape(match):
    byte, short, long, simple = match.groups()
    if byte is not None and int(byte, 16) < 0x80:
        return chr(int(byte, 16))
    code = short or long
    if code is not None and int(code, 16) <= 0x10FFFF:
        return chr(int(code, 16))
    if simple in ESCAPES:
        return ESCAPES[simple]
    raise Rejected(f"unclassified escape: {match[0]!r}")


def odin_strings(source):
    """The values of the string literals. Raw strings stay as written."""
    for match in ODIN_TEXT.finditer(source):
        text = match[0]
        if text.startswith("`"):
            yield text[1:-1]
        elif text.startswith('"'):
            yield ESCAPE.sub(odin_escape, text[1:-1])


def sql_words(text):
    """Lower case words and symbols. Quoted names lose their quotes, SQL strings
    become a mark that is not a name and comments are blank space."""
    words = []
    for token in SQL_TOKEN.findall(text):
        if token.startswith(("--", "/*")):
            continue
        if token.startswith("'"):
            words.append("?")
        elif token[0] in '"`[' and len(token) > 1:
            words.append(token[1:-1].lower())
        else:
            words.append(token.lower())
    return words


def written_tables(text):
    """The tables the statements of one literal change, and whether it creates or
    drops a trigger. Anything else that changes the database, or a write that
    names no table, is rejected. The body of a trigger is read like any text."""
    words = sql_words(text) + [""] * 6
    tables = set()
    trigger = False

    def target(at):
        name = words[at]
        if words[at + 1] == ".":
            if name != "main":
                raise Rejected(f"writes through schema {name!r}: {text!r}")
            name = words[at + 2]
        if not re.fullmatch(r"[a-z_]\w*", name):
            raise Rejected(f"a write names no table: {text!r}")
        tables.add(name)

    for at, word in enumerate(words):
        before = words[at - 1] if at else ""
        if word == "delete" and before not in ("on", "before", "after"):
            if words[at + 1] != "from":
                raise Rejected(f"a write names no table: {text!r}")
            target(at + 2)
        elif word == "insert" and before not in ("before", "after"):
            skip = 3 if words[at + 1] == "or" else 1
            if words[at + skip] != "into":
                raise Rejected(f"a write names no table: {text!r}")
            target(at + skip + 1)
        elif word == "replace" and before != "or" and words[at + 1] != "(":
            if words[at + 1] != "into":
                raise Rejected(f"a write names no table: {text!r}")
            target(at + 2)
        elif word == "update" and before not in ("on", "before", "after", "do"):
            target(at + 3 if words[at + 1] == "or" else at + 1)
        elif word in ("create", "drop") and words[at + 1] == "trigger":
            trigger = True
        elif word == "create":
            if words[at + 1:at + 5] != ["table", "if", "not", "exists"] or words[at + 5] not in CREATED:
                raise Rejected(f"unknown schema change: {text!r}")
        elif word == "drop":
            raise Rejected(f"unknown schema change: {text!r}")
        elif word in ("alter", "attach", "detach", "truncate", "reindex"):
            raise Rejected(f"unknown write: {text!r}")
        elif word == "vacuum" and before != "pragma":
            raise Rejected(f"unknown write: {text!r}")
    return tables, trigger


def check_statements(sources):
    """sources maps file names to Odin text. The tables written must be TABLES."""
    seen = set()
    for name, source in sorted(sources.items()):
        if name == FENCE_FILE:
            for line in FENCE_LINES:
                if source.count(line) != 1:
                    raise Rejected(f"the fences changed: {line}")
                source = source.replace(line, "")
        for literal in odin_strings(source):
            tables, trigger = written_tables(literal)
            # The targets first: a trigger body is judged apart from its schema.
            if tables - TABLES:
                raise Rejected(f"{name} changes {sorted(tables - TABLES)}")
            if trigger:
                raise Rejected(f"{name}: unknown schema change: {literal!r}")
            seen |= tables
    if seen != TABLES:
        raise Rejected(f"no statement changes {sorted(TABLES - seen)}")


def synthetic_controls():
    """A whole inventory written here, not copied from production: each table has
    one statement. It passes; without the target it is refused; every legal
    spelling of the target is seen."""
    def inventory(target):
        lines = [f'a := "DELETE FROM {table} WHERE session_id=?1"' for table in sorted(TABLES - {"work_attempts"})]
        return {"synthetic.odin": "\n".join([*lines, target])}

    def accepted(target):
        try:
            check_statements(inventory(target))
        except Rejected:
            return False
        return True

    for target in ('a := "DELETE FROM work_attempts WHERE session_id=?1"', 'a := "delete from work_attempts"',
                   'a := "Delete From \\"work_attempts\\""', 'a := `DELETE\n  FROM\n  work_attempts`',
                   'a := "DELETE /* one */ FROM /* two */ work_attempts"',
                   'a := `DELETE -- one\n  FROM -- two\n  work_attempts`', r'a := "\x44ELETE FROM work_attempts"'):
        if not accepted(target):
            raise SystemExit(f"the statement rule missed {target!r}")
    for target in ('a := "DELETE FROM work_cancellations WHERE session_id=?1"', 'a := "-- DELETE FROM work_attempts"',
                   'a := "SELECT \'DELETE FROM work_attempts\'"'):
        if accepted(target):
            raise SystemExit(f"the statement rule accepted an inventory without work_attempts: {target!r}")
    whole = 'a := "DELETE FROM work_attempts"\n'
    for outside in (r'a := "\x44ELETE FROM users"', r'a := "DELETE FROM \u0075sers"', r'a := "\104ELETE FROM users"',
                    r'a := "DELETE FROM work_attempts\q"'):
        if accepted(whole + outside):
            raise SystemExit(f"the statement rule accepted {outside!r}")


def statement_controls(sources):
    """The rule rejects what it is meant to and accepts other legal spellings."""
    def added(text):
        return {**sources, "control.odin": text}

    for text in ('a := "delete from users"', 'a := "DELETE FROM \\"users\\""', "a := `DELETE\n  FROM\n  users`",
                 'a := "CREATE TRIGGER t BEFORE INSERT ON workflow_messages BEGIN DELETE FROM users; END"',
                 'a := "insert or replace into [users] values(1)"', 'a := "REPLACE INTO users VALUES(1)"',
                 'a := "UPDATE OR IGNORE users SET a=1"', 'a := "DELETE FROM "', 'a := "DELETE FROM %s"',
                 'a := "DELETE FROM other.workflow_messages"', 'a := "DROP TABLE workflow_messages"',
                 'a := "ALTER TABLE workflow_messages ADD COLUMN x"', 'a := "CREATE TABLE users(a)"'):
        try:
            check_statements(added(text))
        except Rejected:
            continue
        raise SystemExit(f"the statement rule accepted {text!r}")
    def refusal(text):
        try:
            check_statements(added(text))
        except Rejected as refused:
            return str(refused)
        return ""

    # With every table present, a trigger outside the fences is still a change.
    check_statements(sources)
    for text in ('a := "DROP TRIGGER noko_retention_other"', 'a := "Drop Trigger If Exists \\"Other\\""',
                 'a := "CREATE TRIGGER t BEFORE INSERT ON workflow_messages BEGIN SELECT 1; END"'):
        if "unknown schema change" not in refusal(text):
            raise SystemExit(f"the statement rule accepted {text!r}")
    # The body of a trigger is read on its own: its target is what is named.
    body = 'a := "CREATE TRIGGER t BEFORE INSERT ON workflow_messages BEGIN DELETE FROM users; END"'
    if "changes ['users']" not in refusal(body):
        raise SystemExit("the statement rule missed a write in a trigger body")
    synthetic_controls()
    check_statements(added('a := `delete from "workflow_messages"`\nb := "Insert Into main.work_attempts values(1) '
                           'on conflict do update set a=1"\nc := "select replace(a, \'delete from users\', \'\') from t"'
                           '\n// "DELETE FROM users"\nd := "PRAGMA incremental_vacuum(64)"'))


sources = {path.name: path.read_text() for path in (ROOT / PACKAGE).glob("*.odin")
           if not path.name.endswith("_test.odin")}
try:
    statement_controls(sources)
    check_statements(sources)
except Rejected as refused:
    sys.exit(f"statement rule: {refused}")

# 3. The proof. `admit` also names the function under proof, so only its use as a
# tactic is refused.
code = re.sub(r"/-.*?-/|--[^\n]*", "", (ROOT / PROOF).read_text(), flags=re.S)
if re.search(r"\bsorry\b|^\s*axiom\b|(?:^\s*|\bby\s+|;\s*)admit\s*$", code, re.M):
    sys.exit("the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", PROOF])

WITNESS_ACTIONS = {
    "report": "init plan:0",
    "delete": "init plan:0 lock begin commit stage:0 loseMarker:0 removeArtifact:0 finish:0",
    "late_claim": "init plan:0 lock competitorClaim:0 begin commit",
    "busy": "init plan:0 competitorStart:0 lock",
    "crash_before_commit": "init plan:0 lock begin crash",
    "crash_after_commit": "init plan:0 lock begin commit crash",
    "resume": ("init plan:0 lock begin commit stage:0 loseMarker:0 crash replaceDirectory:0 "
               "restoreDirectory:0 removeArtifact:0 failForget:0 finish:0"),
    "resurrect": "init plan:0 lock begin commit writeRetired:0",
}
FAMILY_FIELDS = ("stored", "live", "held", "tombstone", "pending", "artifact", "resurrected",
                 "marker", "staged", "record", "valid", "swapped", "lostOther")
TRACE_META = {"format", "format-description", "source", "status", "description", "timestamp"}
PHASES = ("idle", "planned", "locked", "inTx", "committed")
VERDICTS = ("none", "planned", "reported", "busy", "locked", "changed", "committed", "crashed",
            "incomplete", "finished", "refused", "resurrected", "aborted")


def exact_object(value, fields):
    if type(value) is not dict or set(value) != set(fields):
        raise Rejected(f"expected fields {sorted(fields)}, got {value!r}")
    return value


def no_duplicate_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise Rejected(f"duplicate JSON field {key}")
        result[key] = value
    return result


def bigint(value, domain):
    text = exact_object(value, {"#bigint"})["#bigint"]
    for number in domain:
        if text == str(number):
            return number
    raise Rejected(f"unexpected ITF integer {value!r}")


def boolean(value):
    if type(value) is not bool:
        raise Rejected(f"expected boolean, got {value!r}")
    return value


def decode_witness(path, name):
    trace = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=no_duplicate_fields)
    exact_object(trace, {"#meta", "vars", "states"})
    metadata = exact_object(trace["#meta"], TRACE_META)
    if (metadata["format"] != "ITF" or metadata["status"] not in ("ok", "passed") or metadata["source"] != SPEC
            or any(type(metadata[key]) is not str or not metadata[key] for key in TRACE_META - {"timestamp"})
            or type(metadata["timestamp"]) is not int or metadata["timestamp"] < 0):
        raise Rejected("invalid ITF metadata")
    if trace["vars"] not in (["s", "input"], ["input", "s"]):
        raise Rejected("expected exactly the state and input variables")
    script = WITNESS_ACTIONS[name].split()
    states = trace["states"]
    if type(states) is not list or len(states) != len(script):
        raise Rejected(f"expected {len(script)} states")
    records = []
    for i, (record, command) in enumerate(zip(states, script)):
        try:
            exact_object(record, {"#meta", "s", "input"})
            index = exact_object(record["#meta"], {"index"})["index"]
            if type(index) is not int or index != i:
                raise Rejected(f"wrong ITF state index {index!r}")
            incoming = exact_object(record["input"], {"op", "target", "mode"})
            action, _, family = command.partition(":")
            target = bigint(incoming["target"], (-1, 0, 1))
            mode = ("preview" if name == "report" else "apply") if i == 0 else ""
            if (incoming["op"], target, incoming["mode"]) != (action, int(family) if family else -1, mode):
                raise Rejected(f"wrong input {incoming!r}")
            state = dict(exact_object(record["s"], {"mode", "phase", "current", "verdict", "touched",
                                                   "deletedLive", "fam"}))
            if (state["mode"] not in ("preview", "apply") or state["phase"] not in PHASES
                    or state["verdict"] not in VERDICTS):
                raise Rejected("invalid state domain")
            state["current"] = bigint(state["current"], (0, 1))
            boolean(state["touched"])
            boolean(state["deletedLive"])
            pairs = exact_object(state["fam"], {"#map"})["#map"]
            if type(pairs) is not list or len(pairs) != 2:
                raise Rejected("expected two families")
            families = {}
            for pair in pairs:
                if type(pair) is not list or len(pair) != 2:
                    raise Rejected("invalid family map entry")
                key = bigint(pair[0], (0, 1))
                if key in families:
                    raise Rejected(f"duplicate family {key}")
                families[key] = {field: boolean(value) for field, value in
                                 exact_object(pair[1], FAMILY_FIELDS).items()}
            state["fam"] = families
            records.append((name, i, action, target, mode, state))
        except Rejected as error:
            raise Rejected(f"{name}/{i}/{command}: {error}") from error
    return records


def write_witness_inputs(path, records):
    path.write_text("gc-delete-replay-1\n" + "".join(
        f"{name} {index} {action} {target} {mode or '-'}\n"
        for name, index, action, target, mode, _ in records), encoding="utf-8")


def compare_witness(path, records):
    contents = path.read_text(encoding="utf-8")
    lines = contents.splitlines()
    if not contents.endswith("\n") or len(lines) != len(records) or len(records) != 51:
        raise Rejected(f"incomplete native replay: {len(lines)} rows, expected {len(records)}")
    for line, (name, index, action, target, _, state) in zip(lines, records):
        parts = line.split("\t")
        label = f"{name}/{index}/{action}"
        if len(parts) != 12 or parts[:4] != [name, str(index), action, str(target)]:
            raise Rejected(f"{label}: bad native record {line!r}")
        fields = ("mode", "phase", "current", "verdict", "touched", "deletedLive")
        for field, actual in zip(fields, parts[4:10]):
            expected = state[field]
            wanted = str(int(expected)) if type(expected) is bool else str(expected)
            if actual != wanted:
                raise Rejected(f"{label}/{field}: expected {wanted}, got {actual}")
        for family, actual in enumerate(parts[10:]):
            if len(actual) != len(FAMILY_FIELDS) or set(actual) - {"0", "1"}:
                raise Rejected(f"{label}/{family}: invalid native family bits")
            for field, bit in zip(FAMILY_FIELDS, actual):
                wanted = str(int(state["fam"][family][field]))
                if bit != wanted:
                    raise Rejected(f"{label}/{family}/{field}: expected {wanted}, got {bit}")


def replay_controls(path, clean, records):
    def rejects(probe, diagnostic):
        try:
            probe()
        except (OSError, Rejected) as error:
            if diagnostic not in str(error):
                raise Rejected(f"expected replay refusal {diagnostic}, got {error}") from error
            print(f"replay control rejected: {error}", flush=True)
        else:
            raise Rejected(f"replay control accepted: {diagnostic}")

    trace = json.loads(clean.read_text(encoding="utf-8"))
    families = trace["states"][4]["s"]["fam"]["#map"]
    victim = next(family for key, family in families if bigint(key, (0, 1)) == 0)
    victim["pending"] = False
    altered = path / "altered-delete.itf.json"
    altered.write_text(json.dumps(trace), encoding="utf-8")
    changed = {(record[0], record[1]): record for record in decode_witness(altered, "delete")}
    altered_records = [changed.get((record[0], record[1]), record) for record in records]
    native = path / "witness-native.txt"
    rejects(lambda: compare_witness(native, altered_records), "delete/4/commit/0/pending")

    duplicate = path / "duplicate-field.itf.json"
    duplicate.write_text('{"vars":[],"vars":[]}', encoding="utf-8")
    rejects(lambda: decode_witness(duplicate, "delete"), "duplicate JSON field vars")
    incomplete = path / "incomplete-native.txt"
    incomplete.write_text(native.read_text(encoding="utf-8").split("\n", 1)[1], encoding="utf-8")
    rejects(lambda: compare_witness(incomplete, records), "incomplete native replay")


# 4. Model, exact witnesses, invariant and all three negative controls.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if not all(p.is_file() for p in named) or len(list(traces.glob("*_run.itf.json"))) != len(NAMED):
    sys.exit("the witness set is not exact")
try:
    witness_records = [record for name, path in zip(NAMED, named) for record in decode_witness(path, name)]
except (OSError, UnicodeError, ValueError) as error:
    sys.exit(f"witness decode failed: {error}")
simulate = ["--max-samples=5000", "--max-steps=20", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", *simulate])
text = (ROOT / SPEC).read_text()
for switch, invariant in CONTROLS if faults else ():
    line = f"pure val {switch} = true"
    if text.count(line) != 1:
        sys.exit(f"the model has no single switch {switch}")
    control = RUN / f"control-{switch.lower()}"
    control.mkdir()
    (control / "model.qnt").write_text(text.replace(line, f"pure val {switch} = false"))
    run(f"quint-control-{switch.lower()}", ["quint", "run", control / "model.qnt", f"--invariant={invariant}",
                                           *simulate], expect=1, contains=["violation"])


# 5 and 6. Native tests with fault hooks, then the mutants. A mutant must build,
# run exactly the named test and fail in it.
def fixture(label):
    path = RUN / f"fixture-{label}"
    (path / ".raven").mkdir(parents=True, mode=0o700)
    return path


STAMP = r" --- \[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] "
STATE = re.compile(r"\[INFO \]" + STAMP +
                   r"Test #(\d+) (\w+\.\w+) changed state to (Running|Successful|Failed)\.")
PREAMBLE = (
    r"Starting test runner with 1 thread\.",
    r"The random seed sent to every test is: \d+\. Set with -define:ODIN_TEST_RANDOM_SEED=n\.",
    r"Memory tracking is enabled\. Tests will log their memory usage if there's an issue\.",
    r"< Final Mem/ Total Mem> <  Peak Mem> \(#Free/Alloc\) :: \[package.test_name\]",
)
INFO = re.compile(r"\[INFO \]" + STAMP + "(" + "|".join(PREAMBLE) + ")")
ASSERTION = re.compile(r"\[ERROR\]" + STAMP + r"\[([\w.]+):(\d+):(\w+)\(\)\] (.+)")
FINISHED = re.compile(r"Finished (\d+) (test|tests) in (?:\d+(?:\.\d+)?(?:ns|µs|ms|s|m|h))+\. (.+)")


def verdict(status, output, names, intended=None):
    want_failed = intended is not None
    if status != int(want_failed):
        raise Rejected("wrong test process exit")
    if not output.endswith("\n"):
        raise Rejected("incomplete capture")
    lines = output.splitlines()
    summaries = [(i, FINISHED.fullmatch(line)) for i, line in enumerate(lines) if line.startswith("Finished")]
    if len(summaries) != 1 or summaries[0][1] is None:
        raise Rejected("expected one canonical Finished record")
    end, summary = summaries[0]
    size = len(names)
    suffix = ("The test failed." if want_failed else
              "The test was successful." if size == 1 else "All tests were successful.")
    if (int(summary[1]), summary[2], summary[3]) != (size, "test" if size == 1 else "tests", suffix):
        raise Rejected("incorrect test summary")
    seen = set()
    ids = set()
    running = None
    diagnostics = []
    header = set()
    for line in lines[:end]:
        event = STATE.fullmatch(line)
        if event:
            ident, name, state = event.groups()
            if state == "Running":
                if running or name not in names or name in seen or ident in ids:
                    raise Rejected("unexpected running test")
                running = (ident, name)
                ids.add(ident)
            else:
                if running != (ident, name) or state != ("Failed" if want_failed else "Successful"):
                    raise Rejected("unexpected terminal test state")
                running = None
                seen.add(name)
            continue
        diagnostic = ASSERTION.fullmatch(line)
        if diagnostic and want_failed and running and diagnostic[3] == running[1].split(".")[1]:
            diagnostics.append((diagnostic[1], diagnostic[3], diagnostic[4]))
        elif line:
            info = INFO.fullmatch(line)
            if info is None or running or seen or info[1] in header:
                raise Rejected(f"unexpected runner output: {line}")
            header.add(info[1])
    if running or seen != set(names):
        raise Rejected("selected tests did not complete")
    tail = [line for line in lines[end+1:] if line]
    if want_failed:
        match = re.fullmatch(r" - (\w+\.\w+) +\t(.+)", tail[0]) if len(tail) == 1 else None
        if not match or match[1] != names[0] or match[2] not in [d[2] for d in diagnostics]:
            raise Rejected("incorrect failure list")
        if intended not in diagnostics:
            raise Rejected("missing intended assertion")
    elif tail:
        raise Rejected("extra output after successful verdict")


def verdict_controls():
    name = "gcsweep.families_protect_as_a_whole"
    date = " --- [2026-01-01 00:00:00] "
    running = f"[INFO ]{date}Test #1 {name} changed state to Running.\n"
    failed = f"[INFO ]{date}Test #1 {name} changed state to Failed.\n"
    detail = "expected f.protection to be Unresolved_Lineage, got None"
    assertion = f"[ERROR]{date}[family_test.odin:83:families_protect_as_a_whole()] {detail}\n"
    finished = "Finished 1 test in 1ms. The test failed.\n"
    listing = f" - {name} \t{detail}\n"
    intended = ("family_test.odin", name.split(".")[1], detail)
    mutant = running + assertion + failed + finished + listing
    verdict(1, mutant, (name,), intended)
    verdict(0, running + failed.replace("Failed.", "Successful.") +
            "Finished 1 test in 1ms. The test was successful.\n", (name,))
    for code, bad, reason in (
        (1, f"diagnostic Finished 1 test {name}\n", "canonical Finished"),
        (1, f"other failed mentioning {name}\nFinished 1 test in 1ms. 0 tests successful. 1 test failed.\n",
         "incorrect test summary"),
        (1, mutant.replace(detail, "a different assertion"), "missing intended assertion"),
        (1, mutant.replace(f"{name} changed state to Failed", "gcsweep.other changed state to Failed"),
         "unexpected terminal"),
        (1, mutant + finished, "canonical Finished"),
        (1, mutant.removesuffix(listing), "incorrect failure list"),
        (0, mutant, "wrong test process exit"),
    ):
        try:
            verdict(code, bad, (name,), intended)
        except Rejected as error:
            if reason not in str(error):
                raise SystemExit(f"test verdict control: expected {reason}, got {error}") from error
        else:
            raise SystemExit(f"test verdict control accepted: {reason}")


names_pure = """
gcsweep.admission_refuses_every_difference
gcsweep.bad_accounting_fails
gcsweep.commit_is_refused_after_the_identity_was_admitted
gcsweep.commit_requires_mode_authority_exclusion_and_fresh_evidence
gcsweep.families_protect_as_a_whole
gcsweep.links_out_of_a_family_protect_both_sides
gcsweep.log_selection_applies_age_or_cap_after_grace
gcsweep.overflow_and_unsafe_inputs_never_claim_success
gcsweep.policy_decoding_is_strict_and_replaces_whole_categories
gcsweep.report_maps_store_and_target_states
gcsweep.selection_is_oldest_first_and_bounded
gcsweep.unverified_logs_are_protected_not_selected
gcsweep.work_limits_and_ties_are_deterministic
""".split()

names_native = """
gcsweep_remove.a_change_after_planning_is_refused
gcsweep_remove.a_crash_after_commit_is_finished_by_the_next_run
gcsweep_remove.a_crash_before_commit_deletes_nothing
gcsweep_remove.a_held_session_lock_keeps_the_family
gcsweep_remove.a_retired_session_cannot_be_written_again
gcsweep_remove.an_expired_family_is_deleted_and_nothing_else
gcsweep_remove.an_interrupted_removal_outside_the_default_layout_is_finished
gcsweep_remove.artifact_ownership_decides
gcsweep_remove.artifact_removal_never_leaves_its_tree
gcsweep_remove.every_protection_keeps_all_rows
gcsweep_remove.independent_messages_are_retired_alone
gcsweep_remove.internal_invocations_count_once_against_the_bound
gcsweep_remove.logs_are_removed_only_when_unchanged
gcsweep_remove.unknown_stores_are_refused
""".split()


def build_suite(label, package, mode, defines):
    binary = RUN / label
    run(label + "-build", ["odin", "build", ROOT / package, "-build-mode:test", "-vet", f"-o:{mode}",
                           "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                           "-define:ODIN_TEST_LOG_STATE_CHANGES=true", *defines, f"-out:{binary}"])
    return binary


def suite(label, binary, names, *, selected=False, intended=None, replay=False):
    args = ["-tests:" + ",".join(names)] if selected else []
    status = int(intended is not None)
    path = fixture(label)
    env = None
    if replay:
        write_witness_inputs(path / "witness-input.txt", witness_records)
        env = {**os.environ, "GCDELETE_REPLAY": "1"}
    out = run(label, [binary, *args], expect=status, cwd=path, env=env)
    try:
        verdict(status, out, names, intended)
        if replay:
            compare_witness(path / "witness-native.txt", witness_records)
            print(f"native replay matched {len(witness_records)} witness states", flush=True)
            replay_controls(path, traces / "delete_run.itf.json", witness_records)
    except (OSError, UnicodeError, Rejected) as error:
        sys.exit(f"{label}: {error}. Complete log: {RUN / f'{COUNTER[0]:02d}-{label}.log'}")


verdict_controls()
FAULTS = ["-define:GCDELETE_FAULTS=true"]
PURE = "odin/gcsweep"
if len(names_pure) != PURE_TESTS or len(names_native) != NATIVE_TESTS:
    sys.exit("deletion test inventories changed")
for mode in check_modes.select(("none", "speed")):
    if mode == "none":
        build_suite("unit-native-default", PACKAGE, mode, [])
    pure = build_suite(f"unit-pure-{mode}", PURE, mode, [])
    native = build_suite(f"unit-native-{mode}", PACKAGE, mode, FAULTS)
    suite(f"unit-pure-{mode}", pure, names_pure)
    suite(f"unit-native-{mode}", native, names_native, replay=True)

if faults:
    once = check_modes.tool().removeprefix("-o:")
    for label, package, clean, defines, name, file, detail in (
        ("recheck", PACKAGE, native, [*FAULTS, "-define:GCSWEEP_MUTANT_RECHECK=true"],
         "gcsweep_remove.a_change_after_planning_is_refused", "store_darwin_test.odin", "case 0: changed 0"),
        ("member-pure", PURE, pure, ["-define:GCSWEEP_MUTANT_MEMBER=true"],
         "gcsweep.families_protect_as_a_whole", "family_test.odin",
         "expected f.protection to be Unresolved_Lineage, got None"),
        ("member-native", PACKAGE, native, [*FAULTS, "-define:GCSWEEP_MUTANT_MEMBER=true"],
         "gcsweep_remove.every_protection_keeps_all_rows", "store_darwin_test.odin", "running child: removed"),
    ):
        suite("clean-" + label, clean, (name,), selected=True)
        mutant = build_suite("mutant-" + label, package, once, defines)
        suite("mutant-" + label, mutant, (name,), selected=True, intended=(file, name.split(".")[1], detail))

# 7. Real executables.
binaries = []
for mode, extra in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
    binary = RUN / f"noko-{mode}"
    run(f"cli-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,gcsweep,gcsweep_local,gcsweep_remove", *extra,
                              f"-out:{binary}"])
    binaries.append(binary)
run("cli", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli", *binaries],
    limit=noko_children.CLI_PARENT_LIMIT, env=CLI_ENVIRONMENT)
if faults:
    mutant = RUN / "noko-default-apply"
    run("cli-build-default-apply", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main",
                                    *check_modes.plain(), "-define:GC_MUTANT_DEFAULT_APPLY=true",
                                    f"-out:{mutant}"])
    run("mutant-default-apply", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli-mutant", mutant],
        expect=1, contains=["C1 report changed the tree"], limit=noko_children.CLI_PARENT_LIMIT, env=CLI_ENVIRONMENT)
print(f"\ngcsweep delete gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
