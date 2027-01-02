"""Offline reviewed Gmail draft gate.

Usage: python3 -B tests/catalogparity/gmail_draft.py NOKO NOKO_TEST GMAIL_DRIVER ROOT
NOKO_TEST is the cmd/noko test binary with RUNHOST_DRIVER enabled and the
gmail_draft_loopback_workflow test available. GMAIL_DRIVER is the existing
tests/gmail_read/driver credential seeder. ROOT is a new private directory.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
from email import message_from_bytes, policy
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import threading
import time

REPO = Path(__file__).resolve().parents[2]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, REPO / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


gmail = load("gmail_read_peer", "tests/gmail_read/check.py")
catalog = load("catalog_process_peer", "tests/catalog_durable/process_check.py")

ACCOUNT = "draft-review"
MAIL = b'{"from":"sender@example.test","to":["reader@example.test"],"subject":"Draft review","text":"Private body example"}'
MAIL_HASH = hashlib.sha256(MAIL).hexdigest()
SCOPES = gmail.GMAIL_SCOPE + " " + gmail.P + "gmail.compose"
DRAFT_PATH = "/gmail/v1/users/me/drafts"
END = "following literal completed"
GMAIL_READY = "ready"


def source(name, digest=MAIL_HASH, end=END):
    return json.dumps({
        "format": "noko-plan-2", "id": name, "entryStepId": "seed",
        "nodes": [
            {"id": "seed", "kind": "literal", "text": "ready"},
            {"id": "draft", "kind": "native",
             "native": {"op": "gmail.draft_create", "account": ACCOUNT, "mailSha256": digest}},
            {"id": "end", "kind": "literal", "text": end},
        ],
        "steps": [{"id": "seed", "nodeId": "seed"}, {"id": "draft", "nodeId": "draft"}, {"id": "end", "nodeId": "end"}],
        "transitions": [{"fromStepId": "seed", "target": {"kind": "local", "toStepId": "draft"}},
                        {"fromStepId": "draft", "target": {"kind": "local", "toStepId": "end"}}],
    }, separators=(",", ":")).encode()


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def scrubbed(output):
    for value in (b"Private body example", b"sender@example.test", b"reader@example.test", b"canary-"):
        require(value not in output, "private mail or credential bytes reached output")


class Scenario(gmail.Case):
    def __init__(self, peers, binary, tester, name):
        super().__init__(peers, name)
        self.tester = tester
        self.job = None
        self.binary = binary

    def prepare(self):
        self.job = catalog.Job(self.dir, "gmail", str(self.binary), str(self.tester), self.name)
        self.home = Path(self.job.env["HOME"])
        base = self.home / ".noko"
        base.mkdir(mode=0o700)
        app = base / "nokoapp"
        app.mkdir(mode=0o700)
        self.store = app / "credentials"
        self.intents = app / "gmail-draft-intents"
        self.job.cat_ok("init")
        self.seed()
        self.script = lambda _: gmail.json_reply({"id": "draft-123", "message": {
            "id": "m1", "threadId": "t1", "labelIds": ["DRAFT"],
        }})

    def close(self):
        try:
            super().close()
        finally:
            if self.job is not None:
                self.job.close()

    def seed(self, scopes=SCOPES, expiry=None):
        self.put(account=ACCOUNT, scopes=scopes, expires_at=expiry)

    def cli(self, args, mail=None, expected=0):
        p = subprocess.run([self.job.binary, *args], input=mail, capture_output=True,
                           cwd=self.job.dir / "cwd", env=self.job.env, timeout=30, pass_fds=self.job.fds)
        require((p.returncode == expected) if expected is not None else (p.returncode != 0),
                f"CLI {args[:3]} returned {p.returncode}, expected {expected}: {p.stderr[:180]!r}")
        scrubbed(p.stdout + p.stderr)
        return p.stdout

    def register(self, name="review", digest=MAIL_HASH, plan=None):
        if plan is None:
            plan = source(name, digest)
        registered = json.loads(self.cli(["workflow", "register", "-", "--output", "json"], mail=plan))
        require(registered["id"] == name, "workflow register stores the named definition")
        token = json.loads(self.cli(["workflow", "catalog", "show", name]))["snapshot"]
        require(token.endswith(f"/{name}/1"), "expected real catalog snapshot")
        exported = self.cli(["workflow", "catalog", "export", name, token])
        require(json.loads(exported) == json.loads(plan), "export preserves the reviewed workflow")
        scrubbed(exported)
        return token

    def arguments(self, verb, intent_args=(), account=ACCOUNT):
        return ["connector", "gmail", "draft_create", "--account", account, "--grant", "draft_create",
                verb, *intent_args]

    def preview(self, token, mail=MAIL, expected=0):
        out = self.cli(self.arguments("--plan", ("--snapshot", token, "--step", "draft", "--mail", "-")),
                       mail=mail, expected=expected)
        if expected != 0:
            return
        result = json.loads(out)
        require(result["account"] == ACCOUNT and result["operation"] == "draft_create" and result["step"] == "draft",
                "preview names the reviewed operation")
        require(result["mailSha256"] == MAIL_HASH, "preview names the exact source mail")
        require(re.fullmatch("[0-9a-f]{32}", result["id"]) is not None, "random ID has canonical encoding")
        require(re.fullmatch("[0-9a-f]{64}", result["confirmation"]) is not None, "confirmation is canonical")
        require(int(time.time()) < result["expiresAt"] <= int(time.time()) + 300, "bounded expiry")
        body = self.body(result).read_bytes()
        require(hashlib.sha256(body).hexdigest() == result["requestSha256"], "digest commits to exact frozen body")
        require((self.body(result).stat().st_mode & 0o777) == 0o600, "body owner-only")
        return result

    def body(self, approval):
        return self.intents / (approval["id"] + ".body-v1")

    def status(self, approval, state, account=ACCOUNT, expected=0):
        out = self.cli(self.arguments("--status", (approval["id"],), account), expected=expected)
        if expected != 0:
            return
        value = json.loads(out)
        require(value["status"] == state and value["id"] == approval["id"], f"expected local status {state}")
        if state == "created":
            require(value["draftId"] == "draft-123", "checked receipt has only the safe draft ID")
        else:
            require("draftId" not in value, "without a receipt there is no provider ID")

    def run_args(self, rid, approval, token=None, extra=(), grant=f"gmail.draft_create@{ACCOUNT}"):
        args = ["run" if token else "resume", "--store", str(self.job.runs), "--run-id", str(rid)]
        if token:
            args += ["--catalog-snapshot", token]
        args += ["--authorize-launch", "--connector-grant", grant,
                 "--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"], *extra]
        return args

    def workflow(self, args, crash=None, cut_at_dial=False, closed_stdout=False, kill_after=None, timeout=35):
        env = dict(self.job.env, OTEL_SDK_DISABLED="true", NO_COLOR="1",
                   GMAIL_DRAFT_WORKFLOW_ARGS="\n".join(args),
                   GMAIL_DRAFT_MAIL_PORT=str(self.gmail.port), GMAIL_DRAFT_TOKEN_PORT=str(self.google.port),
                   GMAIL_DRAFT_MAIL_CA=str(self.run.pki[gmail.GMAIL].ca_pem),
                   GMAIL_DRAFT_TOKEN_CA=str(self.run.pki[gmail.GOOGLE].ca_pem))
        if crash:
            env["RH_CRASH_POINT"] = crash
        if cut_at_dial:
            env["GMAIL_DRAFT_CUT_AT_DIAL"] = "1"
        if closed_stdout:
            env["GMAIL_DRAFT_DROP_OUTPUT"] = "1"
        command = [str(self.tester), "-tests:main.gmail_draft_loopback_workflow"]
        options = dict(env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       pass_fds=self.job.fds, cwd=self.job.dir / "cwd")
        with subprocess.Popen(command, **options) as p:
            try:
                if kill_after is not None:
                    require(kill_after.wait(20), "draft request reached the loopback peer")
                    p.kill()
                out, err = p.communicate(timeout=timeout)
            finally:
                if p.poll() is None:
                    p.kill()
                    p.communicate(timeout=5)
        scrubbed(out + err)
        if crash or cut_at_dial:
            require(p.returncode == 42, f"expected exercised crash cut, got {p.returncode}: {err[:400]!r}")
            return 42, out
        if kill_after is not None:
            require(p.returncode == -9, "fixture worker was interrupted after POST")
            return p.returncode, out
        require(p.returncode == 0, f"Odin harness failed: {err[:500]!r}")
        code = re.search(rb"GMAIL_DRAFT_WORKFLOW_EXIT=(\d+)", err)
        require(code is not None, "workflow produced a real exit status")
        return int(code[1]), out

    def no_effects(self):
        require(not self.gmail.requests and not self.google.requests, "denial/preview had provider effects")

    def result(self, rid, expected, approval, store=None):
        # Each read is a fresh real CLI process without catalog descriptors,
        # using an empty home with no credential or intent files.
        root = store if store is not None else self.job.runs
        p = subprocess.run([self.job.binary, "session", "result", str(rid), "--store", str(root)],
                           stdin=subprocess.DEVNULL, capture_output=True, cwd=self.job.dir / "cwd",
                           env=dict(self.job.bare_env, HOME=str(self.job.dir / "result-home")), timeout=30)
        scrubbed(p.stdout + p.stderr)
        for private in (b"draft-123", b"Draft review", MAIL, approval["id"].encode(),
                        approval["confirmation"].encode()):
            require(private not in p.stdout + p.stderr, "result streams exposed draft material")
        want = (1, b"", b"noko session: error: result unavailable\n") if expected is None else (0, expected, b"")
        require((p.returncode, p.stdout, p.stderr) == want, "result exit and streams must match exactly")
        return p.stdout

    def assert_only_draft(self, frozen=None):
        requests = self.gmail.requests
        require([(r["method"], r["path"]) for r in requests] == [("POST", DRAFT_PATH)],
                "one exact POST; never /send, a retry, upload, or a read")
        if frozen is not None:
            require(requests[0]["body"] == frozen, "wire bytes are the identical reviewed body")
        value = json.loads(requests[0]["body"])
        require(list(value) == ["message"] and list(value["message"]) == ["raw"], "closed wire shape")
        encoded = value["message"]["raw"]
        require(re.fullmatch("[A-Za-z0-9_-]+", encoded) is not None, "unpadded base64url")
        raw = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4))
        message = message_from_bytes(raw, policy=policy.default)
        expected = json.loads(MAIL)
        require(str(message["From"]) == expected["from"] and str(message["To"]) == expected["to"][0] and
                str(message["Subject"]) == expected["subject"] and message.get_content() == expected["text"],
                "Gmail receives exactly the operator's MIME message")
        require(message.get_content_type() == "text/plain" and message["Cc"] is None and message["Bcc"] is None,
                "single recipient and text part")


def local_denials(c):
    c.cli(["connector", "gmail", "--help"])
    c.cli(["connector", "gmail", "draft_create", "--help"])
    c.cli(["connector", "google-service", "projects.list", "--help"])
    c.cli(["connector", "list"])
    c.cli(["gmail", "--help"])
    c.cli(["connector", "gmail", "send", "--help"], expected=2)
    c.cli(["connector", "gmail", "collect"], expected=2)
    c.cli(["connector", "gmail", "draft_create", "--allow-send"], expected=2)
    c.cli(c.arguments("--status", ("0" * 32,)), expected=2)
    token = c.register()
    c.preview(token, mail=MAIL + b" ", expected=3)
    invalid = MAIL[:-1] + b',"attachments":[]}'
    invalid_token = c.register("invalid-mail", hashlib.sha256(invalid).hexdigest())
    c.preview(invalid_token, mail=invalid, expected=3)
    approval = c.preview(token)
    c.status(approval, GMAIL_READY)
    c.status(approval, GMAIL_READY, "other", expected=3)
    c.cli(c.arguments("--status", (approval["id"], "--grant", "draft_create")), expected=2)
    with c.body(approval).open("r+b") as body:
        first = body.read(1)
        body.seek(0)
        body.write(b"!")
    require(c.workflow(c.run_args(1, approval, token))[0] != 0, "tampered frozen request refused")
    c.status(approval, GMAIL_READY, expected=3)
    with c.body(approval).open("r+b") as body:
        body.write(first)
    other = dict(approval, confirmation="a" * 64)
    require(c.workflow(c.run_args(2, other, token))[0] != 0, "confirmation forgery refused")
    require(c.workflow(c.run_args(3, approval, token, grant=f"gmail.collect@{ACCOUNT}"))[0] != 0,
            "read grant cannot create")
    require(c.workflow(c.run_args(4, approval, token, grant=f"google-service.services.enable@{ACCOUNT}"))[0] != 0,
            "Google Service grant cannot use Gmail approval")
    google_plan = json.loads(source("google-service-control"))
    next(n for n in google_plan["nodes"] if n["id"] == "draft")["native"] = {"op": "google-service.services.enable", "account": ACCOUNT,
                                          "project": "123", "service": "example.googleapis.com"}
    google_token = c.register("google-service-control", plan=json.dumps(google_plan).encode())
    require(c.workflow(c.run_args(6, approval, google_token, grant=f"google-service.services.enable@{ACCOUNT}"))[0] != 0,
            "Google Service preview cannot accept the Gmail approval ID and confirmation")
    c.seed()  # A new login with exactly the same account and scopes.
    require(c.workflow(c.run_args(5, approval, token))[0] != 0, "replacement login cannot use approval")
    c.status(approval, GMAIL_READY)
    c.seed(scopes=SCOPES + " " + gmail.P + "gmail.send")
    c.preview(token, expected=3)
    c.no_effects()


def confirmed_literal(c, token, plan, result):
    binding = (c.job.host(11) / "binding").read_bytes()
    receipt = (c.job.host(11) / "receipt").read_bytes()
    journal = (c.job.journal(11) / "journal").read_bytes()
    definition = hashlib.sha256(plan).hexdigest()
    instance = catalog.instance_of(plan, ())
    require(binding[:8] == catalog.MAGIC_NATIVE and binding[catalog.DEF_AT].hex() == definition,
            "native binding names the original definition")
    require((c.job.host(11) / "snapshot").read_bytes() == catalog.snapshot_bytes(token) and
            (c.job.host(11) / "source").read_bytes() == plan and
            (c.job.host(11) / "instance").read_bytes() == instance,
            "saved token, source and instance match revision one")

    view = json.loads(c.cli(c.job.status_args(11)))
    require(view["id"] == "11" and view["snapshot"] == token and
            view["definition"] == view["planRevision"] == definition and view["planInstance"] == instance.hex(),
            "verified status identifies the original selection")
    rows = view["receipts"]
    require(len(rows) == 3 and [row["key"][:4] for row in rows] ==
            [["1", "0", "0", "0"], ["2", "1", "0", "0"], ["3", "2", "0", "0"]] and
            all(row["disposition"] == "success" for row in rows),
            "the literal, draft and final literal closed in order")
    revisions = [int(row["revision"]) for row in rows]
    require(0 < revisions[0] < revisions[1] < revisions[2] == int(view["revision"]),
            "last successful closure determines the final revision")
    terminal = view["terminal"]
    ref = {"size": str(len(result)), "hash": hashlib.sha256(result).hexdigest()}
    require(terminal["cause"] == "succeeded" and terminal["decisive"] == rows[2]["key"] and
            terminal["uncertain"] == [] and terminal["sink"] == rows[2]["output"] == ref,
            "the decisive closure and sink commit to exactly stdout")

    # Independently join the host receipt to the command-header V1 image
    # and recompute its chain using every selected frame.
    require(receipt[:8] == b"NKORCP01" and receipt[8:240] == binding and
            receipt[733:] == catalog.sha(receipt[:733]), "canonical host receipt envelope")
    bound_header = binding[catalog.HDR]
    require(journal[:8] == bound_header[:8] == b"NOKORUN1" and journal[8:10] == b"\x04\x00" and
            bound_header[8:10] == b"\x01\x00" and journal[10:112] == bound_header[10:112] and
            bound_header[112:] == catalog.sha(bound_header[:112]) and
            binding[200:] == catalog.sha(binding[:200]), "journal belongs to the original native binding")
    frame_size, = struct.unpack_from("<H", journal, 10)
    require(frame_size == 1088 and len(journal) == 144 + (revisions[2] - 1) * frame_size + 80,
            "selected journal has exactly the committed revision count")
    chain = catalog.sha(journal[:112])
    require(chain == journal[112:144], "journal header checksum")
    for off in range(144, len(journal) - 80, frame_size):
        frame = journal[off:off + frame_size]
        chain = catalog.sha(chain + frame[:-32])
        require(frame[:8] == b"NOKOREC1" and frame[-32:] == chain, "selected frame checksum")
    seal = journal[-80:]
    require(seal[:8] == b"NOKOEND1" and seal[48:] == catalog.sha(seal[:48]) and
            seal[8:16] == receipt[240:248] == struct.pack("<Q", revisions[2]) and
            seal[16:48] == receipt[248:280] == chain and view["digest"] == chain.hex(),
            "receipt and journal seal identify the same committed revision and chain")
    require(receipt[280:288] == struct.pack("<Q", 11) and
            receipt[485:521] == struct.pack("<I", len(result)) + catalog.sha(result),
            "host receipt names the run and exact sink reference")
    middle = rows[1]["output"]
    serial, step, wave, item, attempt = map(int, rows[1]["key"])
    preimage = (binding[20:92] + struct.pack("<QIIIIQI", 11, serial, step, wave, item, attempt, int(middle["size"])) +
                bytes.fromhex(middle["hash"]))
    intermediate = "r-" + catalog.sha(preimage).hex()
    blob = (c.job.host(11) / intermediate).read_bytes()
    require(b"draft-123" in blob and {"size": str(len(blob)), "hash": catalog.sha(blob).hex()} == middle,
            "the journal commits a distinct intermediate draft result")
    return intermediate


def cut_and_recover(c, end=END, hide_catalog=False):
    result_home = c.job.dir / "result-home"
    result_home.mkdir(mode=0o700)
    plan = source("review", end=end)
    token = c.register(plan=plan)
    approval = c.preview(token)
    frozen = c.body(approval).read_bytes()
    c.workflow(c.run_args(11, approval, token), crash="catalog_after_create")
    c.no_effects()
    c.status(approval, GMAIL_READY)
    updated = c.job.update("review", source("review", end="different head"), token, params=(), deps=())
    require(updated != token, "head advanced after pinning")
    # The entry literal is receipt one. Interrupt after the draft receipt.
    c.workflow(c.run_args(11, approval), crash="after_receipt_commit:2")
    c.status(approval, "created")
    c.assert_only_draft(frozen)
    require(not c.body(approval).exists(), "consumption removed frozen mail")
    prefix_receipt = (c.job.host(11) / "receipt").read_bytes()
    prefix_journal = (c.job.journal(11) / "journal").read_bytes()
    at_cut = catalog.full_inventory(c.job.runs)
    c.result(11, None, approval)
    require(catalog.full_inventory(c.job.runs) == at_cut, "result at the cut left the store intact")
    code, out = c.workflow(c.run_args(11, approval))
    require(code == 0 and b"different head" not in out, "resume used saved snapshot")
    want = end.encode("utf-8")
    if hide_catalog:
        c.job.hide_catalog()
    original = catalog.full_inventory(c.job.runs)
    private = catalog.full_inventory(c.home)
    requests = (list(c.gmail.requests), list(c.google.requests))
    emitted = c.result(11, want, approval)
    c.result(11, want, approval)
    intermediate = confirmed_literal(c, token, plan, emitted)
    require(catalog.full_inventory(c.job.runs) == original and catalog.full_inventory(c.home) == private,
            "fresh exports left the runstore, credentials and intents intact")
    if hide_catalog:
        require(not c.job.config.exists() and not c.job.store.exists(), "catalog stayed inaccessible")
    else:
        damaged = c.job.dir / "result-copy"
        shutil.copytree(c.job.runs, damaged)
        for label, rid, mutate in catalog.native_result_mutations(damaged, 11, intermediate, prefix_receipt, prefix_journal):
            try:
                mutate()
                mutated = catalog.full_inventory(damaged)
                require(mutated != original, "the damage changed the copy")
                c.result(rid, None, approval, store=damaged)
                require(catalog.full_inventory(damaged) == mutated, "the refusal left the damage intact")
                catalog.restore_tree(damaged, c.job.runs)
                require(catalog.full_inventory(damaged) == original, "the copy was restored exactly")
                c.result(11, want, approval, store=damaged)
            except AssertionError as error:
                error.add_note(label)
                raise
        require(catalog.full_inventory(c.job.runs) == original and catalog.full_inventory(damaged) == original and
                catalog.full_inventory(c.home) == private, "damaged and restored exports left both stores intact")
    require((c.gmail.requests, c.google.requests) == requests and not c.google.requests,
            "result reads made no Gmail or OAuth request")
    require(not list(result_home.iterdir()), "result reads left the empty home intact")
    c.assert_only_draft(frozen)


def race(c):
    token = c.register()
    approval = c.preview(token)
    frozen = c.body(approval).read_bytes()
    started, release = threading.Event(), threading.Event()

    def answer(_):
        started.set()
        require(release.wait(20), "race harness released the response")
        return gmail.json_reply({"id": "draft-123"})

    c.script = answer
    with ThreadPoolExecutor(max_workers=1) as pool:
        earlier = pool.submit(c.workflow, c.run_args(21, approval, token))
        try:
            require(started.wait(20), "first ticket reached Gmail")
            require(c.workflow(c.run_args(22, approval, token))[0] != 0, "second ticket refused")
            c.status(approval, "outcome_unknown")
        finally:
            release.set()
        require(earlier.result()[0] == 0, "winner got checked draft receipt")
    c.status(approval, "created")
    c.assert_only_draft(frozen)


def failed_refresh(c):
    c.seed(expiry=int(time.time()) + 1)
    token = c.register()
    c.token = lambda _: gmail.json_reply({"error": "temporarily_unavailable"}, 503)
    approval = c.preview(token)
    c.no_effects()
    c.workflow(c.run_args(31, approval, token))
    require(len(c.google.requests) == 1 and not c.gmail.requests, "refresh failure did not consume or POST")
    c.status(approval, GMAIL_READY)
    c.workflow(c.run_args(31, approval))
    require(len(c.google.requests) == 1 and not c.gmail.requests, "committed refresh failure did not replay")
    c.token = lambda _: gmail.json_reply({"access_token": "canary-wrong-scopes", "expires_in": 3600,
                                         "scope": SCOPES + " " + gmail.P + "gmail.send"})
    c.workflow(c.run_args(32, approval, token))
    require(len(c.google.requests) == 2 and not c.gmail.requests, "OAuth scope widening refused before POST")
    c.status(approval, GMAIL_READY)
    c.token = lambda _: gmail.json_reply({"access_token": "canary-refreshed", "expires_in": 3600,
                                         "scope": " ".join(reversed(SCOPES.split()))})
    require(c.workflow(c.run_args(33, approval, token))[0] == 0, "fresh launch retried after valid refresh")
    require(len(c.google.requests) == 3, "one OAuth exchange per attempt")
    require(gmail.bearer(c.gmail.requests[0]) == "Bearer canary-refreshed", "checked new bearer reached Gmail")
    c.assert_only_draft()


def before_post(c):
    token = c.register()
    approval = c.preview(token)
    c.workflow(c.run_args(41, approval, token), cut_at_dial=True)
    c.no_effects()
    c.status(approval, "outcome_unknown")
    c.workflow(c.run_args(41, approval))
    c.workflow(c.run_args(42, approval, token))
    c.no_effects()


def response_case(c, response, final):
    c.script = lambda _: response
    token = c.register()
    approval = c.preview(token)
    frozen = c.body(approval).read_bytes()
    c.workflow(c.run_args(51, approval, token))
    c.status(approval, final)
    require(not c.body(approval).exists(), "consumed body removed")
    c.workflow(c.run_args(51, approval))
    require(c.workflow(c.run_args(52, approval, token))[0] != 0, "new run cannot reuse approval")
    c.status(approval, final)
    require(not c.google.requests, "draft rejection or loss never refreshes and retries")
    c.assert_only_draft(frozen)


def interrupted_after_post(c):
    arrived, release = threading.Event(), threading.Event()

    def answer(_):
        arrived.set()
        release.wait(20)
        return gmail.json_reply({"id": "draft-123"})

    c.script = answer
    token = c.register()
    approval = c.preview(token)
    try:
        c.workflow(c.run_args(81, approval, token), kill_after=arrived)
    finally:
        release.set()
    c.status(approval, "outcome_unknown")
    c.workflow(c.run_args(81, approval))
    c.assert_only_draft()


def lost_receipt_or_drift(c, drift):
    token = c.register()
    approval = c.preview(token)
    arrived, release = threading.Event(), threading.Event()

    def answer(_):
        arrived.set()
        release.wait(20)
        return gmail.json_reply({"id": "draft-123"})

    c.script = answer
    with ThreadPoolExecutor(max_workers=1) as pool:
        running = pool.submit(c.workflow, c.run_args(91, approval, token))
        try:
            require(arrived.wait(20), "draft request left the worker")
            if drift:
                c.seed()
            else:
                receipt = c.intents / (approval["id"] + ".receipt-v1")
                with receipt.open("xb"):
                    pass
                receipt.chmod(0o600)
        finally:
            release.set()
        require(running.result()[0] != 0, "a reply with a failed publication boundary cannot report success")
    c.status(approval, "outcome_unknown")
    c.workflow(c.run_args(91, approval))
    c.assert_only_draft()

def lost_stdout(c):
    token = c.register()
    approval = c.preview(token)
    c.workflow(c.run_args(61, approval, token), closed_stdout=True)
    c.status(approval, "created")
    c.workflow(c.run_args(61, approval))
    c.assert_only_draft()


def main():
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    binary, tester, seeder, root = map(lambda p: Path(p).resolve(), sys.argv[1:])
    peers = gmail.Run(seeder, binary, root)
    cases = {
        "local_denials": local_denials, "cuts": cut_and_recover, "race": race,
        "cuts_catalog_inaccessible": lambda c: cut_and_recover(c, "雪の確認 café \t\n ", hide_catalog=True),
        "refresh": failed_refresh, "before_post": before_post, "after_post": interrupted_after_post,
        "lost_stdout": lost_stdout, "receipt_fault": lambda c: lost_receipt_or_drift(c, False),
        "login_changed_after_post": lambda c: lost_receipt_or_drift(c, True),
        "unauthorized": lambda c: response_case(c, gmail.json_reply({}, 401), "rejected"),
        "server_error": lambda c: response_case(c, gmail.json_reply({}, 503), "outcome_unknown"),
        "malformed_success": lambda c: response_case(c, gmail.json_reply({"id": "bad/id"}), "outcome_unknown"),
        "lost_reply": lambda c: response_case(c, gmail.reply(close=True), "outcome_unknown"),
        "truncated": lambda c: response_case(c, gmail.json_reply({"id": "draft-123"}, cut_after=1), "outcome_unknown"),
    }
    failures = []
    for name, check in cases.items():
        case = Scenario(peers, binary, tester, name)
        try:
            case.prepare()
            check(case)
            print(f"passed {name}", flush=True)
        except Exception as error:
            error.add_note(f"Gmail draft case {name}")
            failures.append(error)
            print(f"failed {name}", flush=True)
        finally:
            case.close()
    if failures:
        raise ExceptionGroup("Gmail draft scenarios", failures)


if __name__ == "__main__":
    main()
