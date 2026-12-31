"""Private fixture connections for the publication replay."""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import sys
from urllib.parse import quote, urlencode

ROOT = Path(__file__).resolve().parents[2]
WRIKE = "wrike.tasks.create"
BATCH = "resend.emails.batch"
UPDATE = "resend.emails.update"
DRAFT = "gmail.draft_create"
DRAFT_NOW = "GMAIL_DRAFT_WORKFLOW_NOW"
I64_MAX = (1 << 63) - 1
SCHEDULE = {"original": "2027-01-15T08:10:00Z", "changed": "2027-01-15T08:11:00Z"}


def load(name, relative):
    spec = spec_from_file_location(name, ROOT / relative)
    module = module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def service_modules(family):
    directory = ROOT / "tests" / family
    previous = sys.modules.pop("peer", None)
    sys.path.insert(0, str(directory))
    try:
        peer = load("peer", f"tests/{family}/peer.py")
        workflow = load(f"publication_{family}", f"tests/{family}/workflow.py")
    finally:
        sys.path.remove(str(directory))
        del sys.modules["peer"]
        if previous is not None:
            sys.modules["peer"] = previous
    return peer, workflow


def private_env(env):
    home = Path(env["HOME"])
    env.update(NO_COLOR="1", OTEL_SDK_DISABLED="true")
    for suffix, leaf in (("CONFIG", "config"), ("CACHE", "cache"), ("DATA", "data"), ("STATE", "state")):
        folder = home / "xdg" / leaf
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        env[f"XDG_{suffix}_HOME"] = str(folder)
    return env


class Wrike:
    def __init__(self, stack, root, binary, reader):
        self.lib, self.workflow = service_modules("wrike")
        self.correlated = reader == "correlated"
        self.reply = self.reader = ""
        self.requests = []
        self.on_write = lambda: None
        self.raw = b""
        self.peer = self.lib.Peer(root, self.respond)
        stack.callback(self.peer.close)
        # The existing fixture exposes parsed form fields. Capture the original
        # read as well so alternate encodings cannot pass byte comparison.
        original = self.peer.server.RequestHandlerClass
        owner = self

        class Capture(original):
            def handle_request(self):
                stream = self.rfile

                class Reader:
                    def read(self, size):
                        owner.raw = stream.read(size)
                        return owner.raw

                try:
                    self.rfile = Reader()
                    super().handle_request()
                finally:
                    self.rfile = stream

        self.peer.server.RequestHandlerClass = Capture
        self.cli = self.lib.CLI(binary, root, self.peer)
        self.env = private_env(self.cli.env)
        self.cwd = self.cli.work
        self.cli.login("edit", "writer", [self.lib.entry("tasks.create", "folder", "F")])
        self.direct = []
        self.extra = []
        operands = self.workflow.CREATE.copy()
        fields = [("title", operands["title"])]
        if self.correlated:
            self.cli.login("read", "reader", [self.lib.entry("tasks.list", "folder", "F")], token="wrike-fixture-reader")
            self.direct = ["--reader-account", "read", "--reader-grant", "tasks.list"]
            self.extra = ["--connector-reader-account", "read", "--connector-reader-grant", "tasks.list"]
            operands.update(description="reviewed body", correlation="unique", readerAccount="read", readerGrant="tasks.list")
            fields.append(("description", "reviewed body\n[noko-correlation:unique]"))
        self.frozen = urlencode(fields, quote_via=quote).encode()
        descriptors, self.fds = stack.enter_context(self.workflow.catalog(self.cli))
        self.journey = self.workflow.Journey(self.cli, descriptors, self.fds)
        self.runs = self.journey.runs
        self.snapshot = self.journey.register("publication", "tasks.create", "edit", operands)
        self.approval = self.journey.preview("tasks.create", "edit", self.snapshot, *self.direct)
        self.claim = self.journey.used(self.approval)
        self.binary = binary
        self.args = ["connector", "wrike", "tasks.create", "--account", "edit", "--grant", "tasks.create"]

    def respond(self, call):
        method, route, query, form, bearer, host = call
        expected_bearer = "wrike-fixture-reader" if method == "GET" else self.lib.TOKEN
        if host != self.lib.HOST or bearer != "Bearer " + expected_bearer:
            raise ValueError("Wrike peer received a foreign host or credential")
        self.requests.append((method, route, self.raw, self.reader))
        row = self.lib.row("wrike-task", parentIds=["F"], title=self.workflow.CREATE["title"],
                           description="reviewed body\n[noko-correlation:unique]")
        if method == "GET":
            if not self.correlated or route != "/api/v4/folders/F/tasks" or query != {"pageSize": ["100"]} or form:
                raise ValueError("Wrike correlation read used a foreign route, query or body")
            return 200, {"data": [row] if self.reply == "unique_match" else []}
        if not self.claim.is_file():
            raise ValueError("Wrike mutation arrived before the exclusive claim")
        self.on_write()
        if self.reply == "dropped":
            return self.lib.DROP
        if self.reply == "pending_202":
            return 202, {}
        if self.reply == "matching_200":
            return 200, {"data": [row]}
        return 400, {"fixture": "unexpected mutation"}

    def clock(self, offset):
        return {"NOKO_WRIKE_TEST_NOW": str(self.workflow.NOW + offset)}

    def observed_requests(self):
        # A race can inspect the ledger while respond is holding the peer's
        # lock. The request is appended to both lists before that response waits.
        observed = list(self.requests)
        if [call[:2] for call in self.peer.calls] != [call[:2] for call in observed]:
            raise ValueError("Wrike issued a request outside the expected credential or peer")
        return observed

    def cut(self, barrier):
        return {"NOKO_WRIKE_TEST_CUT": barrier} if barrier in ("after_claim", "after_receipt") else host_cut(barrier)

    def rights(self, exact):
        return self.workflow.grant("tasks.create", "edit", confirmation(self.approval, exact)) + self.extra

    def status_args(self, reconcile):
        return self.args + ["--status", self.approval["id"]] + (self.direct if reconcile else [])


class Resend:
    def __init__(self, stack, binary, family, reader):
        self.lib, workflow = service_modules("resend")
        from fixture_fds import fixture_fds
        self.case = stack.enter_context(self.lib.fixture(binary))
        self.case.env.pop("RESEND_API_KEY", None)
        self.env = private_env(self.case.env)
        self.cwd = self.case.home
        self.binary = binary
        self.journey = workflow.Journey(self.case)
        self.fds = stack.enter_context(fixture_fds(self.case.home))
        self.runs = self.journey.store
        self.reply, self.reader = "", reader
        self.requests = []
        self.errors = []
        self.on_write = lambda: None
        self.case.api.reply = self.respond
        self.case.login(self.lib.writer_policy(self.case), self.lib.API_KEY)
        self.updated = family == UPDATE
        self.op = family.split(".", 1)[1]
        if self.updated:
            policy = self.case.policy("reader", "reader", {"sent": ["scheduled-id"]}, {"emails.get": {"bytes": 8192}})
            self.case.login(policy, "update-reader-key")
            self.payload = self.case.file("update.json", {"scheduled_at": "2027-01-15T08:20:00Z"})
            native = workflow.native(self.op, "writer", id="scheduled-id", input=str(self.payload),
                                     inputSha256=workflow.digest(self.payload))
            self.snapshot = self.journey.register("publication", native)
            self.approval = self.journey.preview(
                self.snapshot, self.op, "--input", self.payload, "--read-grant", self.payload,
                "--id", "scheduled-id", "--state-account", "reader", "--state-grant", "emails.get")
            self.extra = ["--connector-state-account", "reader", "--connector-state-grant", "emails.get"]
        else:
            mail = [self.lib.email(), self.lib.email("also@example.com")]
            self.snapshot, self.payload, _, self.approval, _ = workflow.send_setup(self.case, self.journey, self.op, contents=mail)
            self.extra = ["--connector-paid-send"]
        self.right = workflow.writer_grant
        self.frozen = self.payload.read_bytes()
        self.claim = self.case.app / "resend-v1" / ("claim-" + self.approval["intent"])

    def respond(self, req):
        key = "update-reader-key" if req.method == "GET" else self.lib.API_KEY
        if req.host != "api.resend.com" or req.bearer != "Bearer " + key:
            return self.lib.Response.json({"fixture": "wrong host or credential"}, 403)
        self.requests.append((req.method, req.target, req.body, self.reader))
        if req.method == "GET":
            if not self.updated or req.target != "/emails/scheduled-id" or req.body:
                self.errors.append("foreign state read route or body")
                return self.lib.Response.json({"fixture": "foreign state read"}, 403)
            return self.lib.Response.json({"id": "scheduled-id", "scheduled_at": SCHEDULE[self.reader], "last_event": "scheduled"})
        if not self.claim.is_file():
            self.errors.append("mutation arrived before claim")
            return self.lib.Response.json({"fixture": "mutation arrived before claim"}, 409)
        self.on_write()
        if self.updated and self.reply == "matching_200":
            return self.lib.Response.json({"id": "scheduled-id"})
        if self.reply not in ("partial_202", "full_202"):
            return self.lib.Response.json({"fixture": "unexpected mutation"}, 400)
        ids = ["first"] if self.reply == "partial_202" else ["first", "second"]
        return self.lib.Response.json({"data": [{"id": item} for item in ids]}, 202)

    def observed_requests(self):
        ledger = [(r.method, r.target, r.body) for r in self.case.api.requests()]
        if self.errors:
            raise ValueError(f"Resend peer: {self.errors}")
        if ledger != [r[:3] for r in self.requests] or self.case.sink.requests():
            raise ValueError("Resend issued a request outside the expected credential or peer")
        return list(self.requests)

    def clock(self, offset):
        return {"NOKO_RESEND_FIXTURE_NOW": str(self.lib.NOW + offset)}

    cut = staticmethod(lambda barrier: host_cut(barrier))

    def rights(self, exact):
        return self.right(self.op, confirmation(self.approval, exact), self.payload, *self.extra)

    def status_args(self, reconcile):
        return ["connector", "resend", self.op, "--account", "writer", "--grant", self.op,
                "--status", self.approval["intent"]]


def host_cut(barrier):
    return {"RH_CRASH_POINT": barrier} if barrier else {}


def confirmation(approval, exact):
    if exact:
        return approval
    original = approval["confirmation"]
    return dict(approval, confirmation=("1" if original[0] == "0" else "0") + original[1:])


def draft_issued(approval):
    expiry = approval["expiresAt"]
    if type(expiry) is not int or not 301 <= expiry <= I64_MAX:
        raise ValueError("Gmail approval expiresAt outside invocation clock range")
    return expiry - 300


def draft_sample(approval, offset):
    issued = draft_issued(approval)
    if type(offset) is not int or offset not in (-1, 0, 299, 300) or issued <= -offset:
        raise ValueError("Gmail invocation offset outside publication clock range")
    return issued + offset


class Draft:
    def __init__(self, stack, peers, binaries, name):
        self.lib = load("publication_legacy_draft", "tests/catalogparity/gmail_draft.py")
        self.case = self.lib.Scenario(peers, binaries.noko, binaries.noko_test, name)
        stack.callback(self.case.close)
        self.case.prepare()
        self.cwd = self.case.job.dir / "cwd"
        self.env = private_env(self.case.job.env)
        self.runs, self.fds = self.case.job.runs, tuple(self.case.job.fds)
        self.binary = binaries.noko
        self.tester = binaries.noko_test
        self.snapshot = self.case.register()
        self.approval = self.case.preview(self.snapshot)
        self.frozen = self.case.body(self.approval).read_bytes()
        self.claim = self.case.intents / (self.approval["id"] + ".consumed-v1")
        self.case.script = self.respond
        self.reply = self.reader = ""

    def respond(self, req):
        if not self.claim.is_file():
            return self.lib.gmail.json_reply({"fixture": "mutation arrived before consumption"}, 409)
        if self.reply == "draft_created":
            return self.lib.gmail.json_reply({"id": "draft-id", "message": {"id": "m1"}})
        return self.lib.gmail.json_reply({"fixture": "unexpected mutation"}, 400)

    def runner(self, args):
        env = {"GMAIL_DRAFT_WORKFLOW_ARGS": "\n".join(args),
               "GMAIL_DRAFT_MAIL_PORT": str(self.case.gmail.port), "GMAIL_DRAFT_TOKEN_PORT": str(self.case.google.port),
               "GMAIL_DRAFT_MAIL_CA": str(self.case.run.pki[self.lib.gmail.GMAIL].ca_pem),
               "GMAIL_DRAFT_TOKEN_CA": str(self.case.run.pki[self.lib.gmail.GOOGLE].ca_pem)}
        return [self.tester, "-tests:main.gmail_draft_loopback_workflow"], env

    def observed_requests(self):
        if self.case.google.requests:
            raise ValueError("Gmail workflow issued an unexpected token request")
        ledger = self.case.gmail.requests
        if any(self.lib.gmail.bearer(r) != "Bearer canary-access-0" for r in ledger):
            raise ValueError("Gmail workflow used a foreign bearer")
        return [(r["method"], r["path"], r["body"], "") for r in ledger]

    def status_args(self, reconcile):
        return self.case.arguments("--status", (self.approval["id"],))

    def rights(self, exact):
        a = confirmation(self.approval, exact)
        return ["--authorize-launch", "--connector-grant", f"gmail.draft_create@{self.lib.ACCOUNT}",
                "--connector-apply", a["id"], "--connector-confirm", a["confirmation"]]

    @staticmethod
    def clock(offset):
        return {}

    def invocation_clock(self, offset):
        return {DRAFT_NOW: str(draft_sample(self.approval, offset))}

    @staticmethod
    def cut(barrier):
        return {"GMAIL_DRAFT_CUT_AT_DIAL": "1"} if barrier == "draft_dial" else host_cut(barrier)
