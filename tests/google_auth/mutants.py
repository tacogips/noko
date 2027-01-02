"""Mutation controls for Google sign-in: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import threading
import types
from urllib.parse import urlencode

import check
import evidence

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "state_unchecked": {"wrong_state": "wrong_state/other-state/accepted"},
    "store_blind": {
        "two_sign_ins": "two_sign_ins/second/overwrote",
        "reverse_order_sign_ins": "reverse_order_sign_ins/late-window/overwrote",
        "unidentified_records": "unidentified_records/consent/overwrote",
    },
    "scopes_requested": {"partial_grant": "partial_grant/docs-refused/stored-as-asked"},
    "network_rejects": {"refresh_outcomes": "refresh_outcomes/closed/rejected"},
    "revoke_forgets": {"revoke_unreachable": "revoke_unreachable/503/revoked"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def secrecy_stub():
    """A record, revoked token or token digest that differs by one byte fails the
    case with its label only, in the traceback and the report too; equal ones
    pass. No process, file or socket is used."""
    login = "0123456789abcdef0123456789abcdef"
    identified = (f"noko-credential 2\nlogin {login}\naccess canary-access-0\n"
                  "refresh canary-refresh-0\nend\n")
    unidentified = check.first_format(identified, "a")
    digest = hashlib.sha256(b"canary-access-2").hexdigest()
    other = hashlib.sha256(b"canary-access-3").hexdigest()
    hidden = ("canary", "noko-credential", login, digest, other)

    class Stored:
        def __init__(self, data):
            self.data = data

        def read_bytes(self):
            return self.data

    class Absent:
        def __truediv__(self, name):
            return self

        def exists(self):
            return False

    class Stub:
        def __init__(self, kept=b"", token="canary-refresh-0", digests=(), body=None):
            self.kept, self.digests, self.dir = kept, digests, Absent()
            if body is None:
                body = urlencode(check.REFRESH_FORM if digests else [("token", token)]).encode()
            self.google = type("Wire", (), {"requests": [{"body": body}]})()

        def record_path(self, account):
            return Stored(self.kept)

        def put(self, scopes, **values):
            pass

        def start(self, operation, **values):
            self.started = getattr(self, "started", 0) + 1
            return self.started - 1

        def finish(self, process):
            return json.dumps({"status": "Ok", "access_sha": self.digests[process]}), b""

    def refused(c, account, replacement, **values):
        return '{"error":{"code":"AUTH_REQUIRED","message":"refused"}}\n'

    def revoke_identified(c):
        check.revoke_leaves(c, "old", identified, "revoke")

    def revoke_unidentified(c):
        check.revoke_leaves(c, "old", unidentified, "revoke")

    def token_site(c):
        check.revoked_token(c)

    def refresh_site(c):
        check.one_refresh(c)

    def passes(case, **values):
        evidence.expect("equal values", evidence.run([case], lambda name: Stub(**values), lambda *_, **__: None), {})

    def fails(case, label, reporter=None, **values):
        evidence.private_failure(case, lambda name: Stub(**values), label, hidden, reporter)

    def silent(failed, total):
        raise SystemExit(1)

    def mislabelled(failed, total):
        print("Mismatch: another label")
        raise SystemExit(1)

    def passing(failed, total):
        print(next(iter(failed.values())).trace)
        raise SystemExit(0)

    def returning(failed, total):
        print(next(iter(failed.values())).trace)

    real, check.revoke_while_replaced = check.revoke_while_replaced, refused
    try:
        for case, record, token in ((revoke_identified, identified, "canary-refresh-0"),
                                    (revoke_unidentified, unidentified, "canary-refresh-a")):
            passes(case, kept=record.encode())
            fails(case, "revoke: record", kept=record.replace(token, token[:-1] + "z").encode())
            fails(case, "revoke: record", kept=record[:-1].encode() + b"\r")
        passes(token_site)
        fails(token_site, "token", token="canary-refresh-1")
        for bad in (returning, silent, mislabelled, passing):
            try:
                fails(token_site, "token", bad, token="canary-refresh-1")
            except RuntimeError:
                continue
            raise RuntimeError("secrecy stub: accepted the report that is " + bad.__name__)
        passes(refresh_site, digests=[digest] * 6)
        fails(refresh_site, "one token", digests=[digest] * 5 + [other])
        # Raw bodies that a dictionary or a lenient parser would take for the
        # form, through each of the three comparisons.
        redirect = "http://127.0.0.1:1/"
        exchange = [("grant_type", "authorization_code"), ("code", check.CODE), ("client_id", check.CLIENT_ID),
                    ("client_secret", check.CLIENT_SECRET), ("redirect_uri", redirect),
                    ("code_verifier", "canary-verifier")]

        def exchange_site(c):
            check.code_form(c.google.requests[0]["body"], redirect)

        passes(exchange_site, body=urlencode(exchange).encode())
        for site, label, good, values in ((token_site, "token", check.REVOKE_FORM, {}),
                                          (refresh_site, "form", check.REFRESH_FORM, {"digests": [digest] * 6}),
                                          (exchange_site, "form", exchange, {})):
            for body in evidence.form_bodies(good):
                fails(site, label, body=body, **values)
    finally:
        check.revoke_while_replaced = real


def grant_stub():
    """A token request that is no strict form gets no token, from the answer of
    grants() and from the one held_sign_in() puts in its place, and the case
    thread fails at a fixed label. No process, file or socket is used."""
    exact = urlencode([("grant_type", "authorization_code"), ("code_verifier", "canary-first"),
                       ("code_verifier", "canary-second")]).encode()
    bad = (exact + b"&canary-bare", exact + b"&canary-bytes=\xff", exact + b"&canary-percent=%ff")
    url = types.SimpleNamespace(params={"scope": "s"})

    class Stub(check.Case):
        def __init__(self, body):
            self.body, self.replies, self.verifiers = body, [], set()
            self.refused_form = threading.Event()
            self.processes, self.servers, self.output = [], [], b""
            self.dir = evidence.NullDir()

        def begin(self, *args, **values):
            return None, types.SimpleNamespace(params=url.params, answer=self.post)

        def post(self):
            self.replies.append(self.answer_google({"path": "/token", "body": self.body}))

        def marker(self, hold):
            # The driver makes it only after an exchange that gave it tokens.
            return types.SimpleNamespace(exists=lambda: self.replies[-1]["status"] == 200)

    def plain(c):
        c.grants(url)
        c.post()
        c.exchanged("hold")

    def replaced(c):
        check.held_sign_in(c, "docs", "held", "a")

    def finished(c):
        c.grants(url)
        c.post()
        c.grants(url)  # a later grant keeps the refusal
        process = types.SimpleNamespace(communicate=lambda timeout: (b"", b""), returncode=1)
        c.processes.append(process)
        c.finish(process)

    for case, access in ((plain, "canary-access-1"), (replaced, "canary-access-a")):
        c = Stub(exact)
        case(c)
        c.require_forms()
        answer = c.replies[0]
        if len(c.replies) != 1 or answer["status"] != 200 or json.loads(answer["body"])["access_token"] != access:
            raise RuntimeError("grant stub: a valid exchange by " + case.__name__)
        if c.verifiers != {"canary-first", "canary-second"}:
            raise RuntimeError("grant stub: a repeated verifier by " + case.__name__)
    for body in bad:
        for case in (plain, replaced, finished):
            made = []

            def make(name):
                made.append(Stub(body))
                return made[-1]

            evidence.private_failure(case, make, "token form", ("canary",))
            if made[0].replies != [check.reply(400)] or made[0].verifiers:
                raise RuntimeError("grant stub: a refused form got an answer from " + case.__name__)


def private_stub():
    """A wrong exit, a missing or broken error line, another timeout wording and
    output that is no text fail at their labels, without the state that the
    output holds, in the traceback and the report too. Matching output passes.
    No process, file or socket is used."""
    state = "canary-state"
    printed = f"https://accounts.google.com/o/oauth2/v2/auth?state={state}\n".encode()
    good = b'{"error":{"code":"TIMEOUT","message":"No answer arrived in time."}}\n'
    other = b'{"error":{"code":"TIMEOUT","message":"canary-state"}}\n'

    class Stub(check.Case):
        def __init__(self, code, err):
            self.code_of_child, self.err = code, err
            self.processes, self.servers, self.output, self.dir = [], [], b"", evidence.NullDir()
            self.run = types.SimpleNamespace(noko="noko")
            self.refused_form = threading.Event()

        def child(self):
            process = types.SimpleNamespace(communicate=lambda timeout: (b"", self.err),
                                            returncode=self.code_of_child)
            self.processes.append(process)
            return process

    def one_shot(c):
        check.shipped_run(c, {}, ["auth"], 5)

    def sign_in_end(c):
        url = types.SimpleNamespace(state=state, port=1)
        check.ended_sign_in(c, c.child(), url, 5)

    def driver_end(c):
        c.finish(c.child(), 5)

    def line(c):
        check.error_of(c.err.decode())

    def wording(c):
        check.timeout_wording(c.err.decode())

    real_subprocess, real_refused = check.subprocess, check.refused
    current = None

    def answer(*args, **values):
        return types.SimpleNamespace(returncode=current.code_of_child, stdout=b"", stderr=current.err)

    def made(code, err):
        """A make() whose case also is the child that subprocess.run answers for."""
        def build(name):
            nonlocal current
            current = Stub(code, err)
            return current
        return build

    def passes(case, err):
        evidence.expect("matching output", evidence.run([case], made(5, err), lambda *_, **__: None), {})

    def fails(case, label, code, err, more=()):
        evidence.private_failure(case, made(code, err), label, ("canary", *more))

    # The stubs have no directory to scan.
    Stub.scan = lambda self: None
    check.subprocess = types.SimpleNamespace(run=answer, DEVNULL=subprocess.DEVNULL)
    check.refused = lambda port: True
    try:
        for case, err in ((one_shot, good), (sign_in_end, b"ended\n"), (driver_end, good), (line, good),
                          (wording, good)):
            passes(case, err)
        for case in (one_shot, sign_in_end, driver_end):
            fails(case, "exit", 1, printed)
        # A wrong exit is judged before what was printed again.
        for err in (printed + other, printed + printed + good):
            fails(sign_in_end, "exit", 1, err)
        fails(sign_in_end, "the state was printed again", 5, printed)
        for label, err in (("one error line", printed), ("one error line", printed + good + good),
                           ("one error line", b'{"errors":"canary-state"}\n' + printed),
                           ("error line", printed + b'{"error" canary-state\n')):
            fails(line, label, 5, err)
        fails(wording, "timeout wording", 5, printed + other)
        for case in (one_shot, driver_end):
            fails(case, "output is not text", 5, printed + b"\xff",
                  ("codec can't decode", "UnicodeDecodeError"))
    finally:
        check.subprocess, check.refused = real_subprocess, real_refused


def lifecycle_stub():
    """Case.start and close against stubbed children and servers."""
    class Stub(check.Case):
        def __init__(self, servers):
            self.processes, self.servers = [], [("host", server) for server in servers]
            self.run = types.SimpleNamespace(driver="driver", pki={})
            self.google = types.SimpleNamespace(port=1)
            self.dir = self.store = self.client = evidence.NullDir()
            self.calls = 0

    evidence.lifecycle_stub(check, Stub, lambda c: c.start("lease", {"access": "a"}))
    evidence.serialization_stub(check, Stub, lambda c, secrets: c.start("lease", secrets), servers=2)


def ending_stub():
    """The driver's refusal to start and a signal are abnormal, also where the
    case judges the status itself; they credit nothing and show nothing of what
    the driver printed. An ordinary wrong status is a mismatch, and an expected
    2 passes. No process, file or socket is used."""
    refusal = b"driver: canary-config\n"

    class Stub(check.Case):
        def __init__(self, code, err):
            self.status, self.err = code, err
            self.processes, self.servers, self.output, self.dir = [], [], b"", evidence.NullDir()
            self.refused_form = threading.Event()

        def scan(self):
            pass

        def child(self):
            process = types.SimpleNamespace(communicate=lambda timeout: (b"", self.err), returncode=self.status)
            self.processes.append(process)
            return process

    def judged(c):
        c.finish(c.child(), 5)

    def deferred(c):
        c.finish(c.child(), None)
        evidence.credit(False, {"wire": lambda: True}, "parsed")

    def usage(c):
        c.finish(c.child(), 2)

    def killed(c):
        c.finish(c.child(), None, killed=True)

    def outcome(case, code, err):
        failed = evidence.run([case], lambda name: Stub(code, err), lambda *_, **__: None)
        failure = failed.get(case.__name__)
        printed = io.StringIO()
        if failure:
            try:
                with contextlib.redirect_stdout(printed):
                    evidence.report(failed, 1)
            except SystemExit:
                pass
            if "canary" in failure.trace + printed.getvalue():
                raise RuntimeError(f"ending stub: {case.__name__} shows what the driver printed")
        return failure and (failure.phase, failure.observation)

    abnormal = ("abnormal", None)
    rows = ((judged, 2, refusal, abnormal), (deferred, 2, refusal, abnormal), (judged, -11, refusal, abnormal),
            (deferred, -9, b"", abnormal), (killed, -11, b"", abnormal), (killed, -9, b"", None),
            (judged, 1, refusal, ("case", None)), (judged, 2, b"canary-other\n", ("case", None)),
            (usage, 2, refusal, None), (deferred, 0, b"", ("case", "wire")))
    for case, code, err, want in rows:
        got = outcome(case, code, err)
        if got != want:
            raise RuntimeError(f"ending stub: {case.__name__} with exit {code} gave {got}, want {want}")


def early_stub():
    """A driver that ends while the case waits for its URL or for it to open the
    lock: its refusal and a signal are abnormal, an ordinary end fails at a fixed
    label, each is collected once and none is credited or shown. The event itself
    passes without a collection. No process, file or socket is used."""
    address = "https://accounts.google.com/a?state=s&redirect_uri=http%3A%2F%2F127.0.0.1%3A1%2F"

    class Stub(check.Case):
        def __init__(self, status, err):
            self.status, self.err, self.limits, self.kid = status, err, [], None
            self.processes, self.servers, self.output, self.dir = [], [], b"", evidence.NullDir()
            self.states, self.exempt = set(), set()

        def scan(self):
            pass

        def close(self):
            """The one synthetic child has no pipe to tear down. A waiting one
            is still listed, live and never collected; an ended one is collected
            once, with the limit, and no longer listed."""
            if self.status is None:
                if (len(self.processes) != 1 or self.processes[0] is not self.kid
                        or self.kid.poll() is not None or self.limits):
                    raise RuntimeError("early stub: the waiting child was not left alone")
            elif self.processes or self.limits != [check.PROCESS_LIMIT]:
                raise RuntimeError("early stub: the ended child was not collected once")
            self.processes.clear()

        def child(self):
            def communicate(timeout):
                self.limits.append(timeout)
                return b"", self.err

            process = types.SimpleNamespace(pid=7, communicate=communicate, returncode=self.status,
                                            poll=lambda: self.status)
            self.processes.append(process)
            self.kid = process
            return process

    class Written:
        def __init__(self, there):
            self.there = there

        def exists(self):
            return self.there

        def read_text(self):
            return address

    def url_wait(c):
        c.url(Written(c.status is None), c.child())

    def lock_wait(c):
        check.wait_for_open(c, c.child(), "lock")

    refusal = b"driver: canary-config\n"
    real = check.subprocess
    check.subprocess = types.SimpleNamespace(run=lambda *_, **__: types.SimpleNamespace(stdout="7\n"))
    try:
        for case, label in ((url_wait, "the driver ended without a URL"),
                            (lock_wait, "the driver ended before the lock")):
            for status, err, phase, collected in ((2, refusal, "abnormal", 1), (-11, refusal, "abnormal", 1),
                                                  (1, b"canary-other\n", "case", 1), (None, b"", None, 0)):
                made = []

                def make(name):
                    made.append(Stub(status, err))
                    return made[-1]

                failed = evidence.run([case], make, lambda *_, **__: None)
                failure = failed.get(case.__name__)
                printed = io.StringIO()
                if failure:
                    try:
                        with contextlib.redirect_stdout(printed):
                            evidence.report(failed, 1)
                    except SystemExit:
                        pass
                    if "canary" in failure.trace + printed.getvalue():
                        raise RuntimeError(f"early stub: {case.__name__} shows what the driver printed")
                    if failure.observation is not None:
                        raise RuntimeError(f"early stub: {case.__name__} credits {failure.observation}")
                    if phase == "case" and not failure.trace.rstrip().endswith(f"Mismatch: {label}"):
                        raise RuntimeError(f"early stub: {case.__name__} failed at another label")
                if (failure and failure.phase) != phase or len(made[0].limits) != collected:
                    raise RuntimeError(f"early stub: {case.__name__} with exit {status}")
    finally:
        check.subprocess = real


def advice_stub():
    """Wrong advice, refresh text, revoke notices and legacy messages, each with
    the right exit, fail at fixed labels without credit and without the text.
    The right ones pass. No process, file or socket is used."""
    wrong = "canary-state"

    def line(message, code="X"):
        return json.dumps({"error": {"code": code, "message": message}}) + "\n"

    class File:
        def __init__(self, read):
            self.read = read

        def read_bytes(self):
            return self.read()

        def read_text(self):
            return self.read()

        def exists(self):
            return True

    class Stub:
        def __init__(self, bad=None):
            self.bad, self.code, self.records, self.said = bad, None, {}, {}
            self.google = types.SimpleNamespace(requests=[])
            self.dir = self

        def __truediv__(self, name):
            return File(lambda: self.said[name])

        def text(self, spot, right):
            return wrong if self.bad == spot else right

        def record_path(self, account="google-personal"):
            return File(lambda: self.records.get(account, (b"record",))[0])

        def record(self, account):
            return None

    class Grants(Stub):
        missing = {"row0": ["docs:reader"], "row1": ["gmail:reader"], "row2": ["docs:reader"],
                   "first": ["calendar:reader", "docs:reader"]}

        def put(self, scopes, account):
            pass

        def sign_in(self, *args, grant, code, account):
            self.code = 6
            self.records[account] = ("active", 1 if account == "first" else 2, check.joined(*grant))
            advice = f"noko google auth login --account {account} --service {self.missing[account][0]}"
            out = json.dumps({"status": "partial", "missing": self.missing[account]})
            return None, out, self.text(account, advice) + "\n"

        def summary(self, account):
            return self.records[account]

    class Refused(Stub):
        def put(self, scopes):
            pass

        def sign_in(self, *args, grant, code):
            message = "Google granted none of the requested services. Nothing was changed."
            return None, "", line(self.text("message", message))

    class Refresh(Stub):
        def __init__(self, bad=None):
            super().__init__(bad)
            refused = (4, "AUTH_REQUIRED", 'Google no longer accepts the sign-in of "google-personal". '
                       "Run: noko google auth login --account google-personal")
            self.answers = [("503", 5, "TEMPORARY", "Google could not answer"),
                            ("invalid_client", 3, "CONFIG", "refused the OAuth client"),
                            ("closed", 5, "TEMPORARY", "Google was not reached"),
                            ("certificate", 5, "TEMPORARY", "Google was not reached"),
                            ("invalid_grant", *refused), ("again", *refused)]
            self.answer_google = None

        def put(self, scopes):
            pass

        def serve(self, *args, **values):
            return types.SimpleNamespace(requests=[])

        def cli(self, *args, code=0, server=None):
            label, self.code, name, message = self.answers.pop(0)
            if label == "invalid_grant":
                self.google.requests.append({})
            return "", line(self.text(label + "/message", message), self.text(label + "/code", name))

        def summary(self):
            return ("rejected",)

    class Revoke(Stub):
        def put(self, scopes, account, state="active"):
            self.records[account] = (b"canary-record", state, 2 if state == "rejected" else 1)

        def cli(self, *args, account, say_file=None):
            _, state, generation = self.records[account]
            if state == "active":
                self.revoke(None)
                self.google.requests.append({"path": "/revoke", "body": urlencode(check.REVOKE_FORM).encode()})
            self.said[f"said-{account}"] = f"Ok {state.capitalize()} {generation}\n"
            self.records[account] = (b"revoked", "revoked", generation + 1)
            notice = {"work": 'Google confirmed: the access of "work" ended.',
                      "old": "Google no longer knew this sign-in.",
                      "refused": 'Google already refuses the sign-in of "refused"'}[account]
            return json.dumps({"status": "ok", "account": account}), self.text(account, notice)

        def summary(self, account):
            return (*self.records[account][1:], "")

    class Unreachable(Stub):
        def put(self, scopes, account):
            pass

        def cli(self, command, *args, code=0, account):
            if command == "logout":
                out = json.dumps({"status": "ok", "account": account})
                return out, self.text("logout", "Google still lists noko")
            self.google.requests.append({})
            return "", self.text("revoke", "Google did not confirm.\n") + line("The sign-in is kept.")

    advice = ['"old" has no login identity', "noko google auth accounts", "noko google auth logout --account old.",
              "noko google auth login --account old.", "Logout does not end the access",
              "https://myaccount.google.com/permissions"]

    class Legacy(Stub):
        def message(self):
            if self.bad == "advice":
                return wrong
            return " ".join(advice) + (" Run the command again " + wrong if self.bad == "retry" else "")

    def legacy(c):
        check.advised(c.message())

    rows = ((check.partial_grant, Grants, (("row0", "docs, Gmail only: advice"),
                                            ("row1", "docs, Docs only: advice"),
                                            ("row2", "no service, Gmail only: advice"))),
            (check.nothing_granted, Refused, (("message", "empty: message"),)),
            (check.refresh_outcomes, Refresh, (("503/message", "503: message"), ("503/code", "503: code"),
                                               ("certificate/message", "certificate: message"),
                                               ("invalid_grant/message", "invalid_grant: message"),
                                               ("again/message", "again: message"))),
            (check.revoke_confirmed, Revoke, (("work", "work: confirmation"), ("old", "old: confirmation"),
                                              ("refused", "refused: notice"))),
            (check.revoke_unreachable, Unreachable, (("revoke", "503"), ("logout", "logout: notice"))),
            (legacy, Legacy, (("advice", 'advice: "old" has no login identity'), ("retry", "a retry cannot help"))))
    for case, stub, spots in rows:
        evidence.expect("right text", evidence.run([case], lambda name: stub(), lambda *_, **__: None), {})
        for spot, label in spots:
            evidence.private_failure(case, lambda name: stub(spot), label, ("canary",))


def url_stub():
    """The wait for the URL of the CLI child: bounded, without the state in a
    failure, decoding once and leaving what follows the URL. A pipe stands for
    the child's standard error; no process."""
    head = b"https://accounts.google.com/"
    longest = head + b"x" * (check.URL_LIMIT - len(head))
    decodes, reads = [], []
    real_text, real_os = check.url_text, check.os

    def text(line):
        decodes.append(len(line))
        return real_text(line)

    def read(fd, count):
        got = real_os.read(fd, count)
        reads.append(len(got))
        return got

    def piped(data, use, close=False):
        """use(stream) while another thread writes data, which can be more than
        the pipe holds."""
        fd_read, fd_write = os.pipe()
        with os.fdopen(fd_read, "rb", 0) as stream, os.fdopen(fd_write, "wb", 0) as child:
            def write():
                view = memoryview(data)
                while view:
                    view = view[child.write(view):]
                if close:
                    child.close()

            writer = threading.Thread(target=write)
            writer.start()
            try:
                return use(stream)
            finally:
                # Lets a writer that is still blocked finish.
                while writer.is_alive():
                    if select.select([stream], [], [], 0.01)[0]:
                        real_os.read(stream.fileno(), 65536)
                writer.join()

    def taken(stream, limit=check.PROCESS_LIMIT):
        return check.url_line(stream, limit), real_os.read(stream.fileno(), 4)

    def fails(data, label, limit=check.PROCESS_LIMIT, close=False):
        def use(stream):
            def url_wait(context):
                check.url_line(stream, limit)

            evidence.private_failure(url_wait, lambda name: None, label,
                                     ("canary", "codec can't decode", "UnicodeDecodeError"))

        piped(data, use, close)

    check.url_text = text
    check.os = types.SimpleNamespace(read=read)
    try:
        # Preamble, then the URL and what follows: a short one with a bare line
        # ending, and the longest one after a line beyond the bound.
        short = b"https://accounts.google.com/x"
        long_preamble = b"Open this address\n" + b"p" * (2 * check.URL_LIMIT) + b"\n"
        for preamble, url, ending in ((b"Open this address\n", short, b"\n"), (long_preamble, longest, b"\r\n")):
            reads.clear()
            decodes.clear()
            data = preamble + url + ending + b"rest"
            # The writer closes, so a read past the line cannot block the check.
            if piped(data, taken, close=True) != (url.decode(), b"rest"):
                raise RuntimeError(f"url stub: the URL of {len(url)} bytes or what follows it")
            # One read per byte and one decoding, of the URL line alone.
            line = len(url) + len(ending) - 1
            if sum(reads) != len(data) - 4 or len(reads) != sum(reads) or decodes != [line]:
                raise RuntimeError(f"url stub: {len(reads)} reads, decoded {decodes}")
        partial = head + b"?state=canary-state"
        fails(partial, "no URL in time", limit=0.2)
        fails(partial, "no URL before the output ended", close=True)
        state = head + b"?state=canary-state&x="
        fails(state + b"x" * (check.URL_LIMIT + 1 - len(state)) + b"\n", "URL too long")
        fails(state + b"x" * (check.URL_LIMIT + 2 - len(state)), "URL too long")
        # A complete line that is no text, though its query would parse.
        redirect = urlencode({"redirect_uri": "http://127.0.0.1:1/", "state": "canary-state"}).encode()
        fails(head + b"\xff?" + redirect + b"\n", "URL is not text", close=True)
    finally:
        check.url_text, check.os = real_text, real_os


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GOOGLE_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_auth/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    secrecy_stub()
    grant_stub()
    lifecycle_stub()
    url_stub()
    private_stub()
    ending_stub()
    early_stub()
    advice_stub()
    if not fault_controls.wanted("verify:google-auth", fault_controls.defines(
        "GOOGLE_MUTANT", MUTANTS, "odin/connectors/google")):
        return
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in MUTANTS.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


if __name__ == "__main__":
    main()
