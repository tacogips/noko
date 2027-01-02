"""Gate for the read-only Gmail connector (odin/connectors/gmail): package and
import boundaries, source rules, the Lean page theorem with a byte-restored
guard mutation, unit tests with fatal bad memory in checked and speed modes for
the shipping and the fixture configuration, seeded defects that must fail named
tests, private-access compile failures, an external consumer, the independent
Quint model with named witnesses and fixed-seed traces, replay through the
production page decisions and a real private store with five seeded defects
(clean baseline first, minimized replay, clean baseline last), and real
processes against debug and -o:speed builds of the shipping noko and the
fixture driver with a loopback provider. Run through `raven builds run` so
RAVEN_RUN_DIR is a private scratch directory. Evidence and complete logs stay
under .raven. All data is synthetic. Nothing outside the run directory is
deleted.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import types
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "connector_base"))
from source import altered, calls, procedure_lines  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/connectors/gmail"
TESTS = ROOT / "tests/gmail"
SEEDS = 20
LIMIT = 1800  # seconds for one subprocess of this gate, on a loaded machine
STEPS = 30
WITNESSES = ["denial_run", "expiry_run", "duplicate_run", "cycle_run", "cancel_run", "stale_run", "restart_run",
             "completion_run", "empty_page_run"]
# mutant: unit tests that must fail and the replay comparison label that must differ
MUTANTS = {
    "bypass_grant": ("every_refusal_preserves_rows_and_head", "status"),
    "ignore_cancel": ("every_refusal_preserves_rows_and_head", "status"),
    "accept_cycle": ("every_refusal_preserves_rows_and_head", "status"),
    "dup_insert": ("pages_commit_the_union_and_advance_once", "cur.rows"),
    "early_cursor": ("every_refusal_preserves_rows_and_head", "cur.head"),
}
# mutant: the line that its mapped test logs only for the behavior that the
# defect alone produces (gmail_test.odin). Another failed assertion of that test,
# a setup that fails or a refusal such as Stale is no evidence of the defect.
EVIDENCE = {
    "bypass_grant": "gmail behavior: a denied read was admitted",
    "ignore_cancel": "gmail behavior: a cancelled read was admitted",
    "accept_cycle": "gmail behavior: a page that repeats a cursor was committed",
    "dup_insert": "gmail behavior: a repeated message is stored twice",
    "early_cursor": "gmail behavior: a late cancellation moved the cursor",
}
THEOREMS = ["stale_refused", "denied_refused", "cancelled_refused", "complete_refused", "refusal_preserves", "step_some",
            "commit_rows_exact", "commit_gen_once", "commit_not_cycle", "step_inv", "run_inv", "run_gen_mono", "run_rows_mono"]
# Exact native test counts. The fixture configuration adds the OAuth test.
# By file: gmail_test 17 (one is the fixture OAuth test), store_darwin_test 4,
# routes_test 9, attach_test 9, collect_test 6, ledger_darwin_test 8,
# real_mail_test 8, echo_test 1, echo_darwin_test 1, ledger_host_darwin_test 0
# (helpers that the ledger tests call), and no test in the other helper files.
UNIT_COUNT = {"shipping": 62, "fixture": 63}
TEST_FILES = {"gmail_test.odin": 17, "store_darwin_test.odin": 4, "routes_test.odin": 9, "attach_test.odin": 9,
              "collect_test.odin": 6, "ledger_darwin_test.odin": 8, "ledger_host_darwin_test.odin": 0, "real_mail_test.odin": 8, "echo_test.odin": 1,
              "echo_darwin_test.odin": 1, "scenario_darwin_test.odin": 0, "store_resume_darwin_test.odin": 0,
              "ledger_staging_darwin_test.odin": 0, "ledger_budget_darwin_test.odin": 0}
# Tests of pure code, which every target discovers, and tests of the Darwin
# routes, which only that target does. By package below odin/connectors.
PORTABLE_TESTS = {"gmail": ("an_echoed_token_is_found_as_written_or_escaped",),
                  "gmailwrite": ("one_loss_then_done", "requests_end", "a_cancel_keeps_an_unknown_verdict")}
DARWIN_TESTS = {"gmail": ("refused_attachment_bytes_are_wiped",),
                "gmailwrite": ("the_session_address_is_wiped_when_released",)}
FORBID = ["odin/cmd", "odin/operator", "odin/flowapi", "odin/flowrun", "odin/runhost", "odin/runstore", "odin/planhost",
          "odin/catalog", "odin/aicli", "odin/adapter", "vendor/miko", "vendor/raven", "odin/tui"]


def follows(lines, wanted):
    """True when the lines of wanted appear once, next to each other."""
    return sum(lines[i:i + len(wanted)] == wanted for i in range(len(lines))) == 1


PROJECTED = ["found, token, pst := project_refs(body, rs.req.first, kept)",
             'if pst != .Ok {return nil, "", pst}',
             "return found[:], token, .Ok"]
CHARGED = ["refs, next, lst := read_list(rs, target, read)",
           "if lst != .Ok {return lst}",
           "if rst := ledger_refs(rs.ledger, len(refs)); rst != .Ok {return rst}"]


def charged_at_once(run_text):
    """Nothing can fail between a projected list and the charge of its
    references: read_list returns the projection as it is and collect_page
    charges it right after the status guard."""
    projected = procedure_lines(run_text, "read_list")
    return (projected[-len(PROJECTED):] == PROJECTED and sum("project_refs(" in line for line in projected) == 1
            and follows(procedure_lines(run_text, "collect_page"), CHARGED))


def one_preflight(project_text):
    """parse_object walks the body once before it decodes it: by keys_unique,
    with no loop and no other helper of its own."""
    body = procedure_lines(project_text, "parse_object")
    called = calls(body)
    return (re.search(r"\bfor\b", "\n".join(body)) is None and called.count("keys_unique") == 1
            and set(called) <= {"len", "keys_unique", "json.parse", "json.destroy_value"})


def structure_controls(run_text, project_text):
    """The two source rules accept the production procedures and refuse each
    altered copy, which differs from them in one known place."""
    clone = "copy, cerr := slice.clone(found[:], context.temp_allocator)\n\tif cerr != nil {return nil, \"\", .Storage}\n\t"
    charge = "\tif rst := ledger_refs(rs.ledger, len(refs)); rst != .Ok {return rst}\n"
    staged = "\tstaged, serr := make([dynamic]Item, 0, len(refs), staging)\n"
    if not charged_at_once(run_text):
        raise ValueError("something can fail between a projected list and its charge")
    for what, changed in (
            ("a page copy before the return", altered(run_text, "return found[:], token, .Ok", clone + "return copy, token, .Ok")),
            ("a page copy before the charge", altered(run_text, charge, "\tkept_refs, kerr := slice.clone(refs, staging)\n" + charge)),
            ("a charge after an allocation", altered(altered(run_text, charge, ""), staged, staged + charge))):
        if changed == run_text or charged_at_once(changed):
            raise ValueError("charge order: accepted " + what)
    preflight = "\tif len(body) == 0 || len(body) > cap || !keys_unique(body) {return nil, nil, false}\n"
    if not one_preflight(project_text):
        raise ValueError("parse_object walks the body more than once before decoding")
    for what, added in (
            ("the depth helper", "\tif !depth_ok(body) {return nil, nil, false}\n"),
            ("an inline depth loop", "\tdepth := 0\n\tfor c in body {\n\t\tif c == '{' || c == '[' {depth += 1}\n\t\tif c == '}' || c == ']' {depth -= 1}\n\t\tif depth > MAX_JSON_DEPTH {return nil, nil, false}\n\t}\n")):
        changed = altered(project_text, preflight, added + preflight)
        if changed == project_text or one_preflight(changed):
            raise ValueError("one preflight: accepted " + what)


OWNERSHIP = "gmail replay ownership ok"


def require_traces(traces):
    """traces is [(file name, parsed trace)]: the witness runs and the seeds.
    Every witness is there under its whole name and every trace takes a step.
    The number of steps of all of them, which both clean replays must report.
    ValueError otherwise. A prefix of one state stays legal for the shrinker,
    which is not judged here."""
    names = {name for name, _ in traces}
    missing = [name for name in WITNESSES if name + ".itf.json" not in names]
    if missing:
        raise ValueError(f"missing witness traces {missing}")
    steps = 0
    for name, data in traces:
        taken = len(data.get("states", [])) - 1
        if taken < 1:
            raise ValueError(f"trace without a transition: {name}")
        steps += taken
    return steps


def require_clean(code, text, runs, steps):
    """ValueError unless a clean replay ended well, checked the ownership of its
    observations and reported exactly these totals."""
    lines = text.splitlines()
    wanted = f"gmail replay runs={runs} steps={steps}"
    if code != 0 or OWNERSHIP not in lines or wanted not in lines:
        raise ValueError(f"clean replay (exit {code}) did not check ownership and report {wanted}")


def divergence(code, text, trace, field):
    """What one probe of a seeded defect showed. True: exactly the wanted field
    of this trace differed after a step. False: the trace passed or failed for
    another cause. ValueError: the probe itself failed, which is no evidence."""
    if code == 0:
        return False
    lines = text.splitlines()
    header = re.compile(re.escape(str(trace)) + r" step ([0-9]+) action (\S+) kind (\S+)")
    found = [match for match in map(header.fullmatch, lines) if match]
    if code != 1 or OWNERSHIP not in lines or len(found) != 1:
        raise ValueError(f"replay of {trace} failed outside its comparison (exit {code})")
    return (int(found[0][1]) >= 1 and found[0][3] == "STATE_MISMATCH"
            and any(line.startswith(f"  field {field}: expected ") for line in lines))


def assertion_failure(code, text, test, evidence):
    """True when exactly the named test ran to its end and failed an assertion
    that logged the evidence, and the evidence of no other defect."""
    plain = re.sub(r"\x1b\[[0-9;]*m", "", text)
    logged = (r"^\[ERROR\] --- (?:\[[^\]\n]*\] )?\[\w+_test\.odin:\d+(?::[^\]\n]*)?\] "
              + re.escape(evidence) + r"[ \t]*$")
    return (code == 1
            and re.search(logged, plain, re.M) is not None
            and not any(other in plain for other in EVIDENCE.values() if other != evidence)
            and re.search(r"^Finished 1 test in [^\n]*\. The test failed\.$", plain, re.M) is not None
            and re.search(rf"^ - gmail\.{re.escape(test)}\s+(?!\s|Signal caught)", plain, re.M) is not None)


LEAN_DIAGNOSTIC = re.compile(r"^(.+?):([0-9]+):[0-9]+: (error|warning|info)(?:\([\w.]+\))?: ?(.*)$")
ODIN_DIAGNOSTIC = re.compile(r"^(.+?)\(([0-9]+):[0-9]+\) (Error|Syntax Error|Warning): (.*?)\s*$")


def lean_source(path):
    """The file a path names, a relative one from ROOT, where the probes run."""
    return (ROOT / path).resolve()


def proof_failure(code, text, source, mutated):
    """True when Lean ended with a proof failure that the removed stale guard
    explains: in the file source, whose text is mutated, the goal of
    stale_refused stays unsolved beside the stale hypothesis. Theorems after it
    may fail too. A diagnostic before it, in another file, even one of the same
    name, or of a parser is another cause."""
    expected = lean_source(source)
    lines = mutated.splitlines()
    first = next(i for i, l in enumerate(lines, 1) if l.startswith("theorem stale_refused "))
    end = next(i for i, l in enumerate(lines, 1) if i > first and l.startswith("theorem "))
    found = []
    for line in text.splitlines():
        match = LEAN_DIAGNOSTIC.match(line)
        if match:
            found.append([lean_source(match[1]), int(match[2]), match[3], match[4]])
        elif found:
            found[-1][3] += "\n" + line
    errors = [(path, at, message) for path, at, severity, message in found if severity == "error"]
    if code != 1 or any(path != expected or at < first or message.startswith("unexpected ") for path, at, message in errors):
        return False
    return any(at < end and message.startswith("unsolved goals") and "hs : p.gen ≠ s.gen" in message and "⊢" in message
               for _, at, message in errors)


def first_error(code, text, source, line, message):
    """True when the compiler exited 1 and its first diagnostic is this error at
    this line of source. An echo of the source is no diagnostic."""
    found = next(filter(None, map(ODIN_DIAGNOSTIC.match, text.splitlines())), None)
    return (code == 1 and found is not None and found[3] == "Error" and int(found[2]) == line
            and os.path.realpath(found[1]) == os.path.realpath(source) and found[4] == message)


def require_refused(probe, name, argv, source, needle, message):
    """Runs one compile that must fail with message at the line of source that
    holds needle."""
    line = next(i for i, l in enumerate(Path(source).read_text().splitlines(), 1) if needle in l)
    code, text = probe(name, argv, True)
    if not first_error(code, text, source, line, message):
        raise ValueError(f"{name} (exit {code}) did not fail at line {line} with: {message}")


def lean_self_test():
    """Stub Lean outputs for the mutated proof."""
    mutated = ("def step := 0\n\ntheorem stale_refused (s : St) :\n    step s = none := by\n"
               "  simp [step]\n\ntheorem denied_refused : True := trivial\n")
    name = "GmailNoStaleGuard.lean"
    expected = ROOT / "evidence/run" / name
    sibling = ROOT / "evidence/other" / name
    goal = "s : St\nhs : p.gen ≠ s.gen\n⊢ False\n"

    def at(line, message="unsolved goals", source=expected):
        return f"{source}:{line}:3: error: {message}\n{goal}"
    relative = expected.relative_to(ROOT)
    for text in (at(4), at(4) + at(7, "Type mismatch"), at(4, source=relative),
                 at(4) + at(7, "Type mismatch", relative)):
        if not proof_failure(1, text, expected, mutated):
            raise RuntimeError("lean: refused the unsolved stale goal")
    for what, code, text in (
            ("the name in prose", 1, "stale_refused did not prove\n"),
            ("the line in another file", 1, at(4, source=expected.with_name("Gmail.lean"))),
            ("the same name in a sibling directory", 1, at(4, source=sibling)),
            ("the same name relative to another directory", 1, at(4, source=sibling.relative_to(ROOT))),
            ("an error of a sibling file beside it", 1, at(4) + at(7, "Type mismatch", sibling)),
            ("a syntax failure", 1, at(4, "unexpected token 'theorem'; expected term")),
            ("a signal", -11, at(4)),
            ("a success", 0, at(4)),
            ("an error before the theorem", 1, at(1) + at(4)),
            ("only a later theorem", 1, at(7)),
            ("another error in the theorem", 1, at(4, "unknown identifier 'step'")),
            ("a goal without the stale hypothesis", 1, f"{expected}:4:3: error: unsolved goals\n⊢ False\n")):
        rejected(what, lambda: proof_failure(code, text, expected, mutated))


def access_self_test():
    """Stub compiler outputs for the private access probes and the driver."""
    source = "/private/evidence/probe.odin"
    for message in ("'row_insert' is not exported by 'gm'", "'store_commit' is not declared by 'gm'",
                    'Compile time assertion: gm.FIXTURE ("needs the switch")'):
        head = f"{source}(6:6) Error: {message} \n"
        echo = f"\t_ = gm.row_insert \n{source}(9:1) Error: {message}\n"
        if not first_error(1, head + echo, source, 6, message):
            raise RuntimeError("access: refused " + message)
        for what, code, text in (
                ("a source echo", 1, "\t_ = gm.row_insert\n\t// " + message + "\n"),
                ("a syntax error", 1, f"{source}(6:6) Syntax Error: {message}\n"),
                ("a signal", -11, head),
                ("a success", 0, head),
                ("another file", 1, head.replace("probe.odin", "other.odin")),
                ("another line", 1, head.replace("(6:6)", "(7:6)")),
                ("another name", 1, f"{source}(6:6) Error: 'other' is not exported by 'gm'\n"),
                ("an unrelated failure first", 1, f"{source}(3:1) Error: unrelated\n" + head)):
            rejected(what, lambda: first_error(code, text, source, 6, message))


def rejected(what, judge):
    """RuntimeError unless judge answers False or raises ValueError."""
    try:
        if not judge():
            return
    except ValueError:
        return
    raise RuntimeError("accepted " + what)


def traces_self_test():
    """Synthetic traces: the genuine set is accepted, and a longer witness name,
    a missing witness and a trace of one state are refused."""
    one, two = {"states": [{}]}, {"states": [{}, {}]}
    good = [(name + ".itf.json", two) for name in WITNESSES]
    good += [(f"seed-{seed}.itf.json", two) for seed in list(range(1, SEEDS + 1)) + [5162887]]
    if require_traces(good) != len(WITNESSES) + SEEDS + 1:
        raise RuntimeError("traces: wrong number of steps")

    def accepted(traces):
        require_traces(traces)
        return True
    rejected("a longer witness name", lambda: accepted([("denial_run_more.itf.json", two), *good[1:]]))
    rejected("a missing witness", lambda: accepted(good[1:]))
    rejected("a trace without a step", lambda: accepted([*good[:-1], (good[-1][0], one)]))
    totals = f"{OWNERSHIP}\ngmail replay runs=30 steps=99\n"
    require_clean(0, totals, 30, 99)
    for what, code, text in (("a failed clean run", 1, totals), ("no ownership check", 0, totals.split("\n", 1)[1]),
                             ("other totals", 0, totals.replace("steps=99", "steps=990"))):
        rejected(what, lambda: require_clean(code, text, 30, 99) is None)


@fault_controls.rehearsal
def divergence_self_test():
    """Stub probe outputs for each seeded defect."""
    trace = "/evidence/seed-1.itf.json"
    for _, field in MUTANTS.values():
        head = f"{OWNERSHIP}\n{trace} step 2 action page kind STATE_MISMATCH\n  detail: differs\n"
        line = f"  field {field}: expected 1 actual 2\n"
        for extra in ("", "  field prev.gen: expected 1 actual 2\n"):
            if divergence(1, head + extra + line, trace, field) is not True:
                raise RuntimeError("divergence: refused the mapped field " + field)
        rejected("a signal", lambda: divergence(-11, head + line, trace, field))
        rejected("a memory error exit", lambda: divergence(3, head + line, trace, field))
        rejected("a setup failure", lambda: divergence(1, "gmail replay: the setup check failed\n", trace, field))
        rejected("a label in prose", lambda: divergence(1, f"{OWNERSHIP}\nfield {field} {trace}\n", trace, field))
        rejected("another trace", lambda: divergence(1, head + line, trace + ".other", field))
        rejected("another field", lambda: divergence(1, head + f"  field durable.{field}: expected 1 actual 2\n", trace, field))
        rejected("another cause", lambda: divergence(1, head.replace("STATE_MISMATCH", "ACTION_REJECTED"), trace, field))
        rejected("the first state", lambda: divergence(1, head.replace("step 2", "step 0") + line, trace, field))


@fault_controls.rehearsal
def assertion_self_test():
    """Stub test runner outputs for each seeded defect."""
    def header(message):
        return f"[ERROR] --- [2026-01-02 03:04:05] [gmail_test.odin:12:a_test()] {message}\n"
    end = "Finished 1 test in 1.5ms. The test failed.\n"
    if set(EVIDENCE) != set(MUTANTS):
        raise RuntimeError("assertion: a mutant without evidence")
    for mutant, (test, _) in MUTANTS.items():
        evidence = EVIDENCE[mutant]
        error = header(evidence)
        summary = f" - gmail.{test}   \t{evidence}\n"
        if not assertion_failure(1, error + end + summary, test, evidence):
            raise RuntimeError("assertion: refused a genuine failure of " + test)
        short = f"[ERROR] --- [gmail_test.odin:12] {evidence}\n"
        if not assertion_failure(1, short + end + summary, test, evidence):
            raise RuntimeError("assertion: refused a short log of " + test)
        stale = "expected st to be Stale, got Ok"
        setup = "the two pages were not set up"
        cases = [
            ("compile diagnostics", 1, f"gmail_test.odin(3:1) Error: {test}\n"),
            ("a signal", -6, error + end + summary),
            ("a caught signal", 1, error + end + f" - gmail.{test}   \tSignal caught: Illegal_Instruction\n"),
            ("truncated output", 1, error + summary),
            ("another test that names it", 1, error + end + f" - gmail.other_test   \t{test}\n"),
            ("a setup failure", 1, header(setup) + end + f" - gmail.{test}   \t{setup}\n"),
            ("the generic stale error", 1, header(stale) + end + f" - gmail.{test}   \t{stale}\n"),
            ("the evidence in prose", 1, f"{evidence}\n" + header(stale) + end + f" - gmail.{test}   \t{stale}\n"),
            ("the evidence in the summary alone", 1, header(stale) + end + summary),
            ("longer evidence", 1, header(evidence + " twice") + end + summary),
        ]
        for other, swapped in EVIDENCE.items():
            if other != mutant:
                cases.append((f"the cause of {other}", 1, header(swapped) + end + f" - gmail.{test}   \t{swapped}\n"))
                cases.append((f"{other} beside it", 1, error + header(swapped) + end + summary))
        for what, code, text in cases:
            rejected(what, lambda: assertion_failure(code, text, test, evidence))


def replay_process(binary, trace, output, env, launch=subprocess.run):
    return launch([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT, env=env, timeout=LIMIT)


def revision(launch=subprocess.run):
    """The commit that the evidence is of. RuntimeError when git does not name one."""
    try:
        done = launch(["git", "rev-parse", "HEAD"], capture_output=True, text=True, cwd=ROOT, timeout=LIMIT)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"git rev-parse did not answer in {LIMIT} s") from None
    found = done.stdout.strip()
    if done.returncode != 0 or not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", found):
        raise RuntimeError(f"git rev-parse named no revision (exit {done.returncode})")
    return found


def revision_self_test():
    """Stubs the lookup: its arguments and limit, the revision it returns and its failures."""
    seen = []

    def answering(code, out):
        def launch(argv, **options):
            seen.append((argv, options))
            if code is None:
                raise subprocess.TimeoutExpired(argv, options["timeout"])
            return types.SimpleNamespace(returncode=code, stdout=out)
        return launch

    name = "0123456789abcdef" * 2 + "01234567"
    if revision(answering(0, name + "\n")) != name:
        raise RuntimeError("revision: another name than git gave")
    if seen != [(["git", "rev-parse", "HEAD"], {"capture_output": True, "text": True, "cwd": ROOT, "timeout": 1800})]:
        raise RuntimeError(f"revision launch: {seen}")
    for what, code, out in (("a timeout", None, ""), ("a failed git", 128, name + "\n"), ("no output", 0, ""),
                            ("another output", 0, "HEAD\n")):
        try:
            revision(answering(code, out))
        except RuntimeError:
            continue
        raise RuntimeError("revision: accepted " + what)


def discovered(sources, darwin):
    """The names of the tests that a target compiles. sources is {file name:
    text}; a build line or a file name suffix restricts a file."""
    found = set()
    for name, text in sources.items():
        tags = re.findall(r"^#\+build (.+)$", text, re.M)
        suffixed = re.search(r"_(darwin|linux|windows)(_test)?\.odin$", name)
        only_darwin = tags == ["darwin"] or (not tags and suffixed is not None and suffixed[1] == "darwin")
        anywhere = not tags and suffixed is None
        if anywhere or (darwin and only_darwin):
            found.update(re.findall(r"^@\(test\)\n(\w+) :: proc", text, re.M))
    return found


def require_discovery(package, sources):
    """RuntimeError unless each listed test of the package is compiled by
    exactly the targets that its list says."""
    everywhere, on_darwin = discovered(sources, False), discovered(sources, True)
    for name in PORTABLE_TESTS[package]:
        if name not in everywhere or name not in on_darwin:
            raise RuntimeError(f"{package}: {name} is not discovered on every target")
    for name in DARWIN_TESTS[package]:
        if name not in on_darwin or name in everywhere:
            raise RuntimeError(f"{package}: {name} is not a Darwin test")


def discovery_self_test():
    """Stub sources: a build line or a suffix that hides a portable test, or
    shows a Darwin one, is refused."""
    def source(name, tag=""):
        return f"#+test\n{tag}package gmail\n\n@(test)\n{name} :: proc(t: ^testing.T) {{}}\n"

    pure, wipe = PORTABLE_TESTS["gmail"][0], DARWIN_TESTS["gmail"][0]
    good = {"a_test.odin": source(pure), "a_darwin_test.odin": source(wipe, "#+build darwin\n")}
    require_discovery("gmail", good)
    for what, change in (("a tagged portable test", {"a_test.odin": source(pure, "#+build darwin\n")}),
                         ("an untagged Darwin test", {"a_darwin_test.odin": None, "b_test.odin": source(wipe)}),
                         ("a missing test", {"a_test.odin": None})):
        broken = {name: text for name, text in {**good, **change}.items() if text is not None}
        try:
            require_discovery("gmail", broken)
        except RuntimeError:
            continue
        raise RuntimeError("discovery: accepted " + what)


def private_probe(name, package):
    """A consumer that is correct but for its one reach for name."""
    return f'''package main

import gm "{package}"

main :: proc() {{
	_ = gm.{name}
}}
'''


def probe_self_test():
    text = private_probe("row_insert", "../../odin/connectors/gmail")
    if 'import gm "../../odin/connectors/gmail"\n' not in text or "\t_ = gm.row_insert\n}" not in text:
        raise RuntimeError("probe: another source")


# How the compiler refuses each name: a private one is there and not exported, a
# removed one stays undeclared.
PRIVATE_NAMES = {"row_insert": "exported", "attachment_insert": "declared", "remove_message_attachments": "declared",
                 "attachment_merge": "exported", "store_commit": "declared"}


def caller_probe(evidence, summary, base_env, launch=subprocess.run):
    """A probe whose exit and log the caller judges. Both are recorded, with
    whether a failure of it is expected."""
    def probe(name, argv, expect_fail, env=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = launch([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                            timeout=LIMIT, env=dict(base_env, **(env or {})), cwd=ROOT)
        summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        return result.returncode, log.read_text(errors="replace")
    return probe


def private_access_checks(probe, evidence):
    """One consumer for each row mutator, the mutators that attachment_merge
    replaced and the removed commit wrapper, so that every name fails on its own."""
    for name, refusal in PRIVATE_NAMES.items():
        probe_path = evidence / f"probe_{name}.odin"
        probe_path.write_text(private_probe(name, os.path.relpath(PKG, evidence)))
        require_refused(probe, "negative-" + name.replace("_", "-"), ["odin", "check", probe_path, "-file", "-vet"],
                        probe_path, f"gm.{name}", f"'{name}' is not {refusal} by 'gm'")


def replay_controls(run, probe, traces, work, evidence, base_env, summary, faults, launch=subprocess.run):
    """Replay through the production decisions: clean first, then each seeded
    defect, clean last."""
    env = {"RAVEN_RUN_DIR": str(work)}
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    # The runner accepts a trace with no step, so the gate requires the steps and their exact number.
    steps = require_traces([(t.name, json.loads(t.read_text())) for t in traces])
    require_clean(*probe("replay-clean", [clean, *traces], False, env), len(traces), steps)
    for mutant, (_, field) in MUTANTS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:GMAIL_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = replay_process(binary, trace, output, dict(base_env, **env), launch=launch)
            summary["steps"].append({"name": log.stem, "exit": result.returncode, "expected_failure": True,
                                     "log": str(log.relative_to(ROOT))})
            if divergence(result.returncode, log.read_text(errors="replace"), trace, field):
                failing = trace
                break
        if failing is None:
            raise ValueError(f"control {mutant} never failed the {field} comparison")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), **env})
        code, text = probe(f"minimized-{mutant}-fails", [binary, minimized], True, env)
        if not divergence(code, text, minimized, field):
            raise ValueError(f"the minimized trace of {mutant} lost the {field} comparison")
        kept = len(json.loads(minimized.read_text())["states"]) - 1
        require_clean(*probe(f"minimized-{mutant}-clean", [clean, minimized], False, env), 1, kept)
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    if faults:
        require_clean(*probe("replay-clean-final", [clean, *traces], False, env), len(traces), steps)


@fault_controls.rehearsal
def sequence_self_test(folder):
    """The private access checks and then the whole replay sequence, as main runs
    them, with stubs for every process. folder is below ROOT and new."""
    folder.mkdir()
    summary = {"steps": []}
    prepared = []
    traces = []
    for name in WITNESSES + [f"seed-{seed}" for seed in [*range(1, SEEDS + 1), 5162887]]:
        trace = folder / f"{name}.itf.json"
        trace.write_text(json.dumps({"states": [{}, {}]}))
        traces.append(trace)

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        if name.startswith("shrink-"):
            mutant = name.removeprefix("shrink-")
            minimized = folder / f"minimized-{mutant}.itf.json"
            binary = folder / f"replay-{mutant}"
            if argv != [ROOT / ".raven" / "raven", "quint", "shrink", traces[0], minimized, "--runner", binary]:
                raise RuntimeError(f"sequence: unexpected shrink command {argv}")
            minimized.write_text(traces[0].read_text())
        return ""

    fields = {name: field for name, (_, field) in MUTANTS.items()}

    def launch(argv, stdout, **options):
        binary, given = Path(argv[0]).name, argv[1:]
        if binary == "odin":
            source = Path(argv[2])
            wanted = source.stem.removeprefix("probe_")
            if f"gm.{wanted}\n" not in source.read_text():
                raise RuntimeError("sequence: no source for " + wanted)
            prepared.append(wanted)
            stdout.write(f"{source}(6:6) Error: '{wanted}' is not {PRIVATE_NAMES[wanted]} by 'gm' \n")
            return types.SimpleNamespace(returncode=1)
        if binary == "replay-clean":
            taken = sum(len(json.loads(Path(t).read_text())["states"]) - 1 for t in given)
            stdout.write(f"{OWNERSHIP}\ngmail replay runs={len(given)} steps={taken}\n")
            return types.SimpleNamespace(returncode=0)
        field = fields[binary.removeprefix("replay-")]
        stdout.write(f"{OWNERSHIP}\n{given[0]} step 1 action page kind STATE_MISMATCH\n  field {field}: expected 1 actual 2\n")
        return types.SimpleNamespace(returncode=1)

    probe = caller_probe(folder, summary, {}, launch)
    private_access_checks(probe, folder)
    replay_controls(run, probe, traces, folder, folder, {}, summary, True, launch)
    steps = {step["name"]: step for step in summary["steps"]}
    final = steps.get("replay-clean-final")
    log = (folder / "replay-clean-final.log").read_text()
    wanted = f"{OWNERSHIP}\ngmail replay runs={len(traces)} steps={len(traces)}\n"
    if final is None or final["exit"] != 0 or final["expected_failure"] is not False or log != wanted:
        raise RuntimeError(f"sequence: final clean replay {final} {log!r}")
    flags = {"replay-clean": False}
    for mutant in MUTANTS:
        flags.update({f"minimized-{mutant}-fails": True, f"minimized-{mutant}-clean": False,
                      f"control-{mutant}-{traces[0].stem}": True})
    if {name: steps.get(name, {}).get("expected_failure") for name in flags} != flags:
        raise RuntimeError(f"sequence: recorded steps {steps}")
    if prepared != list(PRIVATE_NAMES) or set(summary.get("controls", {})) != set(MUTANTS):
        raise RuntimeError(f"sequence: {prepared} {summary.get('controls')}")

    ordinary = folder / "ordinary"
    ordinary.mkdir()
    clean_summary = {"steps": []}
    clean_probe = caller_probe(ordinary, clean_summary, {}, launch)
    replay_controls(run, clean_probe, traces, ordinary, ordinary, {}, clean_summary, False, launch)
    if [step["name"] for step in clean_summary["steps"]] != ["replay-clean"] or "controls" in clean_summary:
        raise RuntimeError(f"sequence: ordinary replay recorded {clean_summary}")


def limits_self_test():
    """Stubs the launch of a replay: its arguments and limit, and one launch per call."""
    seen = []
    replay_process("binary", "trace", None, {"K": "v"}, launch=lambda argv, **options: seen.append((argv, options)))
    want = [(["binary", "trace"], {"stdout": None, "stderr": subprocess.STDOUT, "env": {"K": "v"}, "timeout": 1800})]
    if seen != want:
        raise RuntimeError(f"replay launch: {seen}")
    revision_self_test()
    discovery_self_test()
    probe_self_test()
    traces_self_test()
    divergence_self_test()
    assertion_self_test()
    lean_self_test()
    access_self_test()


LEAN_STALE_GUARD = "  else if p.gen ≠ s.gen ∨ p.cur ≠ s.head then none\n"


def main():
    faults = fault_controls.wanted("verify:mail-collection", [
        ("Lean stale guard", PKG / "proofs/Gmail.lean", LEAN_STALE_GUARD),
        *fault_controls.defines("GMAIL_MUTANT", MUTANTS, PKG),
    ])
    limits_self_test()
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/lib/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    found = revision()
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="gmail-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="gmail-bin.", dir=scratch_root))
    tmp = work / "tmp"
    tmp.mkdir(mode=0o700)
    base_env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": found, "steps": []}

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(base_env, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    probe = caller_probe(evidence, summary, base_env)
    sequence_self_test(evidence / "sequence-self-test")

    # Package boundaries, transitive. Gmail never imports a CLI, a writer or auth lifecycle code.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    forbids = [x for f in FORBID for x in ("--forbid", f)]
    run("deps-gmail", [sys.executable, "-B", deps, PKG, "--require", "vendor/odin-http-client", *forbids])
    run("deps-driver", [sys.executable, "-B", deps, TESTS / "driver", "--define", "GMAIL_FIXTURE=true", "--require", PKG])
    # The inspector builds only what the switches say: the driver closure needs
    # the fixture switch, and malformed or repeated switches stop before a build.
    def driver_deps(name, args, code, marker):
        text = run(name, [sys.executable, "-B", deps, TESTS / "driver", *args], expect_fail=True)
        require(summary["steps"][-1]["exit"] == code and marker in text, f"{name} did not exit {code} with {marker}")

    enabled = ["--define", "GMAIL_FIXTURE=true"]
    driver_deps("deps-driver-default", ["--require", PKG], 1, "GMAIL_FIXTURE")
    driver_deps("deps-driver-false", ["--define", "GMAIL_FIXTURE=false", "--require", PKG], 1, "GMAIL_FIXTURE")
    driver_deps("deps-driver-forbidden", [*enabled, "--define", "DEPS_UNUSED=false", "--forbid", PKG], 1,
                "forbidden odin/connectors/gmail")
    rejected = [["-debug"], ["no_value"], ["name="], ["=true"], ["9invalid=true"], ["X=unknown"], ["X=True"],
                ["X=true", "X=true"], ["X=true", "X=false"]]
    for index, values in enumerate(rejected):
        driver_deps(f"deps-define-rejected-{index}", [x for v in values for x in ("--define", v)], 2, "usage:")
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, *forbids])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", "odin/cmd", "--forbid", "odin/operator"])
    run("deps-noko", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", PKG])
    # The catalog and the operator order stay independent of the connector.
    for other in ("odin/connectors/catalog", "odin/operator"):
        run("deps-isolated-" + other.replace("/", "-"), [sys.executable, "-B", deps, other, "--forbid", PKG])

    # Source rules. Reads only. No write verb, send, draft, environment, user path or credential store.
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("getenv", "get_env", "/Users", "/Volumes", "keychain", "Keychain", "/messages/send", "/drafts", "/modify",
                     "/trash", ".POST", ".PUT", ".PATCH", ".DELETE", "net.dial", "core:net", "refresh_token", "client_secret"):
            require(word not in text, f"{source.name} mentions {word}")
    structure_controls((PKG / "run_darwin.odin").read_text(), (PKG / "project.odin").read_text())
    # Declared native tests, counted from the sources, must match the counts the
    # runs below require. A test file nobody lists, or a count that drifts, fails.
    declared = {source.name: len(re.findall(r"^\s*@\(test\)", source.read_text(), re.M))
                for source in sorted(PKG.glob("*_test.odin"))}
    require(declared == TEST_FILES, f"declared native tests {declared} differ from {TEST_FILES}")
    require(sum(declared.values()) == UNIT_COUNT["fixture"] == UNIT_COUNT["shipping"] + 1,
            "the fixture configuration must add exactly the OAuth test")
    for package in PORTABLE_TESTS:
        folder = ROOT / "odin/connectors" / package
        require_discovery(package, {source.name: source.read_text() for source in folder.glob("*_test.odin")})
    # The one shipping route in noko stays a single exact branch.
    main_source = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(len(re.findall(r'args\[1\] == "gmail"', main_source)) == 1, "exactly one exact gmail route")
    require(main_source.count("gmail_main(args[2:])") == 1, "the route calls the shipping entry")
    require(sum(1 for line in main_source.splitlines() if "gmail" in line and "//" not in line.split("gmail")[0]) == 1,
            "only the route names the connector")
    # Fixture code lives only behind the switch.
    fixture = (PKG / "fixture.odin").read_text()
    require(re.search(r"^when FIXTURE \{", fixture, re.M) is not None, "fixture.odin is not behind the switch")
    run_text = (PKG / "run_darwin.odin").read_text()
    require("synthetic-bearer-token" not in run_text, "run_darwin.odin holds fixture data")
    require("127.0.0.1" in run_text and "when FIXTURE {" in run_text and run_text.index("127.0.0.1") > run_text.index("when FIXTURE {"),
            "loopback host outside the fixture branch")

    # Lean theorem: no holes, named theorems, then a guard mutation on a copy.
    lean = PKG / "proofs/Gmail.lean"
    source_bytes = lean.read_bytes()
    code = "\n".join(line for line in source_bytes.decode().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in THEOREMS:
        require("theorem " + theorem in code, "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", lean])
    if faults:
        guard = LEAN_STALE_GUARD
        require(source_bytes.decode().count(guard) == 1, "stale guard line not found exactly once")
        mutated = evidence / "GmailNoStaleGuard.lean"
        mutated.write_text(source_bytes.decode().replace(guard, ""))
        code, text = probe("lean-mutant", [raven, "lean", "prove", mutated], True)
        require(proof_failure(code, text, mutated, mutated.read_text()),
                "the stale guard mutation did not leave the goal of stale_refused unsolved")
        require("sorry" not in text, "mutant run reported a placeholder")
        require(lean.read_bytes() == source_bytes and hashlib.sha256(lean.read_bytes()).hexdigest() ==
                hashlib.sha256(source_bytes).hexdigest(), "the proof source changed")
        run("lean-restored", [raven, "lean", "prove", lean])

    # Unit tests, both configurations and modes, bad memory fatal, exact counts.
    flags = ["-vet", "-debug", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for config, extra in (("shipping", []), ("fixture", ["-define:GMAIL_FIXTURE=true"])):
        for mode in check_modes.select(("none", "speed")):
            text = run(f"unit-{config}-{mode}", ["odin", "test", PKG, *flags, f"-o:{mode}", *extra,
                                                 f"-out:{work}/unit-{config}-{mode}"])
            match = re.search(r"Finished (\d+) tests?", text)
            require(match is not None and int(match.group(1)) == UNIT_COUNT[config],
                    f"unit-{config}-{mode} ran {match.group(1) if match else 'no'} tests, wanted {UNIT_COUNT[config]}")
    for mutant, (test, _) in MUTANTS.items() if faults else ():
        # A build failure is fatal here, never a rejection of the defect.
        binary = work / f"unit-{mutant}"
        run("unit-build-" + mutant, ["odin", "build", PKG, "-build-mode:test", "-vet", "-o:none", f"-define:GMAIL_MUTANT={mutant}",
                                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"])
        code, text = probe("unit-control-" + mutant, [binary, f"-tests:{test}"], True)
        require(assertion_failure(code, text, test, EVIDENCE[mutant]),
                f"control {mutant} did not fail {test} with: {EVIDENCE[mutant]}")

    # Private helpers and fixture entry points are unreachable from outside.
    access = TESTS / "negative/private_access.odin"
    require_refused(probe, "negative-private", ["odin", "check", access, "-file", "-vet"], access,
                    "gm.valid_account(", "'valid_account' is not exported by 'gm'")
    private_access_checks(probe, evidence)
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])
    driver_main = TESTS / "driver/main.odin"
    require_refused(probe, "negative-fixture-off", ["odin", "check", TESTS / "driver", "-vet"], driver_main, "#assert(gm.FIXTURE",
                    'Compile time assertion: gm.FIXTURE ("the Gmail fixture driver needs -define:GMAIL_FIXTURE=true")')
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"])
        require("gmail consumer ok" in run("consumer-run-" + mode, [binary]), "consumer did not finish")

    # Quint: model check, named witnesses and fixed seeds.
    model = PKG / "model.qnt"
    run("quint-check", [raven, "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    for seed in list(range(1, SEEDS + 1)) + [5162887]:
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    replay_controls(run, probe, traces, work, evidence, base_env, summary, faults)
    summary["coverage"] = {"witnesses": len(WITNESSES), "seeds": SEEDS + 1, "steps_per_seed": STEPS}

    # Real processes. The shipping noko and the fixture driver in checked and speed builds.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli,topiccli"
    marker = b"synthetic-bearer-token"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                    f"-o:{mode}", *extra, f"-out:{noko}"])
        driver = work / f"driver-{mode}"
        run("driver-build-" + mode, ["odin", "build", TESTS / "driver", "-vet", "-vet-packages:main", f"-o:{mode}", *extra,
                                      "-define:GMAIL_FIXTURE=true", f"-out:{driver}"])
        require(marker not in noko.read_bytes(), "the shipping noko holds the synthetic token")
        require(b"fixture-principal" not in noko.read_bytes(), "the shipping noko holds the fixture principal")
        require(marker in driver.read_bytes(), "the fixture driver lacks the synthetic token")
        scratch = work / ("cli-" + mode)
        scratch.mkdir(mode=0o700)
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", noko, driver, scratch, mode])
        require("gmail CLI checks ok" in out, "CLI checks did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("gmail check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
