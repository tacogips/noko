"""Offline saved Calendar release fixture.

Usage: python3 -B tests/productivitynative/calendar/journey.py NOKO NOKO_TEST CALENDAR_DRIVER NEW_ROOT
Use the existing tests/calendar credential driver and a cmd/noko test binary
with main.calendar_loopback_workflow and RUNHOST_DRIVER enabled.
"""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import threading
import time

REPO = Path(__file__).resolve().parents[3]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, REPO / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


direct = load("calendar_peer", "tests/calendar/check.py")
catalog = load("calendar_catalog", "tests/catalog_durable/process_check.py")
ACCOUNT = "calendar-fixture"
BASE = "/calendar/v3/"
PATH = "calendars/team%2Fone/events"
EVENT = PATH + "/event%2Ftwo"
FREE = {
    "timeMin": "2026-03-08T01:59:59.999999999-08:00",
    "timeMax": "2026-03-08T03:00:00-07:00",
    "items": [{"id": "primary"}],
    "timeZone": "America/Los_Angeles",
}
CREATE = {
    "summary": "new planning event",
    "start": {"dateTime": "2026-03-08T01:30:00-08:00", "timeZone": "America/Los_Angeles"},
    "end": {"dateTime": "2026-03-08T03:30:00-07:00", "timeZone": "America/Los_Angeles"},
    "attendees": [{"email": "fixture@example.invalid"}],
    "conferenceData": {"createRequest": {"requestId": "replace-me"}},
}


def compact(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def body(value):
    return compact(value).decode()


def source(name, operation, operands, account=ACCOUNT, version=1):
    return compact({
        "format": "noko-plan-2", "id": name, "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                  {"id": "node", "kind": "native",
                   "native": {"op": f"calendar.{operation}", "version": version,
                              "account": account, "operands": operands}}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "use", "nodeId": "node"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "use"}}],
    })


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def private(p):
    check(b"canary-" not in p.stdout + p.stderr, "synthetic credential reached public output")


class Case(direct.Case):
    def __init__(self, suite, tester, name):
        super().__init__(suite, name)
        self.tester = str(tester)
        self.job = None
        self.api_peer = None

    def __enter__(self):
        try:
            self.job = catalog.Job(self.dir, "calendar", str(self.run.noko), self.tester, self.name)
            self.home = Path(self.job.env["HOME"])
            base = self.home / ".noko"
            base.mkdir(mode=0o700)
            self.app = base / "nokoapp"
            self.app.mkdir(mode=0o700)
            self.store = self.app / "credentials"
            self.reviews = self.app / "calendar-productivity-v1"
            self.job.cat_ok("init")
            return self
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise

    def __exit__(self, *_):
        try:
            self.close()
        finally:
            if self.job is not None:
                self.job.close()

    def seed(self, scopes, expiry=None, secrets=direct.SECRETS):
        self.finish(self.start("put", secrets, account=ACCOUNT,
                               scopes=" ".join(sorted(scopes)),
                               expires_at=expiry if expiry is not None else int(time.time()) + 3600))

    def cli(self, args, data=None, ok=True):
        p = subprocess.run([self.job.binary, *args], input=data, capture_output=True,
                           cwd=self.job.dir / "cwd", env=self.job.env,
                           pass_fds=tuple(self.job.fds), timeout=30)
        private(p)
        check((p.returncode == 0) == ok, f"Calendar CLI exit {p.returncode} for {args[:3]}: {p.stderr[:180]!r}")
        return p.stdout

    def register(self, operation, operands, name="fixture", account=ACCOUNT, plan=None, ok=True):
        if plan is None:
            plan = source(name, operation, operands, account)
        registered = self.cli(["workflow", "register", "-", "--output", "json"], data=plan, ok=ok)
        if not ok:
            return
        value = json.loads(registered)
        check(value["id"] == name, "catalog stores the requested definition")
        token = json.loads(self.cli(["workflow", "catalog", "show", name]))["snapshot"]
        exported = self.cli(["workflow", "catalog", "export", name, token])
        check(exported == plan, "export retained the exact registered source")
        return token

    def connector(self, operation, *tail, account=ACCOUNT, ok=True):
        return self.cli(["connector", "calendar", operation, "--account", account, "--grant", operation, *tail], ok=ok)

    def review(self, operation, token, *extra, step="use", ok=True):
        out = self.connector(operation, "--plan", "--snapshot", token, "--step", step, *extra, ok=ok)
        if not ok:
            return
        fields = self.fields(out)
        check(fields["Operation"] == f"calendar.{operation}" and fields["Account"] == ACCOUNT
              and fields["Role"] == "writer", "review binds the selected operation and writer")
        check(re.fullmatch(r"[0-9a-f]{32}", fields["ID"]), "review ID canonical")
        check(re.fullmatch(r"[0-9a-f]{64}", fields["Confirmation"]), "confirmation canonical")
        check(int(time.time()) < int(fields["Expires"]) <= int(time.time()) + 300, "approval expiry bounded")
        frozen = self.artifact(fields, ".body").read_bytes()
        check(hashlib.sha256(frozen).hexdigest() == fields["Body SHA-256"], "review committed frozen body")
        check(len(frozen) == int(fields["Body bytes"]), "review body length")
        return fields, frozen

    @staticmethod
    def fields(out):
        return dict(line.split(": ", 1) for line in out.decode().splitlines() if ": " in line and not line.startswith(" "))

    def artifact(self, approval, suffix):
        return self.reviews / (approval["ID"] + suffix)

    def status(self, operation, approval, state, ok=True):
        out = self.connector(operation, "--status", approval["ID"], ok=ok)
        if ok:
            fields = self.fields(out)
            check(fields["Status"] == state, f"checked status {fields['Status']} should be {state}")
            return fields

    def workflow(self, operation, rid, token=None, approval=None, *, ok=True, extra=(), grant=None,
                 authorization=True, crash=None, cut_after_receipt=False, kill_after=None):
        args = ["run" if token else "resume", "--store", str(self.job.runs), "--run-id", str(rid)]
        if token:
            args += ["--catalog-snapshot", token]
        if authorization:
            args += ["--authorize-launch", "--connector-grant", grant or f"calendar.{operation}@{ACCOUNT}"]
            if approval:
                args += ["--connector-apply", approval["ID"], "--connector-confirm", approval["Confirmation"]]
        args += list(extra)
        env = dict(self.job.env, OTEL_SDK_DISABLED="true", NO_COLOR="1",
                   CALENDAR_WORKFLOW_ARGS="\n".join(args),
                   CALENDAR_WORKFLOW_API_PORT=str(self.api_peer.port),
                   CALENDAR_WORKFLOW_TOKEN_PORT=str(self.tokens.port),
                   CALENDAR_WORKFLOW_API_CA=str(self.run.pki[direct.API].ca_pem),
                   CALENDAR_WORKFLOW_TOKEN_CA=str(self.run.pki[direct.TOKEN_HOST].ca_pem))
        if crash:
            env["RH_CRASH_POINT"] = crash
        if cut_after_receipt:
            env["CALENDAR_WORKFLOW_CUT_AFTER_RECEIPT"] = "1"
        command = [self.tester, "-tests:main.calendar_loopback_workflow"]
        with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=env, pass_fds=tuple(self.job.fds), cwd=self.job.dir / "cwd") as proc:
            try:
                if kill_after is not None:
                    check(kill_after.wait(20), "Calendar mutation reached the peer before interruption")
                    proc.kill()
                out, err = proc.communicate(timeout=35)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.communicate(timeout=5)
        p = subprocess.CompletedProcess(command, proc.returncode, out, err)
        private(p)
        if kill_after is not None:
            check(p.returncode == -9, "worker was interrupted after the Calendar request")
            return p.stdout
        if crash or cut_after_receipt:
            check(p.returncode == 42, f"requested crash cut was not exercised: {p.stderr[:250]!r}")
            return p.stdout
        code = re.search(rb"CALENDAR_WORKFLOW_EXIT=(\d+)", p.stderr)
        check(p.returncode == 0 and code is not None, f"Calendar test host did not return: {p.stderr[:300]!r}")
        if ok is not None:
            check((int(code[1]) == 0) == ok, f"workflow exit {code[1]!r} for {operation} (wanted success={ok})")
        return p.stdout

    def result(self, rid, expected):
        p = subprocess.run([self.job.binary, "session", "result", str(rid), "--store", str(self.job.runs)],
                           stdin=subprocess.DEVNULL, capture_output=True, env=self.job.bare_env,
                           cwd=self.job.dir / "cwd", timeout=30)
        private(p)
        # The public session exporter permits literal sinks only for native catalog runs.
        check((p.returncode, p.stdout, p.stderr) == (1, b"", b"noko session: error: result unavailable\n"),
              "session export refuses the native Calendar sink")
        view = json.loads(self.cli(["workflow", "status", "--store", str(self.job.runs), "--run-id", str(rid)]))
        host = self.job.host(rid)
        blobs = [file.read_bytes() for file in host.glob("r-*")]
        if expected is None:
            check(not blobs and (view["terminal"] is None or view["terminal"]["sink"] is None),
                  f"run {rid} has no Calendar result")
            return
        ref = {"size": str(len(expected)), "hash": hashlib.sha256(expected).hexdigest()}
        terminal = view["terminal"]
        check(terminal["cause"] == "succeeded" and terminal["decisive"][1] == "1" and terminal["sink"] == ref,
              "Calendar effect owns the exact terminal result")
        check([r["key"][1] for r in view["receipts"]] == ["0", "1"] and view["receipts"][1]["output"] == ref,
              "Calendar result is bound to the effect receipt")
        check(blobs == [expected], f"committed Calendar bytes differ for run {rid}")

    def requests(self):
        return [(r["method"], r["path"], r["body"]) for r in self.api_peer.requests]

    def no_provider(self):
        check(not self.api_peer.requests and not self.tokens.requests, "denial caused provider traffic")


def read_cases(suite, tester):
    items = {"items": [{"id": "dst", "start": "2026-03-08T01:30:00-08:00",
                        "end": "2026-03-08T03:30:00-07:00"}], "nextPageToken": "opaque"}
    busy = {"calendars": {"primary": {"busy": [{"start": FREE["timeMin"], "end": FREE["timeMax"]}]}}}
    query = "calendars/team/events?pageToken=one%3Dtwo&maxResults=1"
    rows = [
        ("calendars", {}, "GET", "users/me/calendarList", b"", items, ("graphql", "{ calendarList }"), direct.READER),
        ("events", {"calendar": "team/one"}, "GET", PATH, b"", items,
         ("graphql", "query { events }", body({"calendar": "team/one"})), direct.READER),
        ("event", {"calendar": "team/one", "id": "event/two"}, "GET", EVENT, b"", items,
         ("graphql", "{ event }", body({"calendar": "team/one", "id": "event/two"})), direct.READER),
        ("free_busy", {"body": body(FREE)}, "POST", "freeBusy", compact(FREE), busy,
         ("graphql", "{ freeBusy }", body({"input": FREE})), direct.READER),
        ("raw_read", {"method": "GET", "access": "read", "path": query}, "GET", query, b"", items,
         ("raw-api", "GET", query, "read"), direct.READER),
        ("raw_read", {"method": "GET", "access": "auto", "path": query}, "GET", query, b"", items,
         ("raw-api", "GET", query, "auto"), direct.READER),
        ("raw_read", {"method": "GET", "access": "write", "path": query}, "GET", query, b"", items,
         ("raw-api", "GET", query, "write"), direct.WRITER),
    ]
    for idx, (op, operands, method, path, payload, response, direct_words, scopes) in enumerate(rows):
        with Case(suite, tester, f"read-{idx}") as c:
            c.seed(scopes)
            c.api_peer = c.api(direct.answer(response))
            if idx == 0:
                listing = c.cli(["connector", "calendar", "--help", "--operations"])
                listed = re.findall(r"^  noko\.connector\.calendar\.(\S+)  ", listing.decode(), re.MULTILINE)
                check(len(listed) == 10 and set(listed) == {"calendars", "events", "event", "free_busy", "create", "update", "delete",
                                      "raw_read", "raw_write", "raw_delete"}, "all ten saved operations discoverable")
                blocks = []
                for word in listed:
                    help_ = c.cli(["connector", "calendar", word, "--help", "--operation"])
                    check(f"--connector-grant calendar.{word}@fixture".encode() in help_
                          and b"    fields:  " in help_, "exact operation help")
                    blocks.append(help_)
                check(listing == b"".join(blocks), "listing contains only individual Calendar help blocks")
            token = c.register(op, operands)
            c.review(op, token, ok=False)
            c.workflow(op, 11, token, ok=False, grant=f"calendar.delete@{ACCOUNT}")
            c.no_provider()
            c.workflow(op, 12, token)
            response_bytes = compact(response) + b"\n"
            c.result(12, response_bytes)
            c.workflow(op, 12)
            c.result(12, response_bytes)
            c.workflow(op, 12, ok=False, authorization=False)
            check(c.requests() == [(method, BASE + path, payload)], "one intended Calendar read across reopen")
            out, _ = c.finish(c.start("run", port=c.api_peer.port, args=["--account", ACCOUNT, *direct_words]))
            check(out.encode() == response_bytes and c.requests() == [(method, BASE + path, payload)] * 2,
                  "direct/GraphQL projection matches saved wire and output bytes")
            check(not c.tokens.requests, "fresh read did not renew")


def write_cases(suite, tester):
    row = {"summary": "changed"}
    rows = [
        ("create", {"calendar": "team/one", "body": body(CREATE)}, "POST", PATH, None),
        ("update", {"calendar": "team/one", "id": "event/two", "body": body(row)}, "PATCH", EVENT, compact(row)),
        ("delete", {"calendar": "team/one", "id": "event/two"}, "DELETE", EVENT, b""),
        ("raw_write", {"method": "PATCH", "path": "calendars/team/events/E?sendUpdates=none&conferenceDataVersion=1",
                       "access": "write", "body": body(row)}, "PATCH",
         "calendars/team/events/E?sendUpdates=none&conferenceDataVersion=1", compact(row)),
        ("raw_write", {"method": "PUT", "path": "calendars/team/events/E", "access": "write", "body": body(row)},
         "PUT", "calendars/team/events/E", compact(row)),
        ("raw_write", {"method": "POST", "path": "freeBusy", "access": "write", "body": body(FREE)},
         "POST", "freeBusy", compact(FREE)),
        ("raw_delete", {"method": "DELETE", "path": "calendars/team/events/E", "access": "write"},
         "DELETE", "calendars/team/events/E", b""),
    ]
    for idx, (op, operands, method, path, exact) in enumerate(rows):
        with Case(suite, tester, f"write-{idx}") as c:
            c.seed(direct.WRITER)
            peer_state = {"sibling": {"summary": "untouched"}, path.split("?")[0]: {"summary": "old"}}
            expected_result = b"null\n" if method == "DELETE" else b'{"id":"fixture-E","kind":"calendar#event"}\n'
            changed = []

            def effect(request):
                got = request["path"].removeprefix(BASE).split("?")[0]
                changed.append(got)
                if request["method"] == "DELETE":
                    peer_state.pop(got, None)
                    return direct.reply(204)
                peer_state[got] = json.loads(request["body"])
                return direct.reply(body=expected_result[:-1])

            c.api_peer = c.serve(direct.API, effect)
            token = c.register(op, operands)
            c.review(op, token, step="missing", ok=False)
            c.review(op, token, step="start", ok=False)
            c.review(op, token, "--body", "{}", ok=False)
            other = c.register(op, operands, name="other")
            approval, frozen = c.review(op, token)
            if exact is None:
                values = json.loads(frozen)
                uuid = values["conferenceData"]["createRequest"]["requestId"]
                check(direct.UUID4.fullmatch(uuid), "Meet ID is a UUID v4 generated at review")
                expected_create = json.loads(body(CREATE))
                expected_create["conferenceData"]["createRequest"]["requestId"] = uuid
                check(frozen == compact(expected_create), "only Meet ID changed")
            else:
                check(frozen == exact, "saved change bytes match direct wire")
            c.status(op, approval, "Ready")
            c.workflow(op, 20, token, ok=False)
            c.workflow(op, 21, other, approval, ok=False)
            c.workflow(op, 22, token, {**approval, "Confirmation": "0" * 64}, ok=False)
            c.workflow(op, 23, token, approval, extra=("--connector-target", "foreign"), ok=False)
            c.no_provider()
            c.workflow(op, 24, token, approval)
            check(c.requests() == [(method, BASE + path, frozen)], "one exact reviewed mutation")
            key = path.split("?")[0]
            check(changed == [key] and peer_state["sibling"] == {"summary": "untouched"} and
                  (key not in peer_state if method == "DELETE" else peer_state[key] == json.loads(frozen)),
                  "only the selected Calendar resource changed")
            receipt = c.status(op, approval, "Applied")
            check(receipt["Result SHA-256"] == hashlib.sha256(expected_result).hexdigest(), "receipt ties to exact result")
            check(not c.artifact(approval, ".body").exists(), "spent private body removed")
            c.result(24, expected_result)
            c.workflow(op, 24, approval=approval)
            c.result(24, expected_result)
            c.workflow(op, 24, approval=approval, authorization=False, ok=False)
            c.workflow(op, 25, token, approval, ok=False)
            check(len(c.requests()) == 1 and not c.tokens.requests, "reopen and reapply issue no requests")


def denials(suite, tester):
    with Case(suite, tester, "denials") as c:
        c.seed(direct.READER)
        c.api_peer = c.api()
        token = c.register("update", {"calendar": "primary", "id": "E", "body": body({"summary": "new"})})
        c.review("update", token, ok=False)
        malformed = [
            source("bad", "raw_read", {"method": "GET", "path": "calendars/primary?access_TOKEN=x", "access": "read"}),
            source("bad", "raw_write", {"method": "GET", "path": "calendars/primary", "access": "write"}),
            source("bad", "update", {"calendar": "primary", "id": "E", "body": {"param": "x"}}),
            source("bad", "calendars", {}, version=2),
            source("bad", "calendars", {}, account="bad@alias"),
            source("bad", "event", {"calendar": "primary", "id": "E"}).replace(b'"id":"E"', b'"id":"E","\\u0069d":"other"'),
        ]
        for text in malformed:
            c.register("", {}, plan=text, ok=False)
        invalid_body = c.register("update", {"calendar": "primary", "id": "E", "body": '{"a":1,"a":2}'}, name="body")
        c.review("update", invalid_body, ok=False)
        invalid_free = c.register("free_busy", {"body": body({**FREE, "calendarExpansionMax": 51})}, name="free")
        c.workflow("free_busy", 18, invalid_free, ok=False)
        c.seed(direct.WRITER + [direct.P + "drive.file"])
        c.review("update", token, ok=False)
        c.seed(direct.WRITER)
        approval, frozen = c.review("update", token)
        c.artifact(approval, ".body").write_bytes(frozen.replace(b"new", b"bad"))
        c.workflow("update", 19, token, approval, ok=False)
        c.artifact(approval, ".body").write_bytes(frozen)
        c.seed(direct.WRITER, secrets=direct.REPLACEMENT)
        c.workflow("update", 20, token, approval, ok=False)
        c.status("update", approval, "", ok=False)
        c.no_provider()
        replacement, _ = c.review("update", token)
        c.api_peer.script = [direct.answer({"id": "E"})]
        c.workflow("update", 21, token, replacement)
        c.result(21, b'{"id":"E"}\n')
        c.workflow("update", 21, approval=replacement)
        check(len(c.requests()) == 1, "replacement needs its own review and executes once")


def transitions(suite, tester):
    scenarios = [
        ("retry", [direct.reply(429, headers=[("Retry-After", "0")]), direct.answer({"id": "E"})], 2, "Applied"),
        ("renew", [direct.reply(401), direct.answer({"id": "E"})], 2, "Applied"),
        ("renew-scope-change", [direct.reply(401)], 1, "Rejected"),
        ("retry-exhausted", [direct.reply(429, headers=[("Retry-After", "0")])], 4, "Rejected"),
        ("redirect", [direct.reply(307, headers=[("Location", "https://not-allowed.invalid/")])], 1, "Rejected"),
        ("unread", [direct.reply(body=b'{"id":"E"}', cut_after=3)], 1, "Accepted_Unread"),
        ("lost", [direct.reply(close=True)], 1, "Unknown"),
        ("server-error", [direct.reply(503)], 1, "Unknown"),
        ("oversize", [direct.reply(body=b'{"x":"' + b'a' * 65528 + b'"}')], 1, "Accepted_Unread"),
    ]
    for name, script, count, status in scenarios:
        with Case(suite, tester, name) as c:
            c.seed(direct.WRITER)
            c.api_peer = c.api(*script)
            token = c.register("create", {"calendar": "primary", "body": body(CREATE)})
            approval, frozen = c.review("create", token)
            if name.startswith("renew"):
                refresh = {"access_token": "canary-access-1", "expires_in": 3599, "token_type": "Bearer"}
                if name == "renew-scope-change":
                    refresh["scope"] = " ".join(direct.READER)
                c.tokens.script = lambda _: direct.answer(refresh)
            c.workflow("create", 30, token, approval, ok=status == "Applied")
            check(c.requests() == [("POST", BASE + "calendars/primary/events", frozen)] * count,
                  "bounded retries used identical bytes and the same Meet ID")
            check(len(c.tokens.requests) == (1 if name.startswith("renew") else 0), "only one definitive 401 renewed")
            if name == "renew":
                check(c.api_peer.header_values("authorization") == [[direct.BEARER], [direct.BEARER1]], "bound renewal")
            c.status("create", approval, status)
            c.workflow("create", 30, approval=approval, ok=None)
            c.workflow("create", 31, token, approval, ok=False)
            if status == "Applied":
                c.result(30, b'{"id":"E"}\n')
            elif status != "Rejected":
                c.result(30, None)
            check(len(c.requests()) == count, "reopen never repeats a submitted change")


def races_and_cuts(suite, tester):
    with Case(suite, tester, "race") as c:
        c.seed(direct.WRITER)
        c.api_peer = c.api(direct.answer({"id": "E"}))
        token = c.register("update", {"calendar": "primary", "id": "E", "body": body({"summary": "once"})})
        approval, _ = c.review("update", token)
        with ThreadPoolExecutor(max_workers=2) as race:
            futures = [race.submit(c.workflow, "update", rid, token, approval, ok=None) for rid in (40, 41)]
            for future in futures:
                future.result()
        check(len(c.requests()) == 1, "one exclusive approval winner across processes")
        c.status("update", approval, "Applied")
        # The session exporter refuses native effects even when the workflow
        # succeeded. Bind the exact stored bytes to the winner's sink instead.
        expected = b'{"id":"E"}\n'
        results = {rid: [file.read_bytes() for file in c.job.host(rid).glob("r-*")] for rid in (40, 41)}
        winners = [rid for rid, blobs in results.items() if blobs == [expected]]
        check(len(winners) == 1 and sum(map(len, results.values())) == 1,
              "only the physical winner can publish the checked successful result")
        c.result(winners[0], expected)
        loser, = results.keys() - set(winners)
        denied = subprocess.run([c.job.binary, "session", "result", str(loser), "--store", str(c.job.runs)],
                                env=c.job.bare_env, capture_output=True, timeout=30)
        private(denied)
        check(denied.returncode != 0 and not denied.stdout, "the losing update cannot export a result")
    with Case(suite, tester, "after-sync-during-submission") as c:
        c.seed(direct.WRITER)
        arrived = threading.Event()

        def hold(_):
            arrived.set()
            return direct.reply(silent=True)

        c.api_peer = c.serve(direct.API, hold)
        token = c.register("create", {"calendar": "primary", "body": body(CREATE)})
        approval, frozen = c.review("create", token)
        c.workflow("create", 42, token, approval, kill_after=arrived)
        check(c.requests() == [("POST", BASE + "calendars/primary/events", frozen)], "one effect reached the peer")
        check(c.artifact(approval, ".claim").is_file() and not c.artifact(approval, ".receipt").exists(),
              "durable claim survived before the result receipt")
        c.status("create", approval, "Unknown")
        c.workflow("create", 42, approval=approval, ok=False)
        c.workflow("create", 43, token, approval, ok=False)
        c.result(42, None)
        check(len(c.requests()) == 1, "crash recovery did not repeat the possibly applied mutation")

    with Case(suite, tester, "after-family-receipt") as c:
        c.seed(direct.WRITER)
        c.api_peer = c.api(direct.answer({"id": "E"}))
        token = c.register("update", {"calendar": "primary", "id": "E", "body": body({"summary": "once"})})
        approval, frozen = c.review("update", token)
        c.workflow("update", 42, token, approval, cut_after_receipt=True)
        c.status("update", approval, "Applied")
        c.workflow("update", 42, approval=approval, ok=False)
        c.result(42, None)
        check(c.requests() == [("PATCH", BASE + "calendars/primary/events/E", frozen)],
              "a family receipt alone cannot reconstruct the missing host result")

    for name, cut, leaves_effect in [
        ("before-claim", "catalog_after_create", False), ("after-journal-receipt", "after_receipt_commit:2", True),
    ]:
        with Case(suite, tester, name) as c:
            c.seed(direct.WRITER)
            c.api_peer = c.api(direct.answer({"id": "E"}))
            args = {"calendar": "primary", "id": "E", "body": body({"summary": "original"})}
            token = c.register("update", args)
            approval, frozen = c.review("update", token)
            c.workflow("update", 42, token, approval, crash=cut)
            check(len(c.requests()) == int(leaves_effect), "correct cut effect count")
            c.status("update", approval, "Applied" if leaves_effect else "Ready")
            if leaves_effect:
                c.result(42, b'{"id":"E"}\n')
            replacement = source("fixture", "update", {**args, "body": body({"summary": "replacement"})})
            check(c.job.update("fixture", replacement, token, params=(), deps=()) != token, "catalog head advanced")
            c.workflow("update", 42, approval=approval)
            c.result(42, b'{"id":"E"}\n')
            check(c.requests() == [("PATCH", BASE + "calendars/primary/events/E", frozen)], "recovery uses pinned source once")
            c.artifact(approval, ".receipt").write_bytes(b"truncated")
            c.workflow("update", 42, approval=approval, ok=False)
            check(len(c.requests()) == 1, "corrupt authenticated evidence refuses terminal reopen")


def main(args):
    if len(args) != 4:
        raise SystemExit(__doc__)
    noko, tester, driver, root = map(lambda path: Path(path).resolve(), args)
    suite = direct.Run(driver, noko, root)
    read_cases(suite, tester)
    write_cases(suite, tester)
    denials(suite, tester)
    transitions(suite, tester)
    races_and_cuts(suite, tester)
    print("Saved Calendar offline journeys passed")


if __name__ == "__main__":
    main(sys.argv[1:])
