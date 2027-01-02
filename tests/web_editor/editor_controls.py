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
        got.append(server.evidence(launch, "succeeded")[0])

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

    for what, state in (("a running run", "running"), ("a contradictory run", "failed"), ("an empty state", None)):
        refused(what, "final run state", change("run", "state", state))
    refused("a run without a state", "final run state", lambda found: found["run"].pop("state"))


def step_outcomes(cli):
    """The run and the step read name the same ended outcome, and both name it."""
    check = cli.check
    absent = object()

    def judged(listed, stepped):
        replies = host_replies()
        for document, value in ((replies["run"][1]["executions"][0], listed), (replies["step1"][1], stepped)):
            if value is absent:
                del document["outcome"]
            else:
                document["outcome"] = value
        return launched(cli, replies)

    for outcome in ("succeeded", "failed", "cancelled"):
        error, path = judged(outcome, outcome)
        check(error is None and path == [("choose", outcome), ("two", "succeeded")], "control: an ended step")
    for listed, stepped in ((absent, absent), (absent, "succeeded"), ("succeeded", absent), (None, None),
                            (None, absent), (absent, None), ("pending", "pending"), ("canceled", "canceled"),
                            ("succeeded", "failed")):
        error, _ = judged(listed, stepped)
        check(scripted.silent(error, "execution facts"), "control: a step without one ended outcome")


def second_path(cli):
    """Both edited runs are judged, not only the first, and their execution ids
    are their own."""
    check = cli.check
    tokens = (("1" * 32, "2" * 32), ("5" * 32, "6" * 32))
    jobs = [{"launchId": launch, "sessionId": session, "sourceId": "demo", "workflowId": "demo",
             "revision": REVISION, "state": "accepted"} for launch, session in tokens]
    arm = (("choose", "pick"), ("one", "keep"), ("tail", "note"))
    # Six ids, none of them another one or an admission token.
    fresh = [["a1" * 16, "a2" * 16, "a3" * 16], ["b1" * 16, "b2" * 16, "b3" * 16]]

    def judged(cut, ids=fresh):
        answers = [{**job, "state": "succeeded"} for job in (jobs[1], jobs[0])]
        for job, steps, own in zip(jobs, (arm, arm[:cut]), ids):
            entries = [{"executionId": own[at], "stepId": name, "outcome": "succeeded"}
                       for at, (name, _) in enumerate(steps)]
            answers.append({**job, "state": "succeeded", "executions": entries})
            answers += [{"sessionId": job["sessionId"], "executionId": entry["executionId"], "ordinal": at,
                         "stepId": entry["stepId"], "nodeId": node, "outcome": "succeeded"}
                        for at, (entry, (_, node)) in enumerate(zip(entries, steps), 1)]
        server, queue = queued(cli, [(200, json.dumps(value).encode()) for value in answers])
        return raised(lambda: cli.edited_runs(server, *jobs)), len(queue)

    error, left = judged(3)
    check(error is None and left == 0, "control: two edited runs")
    error, left = judged(1)
    check(scripted.silent(error, "equals path") and left == 0, "control: a second run cut after choose")
    for job in (0, 1):
        for other in (fresh[1 - job][1], *tokens[0], *tokens[1]):
            ids = [list(own) for own in fresh]
            ids[job][1] = other
            error, left = judged(3, ids)
            check(scripted.silent(error, "execution tokens") and left == 0, "control: a shared execution id")


def capacity_tokens(cli):
    """A token of one admitted job that returns in another is refused before the
    next request."""
    check = cli.check
    definition = {"workflowId": "demo", "revision": REVISION, "nodes": []}
    group = [{"launchId": "%032x" % (2 * at + 1), "sessionId": "%032x" % (2 * at + 2), "sourceId": "demo",
              "workflowId": "demo", "revision": REVISION, "state": "accepted"} for at in range(64)]

    def judged(jobs):
        answers = []
        for job in jobs:
            answers += [(200, definition), (202, job)]
        answers += [(200, definition), (503, {"error": "unavailable"})]
        answers += [(200, {**job, "state": "succeeded"}) for job in (jobs[0], jobs[-1])]
        server, queue = queued(cli, [(status, json.dumps(value).encode()) for status, value in answers])
        return raised(lambda: cli.at_capacity(server, lambda: {"demo": b"unchanged"})), len(queue)

    error, left = judged(group)
    check(error is None and left == 0, "control: 64 distinct jobs")
    for key in ("launchId", "sessionId"):
        for other in ("launchId", "sessionId"):
            jobs = list(group)
            jobs[31] = {**jobs[31], key: group[7][other]}
            error, left = judged(jobs)
            # The 65th request and both polls are never sent.
            check(scripted.silent(error, "distinct tokens") and left == 4, "control: a token used twice")


def copy_of(choice, revision, asset, source="demo"):
    """A definition read of a copy whose node `pick` holds `choice`."""
    return {"workflowId": source, "revision": revision,
            "nodes": [{"nodeId": "pick", "editable": True, "choice": choice, "choices": [0, 1],
                       "assetRevision": asset}]}


def setting_of(choice, revision, asset):
    return {"sourceId": "demo", "nodeId": "pick", "choice": choice, "choices": [0, 1], "revision": revision,
            "assetRevision": asset}


# Revisions and asset revisions of the scripted copy after a change.
NEXT, NEXT_ASSET = "c" * 64, "d" * 64
# change -> (the choice before it, the reply, the next read of the copy)
SETTINGS = (
    ({}, 0, setting_of(0, REVISION, FOREIGN), None),
    ({"choice": 1}, 0, setting_of(1, NEXT, NEXT_ASSET), copy_of(1, NEXT, NEXT_ASSET)),
    ({"restore": True}, 1, setting_of(0, NEXT, NEXT_ASSET), copy_of(0, NEXT, NEXT_ASSET)),
)


def reply_identities(cli):
    """A successful copy or settings reply names what was asked, before it is used."""
    check = cli.check
    absent = object()
    copied = {"sourceId": "demo", "baseRevision": REVISION, "revision": FOREIGN}

    def judged(call, documents):
        server, queue = queued(cli, [(status, json.dumps(value).encode()) for status, value in documents])
        error = raised(lambda: call(server))
        return error, len(queue)

    def refused(call, documents, message, what, left=0):
        error, unused = judged(call, documents)
        check(scripted.silent(error, message) and unused == left, f"control: {what}")

    def create(server):
        server.create("demo")

    definition = copy_of(0, REVISION, FOREIGN)
    check(judged(create, [(200, definition), (200, copied)]) == (None, 0), "control: a bound copy")
    for key, message in (("sourceId", "copy binding"), ("baseRevision", "copy binding"),
                         ("revision", "copy revision")):
        for value in (absent, "other"):
            wrong = {name: item for name, item in copied.items() if name != key}
            if value is not absent:
                wrong[key] = value
            refused(create, [(200, definition), (200, wrong)], message, "another copy")
    check(judged(lambda server: server.create("demo", 409), [(200, definition), (409, {"error": "conflict"})])
          == (None, 0), "control: a refused copy has no identity")

    for change, before, reply, after in SETTINGS:
        def call(server, change=change):
            server.settings("demo", **change)

        def answers(sent, then=after, before=before):
            found = [(200, copy_of(before, REVISION, FOREIGN)), (200, sent)]
            return found if then is None else [*found, (200, then)]

        check(judged(call, answers(reply)) == (None, 0), "control: a bound setting")
        unread = 0 if after is None else 1
        for key in ("sourceId", "nodeId"):
            for value in (absent, "other"):
                wrong = {name: item for name, item in reply.items() if name != key}
                if value is not absent:
                    wrong[key] = value
                refused(call, answers(wrong), "settings binding", "another identity", unread)
        refused(call, answers({**reply, "choice": 1 - reply["choice"]}), "settings choice", "another choice", unread)
        for key in ("revision", "assetRevision"):
            without = {name: item for name, item in reply.items() if name != key}
            refused(call, answers(without), "settings revisions", f"a reply without {key}", unread)
        if after is None:
            for key in ("revision", "assetRevision"):
                refused(call, answers({**reply, key: NEXT}), "settings read", "a substituted revision")
            continue
        for key, kept in (("revision", REVISION), ("assetRevision", FOREIGN)):
            refused(call, answers({**reply, key: kept}), "settings advance", f"a kept {key}", unread)
        choice = reply["choice"]
        for what, then in (("a stale revision", copy_of(choice, REVISION, NEXT_ASSET)),
                           ("another asset", copy_of(choice, NEXT, FOREIGN)),
                           ("another choice", copy_of(1 - choice, NEXT, NEXT_ASSET))):
            refused(call, answers(reply, then), "settings read back", f"a next read with {what}")
    check(judged(lambda server: server.settings("demo", 409, choice=1),
                 [(200, definition), (409, {"error": "conflict"})]) == (None, 0),
          "control: a refused setting has no identity")

    # A read that contradicts its copy, and a reopened copy.
    edited = setting_of(1, NEXT, NEXT_ASSET)

    def reopen(choice, revision, asset):
        documents = [(200, copy_of(choice, revision, asset)), (200, setting_of(choice, revision, asset))]
        return judged(lambda server: cli.reopened(server, edited), documents)

    check(reopen(1, NEXT, NEXT_ASSET) == (None, 0), "control: a reopened copy")
    for what, state in (("a stale revision", (1, REVISION, NEXT_ASSET)), ("an old asset", (1, NEXT, FOREIGN)),
                        ("the choice before", (0, NEXT, NEXT_ASSET))):
        error, _ = reopen(*state)
        check(scripted.silent(error, "reopened copy"), f"control: a reopened copy with {what}")
    refused(lambda server: server.settings("demo"),
            [(200, copy_of(0, REVISION, FOREIGN, "other"))], "copy read", "a copy of another source")


def graphs(cli):
    """The graph of the fixture, part by part."""
    check = cli.check
    clean = {
        "workflowId": "demo", "revision": REVISION, "entryStepId": "choose",
        "steps": [{"stepId": "choose", "nodeId": "pick", "kind": "literal"},
                  {"stepId": "one", "nodeId": "keep", "kind": "pass"},
                  {"stepId": "two", "nodeId": "other", "kind": "pass"},
                  {"stepId": "tail", "nodeId": "note", "kind": "literal"}],
        "edges": [{"fromStepId": "choose", "toStepId": "one", "condition": "equals"},
                  {"fromStepId": "choose", "toStepId": "two", "condition": "otherwise"},
                  {"fromStepId": "one", "toStepId": "tail", "condition": "always"}],
        "nodes": [{"nodeId": "pick", "kind": "literal", "editable": True, "choice": 0, "choices": [0, 1],
                   "assetRevision": FOREIGN},
                  {"nodeId": "keep", "kind": "pass", "editable": False},
                  {"nodeId": "other", "kind": "pass", "editable": False},
                  {"nodeId": "note", "kind": "literal", "editable": False}],
    }
    check(raised(lambda: cli.graph_checked(clean, "demo")) is None, "control: the fixture graph")
    failing = json.loads(json.dumps(clean))
    failing["steps"][2]["kind"] = failing["nodes"][2]["kind"] = "fail"
    check(raised(lambda: cli.graph_checked(failing, "demo", "fail")) is None, "control: the failing graph")

    def changed(what, message, edit):
        definition = json.loads(json.dumps(clean))
        edit(definition)
        error = raised(lambda: cli.graph_checked(definition, "demo"))
        check(scripted.silent(error, message), f"control: {what}")

    def swap(definition):
        first, second = definition["edges"][0], definition["edges"][1]
        first["toStepId"], second["toStepId"] = second["toStepId"], first["toStepId"]

    changed("another workflow", "identity", lambda d: d.__setitem__("workflowId", "other"))
    changed("swapped edge targets", "edges", swap)
    changed("a missing edge", "edges", lambda d: d["edges"].pop())
    changed("another node kind", "ordered steps", lambda d: d["steps"][1].__setitem__("kind", "literal"))
    changed("another node binding", "ordered steps", lambda d: d["steps"][1].__setitem__("nodeId", "other"))
    changed("a dropped step", "ordered steps", lambda d: d["steps"].pop(1))
    changed("a dropped node", "ordered nodes", lambda d: d["nodes"].pop(1))
    changed("swapped nodes", "ordered nodes", lambda d: d["nodes"].reverse())
    changed("a fixed pick", "editable node", lambda d: d["nodes"][0].__setitem__("editable", False))
    changed("a pick without an asset", "editable node", lambda d: d["nodes"][0].pop("assetRevision"))
    changed("another metadata kind", "fixed nodes", lambda d: d["nodes"][1].__setitem__("kind", "fail"))
    changed("an editable note", "fixed nodes", lambda d: d["nodes"][3].__setitem__("editable", True))


def legacy_profile(cli):
    """The legacy profile header reads the whole saved definition."""
    check = cli.check
    saved = {"workflowId": "demo", "revision": REVISION,
             "nodes": [{"nodeId": "pick", "editable": True, "choice": 0, "choices": [0, 1]}]}
    text = json.dumps(saved).encode()

    def judged(body):
        answers = [(status, b"{}" if code is None else json.dumps({"error": code}).encode())
                   for status, code in HEADER_SEQUENCE]
        answers[7] = (200, body)
        server, queue = queued(cli, answers)
        return raised(lambda: cli.header_refusals(server, "workflow-editor/definition", {}, saved)), len(queue)

    error, left = judged(text)
    check(error is None and left == 0, "control: the legacy profile reply")
    for what, body, message in (
            ("an empty object", b"{}", "header profile: another reply"),
            ("another revision", json.dumps({**saved, "revision": FOREIGN}).encode(),
             "header profile: another reply"),
            ("a repeated field", text[:-1] + b',"revision":"%s"}' % REVISION.encode(),
             "configuration reply repeats a field"),
            ("an equal Boolean choice", text.replace(b'"choice": 0', b'"choice": false'),
             "choice is not an integer choice")):
        error, left = judged(body)
        check(scripted.silent(error, message) and left == 1, f"control: a legacy reply with {what}")


def framing_replies(cli):
    """Every framing probe needs its exact refusal."""
    check = cli.check
    saved = {"workflowId": "demo", "revision": REVISION}
    bad, large = (400, "invalid_request_body"), (413, "body_too_large")
    # The GET body, the served chunked body and then each refused one.
    wanted = (bad, (200, None), bad, bad, large, bad, bad, large)

    def judged(at=None, body=None):
        answers = [(status, json.dumps(saved if code is None else {"error": code}).encode())
                   for status, code in wanted]
        if at is not None:
            answers[at] = (answers[at][0], body)
        server, queue = queued(cli, answers)
        half, split = [], []

        def exchange(_data, finish=False):
            half.append(finish)
            status, reply = queue.pop(0)
            return status, [], reply

        server.exchange = exchange
        server.split_definition = lambda _head, data, definition: split.append((data, definition))
        error = raised(lambda: cli.framing_refusals(server, "workflow-editor/definition", b"0123456789", saved))
        return error, len(queue), half, split

    error, left, half, split = judged()
    check(error is None and left == 0 and half == [False, False, False, False, False, True, False]
          and split == [(b"0123456789", saved)], "control: the framing refusals")
    for at, (status, code) in enumerate(wanted):
        if code is None:
            continue
        other = b'{"error":"invalid_request"}' if status == 400 else b"{}"
        message = f"not the {code} refusal"
        repeated = "configuration reply repeats a field"
        for what, body, said in (
                ("another refusal", other, message),
                ("an added field", json.dumps({"error": code, "x": 1}).encode(), message),
                ("a repeated key", b'{"error":"%s","error":"%s"}' % (code.encode(), code.encode()), repeated)):
            error, left, _, split = judged(at, body)
            check(scripted.silent(error, said) and left == len(wanted) - 1 - at and split == [],
                  f"control: framing with {what}")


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


# The replies of the header refusals in order; the one success reads a definition.
HEADER_SEQUENCE = ((403, "invalid_origin"), (403, "invalid_csrf"), (415, "json_content_type_required"),
                   (409, "conflict"), (409, "conflict"), (403, "invalid_profile"), (403, "invalid_csrf"),
                   (200, None), (403, "invalid_host"))


def header_replies(cli):
    check = cli.check
    wanted = HEADER_SEQUENCE
    saved = {"workflowId": "demo"}
    real = [(status, json.dumps(saved if code is None else {"error": code}).encode()) for status, code in wanted]
    server, queue = queued(cli, real)
    cli.header_refusals(server, "workflow-editor/definition", {}, saved)
    check(queue == [], "control: the header refusals")
    for at, (status, code) in enumerate(wanted):
        if code is None:
            continue
        other = "invalid_origin" if code != "invalid_origin" else "invalid_csrf"
        for what, body, message in wrong_refusals(code, other):
            answers = list(real)
            answers[at] = (status, body)
            server, queue = queued(cli, answers)
            error = raised(lambda: cli.header_refusals(server, "workflow-editor/definition", {}, saved))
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


def receipt_projections(cli):
    rows = [{"ordinal": 1, "stepId": "choose", "nodeId": "pick", "outcome": "succeeded"},
            {"ordinal": 2, "stepId": "one", "nodeId": "keep", "outcome": "succeeded"}]
    expected = {"receiptId": "r" + "0" * 32, "sourceId": "demo", "workflowId": "demo",
                "revision": "0" * 64, "state": "succeeded", "executions": rows}
    cli.receipt_checked(json.loads(json.dumps(expected)), expected)
    for changed in ({**expected, "executions": [rows[0], {**rows[1], "stepId": "two"}]},
                    {**expected, "executions": rows[:1]},
                    {**expected, "executions": rows[::-1]},
                    {**expected, "sessionId": "1" * 32},
                    {**expected, "executions": [{**rows[0], "output": cli.CANARY}, rows[1]]}):
        error = raised(lambda: cli.receipt_checked(changed, expected))
        cli.check(scripted.silent(error, "receipt projection"), "control: altered receipt")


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
    step_outcomes(cli)
    second_path(cli)
    capacity_tokens(cli)
    reply_identities(cli)
    legacy_profile(cli)
    framing_replies(cli)
    graphs(cli)
    receipt_projections(cli)
