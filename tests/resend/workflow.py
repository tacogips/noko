"""Offline saved Resend journeys through the actual CLI and private TLS peers."""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
from threading import Barrier, Event

from hook import secret, signed_headers
from peer import ALT_KEY, API_KEY, DOWNLOAD, NOW, Response, compact, email, fixture, writer_policy
from read import EXPIRY, FILE_BYTES, SIGNED_TARGET

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def clean(data):
    for value in (API_KEY, ALT_KEY, "fixture%2Fkey-CANARY", "%72e_encodedCANARY", "SINK_SIGNATURE"):
        assert value.encode() not in data
        assert base64.b64encode(value.encode()) not in data


class Journey:
    def __init__(self, case):
        self.case = case
        self.store = case.home / "runs"
        for part in ("config", "store", "project", "runs"):
            (case.home / part).mkdir(mode=0o700)
        with fixture_fds(case.home) as fds:
            self.command("workflow", "catalog", "init", fds=fds)

    def process(self, args, fds=(), env=None):
        values = self.case.env.copy()
        if fds:
            fd_env(values, fds)
        values.update(env or {})
        return subprocess.Popen(
            [self.case.exe, *map(str, args)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL, cwd=self.case.home, env=values, pass_fds=fds,
        )

    def command(self, *args, fds=(), expected=0, env=None):
        with self.process(args, fds, env) as child:
            return self.finish(child, expected)

    @staticmethod
    def finish(child, expected):
        try:
            out, err = child.communicate(timeout=45)
        except subprocess.TimeoutExpired:
            child.kill()
            child.communicate()
            raise
        if expected == "denied":
            assert child.returncode > 0, (child.returncode, out, err)
        elif expected != "terminal":
            assert child.returncode == expected, (child.returncode, out, err)
        else:
            assert child.returncode >= 0, (child.returncode, out, err)
        clean(out + err)
        return out

    def register(self, name, native, *, step="effect", replace=False, expected=0):
        source = compact({
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                      {"id": "operation", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "start"}, {"id": step, "nodeId": "operation"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": step}}],
        }) + b"\n"
        definition = self.case.home / "project" / (name + ".json")
        definition.write_bytes(source)
        definition.chmod(0o600)
        with fixture_fds(self.case.home) as fds:
            out = self.command("workflow", "register", definition.name, "--output", "json",
                               *(("--overwrite",) if replace else ()), fds=fds, expected=expected)
            if expected != 0:
                return None
            assert json.loads(out)
            snapshot = json.loads(self.command("workflow", "catalog", "show", name, fds=fds))["snapshot"]
            assert self.command("workflow", "catalog", "export", name, fds=fds) == source
        return snapshot

    def preview(self, snapshot, operation, *operands, step="effect", expected=0):
        with fixture_fds(self.case.home) as fds:
            output = self.command("connector", "resend", operation, "--account", "writer", "--grant", operation,
                                  "--plan", "--snapshot", snapshot, "--step", step, *operands,
                                  fds=fds, expected=expected)
        if expected == 0:
            approval = json.loads(output)
            assert approval["operation"] == operation and approval["role"] == "writer"
            return approval

    def arguments(self, verb, rid, authority, snapshot=None):
        args = ["workflow", verb, "--store", self.store, "--run-id", rid]
        if snapshot is not None:
            args += ["--catalog-snapshot", snapshot]
        return [*args, *authority]

    def workflow(self, verb, rid, authority=(), *, snapshot=None, expected=0, env=None):
        args = self.arguments(verb, rid, authority, snapshot)
        if snapshot is not None:
            with fixture_fds(self.case.home) as fds:
                return self.command(*args, fds=fds, expected=expected, env=env)
        return self.command(*args, expected=expected, env=env)

    def results(self, rid):
        root = self.store / f"h-{rid:016x}"
        output = []
        for path in sorted(root.glob("r-*")):
            data = path.read_bytes()
            clean(data)
            assert stat.S_IMODE(path.stat().st_mode) == 0o600
            if data.startswith(b"{"):
                output.append(json.loads(data))
        return output

    def assert_value(self, rid, **fields):
        matches = [value for value in self.results(rid) if all(value.get(k) == v for k, v in fields.items())]
        assert len(matches) == 1, (self.results(rid), fields)


def native(operation, account, **operands):
    return {"op": "resend." + operation, "version": 1, "account": account, **operands}


def grant(operation, account, *more):
    return ["--authorize-launch", "--connector-grant", f"resend.{operation}@{account}", *more]


def writer_grant(operation, approval, path, *more):
    return grant(operation, "writer", "--connector-read-grant", path, "--connector-apply", approval["intent"],
                 "--connector-confirm", approval["confirmation"], *more)


def send_setup(case, j, operation="emails.send", *, contents=None, key=None):
    payload = case.file("workflow-mail.json", email() if contents is None else contents)
    source = native(operation, "writer", input=str(payload), inputSha256=digest(payload))
    snapshot = j.register("send-mail", source)
    direct = ["--input", payload, "--read-grant", payload, "--paid-send"]
    launch = ["--connector-paid-send"]
    if key is not None:
        direct += ["--idempotency-key", key]
        launch += ["--connector-idempotency-key", key]
    approval = j.preview(snapshot, operation, *direct)
    return snapshot, payload, direct, approval, writer_grant(operation, approval, payload, *launch)


def status(case, operation, approval, code=0):
    return json.loads(case.operation(operation, "writer", "--status", approval["intent"], code=code))


def exercise(case):
    j = Journey(case)
    listing = case.command("--help", "--operations").decode()
    help_text = listing.splitlines()
    identifiers = [line.split()[0] for line in help_text if line.startswith("  noko.")]
    syntaxes = [line.removeprefix("    syntax:  ") for line in help_text if line.startswith("    syntax:  ")]
    assert len(identifiers) == len(set(identifiers)) == len(syntaxes) == 16
    details = []
    for identifier, syntax in zip(identifiers, syntaxes, strict=True):
        operation = identifier.removeprefix("noko.connector.resend.")
        assert identifier == "noko.connector.resend." + operation
        assert syntax.startswith(f"noko connector resend {operation} ")
        detail = case.command(operation, "--help", "--operation").decode()
        assert identifier in detail and syntax in detail
        details.append(detail)
    assert "".join(details) == listing
    assert not case.all_requests()
    case.login(writer_policy(case), API_KEY)
    operation = "emails.send"
    case.api.reply = lambda _: Response.json({"id": "workflow-message"}, 202)
    snapshot, path, direct, approval, right = send_setup(case, j, key="workflow-key")
    original = path.read_bytes()
    assert not case.all_requests()
    base = native(operation, "writer", input=str(path), inputSha256=digest(path))
    for changes in ({"version": "1"}, {"version": 2}, {"inputSha256": "F" * 64},
                    {"input": "relative"}, {"grant": operation}, {"inputSha256": "a" * 65}):
        j.register("malformed", base | changes, expected="denied")
    listing = native("domains.list", "reader", limit=100, after="a" * 4096)
    j.register("cursor-bound", listing)
    j.register("cursor-too-long", listing | {"after": "a" * 4097}, expected="denied")
    j.register("limit-too-large", listing | {"limit": 101}, expected="denied")
    j.register("two-cursors", listing | {"before": "b"}, expected="denied")
    for step in ("start", "operation", "absent"):
        j.preview(snapshot, operation, *direct, step=step, expected="denied")
    j.preview(snapshot, operation, *(arg for arg in direct if arg != "--paid-send"), expected="denied")
    other = case.file("wrong.json", original)
    wrong_preview = ["--input", other, "--read-grant", other, "--paid-send"]
    j.preview(snapshot, operation, *wrong_preview, expected="denied")
    for options in (["--snapshot", snapshot], ["--step", "effect"],
                    ["--snapshot", snapshot, "--snapshot", snapshot, "--step", "effect"],
                    ["--snapshot", snapshot, "--step", "effect", "--step", "effect"]):
        with fixture_fds(case.home) as fds:
            j.command("connector", "resend", operation, "--account", "writer", "--grant", operation,
                      *direct, "--plan", *options, fds=fds, expected="denied")
    for rid, bad in enumerate((
        [opt for opt in right if opt != "--connector-paid-send"],
        [other if opt == path else opt for opt in right],
        ["0" * 64 if opt == approval["confirmation"] else opt for opt in right],
        ["mismatched-key" if opt == "workflow-key" else opt for opt in right],
        ["resend.emails.send@reader" if opt == "resend.emails.send@writer" else opt for opt in right],
        [*right, "--connector-create-grant", path],
        [*right, "--connector-paid-send"],
    ), 10):
        j.workflow("run", rid, bad, snapshot=snapshot, expected="denied")
    for rid, clock in ((20, NOW - 1), (21, NOW + 300)):
        j.workflow("run", rid, right, snapshot=snapshot, expected="denied",
                   env={"NOKO_RESEND_FIXTURE_NOW": str(clock)})
    standalone = json.loads(case.operation(operation, "writer", *direct, "--plan"))
    swapped = writer_grant(operation, standalone, path, "--connector-paid-send",
                           "--connector-idempotency-key", "workflow-key")
    j.workflow("run", 22, swapped, snapshot=snapshot, expected="denied")
    case.operation(operation, "writer", *direct, "--apply", approval["intent"],
                   "--confirm", approval["confirmation"], code=3)
    j.workflow("run", 23, right, snapshot=j.register("other", base, step="other-effect"), expected="denied")
    path.write_bytes(original + b"\n")
    j.workflow("run", 24, right, snapshot=snapshot, expected="denied")
    path.write_bytes(original)
    # Keep the old inode allocated while attempting a same-content replacement.
    held = path.with_suffix(".held")
    path.rename(held)
    try:
        case.file(path.name, original)
        j.workflow("run", 25, right, snapshot=snapshot, expected="denied")
    finally:
        os.replace(held, path)
    assert status(case, operation, approval)["state"] == "planned"
    assert not case.all_requests()

    j.workflow("run", 1, right, snapshot=snapshot)
    j.assert_value(1, state="accepted_pending", ids=["workflow-message"], data={"id": "workflow-message"})
    accepted = status(case, operation, approval)
    assert (accepted["state"], accepted["ids"]) == ("accepted_pending", ["workflow-message"])
    j.workflow("status", 1)
    # Replace the catalog head. Resume must use the saved source and coordinate.
    assert j.register("send-mail", base, step="later", replace=True) != snapshot
    j.workflow("resume", 1, expected="denied")
    j.workflow("resume", 1, right)
    j.workflow("resume", 1, right, env={"NOKO_RESEND_FIXTURE_NOW": str(NOW + 300)})
    j.workflow("run", 26, right, snapshot=snapshot, expected="denied")
    case.login(writer_policy(case), "new-fixture-key")
    j.workflow("resume", 1, right, expected="denied")
    assert [(r.method, r.target, r.key, r.body) for r in case.api.requests()] == [
        ("POST", "/emails", "workflow-key", original),
    ]
    assert not case.sink.requests()
    for saved in j.store.rglob("*"):
        if saved.is_file():
            data = saved.read_bytes()
            clean(data)
            assert b"workflow-key" not in data
            assert approval["confirmation"].encode() not in data


def interruptions(case):
    j = Journey(case)
    case.login(writer_policy(case), API_KEY)
    reply = [Response.json({"id": "interruption-message"}, 202)]
    case.api.reply = lambda _: reply[0]
    # The literal commits a receipt but stages no blob. The native result
    # reaches the first result sync and the second receipt commit.
    for rid, cut, expected_before in (
        (1, "after_receipt_commit:1", 0),
        (2, "after_result_sync", 1),
        (3, "after_receipt_commit:2", 1),
    ):
        if rid == 1:
            snapshot, path, direct, approval, right = send_setup(case, j)
        else:
            approval = j.preview(snapshot, "emails.send", *direct)
            right = writer_grant("emails.send", approval, path, "--connector-paid-send")
        before = len(case.api.requests())
        j.workflow("run", rid, right, snapshot=snapshot, expected=42, env={"RH_CRASH_POINT": cut})
        assert len(case.api.requests()) == before + expected_before
        if rid == 2:
            # The family receipt and the staged blob do not prove a host commit.
            assert status(case, "emails.send", approval)["ids"] == ["interruption-message"]
            j.assert_value(rid, state="accepted_pending", ids=["interruption-message"])
            staged = json.loads(j.workflow("status", rid))
            assert staged["terminal"] is None
            active, = staged["active"]
            assert active["phase"] == "dispatched" and active["key"][1] == "1"
            assert [(r["key"][1], r["disposition"]) for r in staged["receipts"]] == [("0", "success")]
            j.workflow("resume", rid, right, expected="denied")
            report = j.workflow("status", rid)
            recovered = json.loads(report.splitlines()[0])
            assert recovered["terminal"]["cause"] == "ambiguous"
            assert recovered["terminal"]["uncertain"] == [active["key"]]
            assert recovered["terminal"]["sink"] is None
            uncertain, = (r for r in recovered["receipts"] if r["key"] == active["key"])
            assert uncertain["disposition"] == "uncertain" and uncertain["output"] is None
        else:
            if rid == 3:
                committed = json.loads(j.workflow("status", rid))
                assert committed["active"] == [] and committed["terminal"]["cause"] == "succeeded"
                literal, native = committed["receipts"]
                assert literal["key"][1] == "0" and native["key"][1] == "1"
                assert native["disposition"] == "success" and native["output"] is not None
                assert committed["terminal"]["decisive"] == native["key"]
                j.workflow("resume", rid, expected="denied")
            resumed = json.loads(j.workflow("resume", rid, right))
            if rid == 3:
                assert resumed["terminal"] == committed["terminal"] and resumed["receipts"] == committed["receipts"]
            j.assert_value(rid, state="accepted_pending", ids=["interruption-message"])
        assert len(case.api.requests()) == before + 1

    # The peer observes the request only after the exclusive durable claim.
    # Stop each child while the peer is holding its response.
    observed, release = Event(), Event()

    def stalled(_):
        observed.set()
        release.wait(15)
        return Response(drop=True)

    case.api.reply = stalled
    before = len(case.api.requests())
    for rid in (4, 5):
        observed.clear()
        release.clear()
        approval = j.preview(snapshot, "emails.send", *direct)
        right = writer_grant("emails.send", approval, path, "--connector-paid-send")
        with fixture_fds(case.home) as fds, j.process(j.arguments("run", rid, right, snapshot), fds) as child:
            try:
                assert observed.wait(15)
                assert (case.app / "resend-v1" / ("claim-" + approval["intent"])).is_file()
                if rid == 4:
                    child.kill()
                    j.finish(child, -9)
                else:
                    child.terminate()
                    release.set()
                    j.finish(child, "terminal")
            finally:
                release.set()
                if child.poll() is None:
                    child.kill()
        assert status(case, "emails.send", approval, code=4)["state"] == "outcome_unknown"
        j.workflow("resume", rid, right, expected="terminal")
        assert not any(row.get("state") == "accepted_pending" for row in j.results(rid))
        assert len(case.api.requests()) == before + rid - 3

    case.api.reply = lambda _: Response(drop=True)
    approval = j.preview(snapshot, "emails.send", *direct)
    right = writer_grant("emails.send", approval, path, "--connector-paid-send")
    j.workflow("run", 6, right, snapshot=snapshot, expected="terminal")
    assert status(case, "emails.send", approval, code=4)["state"] == "outcome_unknown"
    j.workflow("resume", 6, right, expected="terminal")
    assert len(case.api.requests()) == before + 3
    approval = j.preview(snapshot, "emails.send", *direct)
    right = writer_grant("emails.send", approval, path, "--connector-paid-send")
    j.workflow("run", 7, right, snapshot=snapshot, expected="terminal",
               env={"NOKO_RESEND_FIXTURE_FAIL_SYNC": "claim"})
    assert len(case.api.requests()) == before + 3
    assert status(case, "emails.send", approval, code=4)["state"] == "outcome_unknown"
    j.workflow("resume", 7, right, expected="terminal")
    claim = case.app / "resend-v1" / ("claim-" + approval["intent"])
    original = claim.read_bytes()
    claim.write_bytes(bytes((original[0] ^ 1,)) + original[1:])
    j.workflow("resume", 7, right, expected="denied")
    assert len(case.api.requests()) == before + 3
    assert not case.sink.requests()


def race_and_batch(case):
    j = Journey(case)
    case.login(writer_policy(case), API_KEY)
    operation = "emails.batch"
    emails = [email(), email("also@example.com")]
    snapshot, payload, direct, approval, right = send_setup(case, j, operation, contents=emails)
    case.api.reply = lambda _: Response.json({"data": [{"id": "first"}, {"id": "second"}]}, 202)
    start = Barrier(2)

    def launch(rid):
        start.wait(timeout=10)
        j.workflow("run", rid, right, snapshot=snapshot, expected="terminal")

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(launch, (1, 2)))
    assert [(r.target, r.body) for r in case.api.requests()] == [("/emails/batch", payload.read_bytes())]
    assert [v["ids"] for i in (1, 2) for v in j.results(i) if v.get("state") == "accepted_pending"] == [
        ["first", "second"],
    ]
    assert status(case, operation, approval)["ids"] == ["first", "second"]
    case.api.reply = lambda _: Response.json({"data": [{"id": "only-first"}]}, 202)
    partial = j.preview(snapshot, operation, *direct)
    right = writer_grant(operation, partial, payload, "--connector-paid-send")
    j.workflow("run", 3, right, snapshot=snapshot, expected="terminal")
    assert status(case, operation, partial, code=4)["ids"] == ["only-first", ""]
    j.workflow("resume", 3, right, expected="terminal")
    assert len(case.api.requests()) == 2
    assert not case.sink.requests()


def update(case):
    j = Journey(case)
    case.login(writer_policy(case), API_KEY)
    reader = case.policy("reader", "reader", {"sent": ["scheduled-id"]}, {"emails.get": {"bytes": 8192}})
    case.login(reader, "update-reader-key")
    old = ["2027-01-15T08:10:00Z"]
    path = case.file("update.json", {"scheduled_at": "2027-01-15T08:20:00Z"})
    operation = "emails.update"
    case.api.reply = lambda req: Response.json(
        {"id": "scheduled-id", "scheduled_at": old[0], "last_event": "scheduled"}
        if req.method == "GET" else {"id": "scheduled-id"}
    )
    snapshot = j.register("reschedule", native(operation, "writer", id="scheduled-id",
                                              input=str(path), inputSha256=digest(path)))
    direct = ["--input", path, "--read-grant", path, "--id", "scheduled-id",
              "--state-account", "reader", "--state-grant", "emails.get"]
    reader_right = ["--connector-state-account", "reader", "--connector-state-grant", "emails.get"]
    approval = j.preview(snapshot, operation, *direct)
    assert [(r.method, r.target, r.bearer) for r in case.api.requests()] == [
        ("GET", "/emails/scheduled-id", "Bearer update-reader-key"),
    ]
    j.workflow("run", 1, writer_grant(operation, approval, path), snapshot=snapshot, expected="denied")
    case.command("auth", "logout", "--account", "reader")
    j.workflow("run", 2, writer_grant(operation, approval, path, *reader_right),
               snapshot=snapshot, expected="denied")
    case.login(reader, "new-reader-key")
    j.workflow("run", 3, writer_grant(operation, approval, path, *reader_right),
               snapshot=snapshot, expected="denied")
    assert len(case.api.requests()) == 1
    approval = j.preview(snapshot, operation, *direct)
    old[0] = "2027-01-15T08:11:00Z"
    j.workflow("run", 4, writer_grant(operation, approval, path, *reader_right),
               snapshot=snapshot, expected="terminal")
    assert [req.method for req in case.api.requests()] == ["GET", "GET", "GET"]
    approval = j.preview(snapshot, operation, *direct)
    right = writer_grant(operation, approval, path, *reader_right)
    j.workflow("run", 5, right, snapshot=snapshot)
    j.assert_value(5, state="confirmed", ids=["scheduled-id"])
    j.workflow("resume", 5, right)
    assert [req.method for req in case.api.requests()] == ["GET"] * 5 + ["PATCH"]
    assert case.api.requests()[-1].body == path.read_bytes()
    assert not case.sink.requests()


def read_and_verify(case):
    j = Journey(case)
    case.login(writer_policy(case), API_KEY)
    limits = {"domains.get": {"bytes": 8192}, "receiving.attachments.get": {"bytes": 8192},
              "receiving.attachments.download": {"bytes": 8192}}
    case.login(case.policy("reader", "reader", {"domain_ids": ["d-1"], "domains": ["one.example.com"],
                                               "attachments": ["attach"], "received": ["incoming"]},
                           limits, DOWNLOAD), API_KEY)

    def api(req):
        if req.target == "/domains/d-1":
            return Response.json({"id": "d-1", "name": "one.example.com", "status": "verified"})
        if req.target == "/emails":
            return Response.json({"id": "hook-mail-id"}, 202)
        assert req.target == "/emails/receiving/incoming/attachments/attach"
        return Response.json({"id": "attach", "email_id": "incoming", "direction": "received",
                              "size": len(FILE_BYTES), "download_url": DOWNLOAD + SIGNED_TARGET,
                              "expires_at": EXPIRY})

    case.api.reply = api
    case.sink.reply = lambda _: Response(FILE_BYTES)
    snapshot = j.register("domain", native("domains.get", "reader", id="d-1"))
    right = grant("domains.get", "reader")
    j.workflow("run", 1, [*right, "--connector-paid-send"], snapshot=snapshot, expected="denied")
    assert not case.all_requests()
    j.workflow("run", 2, right, snapshot=snapshot)
    j.assert_value(2, id="d-1", status="verified")
    j.workflow("resume", 2, right)

    download = "receiving.attachments.download"
    output = case.app / "new-attachment.bin"
    snapshot = j.register("attachment", native(download, "reader", id="incoming",
                                               attachmentId="attach", output=str(output)))
    right = grant(download, "reader", "--connector-read-grant", "receiving.attachments.get",
                  "--connector-create-grant", output)
    j.workflow("run", 3, ["emails.attachments.get" if x == "receiving.attachments.get" else x for x in right],
               snapshot=snapshot, expected="denied")
    assert len(case.all_requests()) == 1 and not output.exists()
    j.workflow("run", 4, right, snapshot=snapshot)
    j.assert_value(4, bytes=len(FILE_BYTES))
    assert output.read_bytes() == FILE_BYTES
    j.workflow("resume", 4, right)
    j.workflow("run", 5, right, snapshot=snapshot, expected="denied")
    assert [r.target for r in case.sink.requests()] == [SIGNED_TARGET]
    assert all(r.bearer == "Bearer " + API_KEY for r in case.api.requests())

    snapshot, _, _, approval, right = send_setup(case, j)
    j.workflow("run", 6, right, snapshot=snapshot)
    assert status(case, "emails.send", approval)["ids"] == ["hook-mail-id"]
    key = b"independent workflow webhook key"
    case.login(case.policy("hooks", "verifier", {"endpoint": "endpoint-a", "writer_account": "writer"},
                           {"webhooks.verify": {"bytes": 8192}}), secret(key))
    body = case.file("workflow.body", {"type": "email.delivered", "account": "tenant-a",
                                      "endpoint": "endpoint-a", "data": {"email_id": "hook-mail-id"}})
    headers = case.file("workflow.headers", signed_headers(key, "svix", "workflow-event", NOW, body.read_bytes()))
    snapshot = j.register("verify", native("webhooks.verify", "hooks", headers=str(headers),
                                          headersSha256=digest(headers), body=str(body), bodySha256=digest(body)))
    right = grant("webhooks.verify", "hooks", "--connector-headers-grant", headers, "--connector-body-grant", body)
    seen = len(case.all_requests())
    j.workflow("run", 7, [body if x == headers else x for x in right], snapshot=snapshot, expected="denied")
    original = body.read_bytes()
    body.write_bytes(original + b"\n")
    j.workflow("run", 8, right, snapshot=snapshot, expected="denied")
    body.write_bytes(original)
    j.workflow("run", 9, right, snapshot=snapshot)
    j.assert_value(9, event_id="workflow-event", message_id="hook-mail-id", event_type="email.delivered")
    j.workflow("resume", 9, right)
    j.workflow("run", 10, right, snapshot=snapshot, expected="terminal")
    assert not any(row.get("event_id") == "workflow-event" for row in j.results(10))
    assert len(case.all_requests()) == seen
    records = case.app / "resend-v1"
    assert len(list(records.glob("event-*"))) == 1
    for path in records.iterdir():
        data = path.read_bytes()
        clean(data)
        assert secret(key).encode() not in data


if __name__ == "__main__":
    for test in (exercise, interruptions, race_and_batch, update, read_and_verify):
        with fixture(sys.argv[1]) as active:
            test(active)
