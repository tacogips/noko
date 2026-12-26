"""Judgments shared by the editor and the draft journey: fixed labels of known
routes, exact error objects, the binding of one copy and of one launch. The
test drivers of several gates share the count of one test run. No failure
quotes a reply value. Importing this module starts nothing.
"""
import re
from pathlib import Path

ANSI = re.compile(r"\x1b\[[0-9;]*m")
# The duration that the summary of Odin's test runner (core:testing) prints: one
# or more number and unit pairs.
DURATION = r"(?:[0-9]+(?:\.[0-9]+)?(?:ns|\u00b5s|ms|s|m|h))+"
# Any mention of a count, also inside another line or cut short.
COUNTED = re.compile(r"Finished [0-9]+ test")

# Raven's replay output (vendor/raven/quint-odin/driver.odin): the one record of
# a successful run, and the first line of a failure report.
REPLAYED = re.compile(r"Replayed [0-9]+")
DIVERGED = re.compile(r"(?m)^(.*) step ([0-9]+) action (\S+) kind ([A-Z_]+)$")

# The members that a launch keeps for its whole life.
BINDING = ("launchId", "sessionId", "sourceId", "workflowId", "revision")


def _check(condition, what):
    if not condition:
        raise AssertionError(what)


def one_summary(text, count, failed=False):
    """Whether `text` holds one summary of a test run, a whole line with its
    verdict, and it counts `count` tests. The verdict is success, or with
    `failed` the failure of the one selected test, as the caller's contract
    requires; exit status is judged apart. A second count, one inside a line, a
    cut record or the other verdict is refused."""
    if failed:
        _check(count == 1, "a failure is expected of one selected test")
        verdict = "The test failed."
    else:
        verdict = "The test was successful." if count == 1 else "All tests were successful."
    plain = ANSI.sub("", text)
    line = rf"(?m)^Finished {count} test{'' if count == 1 else 's'} in {DURATION}\. {re.escape(verdict)}$"
    return len(COUNTED.findall(plain)) == 1 and re.search(line, plain) is not None


def failed_row(text, name):
    """Whether `text` has exactly one row of failed tests, it names `name` and it
    directly follows the verdict of the one failed test. ANSI colors, the
    runner's padding and a reason after the name are allowed; a line that only a
    diagnostic repeats is no row."""
    plain = ANSI.sub("", text)
    listed = rf"(?m)^Finished 1 test in {DURATION}\. The test failed\.\n - {re.escape(name)}(?!\S)"
    return re.findall(r"(?m)^ - (\S+)", plain) == [name] and re.search(listed, plain) is not None


def replayed(text, driver, count):
    """Whether `text` holds the one success record of a Raven replay of `count`
    traces by `driver`, without a leak or bad free, and no failure report or
    second record beside it. The exit status is judged apart."""
    plain = ANSI.sub("", text)
    record = f"Replayed {count} traces ({driver}) leaks=0 bad_frees=0"
    return (len(REPLAYED.findall(plain)) == 1 and plain.split("\n").count(record) == 1
            and DIVERGED.search(plain) is None and "memory error" not in plain)


def diverged(text, runner, path, step, action, kind, fields=()):
    """Whether `text` holds exactly one Raven failure report and it is the
    intended one: the whole path of the replayed trace, the row, the action and
    the kind, and in that report's own block every (name, expected, actual) of
    `fields`. The block is the optional source and action lines, the detail, the
    field lines and the replay line of `runner` and `path`. A success record, a
    memory report or a second header refuses it. The exit status is judged
    apart."""
    plain = ANSI.sub("", text)
    # The caller's own path and runner may hold these words and are not a record;
    # only those two exact texts are masked, the longer one first.
    masked = plain
    for own in sorted((str(path), str(runner)), key=len, reverse=True):
        if own:
            masked = masked.replace(own, "\0")
    if REPLAYED.search(masked) or "memory error" in masked:
        return False
    heads = list(DIVERGED.finditer(plain))
    if len(heads) != 1 or heads[0].groups() != (str(path), str(step), action, kind):
        return False
    lines = plain[heads[0].end():].split("\n")[1:]
    at = 0
    for optional in ("  trace: ", "  action: "):
        if at < len(lines) and lines[at].startswith(optional):
            at += 1
    if at >= len(lines) or not lines[at].startswith("  detail: "):
        return False
    at += 1
    diffs = []
    while at < len(lines) and lines[at].startswith("  field "):
        diffs.append(lines[at])
        at += 1
    if at >= len(lines) or lines[at] != f"  replay: {runner} {path}":
        return False
    return all(f"  field {name}: expected {expected} actual {actual}" in diffs
               for name, expected, actual in fields)


def scripted_report(runner, path, step, action, kind, fields=()):
    """A failure report as the driver prints it, for the controls of a gate."""
    return "".join(f"{line}\n" for line in (
        f"{path} step {step} action {action} kind {kind}",
        f"  trace: source=model.qnt state_index={step}",
        f"  action: Action{{kind = \"{action}\"}}",
        "  detail: implementation state differs from the model",
        *(f"  field {name}: expected {expected} actual {actual}" for name, expected, actual in fields),
        f"  replay: {runner} {path}"))


def launch_controls(require, launches, build):
    """`launches` (workflow_process.test_launches) accepts `build` with its one
    matching run and refuses each single fault beside it, with that fault's own
    reason, so a reader that ignores a fault cannot be masked by another one."""
    binary = next(part.removeprefix("-out:") for part in build if part.startswith("-out:"))
    run = [binary, "-tests:x.clean"]
    mode = "".join(part for part in build if part.startswith("-o:") or part == "-debug")
    require(launches([build, run]) == {(build[2], mode): [("x.clean",)]}, "the clean launch was refused")
    for what, commands, reason in (
            ("an embedded name", [[*build, "-define:ODIN_TEST_NAMES=x.y"], run],
             "a test name was given to the compiler"),
            ("a second identical build", [build, list(build), run], "the same build twice"),
            ("a binary never run", [build], "built and never run")):
        try:
            launches(commands)
        except ValueError as error:
            require(str(error).startswith(reason), f"{what} was refused as {error}")
            continue
        require(False, f"launches accepted {what}")


def declared_tests(paths):
    """The names of the tests that the Odin files declare, with multiplicity, or
    None when some `@` does not begin a line of one of two exact layouts, so no
    test can be declared out of this list."""
    declared = []
    for path in paths:
        text = Path(path).read_text()
        tests = re.findall(r"^@\(test\)\n(\w+) ::", text, re.M)
        private = re.findall(r'^@\(private = "file"\)$', text, re.M)
        if text.count("@") != len(tests) + len(private):
            return None
        declared += tests
    return declared


def unit_controls(require, unit, scripted, expected, launches, labels):
    """Controls of one driver's unit stage on a runner that compiles nothing.
    `unit(run)` is the stage, `scripted(**faults)` a new runner, `expected` what
    the stage must build and select as `launches` (workflow_process.test_launches)
    reads it, and `labels` the names of its test runs."""
    good = scripted()
    unit(good)
    found = good.test_commands()
    require(launches(found) == expected, f"test launches {found}")
    launch_controls(require, launches, next(command for command in found if command[:2] == ["odin", "build"]))
    selections = [command for command in found if any(part.startswith("-tests:") for part in command)]
    if selections:
        short = [[part.rsplit(",", 1)[0] if part.startswith("-tests:") else part for part in command]
                 for command in found]
        require(launches(short) != expected, "a dropped test name was not noticed")

    def refused(run, what):
        try:
            unit(run)
        except SystemExit:
            return
        require(False, f"a unit stage with {what} was accepted")

    refused(scripted(fault="selection"), "an empty selection")
    for label in labels:
        refused(scripted(fault=f"build-{label}"), f"a failed build of {label}")
        for count in (4, 9):
            line = f"Finished {count} tests in 1ms. All tests were successful.\n"
            refused(scripted(says={label: line}), f"a second count of {count} on {label}")
        for what, change in (("a cut record", lambda text: text.split(".", 1)[0]),
                             ("a failed process", None)):
            runner = scripted()

            def damaged(name, command, expect=(0,), runner=runner, label=label, change=change):
                text = runner(name, command, expect)
                if name != label:
                    return text
                if change is None:
                    require(1 in expect, f"{name} exit 1")
                    return text
                return change(text)

            refused(damaged, f"{what} of {label}")
        # After a genuine success, a later count contradicts it: the counts of
        # the other suites in both orders, and a second count cut at the end.
        for what, suffix in (
                ("a count of 5 appended", "\nFinished 5 tests in 1ms. All tests were successful.\n"),
                ("a count of 7 appended", "\nFinished 7 tests in 1ms. All tests were successful.\n"),
                ("a cut count appended", "\nFinished 9 tests")):
            runner, genuine = scripted(), []

            def appended(name, command, expect=(0,), runner=runner, label=label, suffix=suffix, genuine=genuine):
                text = runner(name, command, expect)
                if name != label:
                    return text
                genuine.append(text)
                return text + suffix

            refused(appended, f"{what} to {label}")
            ran = COUNTED.search(genuine[0]) if len(genuine) == 1 else None
            require(ran is not None and one_summary(genuine[0], int(ran[0].split()[1])),
                    f"{what} did not follow a genuine success of {label}")


class Verdicts:
    """A scripted runner (workflow_process.ScriptedTests) whose successful test
    output ends at the duration, completed with the verdict that the real runner
    appends. A test binary is a command that selects tests at run time or whose
    basename the script counts; every other output is the runner's own."""

    def __init__(self, scripted):
        self.scripted = scripted

    def __getattr__(self, name):
        return getattr(self.scripted, name)

    def __call__(self, label, command, expect=(0,)):
        text = self.scripted(label, command, expect)
        parts = [str(part) for part in command]
        if parts[0] == "odin" or not (Path(parts[0]).name in self.scripted.counts
                                      or any(part.startswith("-tests:") for part in parts[1:])):
            return text
        ran = re.search(rf"Finished ([0-9]+) tests? in {DURATION}\.\Z", text)
        if ran is None:
            return text
        return text + (" The test was successful." if ran[1] == "1" else " All tests were successful.")


def route_label(routes, path):
    """The label of the first of `routes`, (pattern, template) pairs, that the
    whole path matches. A template of None keeps the path. Any other path is
    refused before it is sent, without repeating it."""
    for pattern, template in routes:
        match = re.fullmatch(pattern, path)
        if match:
            return path if template is None else match.expand(template)
    raise AssertionError("unknown editor operation")


def refused(reply, code):
    """Exactly the one error object of `code`."""
    _check(reply == {"error": code}, f"not the {code} refusal")


def is_token(value):
    """One draft, launch, session or execution token."""
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) is not None


def is_revision(value):
    """One SHA-256 revision or asset revision."""
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def copied(reply, source, base):
    """The reply to a successful copy of `source` from its saved revision `base`."""
    _check(isinstance(reply, dict) and reply.get("sourceId") == source and reply.get("baseRevision") == base,
           "copy binding")
    _check(is_revision(reply.get("revision")), "copy revision")
    return reply


def admitted(launch, source, revision):
    """The accepted reply to a launch of `source` at copy `revision`, whose
    workflow has the name of its source."""
    _check(isinstance(launch, dict) and launch.get("state") == "accepted", "launch not accepted")
    _check(is_token(launch.get("launchId")) and is_token(launch.get("sessionId"))
           and launch["launchId"] != launch["sessionId"], "launch tokens")
    _check(launch.get("sourceId") == source and launch.get("workflowId") == source
           and launch.get("revision") == revision, "launch binding")
    return launch


def bound(reply, launch, what):
    """A status or run read of the admitted `launch`."""
    _check(isinstance(reply, dict) and all(reply.get(key) == launch[key] for key in BINDING), what)
    return reply
