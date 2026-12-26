"""Controls of the draft journey's own judgments, run by journey.py before any
host. Children, connections and agents are scripted; no process or connection
is made. Importing this module starts nothing.
"""
import json
import signal
from types import SimpleNamespace

import owner
import scripted
from harness_controls import Response, ended, raised
from workflow_process import PROCESS_LIMIT

QUIET = SimpleNamespace(records=lambda: [])
NOWHERE = SimpleNamespace(binary="noko", env={}, root=".", agent=QUIET)
REPEATED = "configuration reply repeats a field"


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

    server = server_answering(200, scripted.CLEAN_DOCUMENT)
    for read in (lambda: server.post("path", {}), lambda: server.get("path"), lambda: server.settled("draft")):
        check(read() == scripted.CLEAN_VALUE, "control: a clean document")
    for body in scripted.REPEATED_FIELDS:
        server = server_answering(200, body)
        for read in (lambda: server.post("path", {}), lambda: server.get("path"),
                     lambda: server.settled("draft")):
            check(repeated(raised(read)), "control: a repeated field")

    refusal = b'{"error":"invalid_request"}'
    journey.refused_name(server_answering(400, refusal), "_name")
    check(repeated(raised(lambda: journey.refused_name(
        server_answering(400, b'{"error":"conflict",' + refusal[1:]), "_name"))), "control: a contradictory refusal")

    fixture = SimpleNamespace(agent=Turns())
    check(journey.stalled(fixture, server_answering(202, b'{"draftId":"d"}'), "source") == ("d", 1, 2),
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

    accepted = (202, b'{"draftId":"d"}')
    _, error, calls, queue = turn((503, b'{"error":"conflict","error":"unavailable"}'), accepted)
    check(isinstance(error, AssertionError) and str(error) == REPEATED and calls == 1 and queue == [accepted],
          "control: a contradictory refusal of an admission")
    got, error, calls, _ = turn((503, b'{"error":"unavailable"}'), accepted)
    check(error is None and got == ("d", 1, 2) and calls == 2, "control: a turn admitted at the second attempt")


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

    members = ("draftId", "sourceId", "state", "revision", "document", "issue", "reason", "editable")
    value = {**dict.fromkeys(members, scripted.SENTINEL), "draftId": "0" * 32}
    check(scripted.silent(raised(lambda: journey.success(value, "source", "ready")), "source is ready"),
          "control: another draft state")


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
    budgets(journey)
