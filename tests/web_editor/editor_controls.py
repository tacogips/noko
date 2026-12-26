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
    for read in (lambda: server.post("path", {}), lambda: server.get("path")):
        check(read() == scripted.CLEAN_VALUE, "control: a clean document")
    for body in scripted.REPEATED_FIELDS:
        for read in (lambda: server.post("path", {}), lambda: server.get("path")):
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
    usage_budget(cli)
