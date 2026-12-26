"""Controls of the editor journey's own judgments, run by cli.py before any
host. Children and peers are scripted; no process or connection is made.
Importing this module starts nothing.
"""
import itertools
import json
import signal
from types import SimpleNamespace

import scripted
from harness_controls import ended, raised
from workflow_process import PROCESS_LIMIT

NOWHERE = SimpleNamespace(binary="noko", env={}, root=".")


def reply(body, fields=None, line="HTTP/1.1 200 OK"):
    fields = [f"Content-Length: {len(body)}"] if fields is None else fields
    return "\r\n".join([line, *fields, "", ""]).encode() + body


def scripted_server(cli, sock):
    server = cli.Server.__new__(cli.Server)
    server.port, server.token = 4100, "token"
    server.connect = lambda *_address, **_options: sock
    return server


def started(cli, chunks, bootstrap=b'{"csrfToken":"token"}', line="HTTP/1.1 200 OK"):
    """The real constructor over a scripted child, line and bootstrap reply."""
    child, limits, connections, made = scripted.Waited(), [], [], []
    sock = scripted.Socket(chunks=[reply(bootstrap, line=line)])

    def connect(address, timeout):
        connections.append(address)
        return sock

    class Scripted(cli.Server):
        popen = staticmethod(lambda *_args, **_options: child)
        announce = staticmethod(scripted.announcer(chunks, limits))

    Scripted.connect = staticmethod(connect)
    error = raised(lambda: made.append(Scripted(NOWHERE)))
    return SimpleNamespace(child=child, limits=limits, connections=connections, error=error,
                           server=made[0] if made else None)


def announcements(cli):
    check = cli.check
    clean = started(cli, scripted.SPLIT_LINE)
    check(clean.error is None and clean.connections == [("127.0.0.1", 4100)] and clean.server.token == "token",
          "control: a split announcement")
    check(clean.limits == [PROCESS_LIMIT] and scripted.budgeted(clean.limits[0]), "control: the readiness budget")
    check(not scripted.budgeted(1799) and not scripted.budgeted(None), "control: a short budget was accepted")
    clean.server.stop()
    check(clean.child.signals == [signal.SIGINT] and all(map(scripted.budgeted, clean.child.limits)),
          "control: the shutdown budget")
    clean.server.__exit__(None, None, None)
    ended(check, clean.child, "a stopped editor host")
    check(clean.server.owned.records == [0], "control: not one terminal record")

    for what, chunks in scripted.REFUSED_LINES.items():
        refused = started(cli, chunks)
        check(isinstance(refused.error, AssertionError) and refused.connections == [], f"control: {what}")
        check(refused.child.signals == ["kill"] and len(refused.child.limits) == 1, f"control: {what}, cleanup")
        ended(check, refused.child, what)
    contradicted = started(cli, scripted.SPLIT_LINE, b'{"csrfToken":"first","csrfToken":"second"}')
    check(isinstance(contradicted.error, AssertionError) and contradicted.child.signals == ["kill"],
          "control: a contradictory bootstrap")
    ended(check, contradicted.child, "a contradictory bootstrap")
    failed = started(cli, scripted.SPLIT_LINE, scripted.SENTINEL.encode(), "HTTP/1.1 500 Internal Server Error")
    check(scripted.silent(failed.error, "bootstrap status") and failed.child.signals == ["kill"],
          "control: a refused bootstrap")
    ended(check, failed.child, "a refused bootstrap")


def http_replies(cli):
    check = cli.check

    def answer(chunks=(), chunk=None, finish=False, head_only=False, clock=None):
        sock = scripted.Socket(chunk=chunk, chunks=chunks)
        server = scripted_server(cli, sock)
        if clock is not None:
            server.clock = clock
        got = []
        error = raised(lambda: got.append(server.exchange(b"request", finish, head_only)))
        check(sock.closes == 1 and sock.half_closed == finish and sock.sent == b"request",
              "control: an editor socket")
        check(all(0 < size <= 65536 for size in sock.asked), "control: an unbounded read")
        return (got[0] if got else None), error, sock

    got, error, _ = answer([b"HTTP/1.1 200 OK\r\nContent-Le", b"ngth: 2\r\n\r\n{", b"}"], finish=True)
    check(error is None and got == (200, ["Content-Length: 2"], b"{}"), "control: a fragmented reply")

    cap = 2 * 1024 * 1024
    whole = reply(b"a" * cap)
    got, error, _ = answer([whole[at:at + 65536] for at in range(0, len(whole), 65536)])
    check(error is None and got[0] == 200 and len(got[2]) == cap, "control: the largest body")
    over = reply(b"a" * (cap + 1))
    _, error, _ = answer([over[at:at + 65536] for at in range(0, len(over), 65536)])
    check(isinstance(error, AssertionError) and str(error) == "complete body", "control: one byte over the body cap")
    _, error, sock = answer(chunk=b"a" * 65536)
    check(isinstance(error, AssertionError) and str(error) == "reply too long"
          and sock.given == cli.REPLY_LIMIT + 1, "control: an endless reply")
    ticks = itertools.count(0, 50)
    _, error, sock = answer(chunk=b"a", clock=lambda: next(ticks))
    check(isinstance(error, AssertionError) and str(error) == "reply deadline" and sock.given == 2,
          "control: a trickling reply")

    got, error, _ = answer([reply(b"", ["Content-Length: 22"])], head_only=True)
    check(error is None and got[2] == b"", "control: a HEAD reply")
    for what, data in (("a body", reply(b"{}")), ("no length", reply(b"", []))):
        _, error, _ = answer([data], head_only=True)
        check(isinstance(error, AssertionError), f"control: a HEAD reply with {what}")

    for data, message in (
            (reply(b"{}", line="BROKEN +200"), "status line"),
            (b"HTTP/1.1 200 ", "incomplete response"),
            (reply(b"{}", ["Content-Length: 2", "Content-Length: 2"]), "one declared length"),
            (reply(b"{}", ["Content-Length: 2", "content-length: 3"]), "one declared length"),
            (reply(b"{}", []), "one declared length"),
            (reply(b"{}", ["Content-Length: 2", "Transfer-Encoding: chunked"]), "transfer encoding"),
            (reply(b"{}", ["Content-Length: 2", "junk"]), "header line"),
            (reply(b"{}", ["Content-Length: 5"]), "complete body")):
        _, error, _ = answer([data])
        check(isinstance(error, AssertionError) and str(error) == message, f"control: {message} was accepted")

    # A header of `size` bytes, its status line and separator included.
    def padded(size):
        pad = size - len("\r\n".join(["HTTP/1.1 200 OK", "X-Pad: ", "Content-Length: 2", "", ""]))
        data = reply(b"{}", ["X-Pad: " + "a" * pad, "Content-Length: 2"])
        check(len(data) == size + 2, "control: the padded header")
        return [data[:size - 2], data[size - 2:]]

    got, error, _ = answer(padded(64 * 1024))
    check(error is None and got[0] == 200 and got[2] == b"{}", "control: the largest header")
    _, error, _ = answer(padded(64 * 1024 + 1))
    check(isinstance(error, AssertionError) and str(error) == "header too long", "control: one byte over the header cap")

    saved = {"workflowId": "demo", "revision": "a" * 64, "entryStepId": "choose",
             "steps": [{"stepId": "choose", "nodeId": "pick", "kind": "literal"}],
             "edges": [], "nodes": [{"nodeId": "pick", "kind": "literal", "editable": False}]}

    def split(sent):
        data = reply(json.dumps(sent).encode())
        sock = scripted.Socket(chunks=[data[:10], data[10:30], data[30:]])
        error = raised(lambda: scripted_server(cli, sock).split_definition(b"head", b"0123456789", saved))
        check(sock.sent == b"head0123456789" and sock.closes == 1, "control: a split request")
        return error

    check(split(saved) is None, "control: the saved definition")
    for what, sent in (("its id alone", {"workflowId": "demo"}),
                       ("another workflow", {**saved, "workflowId": "other"}),
                       ("another revision", {**saved, "revision": scripted.SENTINEL}),
                       ("another graph", {**saved, "edges": [{"fromStepId": scripted.SENTINEL}]})):
        check(scripted.silent(split(sent), "split body: another reply"), f"control: {what}")


def contradictions(cli):
    check = cli.check
    server = scripted_server(cli, None)
    body = scripted.CLEAN_DOCUMENT
    server.raw = lambda *_args, **_options: (200, [], body)
    path = "workflow-editor/definition"
    for read in (lambda: server.post(path, {}), lambda: server.get(path)):
        check(read() == scripted.CLEAN_VALUE, "control: a clean document")
    for body in scripted.REPEATED_FIELDS:
        for read in (lambda: server.post(path, {}), lambda: server.get(path)):
            error = raised(read)
            check(isinstance(error, AssertionError) and str(error) == "configuration reply repeats a field",
                  "control: a repeated field")


def diagnostics(cli):
    check = cli.check
    server = scripted_server(cli, None)
    body = json.dumps({"error": scripted.SENTINEL}).encode()
    server.raw = lambda *_args, **_options: (400, [], body)
    path = f"workflow-editor/runs/{scripted.SENTINEL}/steps/{scripted.SENTINEL}"
    label = "workflow-editor/runs/{id}/steps/{execution}"
    check(scripted.silent(raised(lambda: server.get(path)), f"GET {label}: status 400, wanted 200"),
          "control: a failed read")
    check(scripted.silent(raised(lambda: server.post(path, {})), f"POST {label}: status 400, wanted 200"),
          "control: a failed write")
    for path, label in (("workflow-editor/launches/" + scripted.SENTINEL, "workflow-editor/launches/{id}"),
                        ("workflow-editor/runs/" + scripted.SENTINEL, "workflow-editor/runs/{id}"),
                        ("workflow-editor/launches", "workflow-editor/launches"),
                        ("workflows/sources/demo/editable-copy", "workflows/sources/demo/editable-copy")):
        check(scripted.silent(raised(lambda: server.get(path)), f"GET {label}: status 400, wanted 200"),
              "control: an ordinary label")
    sent = []
    server.raw = lambda *args, **_options: sent.append(args)
    extra = "x/" + scripted.SENTINEL
    for path in (f"workflow-editor/launches/{extra}", f"workflow-editor/runs/{extra}",
                 f"workflow-editor/runs/x/steps/{extra}", f"workflow-editor/runs/{extra}/steps/x",
                 f"workflows/sources/{extra}/editable-copy"):
        for read in (lambda: server.get(path), lambda: server.post(path, {})):
            check(scripted.silent(raised(read), "unknown editor operation") and sent == [],
                  "control: an unknown operation")


# The values of one scripted launch. All tokens differ.
REVISION, FOREIGN = "a" * 64, "b" * 64
LAUNCH, SESSION, FIRST, SECOND, OTHER = ("1" * 32, "2" * 32, "3" * 32, "4" * 32, "9" * 32)


def host_replies():
    """name -> (status, document) of each read of one launch, in the order of
    the journey."""
    def binding(state):
        return {"launchId": LAUNCH, "sessionId": SESSION, "sourceId": "demo", "workflowId": "demo",
                "revision": REVISION, "state": state}

    def execution(ident, step):
        return {"executionId": ident, "stepId": step, "outcome": "succeeded"}

    def step(ident, ordinal, name, node):
        return {"sessionId": SESSION, "executionId": ident, "ordinal": ordinal, "stepId": name, "nodeId": node,
                "outcome": "succeeded"}

    definition = {"workflowId": "demo", "revision": REVISION, "entryStepId": "choose", "steps": [], "edges": [],
                  "nodes": []}
    return {"definition": (200, definition), "launch": (202, binding("accepted")),
            "running": (200, binding("running")), "settled": (200, binding("succeeded")),
            "run": (200, {**binding("succeeded"),
                          "executions": [execution(FIRST, "choose"), execution(SECOND, "two")]}),
            "step1": (200, step(FIRST, 1, "choose", "pick")), "step2": (200, step(SECOND, 2, "two", "other"))}


def launched(cli, replies):
    """A launch, its end and its evidence against `replies`: (error, path)."""
    server = scripted_server(cli, None)
    queue = [(status, json.dumps(value).encode()) for status, value in replies.values()]

    def raw(*_args, **_options):
        status, body = queue.pop(0)
        return status, [], body

    server.raw, got = raw, []

    def run():
        launch = server.launch("demo")
        cli.check(server.finish(launch) == "succeeded", "control: the scripted end")
        got.append(server.evidence(launch)[0])

    error = raised(run)
    return error, got[0] if got else None


def bindings(cli):
    check = cli.check
    error, path = launched(cli, host_replies())
    check(error is None and path == [("choose", "succeeded"), ("two", "succeeded")], "control: a bound launch")

    def refused(what, message, edit):
        replies = host_replies()
        edit({name: value for name, (_, value) in replies.items()})
        error, _ = launched(cli, replies)
        check(scripted.silent(error, message), f"control: {what}")

    def change(name, key, value):
        return lambda found: found[name].__setitem__(key, value)

    def foreign(found):
        for name in ("launch", "running", "settled", "run"):
            found[name]["revision"] = FOREIGN

    refused("a consistent foreign revision", "launch binding", foreign)
    refused("a launch that already runs", "launch not accepted", change("launch", "state", "running"))
    for what, key, value in (("a short launch id", "launchId", LAUNCH[1:]),
                             ("an upper case session id", "sessionId", "A" * 32),
                             ("one token twice", "launchId", SESSION)):
        refused(what, "launch tokens", change("launch", key, value))
    for key, value in (("sourceId", "other"), ("workflowId", "other"), ("revision", FOREIGN)):
        refused(f"another {key} at admission", "launch binding", change("launch", key, value))
    for key, value in (("launchId", OTHER), ("sessionId", OTHER), ("sourceId", "other"),
                       ("workflowId", "other"), ("revision", FOREIGN)):
        # A valid but different token is found by the next read.
        if key.endswith("Id") and value == OTHER:
            refused(f"another admitted {key}", "stable launch binding", change("launch", key, value))
        for name in ("running", "settled"):
            refused(f"another {key} while {name}", "stable launch binding", change(name, key, value))
        refused(f"another {key} in the run", "run binding", change("run", key, value))

    refused("a foreign execution", "execution join", change("step1", "executionId", OTHER))
    refused("a foreign session", "execution join", change("step1", "sessionId", OTHER))
    for value in (True, 1.0):
        refused(f"the ordinal {value!r}", "execution join", change("step1", "ordinal", value))
    refused("a repeated execution", "execution id",
            lambda found: found["run"]["executions"][1].__setitem__("executionId", FIRST))
    refused("an execution id with a path", "execution id",
            lambda found: found["run"]["executions"][0].__setitem__("executionId", "x/" + scripted.SENTINEL))
    refused("a wrong node", "execution node", change("step2", "nodeId", "keep"))


def leaks(cli):
    """The instruction canary, written plainly or escaped, in a key or a value."""
    check = cli.check
    server = scripted_server(cli, None)
    path = "workflow-editor/definition"
    mark = cli.CANARY
    documents = ({mark: 1}, {"a": [{"b": [f"head {mark} tail"]}]}, {"a": {f"{mark}.": None}}, [[mark]])
    for document in documents:
        plain = json.dumps(document).encode()
        for body in (plain, plain.replace(b"CANARY", b"\\u0043ANARY")):
            server.raw = lambda *_args, **_options: (200, [], body)
            for read in (lambda: server.get(path), lambda: server.post(path, {})):
                check(scripted.silent(raised(read), "instruction text leaked"), "control: a leaked instruction")
    harmless = b'{"a\\u0062":["\\u0043ANARY", "\\n\\""]}'
    server.raw = lambda *_args, **_options: (200, [], harmless)
    check(server.get(path) == {"ab": ["CANARY", '\n"']}, "control: a harmless escape")

    saved = {"workflowId": "demo"}
    body = json.dumps({**saved, "note": mark}).encode().replace(b"CANARY", b"\\u0043ANARY")
    sock = scripted.Socket(chunks=[reply(body)])
    error = raised(lambda: scripted_server(cli, sock).split_definition(b"head", b"0123456789", saved))
    check(scripted.silent(error, "instruction text leaked"), "control: a leaked split definition")


def queued(cli, answers):
    """A server whose next requests get `answers`, (status, body) in order."""
    server = scripted_server(cli, None)
    queue = list(answers)

    def raw(*_args, **_options):
        status, body = queue.pop(0)
        return status, [], body

    server.raw = raw
    return server, queue


def wrong_refusals(code, other):
    """Bodies that are not exactly the refusal `code`, and what each raises."""
    message = f"not the {code} refusal"
    repeated = "configuration reply repeats a field"
    return (("another code", json.dumps({"error": other}).encode(), message),
            ("an added field", json.dumps({"error": code, "x": 1}).encode(), message),
            ("a repeated field", b'{"error":"%s","error":"%s"}' % (code.encode(), code.encode()), repeated),
            ("an escaped repeated field", b'{"error":"%s","\\u0065rror":"%s"}' % (code.encode(), code.encode()),
             repeated))


def write_denials(cli):
    check = cli.check
    denied = (403, b'{"error":"write_denied"}')
    server, queue = queued(cli, [denied] * 3)
    cli.denied_writes(server, REVISION)
    check(queue == [], "control: three denied writes")
    for at in range(3):
        for code in ("invalid_origin", "invalid_csrf"):
            for what, body, message in wrong_refusals("write_denied", code):
                answers = [denied] * 3
                answers[at] = (403, body)
                server, queue = queued(cli, answers)
                error = raised(lambda: cli.denied_writes(server, REVISION))
                check(scripted.silent(error, message) and len(queue) == 2 - at,
                      f"control: a denial with {what}")


def header_replies(cli):
    check = cli.check
    wanted = ((403, "invalid_origin"), (403, "invalid_csrf"), (415, "json_content_type_required"),
              (409, "conflict"), (409, "conflict"), (403, "invalid_profile"), (403, "invalid_csrf"),
              (200, None), (403, "invalid_host"))
    real = [(status, b"{}" if code is None else json.dumps({"error": code}).encode()) for status, code in wanted]
    server, queue = queued(cli, real)
    cli.header_refusals(server, "workflow-editor/definition", {})
    check(queue == [], "control: the header refusals")
    for at, (status, code) in enumerate(wanted):
        if code is None:
            continue
        other = "invalid_origin" if code != "invalid_origin" else "invalid_csrf"
        for what, body, message in wrong_refusals(code, other):
            answers = list(real)
            answers[at] = (status, body)
            server, queue = queued(cli, answers)
            error = raised(lambda: cli.header_refusals(server, "workflow-editor/definition", {}))
            check(scripted.silent(error, message) and len(queue) == len(wanted) - 1 - at,
                  f"control: a {code} refusal with {what}")


def startups(cli):
    check = cli.check
    fixture = SimpleNamespace(root="/synthetic/root")
    line = b"noko serve: error: private server state is unavailable\n"

    def judged(code=1, stdout=b"", stderr=line):
        result = SimpleNamespace(returncode=code, stdout=stdout, stderr=stderr)
        return raised(lambda: cli.startup_refused(fixture, "a mount", result))

    check(judged() is None, "control: the missing project line")
    for change in ({"code": 0}, {"code": 2}, {"code": -9}, {"stdout": b"http://127.0.0.1:4100\n"},
                   {"stdout": line}):
        check(scripted.silent(judged(**change), "startup with a mount: exit or output"),
              "control: another exit or output")
    for stderr in (b"", b"noko serve: error: cannot bind the loopback port\n",
                   b"noko serve: error: cannot publish server state\n", line[:-1], line + b"x", line * 2,
                   b"warning\n" + line):
        check(scripted.silent(judged(stderr=stderr), "startup with a mount: another refusal"),
              "control: another refusal line")
    check(scripted.silent(judged(stderr=line + b"/synthetic/root\n"), "path leaked"), "control: a private path")


def integer_choices(cli):
    check = cli.check
    server = scripted_server(cli, None)
    path = "workflow-editor/definition"

    def definition(**change):
        node = {"nodeId": "pick", "kind": "literal", "editable": True, "choice": 0, "choices": [0, 1], **change}
        return {"workflowId": "demo", "nodes": [node, {"nodeId": "keep", "editable": False}]}

    def settings(**change):
        return {"nodeId": "pick", "choice": 1, "choices": [0, 1], **change}

    def read(document):
        body = json.dumps(document).encode()
        server.raw = lambda *_args, **_options: (200, [], body)
        return raised(lambda: cli.settings_checked(server.post(path, {})))

    check(read(definition()) is None and read(definition(choice=1)) is None and read(settings()) is None
          and read(settings(choice=0)) is None, "control: integer choices")
    for value in (True, 1.0, 2, "1", None):
        for document in (definition(choice=value), settings(choice=value)):
            check(scripted.silent(read(document), "choice is not an integer choice"), "control: another choice")
    for value in ([False, 1], [0, True], [0.0, 1], [0, 1.0], [1, 0], [0], [0, 1, 1], None):
        for document in (definition(choices=value), settings(choices=value)):
            check(scripted.silent(read(document), "choices are not the integers 0 and 1"),
                  "control: other choices")
    check(scripted.silent(read(definition(editable=1)), "editable is not a Boolean"), "control: an integer flag")
    check(cli.choice_is(0, 0) and cli.choice_is(1, 1) and not cli.choice_is(True, 1)
          and not cli.choice_is(1.0, 1) and not cli.choice_is(False, 0), "control: one choice")

    # A split definition that equals the saved one by Python's equality.
    saved = definition()
    for document in (definition(choice=False), definition(choices=[0.0, 1])):
        check(document == saved, "control: an equal definition")
        sock = scripted.Socket(chunks=[reply(json.dumps(document).encode())])
        error = raised(lambda: scripted_server(cli, sock).split_definition(b"head", b"0123456789", saved))
        check(isinstance(error, AssertionError) and str(error).startswith("choice"),
              "control: an equal split definition")


def usage_budget(cli):
    seen = []

    def run(command, **options):
        seen.append((command, options["timeout"]))
        return "ended"

    cli.check(cli.refused_start(NOWHERE, ["--profile", "x"], run) == "ended", "control: a usage call")
    cli.check(seen == [(["noko", "serve", "--port", "0", "--profile", "x"], PROCESS_LIMIT)]
              and scripted.budgeted(seen[0][1]), "control: the usage budget")


def check_editor(cli):
    announcements(cli)
    http_replies(cli)
    contradictions(cli)
    diagnostics(cli)
    bindings(cli)
    leaks(cli)
    write_denials(cli)
    header_replies(cli)
    startups(cli)
    integer_choices(cli)
    usage_budget(cli)
