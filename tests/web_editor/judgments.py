"""Judgments shared by the editor and the draft journey: fixed labels of known
routes, exact error objects, the binding of one copy and of one launch. The
test drivers of several gates share the count of one test run. No failure
quotes a reply value. Importing this module starts nothing.
"""
import re

ANSI = re.compile(r"\x1b\[[0-9;]*m")
# The duration that the summary of Odin's test runner (core:testing) prints: one
# or more number and unit pairs.
DURATION = r"(?:[0-9]+(?:\.[0-9]+)?(?:ns|\u00b5s|ms|s|m|h))+"
# Any mention of a count, also inside another line or cut short.
COUNTED = re.compile(r"Finished [0-9]+ test")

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


class Verdicts:
    """A scripted runner (workflow_process.ScriptedTests) whose successful test
    output ends at the duration, completed with the verdict that the real runner
    appends. Only that output of a passed test binary changes; builds, faults,
    other programs, failures and the command history are the runner's own."""

    def __init__(self, scripted):
        self.scripted = scripted

    def __getattr__(self, name):
        return getattr(self.scripted, name)

    def __call__(self, label, command, expect=(0,)):
        text = self.scripted(label, command, expect)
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
