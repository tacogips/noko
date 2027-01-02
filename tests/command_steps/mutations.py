#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited.
The whole output of every phase stays in LOGS, a new directory outside WORK, or
in WORK/logs without it: the judged output in m<n>-<phase>.log and every command
of the phase, with its status, in m<n>-<phase>.commands.log. A phase that times
out is incomplete and fails its control.

The runner and its verdicts (run_suite) also serve the controls of data steps,
dynamic fan-out, workflow calls, plugin steps, OTLP traces, container steps,
step combinations, git steps and state steps."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests" / "command_steps"))
from children import run_jobs  # noqa: E402
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import mutation_unit  # noqa: E402
from mutation_work import claim_work  # noqa: E402

TIMEOUT = 1800
# The one result of a replay that no process produced.
NO_TRACES = "TRACES FAILED none written"
# The lines that state what the replay of one phase was given: the count, then
# each submitted file.
REPLAY_INPUT = "replay input: %d traces in %s"
REPLAY_TRACE = "replay trace: %s"
# The first line of one failed trace in print_failure of
# vendor/raven/quint-odin/driver.odin; its other lines are indented.
FAILURE_HEADER = re.compile(r"(\S.*) step \d+ action .* kind ([A-Z_]+)")
# Where the phase that runs on this thread keeps its commands.
EVIDENCE = threading.local()


class Incomplete(Exception):
    """A phase that timed out: no status and only part of its output."""


def text_of(output):
    if output is None:
        return ""
    return output.decode(errors="replace") if isinstance(output, bytes) else output


def record(argv, status, output):
    """Appends one command of the running phase to its evidence. Nothing that
    judges the phase reads this file."""
    path = getattr(EVIDENCE, "path", None)
    if path is None:
        return
    with path.open("a") as log:
        log.write("command: %s\nstatus: %s\n%s\nend of command\n" % (" ".join(map(str, argv)), status, output))


def sh(argv, cwd, env=None):
    try:
        done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=TIMEOUT,
                              env={**os.environ, **(env or {})})
    except subprocess.TimeoutExpired as expired:
        record(argv, "timed out, output incomplete", text_of(expired.stdout) + text_of(expired.stderr))
        raise
    output = done.stdout + done.stderr
    record(argv, done.returncode, output)
    return done.returncode, output


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "tests" / "command_steps", copy / "tests" / "command_steps")
    # The staged harness reads stored journals with the independent decoder.
    (copy / "tests" / "answer_cross").mkdir()
    shutil.copy(ROOT / "tests" / "answer_cross" / "journal.py", copy / "tests" / "answer_cross" / "journal.py")
    shutil.copytree(ROOT / "examples", copy / "examples")
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def command_stage(work, name):
    """The stage of these controls. The wrappers of stage() add their own
    scripts folder, so this one stays apart."""
    copy = stage(work, name)
    # The staged check.py imports the check modes from scripts/.
    (copy / "scripts").mkdir()
    shutil.copy(ROOT / "scripts" / "check_modes.py", copy / "scripts" / "check_modes.py")
    return copy


def unit(package, *tests):
    """Tests of odin/<package>, whose package name is <package>."""
    return unit_in(package, package, *tests)


def report_refusal(code, text, package, tests):
    """Why `text`, the whole output of one run of the Odin test runner of
    `tests` with exit `code`, is not a complete report, or None. A green run
    exits 0 and a failed one 1. Each ends in exactly one whole verdict that
    matches its Failed states, and its failure list names exactly those. No
    line of it reports memory or holds a second completion or a bad row."""
    plain = mutation_unit._COLOUR.sub("", text)
    if code not in (0, 1):
        return "exit %d" % code
    if not plain.endswith("\n"):
        return "the output is cut"
    # The runner's marker for a leak or a bad free, with or without a summary.
    if "+++ " in plain:
        return "the output holds memory details"
    lines = plain.split("\n")
    failed = sorted(name for name, state in mutation_unit._STATE.findall(plain) if state == "Failed")
    if (code == 1) != bool(failed):
        return "exit %d with failed tests %r" % (code, failed)
    count = len(tests)
    if not failed:
        verdict = "The test was successful." if count == 1 else "All tests were successful."
    elif len(failed) == count:
        verdict = "The test failed." if count == 1 else "All tests failed."
    else:
        verdict = "%d test%s failed." % (len(failed), "" if len(failed) == 1 else "s")
    # Every line that starts a completion counts, clipped and quoted ones too.
    found = [line for line in lines if "Finished" in line]
    whole = r"Finished %d test%s in \S+\. %s" % (count, "" if count == 1 else "s", re.escape(verdict))
    if len(found) != 1 or not re.fullmatch(whole, found[0]):
        return "the verdict is not %r: %r" % (verdict, found)
    listed = []
    for line in (line for line in lines if line.startswith(" - ")):
        row = re.fullmatch(r" - (\S+) *\t.*", line)
        if not row:
            return "a malformed failure row: %r" % line
        listed.append(row[1])
    if listed != failed:
        return "the failure list %r is not %r" % (listed, failed)
    return None


def unit_in(folder, package, *tests, run=subprocess.run):
    """Tests of odin/<folder>, whose package name is <package>. The raw exit and
    output of the test binary are recorded and judged whole before the adapter
    reduces them to 0, 1 or 2."""
    # Refuses an unnamed failing test before any control runs.
    mutation_unit.unit(folder, package, tests)

    def check(copy):
        refused = []

        def guarded(argv, **keywords):
            try:
                done = run(argv, **keywords)
            except subprocess.TimeoutExpired as expired:
                record(argv, "timed out, output incomplete", text_of(expired.stdout) + text_of(expired.stderr))
                raise
            output = done.stdout + done.stderr
            record(argv, done.returncode, output)
            if argv[0] != "odin":
                why = report_refusal(done.returncode, output, package, tests)
                if why is not None:
                    refused.append("%s\nexit %d\n%s" % (why, done.returncode, output))
            return done

        code, out = mutation_unit.unit(folder, package, tests, run=guarded)(copy)
        if refused:
            return 2, mutation_unit.INVALID + refused[0]
        return code, out

    # Its status is the adapter's judgment of 0, 1 or 2, not a process exit.
    check.unit_verdict = True
    return check


def case(name, kind="driver"):
    def run(copy):
        out = copy / (kind + "-bin")
        if kind == "driver":
            build = ["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(), "-define:RUNHOST_DRIVER=true", "-out:" + str(out)]
        else:
            build = ["odin", "build", "tests/command_steps/consumer", *check_modes.plain(), "-out:" + str(out)]
        code, text = sh(build, copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return sh([sys.executable, "-B", "tests/command_steps/check.py", "case", name, str(out),
                   str(copy / "scratch")], copy)
    return judged_by_case(run, "command_steps", name)


def judged_by_case(run, suite, name):
    """`run` as a check that is judged by the report of the case `name` of the
    check.py of `suite`, not by the exit status alone."""
    run.suite, run.case_name = suite, name
    return run


def quint_run(model, name):
    """The named run of the staged model, judged by that run's own result."""
    def run(copy):
        return sh(["quint", "test", str(copy / model), "--backend=rust", "--match", "^%s$" % name, "--seed=12345"], copy)
    run.run_name = name
    return run


def traced_replay(package, driver, traces, prepare=None):
    """The traces of a staged model replayed by the runner `package`, built from
    the staged sources, whose driver is named `driver`. traces(copy, directory)
    is the quint command that writes them into `directory`, a new one for every
    phase: no phase replays the files of another. It is judged by the report of
    the runner, not by the exit status alone. A directed exporter can prepare
    the contents of its trace files before replay."""
    def run(copy):
        # Run directories of Raven belong to the checkout, so the traces of the
        # staged model are replayed by a runner built from the staged sources.
        runner = copy / "replay-bin"
        code, text = sh(["odin", "build", package, *check_modes.plain(), "-out:" + str(runner)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        directory = Path(tempfile.mkdtemp(prefix="traces.", dir=copy))
        code, text = sh(traces(copy, directory), copy)
        if code != 0:
            return code, "TRACES FAILED " + text
        files = sorted(str(p) for p in directory.iterdir())
        if not files:
            return 1, NO_TRACES
        if run.prepare is not None:
            run.prepare(directory)
        code, text = sh([str(runner), *files], copy)
        given = [REPLAY_INPUT % (len(files), directory), *(REPLAY_TRACE % file for file in files)]
        return code, "\n".join([*given, text])
    run.driver = driver
    run.prepare = prepare
    return run


def command_traces(copy, directory):
    return ["quint", "run", str(copy / "odin/runhost/command_step.qnt"), "--backend=rust",
            "--n-traces=400", "--max-samples=400", "--max-steps=60", "--seed=12345",
            "--out-itf=" + str(directory / "t_{seq}.itf.json")]


replay = traced_replay("odin/runhost/command_replay", "runhost-command-step", command_traces)


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 every command repeats", "odin/flowcore/plan.odin",
     "case .Declared: return n.repeatable", "case .Declared: return true",
     case("crash_plain"), "is never repeated"),
    ("M2 the guard signals one process", "odin/commandrun/guard_darwin.odin",
     "g_kill(-me, sig)", "g_kill(me, sig)", case("sigkill"), "sigkill ends the whole process group"),
    ("M3 a lost owner is ignored", "odin/commandrun/wire.odin",
     "case .Owner_Gone: return .Done, .Kill_Group\n\t\t}\n\tcase .Stopping:",
     "case .Owner_Gone: return .Running, .None\n\t\t}\n\tcase .Stopping:",
     unit("commandrun", "guard_decisions_are_the_whole_table"), "guard_decisions_are_the_whole_table"),
    ("M4 truncation is never stated", "odin/commandrun/command.odin",
     'put(&w, "true" if truncated else "false")', 'put(&w, "false")',
     unit("commandrun", "limits_are_stated"), "limits_are_stated"),
    ("M5 no room to mask a split secret", "odin/commandrun/command.odin",
     "CAPTURE_BYTES :: KEEP_BYTES + MAX_SECRET", "CAPTURE_BYTES :: KEEP_BYTES",
     unit("commandrun", "secrets_are_masked_wherever_they_start"), "secrets_are_masked_wherever_they_start"),
    ("M6 no access check for commands", "odin/runhost/access_rule.odin",
     "r = command_access_check(plan)", "r = {}", case("refusals"), "read-only by node"),
    ("M7 a repeat outranks a stop", "odin/runstate/transition.odin",
     "if guard.priority == .Proceed {\n\t\t// Version two",
     "if repeat {guard = {}}\n\tif guard.priority == .Proceed {\n\t\t// Version two",
     replay, "cause"),
    ("M8 a plain binding header", "odin/runhost/binding_plan.odin",
     "plain, boot, fingerprint, .V2)", "plain, boot, fingerprint, .V1)",
     unit("runhost", "command_binding_is_the_plan_magic_with_the_version_two_header"),
     "command_binding_is_the_plan_magic"),
    ("M9 recovery without a grant", "odin/runhost/execute.odin",
     "!rs.can_repeat(s.head, s.plan))", "true)", case("crash_repeatable"), "resume needs the grant"),
    ("M10 any reader takes the command flag", "odin/runstore/codec.odin",
     "if !valid || contract != .V1 || header.commands {", "if !valid || contract != .V1 {",
     unit("runstore", "command_header_is_version_four_and_only_the_journal_readers_take_it"),
     "command_header_is_version_four"),
    ("M11 evidence needs a single closure", "odin/sessiondiff/fold.odin",
     "rec.event.outcome != .Failed || !ref_present", "rec.event.outcome != .Failed || rec.closed_count != 1 || !ref_present",
     unit("sessiondiff", "a_failed_command_closes_its_sibling_in_the_same_record"),
     "a_failed_command_closes_its_sibling"),
    ("M12 a failed flag change is ignored", "odin/commandrun/guard_darwin.odin",
     "return flags >= 0 && guard_fcntl(g, fd, F_SETFL, flags | O_NONBLOCK) != -1",
     "_ = guard_fcntl(g, fd, F_SETFL, flags | O_NONBLOCK)\n\treturn flags >= 0",
     unit("commandrun", "spawn_checks_every_flag_before_the_fork"), "spawn_checks_every_flag_before_the_fork"),
    ("M13 exclusive change limit", "odin/flowplan/change_tracking.odin",
     "n <= MAX_OBSERVATION_INLINE_LIMIT", "n < MAX_OBSERVATION_INLINE_LIMIT",
     unit("flowplan", "change_observation_bounds"), "change_observation_bounds: limit=10000"),
    ("M14 fabricate empty change evidence", "odin/commandrun/change_evidence.odin",
     "h: sha2.Context_256\n\tsha2.init_256(&h)\n\tsha2.update(&h, transmute([]u8)string(CHANGE_VERSION))",
     "out.total = 0\n\tout.counts = {}\n\th: sha2.Context_256\n\tsha2.init_256(&h)\n\tsha2.update(&h, transmute([]u8)string(CHANGE_VERSION))",
     case("change_observation_files"), "change observation filesystem witness differs"),
]


def summaries(suite, lines):
    """(case, checks, failures) of every case summary of `suite` in `lines`."""
    pattern = re.compile(re.escape(suite) + r" case (\S+): (\d+) checks, (\d+) failures")
    return [(found[1], int(found[2]), int(found[3])) for found in map(pattern.fullmatch, lines) if found]


def report_lines(out):
    """The lines of an output without terminal colours."""
    return re.sub(r"\x1b\[[0-9;]*m", "", out).splitlines()


def run_result(lines, name, result):
    """True when quint reports exactly one result of its run `name`, that
    result, after at least one test."""
    run = re.escape(name)
    pattern = re.compile(r" *(?:ok %s (passed) (\d+) test\(s\)|\d+\) %s (failed) after (\d+) test\(s\))" % (run, run))
    found = [(m[1] or m[3], int(m[2] or m[4])) for m in map(pattern.fullmatch, lines) if m]
    return len(found) == 1 and found[0][0] == result and found[0][1] > 0


def replay_input(lines):
    """(submitted files, output of the runner) of a replay phase, or None. Only
    the leading lines state what was submitted, so nothing that the runner
    prints can add a file."""
    header = re.fullmatch(r"replay input: (\d+) traces in (.+)", lines[0]) if lines else None
    if header is None or int(header[1]) == 0:
        return None
    count, directory = int(header[1]), header[2]
    prefix = REPLAY_TRACE % ""
    given = lines[1:count + 1]
    if len(given) != count or not all(line.startswith(prefix) for line in given):
        return None
    files = [line[len(prefix):] for line in given]
    if len(set(files)) != count or any(os.path.dirname(file) != directory for file in files):
        return None
    return files, lines[count + 1:]


def failed_field(files, lines, field):
    """True when the runner reports exactly one failed trace, a state difference
    of a submitted file in `field`, and no success."""
    headers = [(at, found) for at, found in ((at, FAILURE_HEADER.fullmatch(line)) for at, line in enumerate(lines))
               if found]
    if len(headers) != 1 or any(line.startswith("Replayed ") for line in lines):
        return False
    at, header = headers[0]
    path, kind = header[1], header[2]
    if kind != "STATE_MISMATCH" or path not in files:
        return False
    # The one replay line of the output ends the report, so a cut, repeated or
    # displaced one earns nothing. A difference counts only before it.
    footers = [number for number, line in enumerate(lines) if line.startswith("  replay: ")]
    if len(footers) != 1 or footers[0] <= at or not lines[footers[0]].endswith(" " + path):
        return False
    report, rest = lines[at + 1:footers[0]], lines[footers[0] + 1:]
    if not all(line.startswith("  ") for line in report) or any(line.startswith("  field ") for line in rest):
        return False
    return any(line.startswith("  field %s: expected " % field) for line in report)


def memory_error(lines):
    """Raven's report of a leak or a bad free, which it prints after any
    difference it found."""
    return any(line.startswith("memory error:") for line in lines)


def accepted(check, code, out):
    """True when the unedited copy passed a check that ran to its end. A case
    exits 0 after exactly one summary, its own, with checks and no failure. A
    named quint run reports that it passed. A replay prints one completion
    record, by its own driver, with clean memory and every trace it was given; a
    second one of any driver or count, or a cut one, spoils it."""
    if code != 0 or "BUILD FAILED" in out or "TRACES FAILED" in out:
        return False
    name = getattr(check, "case_name", None)
    if name is not None:
        found = summaries(check.suite, out.splitlines())
        return len(found) == 1 and found[0][0] == name and found[0][1] > 0 and found[0][2] == 0
    driver = getattr(check, "driver", None)
    if driver is not None:
        given = replay_input(out.splitlines())
        if given is None:
            return False
        files, lines = given
        report = re.compile(r"Replayed (\d+) traces \(%s\) leaks=0 bad_frees=0" % re.escape(driver))
        records = [line for line in report_lines("\n".join(lines)) if line.startswith("Replayed")]
        replayed = report.fullmatch(records[0]) if len(records) == 1 else None
        return (replayed is not None and int(replayed[1]) == len(files) and
                not any(map(FAILURE_HEADER.fullmatch, lines)) and not memory_error(lines))
    run = getattr(check, "run_name", None)
    return run is None or run_result(report_lines(out), run, "passed")


def rejected(check, code, out, reason):
    """True when the edited copy was refused for `reason` by a check that ran to
    its end. A case exits 1 after its own summary and a failing assertion that
    states the reason. The unit adapter answers 1 for exactly the named test. A
    named quint run reports its own failure. A replay exits 1 with clean memory
    after one state difference, in a trace submitted by this phase and in the
    field `reason`. A signal is never a rejection."""
    if "BUILD FAILED" in out or "TRACES FAILED" in out:
        return False
    name = getattr(check, "case_name", None)
    if name is not None:
        lines = out.splitlines()
        found = summaries(check.suite, lines)
        return (code == 1 and len(found) == 1 and found[0][0] == name and found[0][1] > 0 and found[0][2] > 0 and
                any(line.startswith("FAIL ") and reason in line for line in lines))
    run = getattr(check, "run_name", None)
    if run is not None:
        return code == 1 and run_result(report_lines(out), run, "failed")
    if getattr(check, "driver", None) is not None:
        given = replay_input(out.splitlines())
        if code != 1 or given is None or memory_error(given[1]):
            return False
        return failed_field(*given, reason)
    return code == 1 and reason in out


def source_of(check, out):
    """What the status of a result is, as its saved evidence names it."""
    if getattr(check, "unit_verdict", False):
        return "unit verdict"
    if out == NO_TRACES:
        return "synthetic status"
    if out.startswith("BUILD FAILED"):
        return "build exit"
    if out.startswith("TRACES FAILED") or getattr(check, "run_name", None) is not None:
        return "quint exit"
    return "replay exit" if getattr(check, "driver", None) is not None else "case exit"


def edits_of(item):
    """(name, [(file, old, new)], check, reason) of a control, stated as (name,
    file, old, new, check, reason), as (name, file, [(old, new)], check, reason)
    for several edits of one file, or as (name, [(file, old, new)], check,
    reason) for ordered edits of several files."""
    name, *edit, check, reason = item
    if len(edit) == 3:
        return name, [tuple(edit)], check, reason
    if len(edit) == 2:
        return name, [(edit[0], old, new) for old, new in edit[1]], check, reason
    return name, edit[0], check, reason


def run_controls(work, controls, stage_copy=command_stage, logs=None):
    """The problems of the controls, in their order (edits_of). Every edit must
    match once in the text that the edits before it leave, or nothing runs.
    Every phase keeps its whole output and status in `logs`, work/logs by
    default, outside the staged copy. A phase whose evidence cannot be written
    fails its control."""
    logs = work / "logs" if logs is None else logs
    logs.mkdir(parents=True, exist_ok=True)

    def control(item):
        index, stated = item
        name, edits, check, reason = edits_of(stated)
        copy = stage_copy(work, "m%d" % index)
        texts, originals = {}, {}
        for path, old, new in edits:
            if path not in texts:
                originals[path] = (copy / path).read_bytes()
                texts[path] = originals[path].decode()
            if texts[path].count(old) != 1:
                return "%s: the edited text %r is found %d times in %s" % (name, old, texts[path].count(old), path)
            texts[path] = texts[path].replace(old, new)

        def phase(what):
            log = logs / ("m%d-%s.log" % (index, what))
            EVIDENCE.path = logs / ("m%d-%s.commands.log" % (index, what))
            try:
                code, out = check(copy)
            except subprocess.TimeoutExpired as expired:
                log.write_text("timed out after %s seconds, incomplete, no status\n%s%s" %
                               (expired.timeout, text_of(expired.stdout), text_of(expired.stderr)))
                raise Incomplete(log) from expired
            finally:
                EVIDENCE.path = None
            status = "%s %d" % (source_of(check, out), code)
            log.write_text("%s\n%s" % (status, out))
            return code, out, "(%s, whole output in %s)\n%s" % (status, log, out[-1500:])

        try:
            code, out, report = phase("unedited")
            if not accepted(check, code, out):
                return "%s: the unedited copy fails %s" % (name, report)
            for path, text in texts.items():
                (copy / path).write_text(text)
            code, out, report = phase("edited")
        except OSError as error:
            return "%s: a phase has no saved evidence: %s" % (name, error)
        except Incomplete as error:
            return "%s: a phase timed out, its incomplete output is in %s" % (name, error)
        if not rejected(check, code, out, reason):
            return "%s: not caught for its reason %s" % (name, report)
        if name.split()[0] in {"M13", "M14"} and any(
                path.startswith(("odin/flowplan/change_tracking.", "odin/commandrun/change_evidence."))
                for path, _, _ in edits):
            # The new witnesses have to turn green again on byte-identical
            # sources before a semantic failure qualifies as a kill.
            try:
                for path, original in originals.items():
                    (copy / path).write_bytes(original)
                    if (copy / path).read_bytes() != original:
                        return "%s: restored source differs at %s" % (name, path)
                code, out, report = phase("restored")
            except OSError as error:
                return "%s: restoration has no saved evidence: %s" % (name, error)
            except Incomplete as error:
                return "%s: restoration timed out, incomplete output in %s" % (name, error)
            if not accepted(check, code, out):
                return "%s: the restored copy fails %s" % (name, report)
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    return [p for p in run_jobs(control, enumerate(controls, 1)) if p]


def run_suite(suite, usage, controls, stage_copy, argv):
    """The command line of one suite's mutations.py: WORK [LOGS]."""
    if len(argv) not in (2, 3):
        sys.exit(usage)
    work = claim_work(argv[1])
    logs = work / "logs"
    if len(argv) == 3:
        logs = claim_work(argv[2])
        if logs.is_relative_to(work):
            sys.exit("log directory refused, it is inside the work directory: %s" % logs)
    print("%s mutation logs: %s" % (suite, logs), flush=True)
    rows = [(f"{name} {n}", file, old)
            for name, edits, *_ in map(edits_of, controls)
            for n, (file, old, _new) in enumerate(edits)]
    if not fault_controls.wanted("verify:" + suite.replace("_", "-"), rows):
        sys.exit(0)
    problems = run_controls(work, controls, stage_copy, logs)
    for p in problems:
        print("FAIL " + p)
    print("%s mutations: %d controls, %d failures" % (suite, len(controls), len(problems)))
    sys.exit(1 if problems else 0)


def main():
    run_suite("command_steps", __doc__, CONTROLS, command_stage, sys.argv)


if __name__ == "__main__":
    main()
