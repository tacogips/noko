#!/usr/bin/env python3
"""Gate for the deletion of `noko gc`.

Run through `.raven/raven builds run -- python -B odin/gcsweep/remove/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command.
Its exit status and complete log path are printed. All stores are synthetic.
"""
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
import check_modes  # noqa: E402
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

# 4. Model, exact witnesses, invariant and both negative controls.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if not all(p.is_file() for p in named) or len(list(traces.glob("*_run.itf.json"))) != len(NAMED):
    sys.exit("the witness set is not exact")
simulate = ["--max-samples=5000", "--max-steps=20", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", *simulate])
text = (ROOT / SPEC).read_text()
for switch, invariant in CONTROLS:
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


def suite(label, package, mode, count, expect=0, defines=(), names=()):
    select = [f"-define:ODIN_TEST_NAMES={','.join(names)}"] if names else []
    out = run(label, ["odin", "test", ROOT / package, "-vet", f"-o:{mode}",
                      "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      *defines, *select, f"-out:{RUN}/{label}"], expect=expect, cwd=fixture(label),
              contains=names)
    if not re.search(rf"Finished {count} tests?\b", out):
        sys.exit(f"{label} did not run exactly {count} tests")


FAULTS = ["-define:GCDELETE_FAULTS=true"]
for mode in check_modes.select(("none", "speed")):
    suite(f"unit-pure-{mode}", "odin/gcsweep", mode, PURE_TESTS)
    suite(f"unit-native-{mode}", PACKAGE, mode, NATIVE_TESTS, defines=FAULTS)

once = check_modes.tool().removeprefix("-o:")
suite("mutant-recheck", PACKAGE, once, 1, expect=1,
      defines=[*FAULTS, "-define:GCSWEEP_MUTANT_RECHECK=true"],
      names=["gcsweep_remove.a_change_after_planning_is_refused"])
suite("mutant-member-pure", "odin/gcsweep", once, 1, expect=1,
      defines=["-define:GCSWEEP_MUTANT_MEMBER=true"],
      names=["gcsweep.families_protect_as_a_whole"])
suite("mutant-member-native", PACKAGE, once, 1, expect=1,
      defines=[*FAULTS, "-define:GCSWEEP_MUTANT_MEMBER=true"],
      names=["gcsweep_remove.every_protection_keeps_all_rows"])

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
mutant = RUN / "noko-default-apply"
run("cli-build-default-apply", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main",
                                *check_modes.plain(), "-define:GC_MUTANT_DEFAULT_APPLY=true",
                                f"-out:{mutant}"])
run("mutant-default-apply", ["python", "-B", "tests/gcsweep/check.py", RUN / "cli-mutant", mutant],
    expect=1, contains=["C1 report changed the tree"], limit=noko_children.CLI_PARENT_LIMIT, env=CLI_ENVIRONMENT)
print(f"\ngcsweep delete gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
