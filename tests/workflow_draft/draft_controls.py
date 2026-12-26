"""Controls of the draft journey's own judgments, run by journey.py before any
host. Children, connections and agents are scripted; no process or connection
is made. Importing this module starts nothing.
"""
import json
from pathlib import Path
import signal
from types import SimpleNamespace

import owner
import scripted
from harness_controls import Response, ended, raised
from workflow_process import PROCESS_LIMIT

QUIET = SimpleNamespace(records=lambda: [])
NOWHERE = SimpleNamespace(binary="noko", env={}, root=".", agent=QUIET)
REPEATED = "configuration reply repeats a field"
# Scripted draft ids and the values of one scripted launch.
DRAFT, OTHER_DRAFT = "0" * 32, "b" * 32
ADMITTED = b'{"draftId":"%s"}' % DRAFT.encode()
REVISION, FOREIGN = "a" * 64, "c" * 64
LAUNCH, SESSION = "1" * 32, "2" * 32


class Connection:
    """One scripted HTTP connection that answers with `response`."""

    def __init__(self, response):
        self.response, self.closes = response, 0

    def request(self, _method, _path, body=None, headers=None):
        pass

    def getresponse(self):
        return self.response

    def close(self):
        self.closes += 1


class Chunked(Response):
    def getheader(self, name):
        return "chunked" if name == "Transfer-Encoding" else super().getheader(name)


def scripted_server(journey, response=None):
    server = journey.Server.__new__(journey.Server)
    server.port, server.token, server.fixture = 4100, "token", NOWHERE
    connection = Connection(response)
    server.connection = lambda *_address, **_options: connection
    return server, connection


def started(journey, chunks, bootstrap=b'{"csrfToken":"token"}', status=200):
    """The real constructor over a scripted child, line and bootstrap reply."""
    child, limits, connections, made = scripted.Waited(), [], [], []

    def connect(host, port, timeout):
        connections.append((host, port, timeout))
        return Connection(Response(status, bootstrap))

    class Scripted(journey.Server):
        popen = staticmethod(lambda *_args, **_options: child)
        announce = staticmethod(scripted.announcer(chunks, limits))

    Scripted.connection = staticmethod(connect)
    error = raised(lambda: made.append(Scripted(NOWHERE, [])))
    return SimpleNamespace(child=child, limits=limits, connections=connections, error=error,
                           server=made[0] if made else None)


def announcements(journey):
    check = journey.check
    clean = started(journey, scripted.SPLIT_LINE)
    check(clean.error is None and clean.connections == [("127.0.0.1", 4100, journey.LIMIT)]
          and clean.server.token == "token", "control: a split announcement", clean.error)
    check(clean.limits == [PROCESS_LIMIT] and scripted.budgeted(clean.limits[0]), "control: the readiness budget")
    check(not scripted.budgeted(1799) and not scripted.budgeted(None), "control: a short budget was accepted")
    clean.server.stop()
    check(clean.child.signals == [signal.SIGINT] and all(map(scripted.budgeted, clean.child.limits)),
          "control: the shutdown budget", clean.child.limits)
    clean.server.owned.release()
    ended(check, clean.child, "a stopped draft host")

    abandoned = started(journey, scripted.SPLIT_LINE)
    left = []
    abandoned.server.shut_down(left)
    check(left == [] and abandoned.child.limits == [PROCESS_LIMIT] and abandoned.child.signals == [signal.SIGINT],
          "control: the budget of a shutdown after a failure", (left, abandoned.child.limits))
    abandoned.server.owned.release()

    for what, chunks in scripted.REFUSED_LINES.items():
        refused = started(journey, chunks)
        check(isinstance(refused.error, AssertionError) and refused.connections == [], f"control: {what}")
        check(refused.child.signals == ["kill"] and len(refused.child.limits) == 1, f"control: {what}, cleanup")
        ended(check, refused.child, what)
    contradicted = started(journey, scripted.SPLIT_LINE, b'{"csrfToken":"first","csrfToken":"second"}')
    check(isinstance(contradicted.error, AssertionError) and contradicted.child.signals == ["kill"],
          "control: a contradictory bootstrap")
    ended(check, contradicted.child, "a contradictory bootstrap")
    failed = started(journey, scripted.SPLIT_LINE, scripted.SENTINEL.encode(), 500)
    check(scripted.silent(failed.error, "bootstrap: status 500, wanted 200") and failed.child.signals == ["kill"],
          "control: a refused bootstrap")
    ended(check, failed.child, "a refused bootstrap")


def bounded_replies(journey):
    check = journey.check
    cap = 2 * 1024 * 1024

    def answer(response):
        server, connection = scripted_server(journey, response)
        got = []
        error = raised(lambda: got.append(server.raw("GET", "/path", {})))
        check(connection.closes == 1 and response.closes == 1, "control: a reply was left open")
        check(all(0 < size <= cap + 1 for size in response.asked) and response.taken <= cap + 1,
              "control: an unbounded read", response.asked)
        return (got[0] if got else None), error

    got, error = answer(Response(200, b"a" * cap, step=65536))
    check(error is None and got[0] == 200 and len(got[1]) == cap, "control: the largest reply", error)
    for what, response, unread in (
            ("one byte over the cap", Response(200, b"a" * (cap + 1)), True),
            ("no length", Response(200, b"{}", declared=False), True),
            ("two lengths", Response(200, b"{}", declared="2, 2"), True),
            ("a transfer encoding", Chunked(200, b"{}"), True),
            ("a truncated body", Response(200, b"{}", declared="3"), False),
            ("more than declared", Response(200, b"{}", declared="1"), False)):
        _, error = answer(response)
        check(isinstance(error, AssertionError), f"control: a reply with {what} was accepted")
        check(not unread or response.asked == [], f"control: a reply with {what} was read")
    check(raised(lambda: owner.read_reply(Response(200, b"a" * 65536))) is None
          and isinstance(raised(lambda: owner.read_reply(Response(200, b"a" * 65537))), AssertionError),
          "control: the configuration default")


class Turns:
    """An agent whose one turn and child appear after the first read."""

    def __init__(self):
        self.reads = 0

    def say(self, *_args):
        pass

    def launches(self):
        return [{"pid": 1}] if self.reads else []

    def records(self):
        self.reads += 1
        return [{"child": 2}] if self.reads > 1 else []


def contradictions(journey):
    check = journey.check

    def server_answering(status, body):
        server, _ = scripted_server(journey)
        server.raw = lambda *_args, **_options: (status, body)
        return server

    def repeated(error):
        return isinstance(error, AssertionError) and str(error) == REPEATED

    path = "workflow-editor/definition"
    server = server_answering(200, scripted.CLEAN_DOCUMENT)
    for read in (lambda: server.post(path, {}), lambda: server.get(path)):
        check(read() == scripted.CLEAN_VALUE, "control: a clean document")
    own = {**scripted.CLEAN_VALUE, "draftId": DRAFT}
    check(server_answering(200, json.dumps(own).encode()).settled(DRAFT) == own, "control: a clean draft")
    for body in scripted.REPEATED_FIELDS:
        server = server_answering(200, body)
        for read in (lambda: server.post(path, {}), lambda: server.get(path),
                     lambda: server.settled(DRAFT)):
            check(repeated(raised(read)), "control: a repeated field")

    refusal = b'{"error":"invalid_request"}'
    journey.refused_name(server_answering(400, refusal), "_name")
    check(repeated(raised(lambda: journey.refused_name(
        server_answering(400, b'{"error":"conflict",' + refusal[1:]), "_name"))), "control: a contradictory refusal")

    fixture = SimpleNamespace(agent=Turns())
    check(journey.stalled(fixture, server_answering(202, ADMITTED), "source") == (DRAFT, 1, 2),
          "control: an admitted turn")
    fixture = SimpleNamespace(agent=Turns())
    admitted = server_answering(202, b'{"draftId":"first","draftId":"second"}')
    check(repeated(raised(lambda: journey.stalled(fixture, admitted, "source"))), "control: a contradictory admission")


def admissions(journey):
    """Every attempt is decoded, also one that is tried again."""
    check = journey.check

    def turn(*answers):
        server, _ = scripted_server(journey)
        queue, calls = list(answers), []

        def raw(*args, **_options):
            calls.append(args[:2])
            return queue.pop(0)

        server.raw = raw
        got = []
        error = raised(lambda: got.append(journey.stalled(SimpleNamespace(agent=Turns()), server, "source")))
        return (got[0] if got else None), error, len(calls), queue

    accepted = (202, ADMITTED)
    _, error, calls, queue = turn((503, b'{"error":"conflict","error":"unavailable"}'), accepted)
    check(isinstance(error, AssertionError) and str(error) == REPEATED and calls == 1 and queue == [accepted],
          "control: a contradictory refusal of an admission")
    got, error, calls, _ = turn((503, b'{"error":"unavailable"}'), accepted)
    check(error is None and got == (DRAFT, 1, 2) and calls == 2, "control: a turn admitted at the second attempt")
    for body in (b'{"error":"agent_unavailable"}', b'{"error":"publication_uncertain"}',
                 b'{"error":"unavailable","x":1}'):
        _, error, calls, queue = turn((503, body), accepted)
        check(scripted.silent(error, "start of a stalled turn: another refusal") and calls == 1
              and queue == [accepted], "control: another 503 is not tried again", error)


def queued(journey, answers):
    """A server whose next requests get `answers`, (status, body) in order."""
    server, _ = scripted_server(journey)
    queue = list(answers)
    server.raw = lambda *_args, **_options: queue.pop(0)
    return server, queue


def draft_bindings(journey):
    """Start, a running and a settled poll, edit, save and discard of one draft,
    with one id changed at a time."""
    check = journey.check
    states = ((202, "running"), (200, "running"), (200, "ready"), (200, "ready"), (200, "saved"),
              (200, "discarded"))

    def walked(ids):
        answers = [(status, json.dumps({"draftId": ident, "state": state}).encode())
                   for (status, state), ident in zip(states, ids)]
        server, queue = queued(journey, answers)

        def walk():
            ident = server.start("source")["draftId"]
            server.settled(ident)
            for verb in ("edit", "save", "discard"):
                server.act(ident, verb, {})

        error = raised(walk)
        return error, len(answers) - len(queue)

    error, calls = walked([DRAFT] * len(states))
    check(error is None and calls == len(states), "control: a stable draft", error)
    for at in range(len(states)):
        ids = [DRAFT] * len(states)
        ids[at] = OTHER_DRAFT
        error, calls = walked(ids)
        # A foreign admission is found by the first poll.
        check(scripted.silent(error, "another draft id") and calls == max(at + 1, 2),
              f"control: another draft id at step {at}", (error, calls))
    for bad in ("A" * 32, "b" * 31, "x/" + scripted.SENTINEL, 7, None):
        error, calls = walked([bad] + [DRAFT] * (len(states) - 1))
        check(scripted.silent(error, "draft id") and calls == 1, "control: a malformed admission", (error, calls))
        server, queue = queued(journey, [(202, json.dumps({"draftId": bad}).encode())])
        error = raised(lambda: journey.stalled(SimpleNamespace(agent=Turns()), server, "source"))
        check(scripted.silent(error, "draft id") and queue == [], "control: a malformed stalled admission", error)


def launch_bindings(journey):
    check = journey.check
    admitted = {"launchId": LAUNCH, "sessionId": SESSION, "sourceId": "report", "workflowId": "report",
                "revision": REVISION, "state": "accepted"}

    def followed(launch, poll):
        server, queue = queued(journey, [(202, json.dumps(launch).encode()), (200, json.dumps(poll).encode())])
        got = []
        error = raised(lambda: got.append(journey.launched(server, "report", REVISION)))
        return (got[0] if got else None), error, len(queue)

    done = {**admitted, "state": "succeeded"}
    got, error, left = followed(admitted, done)
    check(error is None and got == "succeeded" and left == 0, "control: a bound launch", error)
    got, error, left = followed({**admitted, "revision": FOREIGN}, {**done, "revision": FOREIGN})
    check(scripted.silent(error, "launch binding") and left == 1, "control: a foreign revision", error)
    for key, value in (("launchId", "3" * 32), ("sessionId", "3" * 32), ("sourceId", "other"),
                       ("workflowId", "other"), ("revision", FOREIGN)):
        _, error, _ = followed(admitted, {**done, key: value})
        check(scripted.silent(error, "stable launch binding"), f"control: another {key} on a poll", error)


def refusal_bodies(journey):
    """The header refusals, with one reply wrong at a time."""
    check = journey.check
    wanted = ((409, "conflict"), (403, "invalid_origin"), (403, "invalid_csrf"))
    real = [(status, json.dumps({"error": code}).encode()) for status, code in wanted]
    server, queue = queued(journey, real)
    journey.header_refusals(server, {})
    check(queue == [], "control: the header refusals")
    for at, (status, code) in enumerate(wanted):
        other = "invalid_csrf" if code == "invalid_origin" else "invalid_origin"
        repeated = b'{"error":"%s","error":"%s"}' % (code.encode(), code.encode())
        for body, message in ((json.dumps({"error": other}).encode(), f"not the {code} refusal"),
                              (json.dumps({"error": code, "x": 1}).encode(), f"not the {code} refusal"),
                              (repeated, REPEATED),
                              (repeated.replace(b'","error', b'","\\u0065rror'), REPEATED)):
            answers = list(real)
            answers[at] = (status, body)
            server, queue = queued(journey, answers)
            error = raised(lambda: journey.header_refusals(server, {}))
            check(scripted.silent(error, message) and len(queue) == len(wanted) - 1 - at,
                  f"control: a wrong {code} refusal", error)


def cleanup_lines(journey):
    check = journey.check
    line = f"noko serve: error: draft folder {DRAFT} under ~/.noko/nokoapp/drafts could not be removed\n"
    check(raised(lambda: journey.cleanup_line(line.encode(), DRAFT)) is None, "control: the cleanup line")
    for what, said in (("nothing", ""), ("the id alone", DRAFT), ("another id", line.replace(DRAFT, OTHER_DRAFT)),
                       ("an extra line", line + "warning\n"), ("a line before", "warning\n" + line),
                       ("a duplicate", line * 2), ("no line feed", line[:-1]),
                       ("a private suffix", line[:-1] + " /private/" + scripted.SENTINEL + "\n")):
        error = raised(lambda: journey.cleanup_line(said.encode(), DRAFT))
        check(scripted.silent(error, "the cleanup line"), f"control: {what} as the cleanup line", error)


def diagnostics(journey):
    check = journey.check
    body = json.dumps({"error": scripted.SENTINEL}).encode()

    def answering(status, reply=body):
        server, _ = scripted_server(journey)
        server.raw = lambda *_args, **_options: (status, reply)
        return server

    draft = f"workflow-editor/drafts/{scripted.SENTINEL}"
    label = "workflow-editor/drafts/{draft}"
    for read, message in (
            (lambda: answering(500).get(draft), f"GET {label}: status 500, wanted 200"),
            (lambda: answering(500).post(f"{draft}/save", {}), f"POST {label}/save: status 500, wanted 200"),
            (lambda: answering(500).settled(scripted.SENTINEL), f"GET {label}: status 500, wanted 200"),
            (lambda: answering(500).get(f"workflow-editor/launches/{scripted.SENTINEL}"),
             "GET workflow-editor/launches/{launch}: status 500, wanted 200"),
            (lambda: journey.refused_name(answering(500), "_name"), "refused name _name: status 500, wanted 400"),
            (lambda: journey.refused_name(answering(400), "_name"), "refused name _name: another refusal"),
            (lambda: journey.stalled(SimpleNamespace(agent=Turns()), answering(500), "source"),
             "start of a stalled turn: status 500")):
        check(scripted.silent(raised(read), message), f"control: {message}")

    for path, shown in (("workflow-editor/drafts", "workflow-editor/drafts"),
                        (f"{draft}/discard", f"{label}/discard"),
                        ("workflows/sources/report/editable-copy", "workflows/sources/report/editable-copy")):
        check(scripted.silent(raised(lambda: answering(500).post(path, {})), f"POST {shown}: status 500, wanted 200"),
              "control: an ordinary label")
    server, queue = queued(journey, [])
    extra = "x/" + scripted.SENTINEL
    for path in (f"workflow-editor/drafts/{extra}", f"workflow-editor/drafts/{extra}/save",
                 f"workflow-editor/launches/{extra}", f"workflows/sources/{extra}/editable-copy"):
        for read in (lambda: server.get(path), lambda: server.post(path, {})):
            # A request that was sent would fail on the empty queue instead.
            check(scripted.silent(raised(read), "unknown editor operation"), "control: an unknown operation")

    members = ("draftId", "sourceId", "state", "revision", "document", "issue", "reason", "editable")
    value = {**dict.fromkeys(members, scripted.SENTINEL), "draftId": "0" * 32}
    check(scripted.silent(raised(lambda: journey.success(value, "source", "ready")), "source is ready"),
          "control: another draft state")


# SHA-256 of "source", "team", "report" and each document, computed outside the
# journey. The first is EMPTY_REV of suite/suite_test.odin.
EMPTY_REVISION = "527432ce2a272e5261347d9414b242f396164b4a97c031c019e379c9a19979b4"
WIDE_DOCUMENT = '{"note":"Gr\u00fc\u00dfe \u65e5\u672c \U0001f388"}'
WIDE_REVISION = "fe25d45b3f593fc6d5b65f23d2edec82de213ab48d682bc6f1a71facaf18fce7"


def draft_reply(state, document, revision):
    kept = state in ("ready", "rejected", "saved")
    return {"draftId": DRAFT, "sourceId": "report", "state": state, "revision": revision if kept else None,
            "document": document if kept else None, "issue": "no document" if state == "rejected" else None,
            "reason": "timed_out" if state == "failed" else None, "editable": state == "ready"}


def revisions(journey):
    """A kept reply binds its revision to its own document, and an edit and a
    save return the submitted text."""
    check = journey.check
    for state, document, revision in (("rejected", "", EMPTY_REVISION), ("ready", WIDE_DOCUMENT, WIDE_REVISION),
                                      ("saved", WIDE_DOCUMENT, WIDE_REVISION)):
        reply = draft_reply(state, document, revision)
        check(journey.success(reply, "report", state) == reply, "control: a bound revision")
        for what, changed, message in (
                ("changed text", {"document": document + " "}, "document revision"),
                ("a non-string", {"document": 7}, "document text"),
                ("a wrong digest", {"revision": FOREIGN}, "document revision")):
            error = raised(lambda: journey.success({**reply, **changed}, "report", state))
            check(scripted.silent(error, message), f"control: {what}", error)
    for state in ("running", "failed", "discarded"):
        reply = draft_reply(state, None, None)
        check(journey.success(reply, "report", state) == reply, "control: a reply without a document")
        error = raised(lambda: journey.success({**reply, "document": ""}, "report", state))
        check(scripted.silent(error, "kept members"), "control: a document that is not kept", error)

    ready = draft_reply("ready", "", EMPTY_REVISION)
    changed = draft_reply("ready", WIDE_DOCUMENT, WIDE_REVISION)
    saved = draft_reply("saved", WIDE_DOCUMENT, WIDE_REVISION)

    def edited(first, last):
        server, queue = queued(journey, [(200, json.dumps(first).encode()), (409, b'{"error":"conflict"}'),
                                         (200, json.dumps(last).encode())])
        written = SimpleNamespace(read_bytes=lambda: WIDE_DOCUMENT.encode())
        fixture = SimpleNamespace(source=lambda _name: written)
        error = raised(lambda: journey.edit_and_save(fixture, server, ready, WIDE_DOCUMENT))
        return error, len(queue)

    error, left = edited(changed, saved)
    check(error is None and left == 0, "control: an edit and its save", error)
    other = {"document": "", "revision": EMPTY_REVISION}
    for what, first, last, unsent in (("edit", {**changed, **other}, saved, 2),
                                      ("save", changed, {**saved, **other}, 0)):
        error, left = edited(first, last)
        check(scripted.silent(error, "another document") and left == unsent,
              f"control: another document after the {what}", error)


# The revisions of the source "prose" for no document and for its literal
# workflow, computed outside the journey.
PROSE_EMPTY_REVISION = "5cdc3185de537990ef2de3fe8dca6528b50ef0fadcd940937bb2e8e4456318c8"
PROSE_REVISION = "dda80bdc6980fb627fdfff6d6549a9ccc7df8eb68cd7c12db7c5281123637bd2"
PROSE = ('{"format":"noko-local-v1","id":"prose","entryStepId":"s",'
         '"nodes":[{"id":"n","kind":"literal","text":"hi"}],'
         '"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')


def repaired_saves(journey):
    """The save of a repaired draft is judged as every other save is, with the
    file on disk unchanged whatever the reply says."""
    check = journey.check

    def reply(state, document, revision):
        return {**draft_reply(state, document, revision), "sourceId": "prose"}

    bad = {**reply("rejected", "", PROSE_EMPTY_REVISION),
           "issue": "the answer holds no single workflow document"}
    saved = reply("saved", PROSE, PROSE_REVISION)
    written = SimpleNamespace(read_bytes=lambda: PROSE.encode())
    fixture = SimpleNamespace(source=lambda _name: written)

    def repaired(last):
        # The last answer is never asked for.
        server, queue = queued(journey, [(400, b'{"error":"unsupported_workflow"}'),
                                         (200, json.dumps(reply("ready", PROSE, PROSE_REVISION)).encode()),
                                         (200, json.dumps(last).encode()), (200, b"{}")])
        error = raised(lambda: journey.repair_and_save(fixture, server, bad))
        return error, len(queue)

    error, left = repaired(saved)
    check(error is None and left == 1, "control: a repaired draft and its save", error)
    for what, changed, message in (
            ("changed text", {"document": PROSE + " "}, "document revision"),
            ("another document with its digest", {"document": "", "revision": PROSE_EMPTY_REVISION},
             "another document")):
        error, left = repaired({**saved, **changed})
        check(scripted.silent(error, message) and left == 1, f"control: a save with {what}", error)


def usage_lines(journey):
    """Each usage case takes its own line and nothing else."""
    check = journey.check
    f = journey.Fixture.__new__(journey.Fixture)
    f.binary, f.env, f.root = "noko", {}, "."
    f.home, f.projects = Path("/nonexistent/noko-control/home"), Path("/nonexistent/noko-control/projects")
    f.agent = SimpleNamespace(exe="/nonexistent/noko-control/claude")
    lines = [line for _, line in journey.usage_cases(f)]
    check(len(lines) == 9 and len(set(lines)) == 9, "control: nine distinct usage lines")

    def judged(at=None, code=2, stdout=b"", stderr=None):
        calls = []

        def run(_command, **_options):
            here = len(calls)
            calls.append(here)
            if here == at:
                return SimpleNamespace(returncode=code, stdout=stdout,
                                       stderr=lines[here] if stderr is None else stderr)
            return SimpleNamespace(returncode=2, stdout=b"", stderr=lines[here])

        return raised(lambda: journey.usage_errors(f, run)), len(calls)

    error, calls = judged()
    check(error is None and calls == 9, "control: the nine usage lines", error)
    for at, line in enumerate(lines):
        for what, said in (("the next case's line", lines[(at + 1) % 9]), ("nothing", b""),
                           ("generic text", b"noko serve: error: bad option\n"), ("a truncated line", line[:-1]),
                           ("a duplicate", line * 2), ("an extra line", line + b"warning\n")):
            error, calls = judged(at, stderr=said)
            check(scripted.silent(error, f"usage case {at}: another line") and calls == at + 1,
                  f"control: {what} in usage case {at}", error)
    for change in ({"code": 1}, {"code": 0}, {"stdout": b"x"}):
        error, calls = judged(0, **change)
        check(scripted.silent(error, "usage case 0: exit or output") and calls == 1,
              "control: another usage exit or output", error)


def budgets(journey):
    check = journey.check
    seen = []

    def run(command, **options):
        seen.append((command, options["timeout"]))
        return "ended"

    check(journey.refused_start(NOWHERE, ["--profile", "x"], run) == "ended", "control: a usage call")
    check(seen == [(["noko", "serve", "--port", "0", "--profile", "x"], PROCESS_LIMIT)]
          and scripted.budgeted(seen[0][1]), "control: the usage budget", seen)
    # The product's own limits are not process budgets and stay as they are.
    check((journey.DISCARD_SECONDS, journey.ABANDON_SECONDS, journey.Server.gone_seconds,
           journey.AGENT_DEADLINE_MS) == (10, 30, 15, "1000"), "control: the product limits")
    for seconds in (journey.DISCARD_SECONDS, journey.ABANDON_SECONDS):
        check(journey.prompt_enough(100.0, seconds, clock=lambda: 100.0 + seconds - 0.5),
              "control: a prompt end was refused")
        check(not journey.prompt_enough(100.0, seconds, clock=lambda: 100.0 + seconds),
              "control: a held up end was accepted")


def check_drafts(journey):
    announcements(journey)
    bounded_replies(journey)
    contradictions(journey)
    admissions(journey)
    diagnostics(journey)
    draft_bindings(journey)
    launch_bindings(journey)
    refusal_bodies(journey)
    cleanup_lines(journey)
    revisions(journey)
    repaired_saves(journey)
    usage_lines(journey)
    budgets(journey)
