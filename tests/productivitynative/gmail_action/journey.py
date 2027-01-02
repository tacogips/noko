"""Saved Gmail through real CLI, catalog, OAuth transport, workers and journal.

The coordinator runs this on Darwin. It builds a private test copy, rewiring only
transport endpoints, fixture time, and the synthetic sign-in command.
"""
import argparse
import base64
from copy import deepcopy
from concurrent.futures import ThreadPoolExecutor
from email import message_from_bytes, policy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Event
from urllib.parse import quote

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/catalogparity"))
import gmail_collection as fixture
spec = importlib.util.spec_from_file_location("mailbox_fixture", ROOT / "tests/gmail_write/mailbox.py")
mailbox_peer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mailbox_peer)

API = "/gmail/v1/users/me/"
SCOPES = {
    "reader": fixture.GMAIL_SCOPE,
    "draft": fixture.GMAIL_SCOPE + " https://www.googleapis.com/auth/gmail.compose",
    "sender": fixture.GMAIL_SCOPE + " https://www.googleapis.com/auth/gmail.compose https://www.googleapis.com/auth/gmail.send",
    "threads": fixture.GMAIL_SCOPE + " https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.insert",
    "box": "https://mail.google.com/",
}
MAIL = b'{"from":"sender@example.invalid","to":["recipient@example.invalid"],"subject":"Saved Gmail fixture","text":"synthetic text"}'
RAW = b"From: sender@example.invalid\r\nTo: recipient@example.invalid\r\nSubject: Raw example\r\n\r\nbody"
MAIL_HASH = hashlib.sha256(MAIL).hexdigest()
RAW_HASH = hashlib.sha256(RAW).hexdigest()
REPLY = ("messages/m1?format=metadata&metadataHeaders=Message-ID&metadataHeaders=References&"
         "metadataHeaders=Subject&fields=id%2CthreadId%2Cpayload%28headers%29")
FORWARD = "messages/m1?format=raw&fields=id%2Craw"
MESSAGE = {"id": "m1", "threadId": "t1", "labelIds": ["INBOX"], "snippet": "fixture"}
DRAFT = {"id": "d1", "message": MESSAGE}
EXPECTED = ["--authorize-launch"]
CREATE = "--connector-create-grant"
STORE_READ = "--connector-store-read"


def compile_fixture(at, binary, log, env):
    cmd = fixture.stage(at)
    auth = cmd / "gmail_action_authority_darwin.odin"
    text = auth.read_text()
    auth.unlink()
    text = fixture.replace_once(text, 'import "core:crypto/sha2"',
                                'import "core:crypto/sha2"\nimport "core:crypto/cert_store"')
    text = fixture.replace_once(text, "gmail_action_clients :: proc(mail, token: ^transport.Client) -> bool {",
                                """gmail_action_clients :: proc(mail, token: ^transport.Client) -> bool {
	// The calls borrow test state until this one CLI process exits.
	cert_store.init(&gmail_action_fixture_roots)
	if !gmail_fixture_setup(&gmail_action_fixture_setup, &gmail_action_fixture_roots, &gmail_action_fixture_grants) {return false}""")
    text += """
gmail_action_fixture_setup: transport.Test_Setup
gmail_action_fixture_roots: cert_store.Store
gmail_action_fixture_grants: [2]transport.Test_Grant
"""
    for name in ("gmail_family", "auth_family"):
        text = fixture.replace_once(text, "{hosts = " + name + ".hosts}",
                                    "{hosts = " + name + ".hosts, test = &gmail_action_fixture_setup}")
    auth.write_text(text)
    seed = cmd / "gmail_fixture_darwin.odin"
    text = seed.read_text()
    text = fixture.replace_once(text, "case \"broader\": scopes = rh.GMAIL_READER_SCOPE + \" \" + rh.GMAIL_COMPOSE_SCOPE",
                                'case "fixture-scopes": if len(args) != 3 {return 2}; scopes = args[2]')
    text = fixture.replace_once(text, "if len(args) != 2 {return 2}", "if len(args) < 2 || len(args) > 3 {return 2}")
    seed.write_text(text)
    with log.open("wb") as trace:
        try:
            proc = subprocess.run(["odin", "build", cmd, *fixture.VET, fixture.check_modes.tool(),
                                   "-define:RUNHOST_DRIVER=true", f"-out:{binary}"],
                                  cwd=ROOT, env=env, stdout=trace, stderr=subprocess.STDOUT, timeout=180)
        except subprocess.TimeoutExpired:
            trace.write(b"\nexit=timeout\n")
            raise
        trace.write(f"\nexit={proc.returncode}\n".encode())
    assert proc.returncode == 0, log


class Journey(fixture.Journey):
    def call(self, label, *argv, exit_code=0, fds=(), cut="", input_bytes=None):
        env = dict(self.env, HOME=str(self.home))
        if fds:
            fixture.fd_env(env, fds)
        if cut:
            env["RH_CRASH_POINT"] = cut
        log = self.logs / f"{label}.log"
        try:
            proc = subprocess.run([self.binary, *map(str, argv)], cwd=self.home / "project",
                                  env=env, input=input_bytes if input_bytes is not None else b"",
                                  capture_output=True, pass_fds=fds, timeout=60)
        except subprocess.TimeoutExpired as error:
            log.write_bytes((error.stdout or b"") + (error.stderr or b"") + b"\nexit=timeout\n")
            raise
        log.write_bytes(proc.stdout + proc.stderr + f"\nexit={proc.returncode}\n".encode())
        assert b"canary-workflow-" not in proc.stdout + proc.stderr, log
        assert proc.returncode != 0 if exit_code is None else proc.returncode == exit_code, log
        return proc.stdout

    def sign_in(self, role="reader", label="sign-in"):
        self.call(label, "fixture-seed", fixture.TEST_NOW + 3600, "fixture-scopes", SCOPES[role])

    def register(self, op, operands, name="action", *, exit_code=0, native_override=None):
        native = native_override or {"op": "gmail." + op, "version": 1, "account": "reader", "operands": operands}
        definition = {
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                      {"id": "gmail", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "use", "nodeId": "gmail"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "use"}}],
        }
        original = json.dumps(definition, ensure_ascii=False, separators=(",", ":")).encode()
        with fixture.fixture_fds(self.home) as fds:
            self.call(name + "-register", "workflow", "register", "-", "--output", "json", fds=fds,
                      input_bytes=original, exit_code=exit_code)
            if exit_code != 0:
                return None
            artifact = self.call(name + "-export", "workflow", "catalog", "export", name, fds=fds)
            assert artifact == original
            shown = json.loads(self.call(name + "-show", "workflow", "catalog", "show", name, fds=fds))
            assert shown["graph"] == {"entry": 0, "max_issues": 256, "node_steps": [1, 1],
                                     "step_node": [0, 1], "edges": [[0, 1]]}
            return shown["snapshot"]

    def review(self, op, snapshot, flags, input_bytes=None, label="review", exit_code=0, step="use"):
        with fixture.fixture_fds(self.home) as fds:
            data = self.call(label, "connector", "gmail", op, "--account", "reader", "--grant", op,
                             "--plan", "--snapshot", snapshot, "--step", step, *flags,
                             fds=fds, input_bytes=input_bytes, exit_code=exit_code)
        return json.loads(data) if exit_code == 0 else None

    def status(self, op, approval, label="status", exit_code=0):
        data = self.call(label, "connector", "gmail", op, "--account", "reader", "--grant", op,
                         "--status", approval["id"], exit_code=exit_code)
        return json.loads(data) if exit_code == 0 else None

    def run(self, op, snapshot, flags=(), approval=None, rid=1, label="run", exit_code=0, cut=""):
        tail = [*EXPECTED, "--connector-grant", "gmail." + op + "@reader", *flags]
        if approval is not None:
            tail += ["--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
        verb = "run" if snapshot is not None else "resume"
        args = ["workflow", verb, "--store", self.run_root, "--run-id", rid]
        if snapshot is None:
            return self.call(label, *args, *tail, exit_code=exit_code, cut=cut)
        with fixture.fixture_fds(self.home) as fds:
            return self.call(label, *args, "--catalog-snapshot", snapshot, *tail,
                             fds=fds, exit_code=exit_code, cut=cut)

    def result(self, rid=1):
        folder = self.run_root / f"h-{rid:016x}"
        lines = [path.read_bytes() for path in folder.glob("r-*")]
        results = [line for line in lines if line.startswith(b'{"ok":true,"data":')]
        assert len(lines) == len(results) == 1, folder
        result, = results
        view = json.loads(self.call(f"result-{rid}-status", "workflow", "status",
                                    "--store", self.run_root, "--run-id", rid))
        ref = {"size": str(len(result)), "hash": hashlib.sha256(result).hexdigest()}
        assert view["terminal"]["cause"] == "succeeded" and view["terminal"]["decisive"][1] == "1"
        assert view["terminal"]["sink"] == ref
        assert [r["key"][1] for r in view["receipts"]] == ["0", "1"]
        assert view["receipts"][1]["output"] == ref
        return result


class Suite:
    def __init__(self, root, binary, env, mail_pki, oauth_pki):
        self.root, self.binary, self.env = root, binary, env
        self.mail_pki, self.oauth_pki = mail_pki, oauth_pki

    def journey(self, name, mail, oauth):
        env = fixture.endpoints(self.env, mail, oauth, self.mail_pki, self.oauth_pki)
        return Journey(self.root / name, self.binary, env)

    def peers(self, mail_script):
        return (fixture.Server(*self.mail_pki.leaves["good"], mail_script),
                fixture.Server(*self.oauth_pki.leaves["good"], [fixture.reply(500)]))


def path(steps, mask):
    return API + steps + quote(mask, safe="")


READS = [
    ("profile", {}, "reader", fixture.PROFILE_TARGET, fixture.PROFILE),
    ("labels", {}, "reader",
     path("labels?fields=", "labels(id,name,type,messageListVisibility,labelListVisibility,color(textColor,backgroundColor))"),
     fixture.json_reply({"labels": [{"id": "INBOX", "name": "INBOX", "type": "system"}]})),
    ("message_get", {"id": "m1"}, "reader", path("messages/m1?format=metadata&fields=", "id,threadId,snippet"), fixture.json_reply(MESSAGE)),
    ("thread_get", {"id": "t1"}, "reader",
     path("threads/t1?format=minimal&fields=", "id,historyId,snippet,messages(id,threadId,snippet)"),
     fixture.json_reply({"id": "t1", "messages": [{"id": "m1", "threadId": "t1", "snippet": "fixture"}]})),
    ("messages_list", {"first": 2}, "reader",
     path("messages?maxResults=2&fields=", "messages(id,threadId),nextPageToken"), fixture.listed("m1")),
    ("messages_search", {"q": fixture.Q, "first": 2, "after": fixture.CURSOR}, "reader",
     fixture.list_target(fixture.Q, first=2, token=fixture.CURSOR), fixture.listed("m1")),
    ("threads_list", {"first": 2}, "reader",
     path("threads?maxResults=2&fields=", "threads(id,snippet,historyId),nextPageToken,resultSizeEstimate"),
     fixture.json_reply({"threads": [{"id": "t1"}]})),
    ("attachment_get", {"message": "m1", "id": "p1"}, "reader", fixture.attachment_target("m1", "p1"),
     fixture.json_reply({"size": 3, "data": "YWJj"})),
    ("drafts_list", {"first": 2}, "draft",
     path("drafts?maxResults=2&fields=", "drafts(id,message(id,threadId)),nextPageToken,resultSizeEstimate"),
     fixture.json_reply({"drafts": [DRAFT]})),
    ("draft_get", {"id": "d1"}, "draft",
     path("drafts/d1?format=metadata&fields=", "id,message(id,threadId,labelIds,snippet,payload(headers))"),
     fixture.json_reply(DRAFT)),
]


def requests(mail):
    return [(request["method"], request["path"], request["body"]) for request in mail.requests]


def reads(suite):
    for op, operands, role, target, reply in READS:
        mail_peer, oauth_peer = suite.peers([reply])
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(op, mail, oauth)
            j.sign_in(role)
            token = j.register(op, operands)
            j.run(op, token, ["--allow-send"], rid=2, label="unused-allowance", exit_code=None)
            assert not mail.requests and not oauth.requests
            j.run(op, token)
            want = target if target.startswith("/") else API + target
            assert requests(mail) == [("GET", want, b"")], requests(mail)
            result = j.result()
            j.run(op, None, label="reopen")
            assert j.result() == result and len(mail.requests) == 1 and not oauth.requests

    mail_peer, oauth_peer = suite.peers([fixture.json_reply({"size": 3, "data": "YWJj"})])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("attachment-save", mail, oauth)
        j.sign_in()
        sink = j.home / "project" / "attachment.bin"
        token = j.register("attachment_get", {"message": "m1", "id": "p1", "save": str(sink)})
        j.run("attachment_get", token, [CREATE, str(sink) + ".wrong"], rid=2, label="wrong-sink", exit_code=None)
        assert not sink.exists() and not mail.requests
        j.run("attachment_get", token, [CREATE, str(sink)])
        assert sink.read_bytes() == b"abc" and sink.stat().st_mode & 0o777 == 0o600
        snap = j.result()
        assert json.loads(snap)["data"]["size"] == 3
        j.run("attachment_get", None, [CREATE, str(sink)], label="reopen")
        assert j.result() == snap and len(mail.requests) == 1 and not oauth.requests
        j.run("attachment_get", token, [CREATE, str(sink)], rid=3, label="exclusive", exit_code=None)
        assert sink.read_bytes() == b"abc" and len(mail.requests) == 1

    mail_peer, oauth_peer = suite.peers([
        fixture.PROFILE, fixture.listed("m1", cursor=fixture.CURSOR), fixture.detail("m1"), fixture.reply(500),
        fixture.PROFILE, fixture.listed("m1", "m2"), fixture.detail("m2"),
    ])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("digest", mail, oauth)
        j.sign_in()
        token = j.register("digest", {"q": fixture.Q, "first": 2})
        j.run("digest", token, [STORE_READ], rid=2, label="absent", exit_code=None)
        assert not j.checkpoints() and not mail.requests and not oauth.requests
        collect = j.definition("legacy-collect", "collect", first=2)
        j.run("collect", collect, rid=3, label="legacy-collect", exit_code=None)
        assert len(mail.requests) == 4 and not oauth.requests
        j.run("digest", token, rid=4, label="store-right-required", exit_code=None)
        j.run("digest", token, [STORE_READ])
        saved = j.result()
        data = json.loads(saved)["data"]
        assert not data["complete"] and data["messages"] == 1 and data["threads"] == 1
        resume = j.definition("legacy-resume", "resume", first=2)
        j.run("resume", resume, rid=5, label="legacy-resume")
        j.run("digest", token, [STORE_READ], rid=6, label="new-digest")
        complete = json.loads(j.result(6))["data"]
        assert complete["complete"] and complete["messages"] == 2
        j.run("digest", None, [STORE_READ], label="reopen")
        assert j.result() == saved and len(mail.requests) == 7 and not oauth.requests
        j.run("digest", None, label="terminal-store-right-required", exit_code=None)
        assert len(mail.requests) == 7 and not oauth.requests


MODIFY, DELETE, LABEL = "--allow-modify", "--allow-delete", "--allow-labels"
MAILBOX = [
    ("modify_message_labels", "POST", "messages/m1/modify", MODIFY, {"id": "m1", "add": "STARRED", "remove": "INBOX"},
     b'{"addLabelIds":["STARRED"],"removeLabelIds":["INBOX"]}', "m1", False),
    ("modify_thread_labels", "POST", "threads/t1/modify", MODIFY, {"id": "t1"},
     b'{"addLabelIds":[],"removeLabelIds":[]}', "t1", False),
    ("batch_modify_message_labels", "POST", "messages/batchModify", MODIFY, {"ids": "m2,m1", "add": "STARRED"},
     b'{"addLabelIds":["STARRED"],"removeLabelIds":[],"ids":["m2","m1"]}', "m2,m1", True),
    ("trash_message", "POST", "messages/m1/trash", MODIFY, {"id": "m1"}, b"", "m1", False),
    ("untrash_message", "POST", "messages/m1/untrash", MODIFY, {"id": "m1"}, b"", "m1", False),
    ("trash_thread", "POST", "threads/t1/trash", MODIFY, {"id": "t1"}, b"", "t1", False),
    ("untrash_thread", "POST", "threads/t1/untrash", MODIFY, {"id": "t1"}, b"", "t1", False),
    ("delete_message", "DELETE", "messages/m1", DELETE, {"id": "m1"}, b"", "m1", True),
    ("delete_thread", "DELETE", "threads/t1", DELETE, {"id": "t1"}, b"", "t1", True),
    ("batch_delete_messages", "POST", "messages/batchDelete", DELETE, {"ids": "m2,m1"},
     b'{"ids":["m2","m1"]}', "m2,m1", True),
    ("create_label", "POST", "labels", LABEL, {"label": '{"name":"New Label"}'}, b'{"name":"New Label"}', "New Label", False),
    ("update_label", "PATCH", "labels/L1", LABEL, {"id": "L1", "label": '{"name":"Renamed"}'},
     b'{"name":"Renamed"}', "L1", False),
    ("delete_label", "DELETE", "labels/L1", LABEL, {"id": "L1"}, b"", "L1", True),
]


def mailbox(suite):
    for op, method, target_path, allow, operands, body, target, empty in MAILBOX:
        identifier = "Lnew" if op == "create_label" else target
        baseline = mailbox_peer.snapshot(trashed=("m1", "m3"))
        observed = deepcopy(baseline)

        def respond(call):
            mailbox_peer.apply_wire(observed, mailbox_peer.PRIMARY, {
                "method": call["method"], "url": "https://" + fixture.GMAIL + call["path"], "body": call["body"],
            })
            return fixture.reply(204) if empty else fixture.json_reply({"id": identifier})

        mail_server, oauth_peer = suite.peers(respond)
        with mail_server as mail, oauth_peer as oauth:
            j = suite.journey(op, mail, oauth)
            j.sign_in("box" if allow == DELETE else "threads")
            snapshot = j.register(op, operands)
            flags = [allow, "--connector-target", target]
            j.review(op, snapshot, [allow, "--connector-target", target + "-wrong"], label="wrong-target", exit_code=None)
            approval = j.review(op, snapshot, flags)
            assert approval["change"]["target"] == target and not mail.requests and not oauth.requests
            j.run(op, snapshot, [allow, "--connector-target", target + "-wrong"], approval, rid=2,
                  label="wrong-run-target", exit_code=None)
            j.run(op, snapshot, flags, approval)
            assert requests(mail) == [(method, API + target_path, body)] and not oauth.requests
            snap = j.result()
            assert json.loads(snap)["data"] == (None if empty else {"id": identifier})
            j.run(op, None, flags, approval, label="reopen")
            assert j.result() == snap and j.status(op, approval)["status"] == "applied"
            j.run(op, snapshot, flags, approval, rid=3, label="spent-approval", exit_code=None)
            assert len(mail.requests) == 1 and not oauth.requests


        want = deepcopy(baseline)
        box = want[mailbox_peer.PRIMARY]
        messages = box["messages"]
        if op == "create_label":
            box["labels"]["Lnew"] = {"name": "New Label"}
        elif op == "update_label":
            box["labels"]["L1"]["name"] = "Renamed"
        elif op == "delete_label":
            del box["labels"]["L1"]
            for key in ("m3", "m4"):
                messages[key]["labels"].remove("L1")
        elif op == "modify_message_labels":
            messages["m1"]["labels"] = {"STARRED", "L2"}
        elif op == "batch_modify_message_labels":
            for key in ("m1", "m2"):
                messages[key]["labels"].add("STARRED")
        elif "trash" in op:
            changed = ("m1", "m3") if op.endswith("thread") else ("m1",)
            for key in changed:
                messages[key]["trashed"] = op.startswith("trash")
        elif allow == DELETE:
            changed = ("m1", "m2") if op.startswith("batch") else ("m1", "m3") if op.endswith("thread") else ("m1",)
            for key in changed:
                del messages[key]
        else:
            assert op == "modify_thread_labels"
        assert observed == want

ORIGINAL = fixture.json_reply({"id": "m1", "threadId": "t1", "payload": {"headers": [
    {"name": "Message-ID", "value": "<original@example.invalid>"},
    {"name": "References", "value": "<older@example.invalid>"},
    {"name": "Subject", "value": "Original subject"},
]}})
RAW_ORIGINAL = fixture.json_reply({"id": "m1", "raw": base64.urlsafe_b64encode(RAW).decode().rstrip("=")})
WRITES = [
    ("draft_create_mail", "POST", "drafts", {"thread": "t1"}, None),
    ("draft_update", "PUT", "drafts/d1", {"id": "d1", "thread": "t1"}, None),
    ("draft_delete", "DELETE", "drafts/d1", {"id": "d1"}, None),
    ("draft_reply", "POST", "drafts", {"message": "m1"}, REPLY),
    ("draft_forward", "POST", "drafts", {"message": "m1", "as-attachment": True}, FORWARD),
    ("send_message", "POST", "messages/send", {"thread": "t1"}, None),
    ("send_reply", "POST", "messages/send", {"message": "m1"}, REPLY),
    ("send_forward", "POST", "messages/send", {"message": "m1"}, FORWARD),
]


def frozen(j, approval, suffix=".body"):
    return j.home / ".noko/nokoapp/gmail-action-reviews" / (approval["id"] + suffix)


def mail_writes(suite):
    _mail_writes(suite, WRITES, MAIL, MAIL_HASH)
    saved_reply_trial(suite)


def saved_reply_trial(suite):
    mail_bytes = MAIL.replace(b"Saved Gmail fixture", b"x" * 901, 1)
    reply = ("draft_reply", "POST", "drafts", {"message": "m1"}, REPLY)
    _mail_writes(suite, [reply], mail_bytes, hashlib.sha256(mail_bytes).hexdigest(),
                 journey_name="draft-reply-overlong-subject")


def _mail_writes(suite, writes, mail_bytes, mail_hash, *, journey_name=None):
    for op, method, target, config, original in writes:
        send = op.startswith("send_")
        delete = op == "draft_delete"
        answer = fixture.reply(204) if delete else fixture.json_reply(MESSAGE if send else DRAFT)
        if original:
            observed = ORIGINAL if original == REPLY else RAW_ORIGINAL
            replies = [observed, observed, answer]
        else:
            replies = [answer]
        mail_peer, oauth_peer = suite.peers(replies)
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(journey_name or op, mail, oauth)
            j.sign_in("sender" if send else "draft")
            operands = dict(config)
            if not delete:
                operands["mailSha256"] = mail_hash
            token = j.register(op, operands)
            flags = ["--allow-send"] if send else []
            if original:
                flags += ["--connector-reader-grant", "message_get"]
            review_flags = flags + (["--mail", "-"] if not delete else [])
            before = j.review(op, token, review_flags, mail_bytes if not delete else None,
                              label="wrong-step", step="other", exit_code=None)
            assert before is None and not mail.requests
            if not delete:
                j.review(op, token, review_flags, mail_bytes + b"\n", label="wrong-hash", exit_code=None)
                assert not mail.requests
            approval = j.review(op, token, review_flags, mail_bytes if not delete else None)
            assert approval["operation"] == op and len(mail.requests) == (1 if original else 0)
            if original:
                assert requests(mail) == [("GET", API + original, b"")]
            body = b"" if delete else frozen(j, approval).read_bytes()
            if not delete:
                wire = json.loads(body)
                item = wire if send else wire["message"]
                raw = base64.urlsafe_b64decode(item["raw"] + "=" * (-len(item["raw"]) % 4))
                message = message_from_bytes(raw, policy=policy.default)
                assert str(message["To"]) == "recipient@example.invalid"
                assert approval["change"]["to"] == ["recipient@example.invalid"]
                assert hashlib.sha256(raw).hexdigest() == approval["change"]["mimeSha256"]
                if original == REPLY:
                    assert item["threadId"] == "t1"
                    assert str(message["In-Reply-To"]) == "<original@example.invalid>"
                    assert "<older@example.invalid>" in str(message["References"])
                    if journey_name == "draft-reply-overlong-subject":
                        assert approval["change"]["threadId"] == "t1"
                        assert approval["change"]["subject"] == str(message["Subject"]) == "Re: Original subject"
                        assert str(message["References"]) == "<older@example.invalid> <original@example.invalid>"
                elif original == FORWARD:
                    assert approval["change"]["subject"] == str(message["Subject"]) == "Fwd: Raw example"
                    if config.get("as-attachment"):
                        assert any(part.get_content_type() == "message/rfc822" for part in message.iter_attachments())
                    else:
                        assert "body" in message.get_body(preferencelist=("plain",)).get_content()
                elif config.get("thread"):
                    assert item["threadId"] == config["thread"]
            if flags:
                j.run(op, token, flags[:-1], approval, rid=2, label="missing-right", exit_code=None)
                assert len(mail.requests) == (1 if original else 0)
            j.run(op, token, flags, approval)
            expected = ([("GET", API + original, b"")] * 2 if original else []) + [(method, API + target, body)]
            assert requests(mail) == expected and not oauth.requests
            assert not frozen(j, approval).exists()
            assert j.status(op, approval)["status"] == "applied"
            result = j.result()
            j.run(op, None, flags, approval, label="reopen")
            assert j.result() == result and requests(mail) == expected
            assert not oauth.requests


def image(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def ingest(suite):
    wire_rows = [
        ("import_message", "--allow-import", "messages/import", {"neverMarkSpam": False, "processForCalendar": True},
         "&neverMarkSpam=false&processForCalendar=true"),
        ("insert_message", "--allow-insert", "messages/insert", {}, ""),
    ]
    for op, right, target, options, query_extra in wire_rows:
        mail_peer, oauth_peer = suite.peers([fixture.json_reply(MESSAGE)])
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(op, mail, oauth)
            j.sign_in("box")
            token = j.register(op, {"rawSha256": RAW_HASH, "threadId": "t1", "labelIds": ["L1", "L2"],
                                    "internalDateSource": "receivedTime", "deleted": False, **options})
            j.review(op, token, ["--allow-delete", "--raw", "-"], image(RAW).encode(),
                     label="wrong-allowance", exit_code=None)
            j.review(op, token, [right, "--raw", "-"], image(b"invalid").encode(),
                     label="wrong-raw", exit_code=None)
            approval = j.review(op, token, [right, "--raw", "-"], base64.urlsafe_b64encode(RAW))
            assert approval["change"] == {"rawBytes": len(RAW), "rawSha256": RAW_HASH,
                                           "threadId": "t1", "labelIds": ["L1", "L2"],
                                           "internalDateSource": "receivedTime", "deleted": False, **options}
            assert not mail.requests and not oauth.requests
            j.run(op, token, [right], approval)
            expected_body = json.dumps({"labelIds": ["L1", "L2"], "raw": image(RAW), "threadId": "t1"},
                                       separators=(",", ":"), sort_keys=True).encode()
            expected_path = API + target + "?internalDateSource=receivedTime&deleted=false" + query_extra
            assert requests(mail) == [("POST", expected_path, expected_body)] and not oauth.requests
            result = j.result()
            j.run(op, None, [right], approval, label="reopen")
            assert j.result() == result and len(mail.requests) == 1

    size = 5 * 1024 * 1024 + 1
    raw = RAW + b"x" * (size - len(RAW))
    piece = 256 * 1024
    location = f"https://{fixture.GMAIL}/upload/synthetic?upload_id=fixture-only"
    ranges = [fixture.reply(308, headers=(("Range", f"bytes=0-{end - 1}"),))
              for end in range(piece, size, piece)]
    opening = fixture.reply(200, headers=(("Location", location),))
    mail_peer, oauth_peer = suite.peers([opening, *ranges, fixture.json_reply(MESSAGE)])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("ingest-upload", mail, oauth)
        j.sign_in("box")
        token = j.register("insert_message", {"rawSha256": hashlib.sha256(raw).hexdigest(), "threadId": "t1"})
        approval = j.review("insert_message", token, ["--allow-insert", "--raw", "-"], image(raw).encode())
        assert frozen(j, approval, ".upload").read_bytes() == raw
        j.run("insert_message", token, ["--allow-insert"], approval)
        start, *pieces = mail.requests
        assert start["method"] == "POST"
        assert start["path"] == "/upload" + API + "messages/insert?uploadType=resumable"
        assert json.loads(start["body"]) == {"threadId": "t1"}
        assert len(pieces) == len(ranges) + 1 and b"".join(p["body"] for p in pieces) == raw
        for i, sent in enumerate(pieces):
            assert sent["method"] == "PUT" and sent["path"] == "/upload/synthetic?upload_id=fixture-only"
            assert dict((k.lower(), v) for k, v in sent["headers"])["content-range"] == f"bytes {i * piece}-{i * piece + len(sent['body']) - 1}/{size}"
        assert not oauth.requests and not frozen(j, approval, ".upload").exists()

    hostile = fixture.reply(200, headers=(("Location", "https://example.invalid/session"),))
    mail_peer, oauth_peer = suite.peers([hostile])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("ingest-hostile-location", mail, oauth)
        j.sign_in("box")
        token = j.register("import_message", {"rawSha256": hashlib.sha256(raw).hexdigest()})
        approval = j.review("import_message", token, ["--allow-import", "--raw", "-"], image(raw).encode())
        j.run("import_message", token, ["--allow-import"], approval, exit_code=None)
        assert len(mail.requests) == 1 and not oauth.requests
        assert j.status("import_message", approval)["status"] == "rejected"


    probe_rows = [
        ("ingest-final-probe", fixture.json_reply(MESSAGE), 0, "applied"),
        (Path("ingest-final-probe") / "1", fixture.reply(503), None, "outcome_unknown"),
    ]
    session_path = "/upload/synthetic?upload_id=fixture-only"
    expected_history = [("POST", "/upload" + API + "messages/insert?uploadType=resumable", b"{}")]
    expected_ranges = [[]]
    for start in range(0, size, piece):
        end = min(start + piece, size)
        expected_history.append(("PUT", session_path, raw[start:end]))
        expected_ranges.append([f"bytes {start}-{end - 1}/{size}"])
    expected_history.append(("PUT", session_path, b""))
    expected_ranges.append([f"bytes */{size}"])
    for case, probe_reply, exit_code, state in probe_rows:
        mail_peer, oauth_peer = suite.peers([opening, *ranges, fixture.reply(close=True), probe_reply])
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(case, mail, oauth)
            j.sign_in("box")
            token = j.register("insert_message", {"rawSha256": hashlib.sha256(raw).hexdigest()})
            approval = j.review("insert_message", token, ["--allow-insert", "--raw", "-"], image(raw).encode())
            assert frozen(j, approval, ".upload").read_bytes() == raw
            assert not mail.requests and not oauth.requests
            j.run("insert_message", token, ["--allow-insert"], approval, exit_code=exit_code)
            assert j.status("insert_message", approval)["status"] == state
            assert requests(mail) == expected_history and not oauth.requests
            start, *pieces, probe = mail.requests
            assert start["method"] == "POST" and len(pieces) == len(ranges) + 1
            assert b"".join(p["body"] for p in pieces) == raw
            assert probe["method"] == "PUT" and probe["body"] == b""
            assert mail.header_values("Content-Range") == expected_ranges
            assert mail.header_values("Content-Type") == (
                [["application/json; charset=UTF-8"]] + [["message/rfc822"]] * (len(pieces) + 1)
            )
            assert mail.header_values("X-Upload-Content-Type")[0] == ["message/rfc822"]
            assert mail.header_values("X-Upload-Content-Length")[0] == [str(size)]

    ahead = fixture.reply(308, headers=(("Range", f"bytes=0-{piece}"),))
    mail_peer, oauth_peer = suite.peers([opening, ahead])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("ingest-beyond-sent-offset", mail, oauth)
        j.sign_in("box")
        token = j.register("insert_message", {"rawSha256": hashlib.sha256(raw).hexdigest()})
        approval = j.review("insert_message", token, ["--allow-insert", "--raw", "-"], image(raw).encode())
        j.run("insert_message", token, ["--allow-insert"], approval, exit_code=None)
        assert len(mail.requests) == 2 and not oauth.requests
        assert j.status("insert_message", approval)["status"] == "rejected"


def mime_upload(suite):
    mail_object = json.loads(MAIL)
    mail_object["text"] = "x" * (5 * 1024 * 1024 + 1)
    source = json.dumps(mail_object, separators=(",", ":"), ensure_ascii=False).encode()
    location = f"https://{fixture.GMAIL}/upload/mime?upload_id=fixture-only"
    opening = fixture.reply(200, headers=(("Location", location),))
    upload_rows = [
        ("mime-upload", [fixture.json_reply(MESSAGE)], 0, "applied", 0),
        (Path("mime-upload") / "1", [fixture.reply(503), fixture.reply(503), fixture.reply(404)],
         None, "outcome_unknown", 2),
    ]
    session_path = "/upload/mime?upload_id=fixture-only"
    for case, replies, exit_code, state, questions in upload_rows:
        mail_peer, oauth_peer = suite.peers([opening, *replies])
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(case, mail, oauth)
            j.sign_in("sender")
            token = j.register("send_message", {"mailSha256": hashlib.sha256(source).hexdigest()})
            approval = j.review("send_message", token, ["--allow-send", "--mail", "-"], source)
            frozen_mime = frozen(j, approval, ".upload").read_bytes()
            size = len(frozen_mime)
            assert size > 5 * 1024 * 1024
            assert approval["change"]["mimeSha256"] == hashlib.sha256(frozen_mime).hexdigest()
            assert not mail.requests and not oauth.requests
            j.run("send_message", token, ["--allow-send"], approval, exit_code=exit_code)
            assert j.status("send_message", approval)["status"] == state
            assert requests(mail) == [
                ("POST", "/upload" + API + "messages/send?uploadType=resumable", b"{}"),
                ("PUT", session_path, frozen_mime),
            ] + [("PUT", session_path, b"")] * questions and not oauth.requests
            assert mail.header_values("Content-Range") == (
                [[], [f"bytes 0-{size - 1}/{size}"]] + [[f"bytes */{size}"]] * questions
            )
            assert mail.header_values("Content-Type") == (
                [["application/json; charset=UTF-8"]] + [["message/rfc822"]] * (1 + questions)
            )
            assert mail.header_values("X-Upload-Content-Type")[0] == ["message/rfc822"]
            assert mail.header_values("X-Upload-Content-Length")[0] == [str(size)]


def recovery(suite):
    op, flag = "send_message", ["--allow-send"]
    for case, reply, state in [
        ("lost-response", fixture.reply(close=True), "outcome_unknown"),
        ("unread-response", fixture.json_reply({"id": "bad id"}), "accepted_unread"),
    ]:
        mail_peer, oauth_peer = suite.peers([reply])
        with mail_peer as mail, oauth_peer as oauth:
            j = suite.journey(case, mail, oauth)
            j.sign_in("sender")
            token = j.register(op, {"mailSha256": MAIL_HASH})
            approval = j.review(op, token, [*flag, "--mail", "-"], MAIL)
            j.run(op, token, flag, approval, exit_code=None)
            assert j.status(op, approval)["status"] == state
            j.run(op, None, flag, approval, label="reopen", exit_code=None)
            j.run(op, token, flag, approval, rid=2, label="second-run", exit_code=None)
            assert len(mail.requests) == 1 and not oauth.requests

    mail_peer, oauth_peer = suite.peers([fixture.json_reply(MESSAGE)])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("approval-race", mail, oauth)
        j.sign_in("sender")
        token = j.register(op, {"mailSha256": MAIL_HASH})
        approval = j.review(op, token, [*flag, "--mail", "-"], MAIL)
        # Both physical runs are independent. Exactly one may send.
        def attempt(rid):
            with fixture.fixture_fds(j.home) as fds:
                env = dict(j.env, HOME=str(j.home))
                fixture.fd_env(env, fds)
                argv = [j.binary, "workflow", "run", "--store", str(j.run_root), "--run-id", str(rid),
                        "--catalog-snapshot", token, *EXPECTED, "--connector-grant", "gmail.send_message@reader",
                        *flag, "--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
                p = subprocess.run(argv, env=env, cwd=j.home / "project", input=b"", capture_output=True,
                                   pass_fds=fds, timeout=60)
                log = j.logs / f"race-{rid}.log"
                log.write_bytes(p.stdout + p.stderr + f"\nexit={p.returncode}\n".encode())
                return p.returncode
        with ThreadPoolExecutor(2) as pool:
            statuses = list(pool.map(attempt, (10, 11)))
        assert statuses.count(0) == 1 and len(mail.requests) == 1 and not oauth.requests
        assert j.status(op, approval)["status"] == "applied"

    changed = fixture.json_reply({"id": "m1", "threadId": "t2", "payload": {"headers": [
        {"name": "Message-ID", "value": "<changed@example.invalid>"},
    ]}})
    mail_peer, oauth_peer = suite.peers([ORIGINAL, changed])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("original-changed", mail, oauth)
        j.sign_in("sender")
        token = j.register("send_reply", {"mailSha256": MAIL_HASH, "message": "m1"})
        flags = [*flag, "--connector-reader-grant", "message_get"]
        approval = j.review("send_reply", token, [*flags, "--mail", "-"], MAIL)
        j.run("send_reply", token, flags, approval, exit_code=None)
        assert requests(mail) == [("GET", API + REPLY, b"")] * 2 and not oauth.requests
        assert j.status("send_reply", approval)["status"] == "ready"


    mail_peer, oauth_peer = suite.peers([fixture.json_reply(MESSAGE)])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("approval-expiry", mail, oauth)
        j.sign_in("sender")
        token = j.register(op, {"mailSha256": MAIL_HASH})
        approval = j.review(op, token, [*flag, "--mail", "-"], MAIL)
        j.env["GMAIL_TEST_NOW"] = str(approval["expiresAt"])
        j.run(op, token, flag, approval, exit_code=None)
        assert j.status(op, approval)["status"] == "expired"
        assert not frozen(j, approval).exists() and not mail.requests and not oauth.requests

    mail_peer, oauth_peer = suite.peers([fixture.json_reply(MESSAGE)])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("after-provider-receipt", mail, oauth)
        j.sign_in("sender")
        token = j.register(op, {"mailSha256": MAIL_HASH})
        approval = j.review(op, token, [*flag, "--mail", "-"], MAIL)
        j.run(op, token, flag, approval, exit_code=42, cut="after_result_sync")
        assert j.status(op, approval)["status"] == "applied"
        j.run(op, None, flag, approval, label="reopen", exit_code=None)
        j.run(op, token, flag, approval, rid=2, label="spent", exit_code=None)
        assert len(mail.requests) == 1 and not oauth.requests


    submitted, release = Event(), Event()

    def wait_after_submission(_):
        submitted.set()
        release.wait(timeout=20)
        return fixture.reply(close=True)

    mail_peer, oauth_peer = suite.peers(wait_after_submission)
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("stopped-after-claim", mail, oauth)
        j.sign_in("sender")
        token = j.register(op, {"mailSha256": MAIL_HASH})
        approval = j.review(op, token, [*flag, "--mail", "-"], MAIL)
        env = dict(j.env, HOME=str(j.home))
        args = [j.binary, "workflow", "run", "--store", str(j.run_root), "--run-id", "1",
                "--catalog-snapshot", token, *EXPECTED, "--connector-grant", "gmail.send_message@reader",
                *flag, "--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
        with fixture.fixture_fds(j.home) as fds:
            fixture.fd_env(env, fds)
            with subprocess.Popen(args, cwd=j.home / "project", env=env, pass_fds=fds,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    assert submitted.wait(timeout=20), "worker never reached the peer"
                    assert frozen(j, approval, ".claim").is_file()
                    assert not frozen(j, approval).exists()
                    assert not frozen(j, approval, ".receipt").exists()
                finally:
                    p.kill()
                    stdout, stderr = p.communicate(timeout=15)
                    release.set()
                    (j.logs / "crash.log").write_bytes(stdout + stderr + f"\nexit={p.returncode}\n".encode())
        assert j.status(op, approval)["status"] == "outcome_unknown"
        j.run(op, None, flag, approval, label="reopen", exit_code=None)
        j.run(op, token, flag, approval, rid=2, label="spent", exit_code=None)
        assert len(mail.requests) == 1 and not oauth.requests


def denials(suite):
    mail_peer, oauth_peer = suite.peers([fixture.reply(500)])
    with mail_peer as mail, oauth_peer as oauth:
        j = suite.journey("denials", mail, oauth)
        for op, operands in [
            ("send", {}),
            ("messages_search", {"q": ""}),
            ("messages_list", {"first": "25"}),
            ("profile", {"q": "in:inbox"}),
            ("draft_create", {"mailSha256": MAIL_HASH}),
            ("attachment_get", {"message": "m1", "id": "p1", "save": "/private/../outside"}),
            ("insert_message", {"rawSha256": RAW_HASH, "neverMarkSpam": False}),
            ("import_message", {"rawSha256": RAW_HASH, "filePath": "/private/input"}),
            ("trash_thread", {"id": "t1", "confirm": "t1"}),
            ("batch_delete_messages", {"ids": "m1,m1"}),
            ("modify_message_labels", {"id": "m1", "add": "L1", "remove": "L1"}),
            ("update_label", {"id": "INBOX", "label": '{"name":"wrong"}'}),
            ("create_label", {"label": '{"name":"one","na\\u006de":"two"}'}),
        ]:
            j.register(op, operands, name=op.replace("_", "-"), exit_code=None)
        j.call("operations", "connector", "gmail", "--help", "--operations")
        j.call("held-help", "connector", "gmail", "send_draft", "--help", "--operation")
        j.call("bare-send-denied", "connector", "gmail", "send", "--help", exit_code=None)
        j.sign_in("sender")
        token = j.register("send_draft", {"id": "d1"}, name="held-draft")
        j.review("send_draft", token, ["--allow-send", "--connector-reader-grant", "draft_get"], exit_code=None)
        j.run("send_draft", token, ["--allow-send", "--connector-reader-grant", "draft_get"],
              {"id": "1" * 32, "confirmation": "2" * 64}, exit_code=None)
        token = j.register("send_message", {"mailSha256": MAIL_HASH}, name="same-alias")
        j.review("send_message", token, ["--allow-send", "--mail", "-"], MAIL,
                 label="literal-is-not-a-review-target", exit_code=3, step="start")
        approval = j.review("send_message", token, ["--allow-send", "--mail", "-"], MAIL)
        j.sign_in("sender", "replace-login")
        j.run("send_message", token, ["--allow-send"], approval, rid=3, label="swap-refused", exit_code=None)
        j.status("send_message", approval, label="status-after-swap", exit_code=None)
        assert not mail.requests and not oauth.requests


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    output = args.output.resolve()
    if (ROOT / ".raven") not in output.parents:
        parser.error("output must be a new directory under this checkout's .raven")
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="fixture.", dir=output) as tmp:
        scratch = Path(tmp)
        home = scratch / "build-home"
        home.mkdir(mode=0o700)
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp,
               "OTEL_SDK_DISABLED": "true"}
        binary = output / "noko-gmail-action-fixture"
        compile_fixture(scratch / "stage", binary, output / "build.log", env)
        for host in (fixture.GMAIL, fixture.GOOGLE):
            (scratch / host).mkdir(mode=0o700)
        mail_pki = fixture.Pki.generate(scratch / fixture.GMAIL, domain=fixture.GMAIL)
        oauth_pki = fixture.Pki.generate(scratch / fixture.GOOGLE, domain=fixture.GOOGLE)
        s = Suite(output, binary, env, mail_pki, oauth_pki)
        denials(s)
        reads(s)
        mailbox(s)
        mail_writes(s)
        ingest(s)
        mime_upload(s)
        recovery(s)
    print(f"Saved Gmail journeys passed. Logs: {output}")


if __name__ == "__main__":
    main()
