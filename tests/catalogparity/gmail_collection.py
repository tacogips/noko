"""Stored Gmail workflow regression through the CLI and loopback TLS peers.

Run with an absolute private output directory under this checkout's .raven.
The fixture changes only transport setup and adds a synthetic sign-in command.
Settle and restart use the shipped catalog, host, grants, credential store,
transport, Gmail projection, SQLite checkpoint and workflow journal.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing

ROOT = Path(__file__).resolve().parents[2]
for folder in ("scripts", "odin/catalog", "tests/connector_base",
               "tests/provider_transport/loopback_tls", "tests/gmail_read"):
    sys.path.insert(0, str(ROOT / folder))

import check_modes
from fixture_fds import fd_env, fixture_fds
from check import (GMAIL, GOOGLE, GMAIL_SCOPE, PROFILE_TARGET, attachment_target,
                   detail_target, json_reply, list_target, bearer)
from pki import Pki
from server import Server, reply

Q = "in:inbox +private"
CURSOR = "cursor+A/="
CANARY = b"canary-workflow-"
GET_FIRST = list_target(Q)
GET_NEXT = list_target(Q, token=CURSOR)
GET_M1 = detail_target("m1")
GET_M2 = detail_target("m2")
GET_PART = attachment_target("m1", "p1")
ACCESS = "Bearer canary-workflow-access"
RENEWED = "Bearer canary-workflow-renewed"
TEST_NOW = 1_800_000_000
EXPIRY = TEST_NOW + 60
VET = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
       "-custom-attribute:raven_checked,raven_wrap"]


def replace_once(text, old, new):
    assert text.count(old) == 1, old
    return text.replace(old, new, 1)


def stage(folder, mutant=False):
    source = ROOT / "odin/cmd/noko"
    cmd = folder / "odin/cmd/noko"
    cmd.mkdir(parents=True)
    (folder / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    for item in (ROOT / "odin").iterdir():
        if item.name != "cmd":
            (folder / "odin" / item.name).symlink_to(item, target_is_directory=item.is_dir())
    for item in source.iterdir():
        if item.name.endswith("_test.odin"):
            continue
        target = cmd / item.name
        if item.name == "gmail_workflow_collect_darwin.odin":
            text = replace_once(item.read_text(), 'import "core:crypto/sha2"',
                                'import "core:crypto/sha2"\nimport "core:crypto/cert_store"')
            text = replace_once(text, "\tclient, token_client: transport.Client", """	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	peer_grants: [2]transport.Test_Grant
	setup: transport.Test_Setup
	if !gmail_fixture_setup(&setup, &roots, &peer_grants) {return {}, .Failed}
	client, token_client: transport.Client""")
            for family in ("mail", "tokens"):
                text = replace_once(text, "{hosts = " + family + ".hosts}",
                                    "{hosts = " + family + ".hosts, test = &setup}")
            if mutant:
                text = replace_once(text, "login_bytes := login", "login_bytes: [16]u8")
            target.write_text(text)
        elif item.name == "gmail_workflow_darwin.odin":
            target.write_text(replace_once(item.read_text(), "return time.time_to_unix(time.now())",
                                           "return gmail_fixture_now()"))
        elif item.name == "main.odin":
            needle = "main :: proc() {"
            target.write_text(replace_once(item.read_text(), needle, needle +
                '\n\tif len(os.args) >= 2 && os.args[1] == "fixture-seed" {os.exit(gmail_fixture_seed(os.args[2:]))}'))
        else:
            target.symlink_to(item, target_is_directory=item.is_dir())
    shutil.copyfile(Path(__file__).with_name("gmail_fixture_darwin.odin.txt"),
                    cmd / "gmail_fixture_darwin.odin")
    return cmd


class Journey:
    def __init__(self, root, binary, env):
        self.binary, self.env = binary, dict(env, GMAIL_TEST_NOW=str(TEST_NOW))
        self.home = Path(tempfile.mkdtemp(prefix="home.", dir=env["TMPDIR"]))
        self.logs = root / "logs"
        self.run_root = self.home / "runs"
        for path in (root, self.logs, self.run_root, self.home / "config",
                     self.home / "store", self.home / "project"):
            path.mkdir(mode=0o700)
        self.catalog("catalog-init", "catalog", "init")

    def call(self, label, *argv, exit_code=0, fds=(), cut=""):
        env = dict(self.env, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / ".config"),
                   XDG_CACHE_HOME=str(self.home / ".cache"), XDG_DATA_HOME=str(self.home / ".local/share"),
                   XDG_STATE_HOME=str(self.home / ".local/state"))
        if fds:
            fd_env(env, fds)
        if cut:
            env["RH_CRASH_POINT"] = cut
        log = self.logs / f"{label}.log"
        with log.open("wb") as trace:
            try:
                proc = subprocess.run([self.binary, *map(str, argv)], cwd=self.home, env=env,
                                      stdin=subprocess.DEVNULL, stdout=trace, stderr=subprocess.STDOUT,
                                      pass_fds=fds, timeout=60)
            except subprocess.TimeoutExpired:
                trace.write(b"\nexit=timeout\n")
                raise
            trace.write(f"\nexit={proc.returncode}\n".encode())
        data = log.read_bytes()
        codes = exit_code if isinstance(exit_code, tuple) else (exit_code,)
        assert proc.returncode in codes, (label, proc.returncode, log)
        assert all(s not in data for s in (CANARY, Q.encode(), CURSOR.encode(), b"private snippet")), log
        return data.removesuffix(f"\nexit={proc.returncode}\n".encode())

    def catalog(self, label, *argv):
        with fixture_fds(self.home) as fds:
            return self.call(label, "workflow", *argv, fds=fds)

    def seed(self, label, *, expires=EXPIRY, scopes="reader"):
        self.call(label, "fixture-seed", expires, scopes)

    def definition(self, name, op, first=2, overwrite=False):
        native = {"op": f"gmail.{op}", "account": "reader", "q": Q, "first": first}
        source = json.dumps({
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                      {"id": "target", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "start"}, {"id": "effect", "nodeId": "target"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
        }, separators=(",", ":")).encode() + b"\n"
        path = self.home / "project" / (name + ".json")
        path.write_bytes(source)
        path.chmod(0o600)
        label = name + ("-replacement" if overwrite else "")
        self.catalog(label + "-register", "register", path.name, *(["--overwrite"] if overwrite else []))
        snapshot = json.loads(self.catalog(label + "-show", "catalog", "show", name))["snapshot"]
        # Export explicitly returns the definition and therefore intentionally includes q.
        with fixture_fds(self.home) as fds:
            env = dict(self.env, HOME=str(self.home))
            fd_env(env, fds)
            exported = subprocess.run([self.binary, "workflow", "catalog", "export", name],
                                      cwd=self.home, env=env, pass_fds=fds, stdin=subprocess.DEVNULL,
                                      capture_output=True, timeout=60)
        assert exported.returncode == 0 and exported.stdout == source and not exported.stderr
        (self.logs / f"{label}-export.log").write_text("exact definition bytes; exit=0\n")
        return snapshot

    def workflow(self, label, rid, *, snapshot=None, op="collect", exit_code=0, cut="", tail=None):
        args = ["workflow", "run" if snapshot else "resume", "--store", self.run_root, "--run-id", rid]
        if tail is None:
            tail = ["--authorize-launch", "--connector-grant", f"gmail.{op}@reader"]
        if snapshot:
            with fixture_fds(self.home) as fds:
                data = self.call(label, *args, "--catalog-snapshot", snapshot, *tail,
                                 exit_code=exit_code, fds=fds, cut=cut)
        else:
            data = self.call(label, *args, *tail, exit_code=exit_code, cut=cut)
        return json.loads(data.splitlines()[0]) if data.startswith(b"{") else None

    def result(self, rid, pages, messages):
        folder = self.run_root / f"h-{rid:016x}"
        reports = []
        for path in folder.glob("r-*"):
            raw = path.read_bytes()
            assert all(s not in raw for s in (CANARY, Q.encode(), CURSOR.encode(), b"private snippet"))
            if raw.startswith(b'{"ok":'):
                reports.append(json.loads(raw))
        assert reports == [{"ok": True, "data": {"pages": pages, "messages": messages, "complete": True}}]

    def checkpoints(self):
        return list(self.home.rglob("gmail.db"))

    def checkpoint(self, generation, done, ids):
        db, = self.checkpoints()
        assert db.stat().st_mode & 0o777 == 0o600
        assert db.parent.stat().st_mode & 0o777 == 0o700
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as conn:
            assert conn.execute("SELECT gen,done FROM heads").fetchall() == [(generation, done)]
            assert conn.execute("SELECT id,thread,snippet FROM rows ORDER BY id").fetchall() == [
                (i, "thread", "private snippet") for i in ids]
            assert conn.execute("SELECT address FROM mailboxes").fetchall() == [("reader@example.test",)]
            return conn.execute("SELECT requests,refs FROM budgets").fetchone()


def listed(*ids, cursor=None):
    data = {"messages": [{"id": i, "threadId": "thread"} for i in ids]}
    if cursor:
        data["nextPageToken"] = cursor
    return json_reply(data)


def detail(mid, attachment=False):
    data = {"id": mid, "threadId": "thread", "snippet": "private snippet"}
    if attachment:
        data["payload"] = {"partId": "0", "filename": "note.txt", "mimeType": "text/plain",
                           "body": {"attachmentId": "p1", "size": 3}}
    return json_reply(data)


PROFILE = json_reply({"emailAddress": "Reader@Example.test", "historyId": "7",
                      "messagesTotal": 2, "threadsTotal": 1})
REFRESH = json_reply({"access_token": "canary-workflow-renewed",
                      "token_type": "Bearer", "expires_in": 3600, "scope": GMAIL_SCOPE})


def exact_requests(mail, oauth, expected, token_count):
    assert [(r["method"], r["path"], bearer(r), r["body"]) for r in mail.requests] == [
        ("GET", path, token, b"") for path, token in expected], "unexpected Gmail request"
    assert [(r["method"], r["path"], r["body"], bearer(r)) for r in oauth.requests] == [
        ("POST", "/token", b"grant_type=refresh_token&refresh_token=canary-workflow-refresh&client_id=fixture-client",
         None)] * token_count, "unexpected OAuth request"


def endpoints(env, mail, oauth, mail_pki, oauth_pki):
    return dict(env, GMAIL_TEST_MAIL_PORT=str(mail.port), GMAIL_TEST_TOKEN_PORT=str(oauth.port),
                GMAIL_TEST_MAIL_CA=str(mail_pki.ca_pem), GMAIL_TEST_TOKEN_CA=str(oauth_pki.ca_pem))


def partial_and_complete(root, binary, env, mail_pki, oauth_pki, mutant=False):
    mail_script = [
        PROFILE, listed("m1", cursor=CURSOR), detail("m1", attachment=True),
        json_reply({"size": 3, "data": "YWJj"}),
        json_reply({"error": {"message": "expired"}}, 401),
        PROFILE, listed("m1", "m2"), detail("m2"),
    ]
    token_script = [REFRESH, reply(500), REFRESH]
    with Server(*mail_pki.leaves["good"], mail_script) as mail, Server(*oauth_pki.leaves["good"], token_script) as oauth:
        j = Journey(root, binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        j.seed("seed-expiring")
        collect = j.definition("mail-collect", "collect")
        resume = j.definition("mail-resume", "resume")
        wrong_page = j.definition("wrong-first", "resume", first=3)
        j.workflow("missing-checkpoint", 1, snapshot=resume, op="resume", exit_code=1)
        assert not j.checkpoints() and not mail.requests and not oauth.requests
        j.workflow("wrong-operation", 2, snapshot=collect, op="resume", exit_code=1)
        j.workflow("wrong-account", 2, snapshot=collect, exit_code=1,
                   tail=["--authorize-launch", "--connector-grant", "gmail.collect@someone"])
        j.workflow("missing-grant", 2, snapshot=collect, tail=[], exit_code=1)
        right = ["--authorize-launch", "--connector-grant", "gmail.collect@reader"]
        j.workflow("duplicate-grant", 2, snapshot=collect, exit_code=2, tail=right + right[1:])
        j.call("file-run-refused", "workflow", "run", "--store", j.run_root, "--run-id", 2,
               *right, j.home / "project/mail-collect.json", exit_code=2)
        j.workflow("read-with-apply", 2, snapshot=collect, exit_code=2,
                   tail=["--authorize-launch", "--connector-grant", "gmail.collect@reader",
                         "--connector-apply", "0" * 32, "--connector-confirm", "0" * 64])
        assert not j.checkpoints() and not mail.requests and not oauth.requests

        failed = j.workflow("refresh-failed-after-first-page", 3, snapshot=collect, exit_code=1)
        assert failed["terminal"]["cause"] != "succeeded"
        assert j.checkpoint(1, 0, ["m1"]) == (5, 1)
        first = [(p, RENEWED) for p in (PROFILE_TARGET, GET_FIRST, GET_M1, GET_PART, GET_NEXT)]
        exact_requests(mail, oauth, first, 2)
        reopened = j.workflow("same-run-keeps-failure", 3, exit_code=1)
        assert reopened["terminal"]["cause"] == failed["terminal"]["cause"]
        j.workflow("different-page-size", 4, snapshot=wrong_page, op="resume", exit_code=1)
        j.workflow("repeat-collect-refused", 5, snapshot=collect, exit_code=1)
        exact_requests(mail, oauth, first, 2)

        j.workflow("finish-saved-cursor", 6, snapshot=resume, op="resume")
        j.result(6, 1, 2)
        assert j.checkpoint(2, 1, ["m1", "m2"]) == (8, 3)
        all_gets = first + [(p, RENEWED) for p in (PROFILE_TARGET, GET_NEXT, GET_M2)]
        exact_requests(mail, oauth, all_gets, 2)
        j.env["GMAIL_TEST_NOW"] = str(TEST_NOW + 7200)
        j.workflow("already-complete", 7, snapshot=resume, op="resume")
        j.result(7, 0, 2)
        exact_requests(mail, oauth, all_gets, 2)

        j.seed("replacement-login")
        code = 0 if mutant else 1
        j.workflow("different-login", 8, snapshot=resume, op="resume", exit_code=code)
        if mutant:
            # The specific forbidden adoption must be visible as a success with
            # the previous login's durable message count, without any request.
            j.result(8, 0, 2)
        assert j.checkpoint(2, 1, ["m1", "m2"]) == (8, 3)
        exact_requests(mail, oauth, all_gets, 2)
        j.workflow("original-workflow-seal-refuses-replacement", 6, op="resume", exit_code=1)
        exact_requests(mail, oauth, all_gets, 2)
        (j.logs / "peer-counts.log").write_text(f"Gmail GETs={len(mail.requests)}; OAuth POSTs={len(oauth.requests)}\n")


def recovery_cuts(root, binary, env, mail_pki, oauth_pki):
    with Server(*mail_pki.leaves["good"], [PROFILE, listed("m1"), detail("m1")]) as mail, \
         Server(*oauth_pki.leaves["good"], [REFRESH]) as oauth:
        j = Journey(root, binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        j.seed("fresh-lease", expires=TEST_NOW + 3600)
        snapshot = j.definition("cut-collect", "collect")
        j.workflow("cut-before-start", 1, snapshot=snapshot, exit_code=42, cut="after_receipt_commit:1")
        assert not j.checkpoints() and not mail.requests and not oauth.requests
        changed = j.definition("cut-collect", "collect", first=4, overwrite=True)
        assert changed != snapshot
        done = j.workflow("reopen-before-start", 1, cut="after_receipt_commit:1", exit_code=42)
        assert done is None
        j.result(1, 1, 1)
        assert j.checkpoint(1, 1, ["m1"]) == (3, 1)
        got = j.workflow("reopen-after-gmail-receipt", 1)
        assert got["snapshot"] == snapshot and got["terminal"]["cause"] == "succeeded"
        exact_requests(mail, oauth, [(p, ACCESS) for p in (PROFILE_TARGET, GET_FIRST, GET_M1)], 0)


def uncertain_start(root, binary, env, mail_pki, oauth_pki):
    with Server(*mail_pki.leaves["good"], [PROFILE, listed("m1"), detail("m1")]) as mail, \
         Server(*oauth_pki.leaves["good"], [REFRESH]) as oauth:
        j = Journey(root, binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        j.seed("fresh-lease", expires=TEST_NOW + 3600)
        collect = j.definition("uncertain-collect", "collect")
        continuation = j.definition("uncertain-resume", "resume")
        j.workflow("cut-ahead-of-receipt", 1, snapshot=collect, exit_code=42, cut="after_result_sync")
        expected = [(p, ACCESS) for p in (PROFILE_TARGET, GET_FIRST, GET_M1)]
        exact_requests(mail, oauth, expected, 0)
        j.workflow("uncertain-no-reissue", 1, exit_code=1)
        status = j.call("inspect-uncertain", "workflow", "status", "--store", j.run_root, "--run-id", 1)
        terminal = json.loads(status)["terminal"]
        assert terminal["cause"] == "ambiguous" and len(terminal["uncertain"]) == 1
        j.workflow("distinct-continuation", 2, snapshot=continuation, op="resume")
        j.result(2, 0, 1)
        exact_requests(mail, oauth, expected, 0)


def refusal_and_renewal(root, binary, env, mail_pki, oauth_pki):
    mailbox_changed = json_reply({"emailAddress": "other@example.test"})
    with Server(*mail_pki.leaves["good"], [PROFILE, reply(401), listed("m1"), mailbox_changed]) as mail, \
         Server(*oauth_pki.leaves["good"], [REFRESH]) as oauth:
        j = Journey(root / "mailbox", binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        snapshot = j.definition("renew-collect", "collect")
        j.seed("broader-scope", scopes="broader")
        j.workflow("broader-refused-before-effect", 1, snapshot=snapshot, exit_code=1)
        assert not j.checkpoints() and not mail.requests and not oauth.requests
        j.seed("exact-scope", expires=TEST_NOW + 3600)
        j.workflow("other-mailbox-after-renew", 2, snapshot=snapshot, exit_code=1)
        assert j.checkpoint(0, 0, []) == (4, 0)
        exact_requests(mail, oauth, [(PROFILE_TARGET, ACCESS), (GET_FIRST, ACCESS),
                                    (GET_FIRST, RENEWED), (PROFILE_TARGET, RENEWED)], 1)

    drift = json_reply({"access_token": "canary-workflow-renewed", "token_type": "Bearer",
                        "expires_in": 3600, "scope": GMAIL_SCOPE + " https://mail.google.com/"})
    with Server(*mail_pki.leaves["good"], [PROFILE]) as mail, \
         Server(*oauth_pki.leaves["good"], [drift]) as oauth:
        j = Journey(root / "scope", binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        snapshot = j.definition("drift-collect", "collect")
        j.seed("expiring-lease")
        j.workflow("refresh-scope-drift", 1, snapshot=snapshot, exit_code=1)
        exact_requests(mail, oauth, [], 1)

    with Server(*mail_pki.leaves["good"], [reply(401), reply(401)]) as mail, \
         Server(*oauth_pki.leaves["good"], [REFRESH]) as oauth:
        j = Journey(root / "repeat", binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        snapshot = j.definition("reject-collect", "collect")
        j.seed("fresh-lease", expires=TEST_NOW + 3600)
        j.workflow("second-rejection-stops", 1, snapshot=snapshot, exit_code=1)
        exact_requests(mail, oauth, [(PROFILE_TARGET, ACCESS), (PROFILE_TARGET, RENEWED)], 1)


def replaced_during_page(root, binary, env, mail_pki, oauth_pki):
    def midpage(request):
        target = request["path"]
        if target == PROFILE_TARGET:
            return PROFILE
        if target == GET_FIRST:
            return listed("m1")
        if target == GET_M1:
            # Replace the login after the provider has accepted the detail
            # read and before the answer reaches the workflow. This is a
            # barrier tied to the actual GET, with no time-based race.
            j.seed("replaced-while-detail-in-flight")
            return detail("m1")
        return reply(500)

    with Server(*mail_pki.leaves["good"], midpage) as mail, \
         Server(*oauth_pki.leaves["good"], [REFRESH]) as oauth:
        j = Journey(root, binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
        snapshot = j.definition("login-fence", "collect")
        j.seed("fresh-lease", expires=TEST_NOW + 3600)
        j.workflow("stopped-at-original-login-guard", 1, snapshot=snapshot, exit_code=(1, 130))
        db, = j.checkpoints()
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as conn:
            assert conn.execute("SELECT gen,done FROM heads").fetchall() == [(0, 0)]
            assert conn.execute("SELECT id FROM rows").fetchall() == []
        exact_requests(mail, oauth, [(p, ACCESS) for p in (PROFILE_TARGET, GET_FIRST, GET_M1)], 0)

def compile_fixture(stage_dir, binary, log, env, mutant=False):
    cmd = stage(stage_dir, mutant)
    with log.open("wb") as trace:
        try:
            result = subprocess.run(["odin", "build", cmd, *VET, check_modes.tool(), "-define:RUNHOST_DRIVER=true",
                                     f"-out:{binary}"], cwd=ROOT, env=env, stdout=trace,
                                    stderr=subprocess.STDOUT, timeout=180)
        except subprocess.TimeoutExpired:
            trace.write(b"\nexit=timeout\n")
            raise
        trace.write(f"\nexit={result.returncode}\n".encode())
    assert result.returncode == 0, log


def main():
    parser = argparse.ArgumentParser()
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
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": tmp, "TMP": tmp,
               "TEMP": tmp, "OTEL_SDK_DISABLED": "true"}
        binary = output / "noko-gmail-fixture"
        compile_fixture(scratch / "stage", binary, output / "build.log", env)
        for host in (GMAIL, GOOGLE):
            (scratch / host).mkdir(mode=0o700)
        mail_pki = Pki.generate(scratch / GMAIL, domain=GMAIL)
        oauth_pki = Pki.generate(scratch / GOOGLE, domain=GOOGLE)

        with Server(*mail_pki.leaves["good"]) as mail, Server(*oauth_pki.leaves["good"]) as oauth:
            help_case = Journey(output / "help", binary, endpoints(env, mail, oauth, mail_pki, oauth_pki))
            catalog_help = help_case.call("catalog-run-help", "workflow", "run", "--store", "--catalog-snapshot", "--help")
            assert b"gmail.collect@ACCOUNT or gmail.resume@ACCOUNT" in catalog_help
            assert b"fresh run" in help_case.call("resume-help", "workflow", "resume", "--help")
            assert b"gmail collect | resume" in help_case.call("direct-gmail-help", "gmail", "--help")
            assert not help_case.checkpoints() and not mail.requests and not oauth.requests

        partial_and_complete(output / "collection", binary, env, mail_pki, oauth_pki)
        recovery_cuts(output / "receipt-cuts", binary, env, mail_pki, oauth_pki)
        uncertain_start(output / "uncertain-start", binary, env, mail_pki, oauth_pki)
        replaced_during_page(output / "replaced-in-flight", binary, env, mail_pki, oauth_pki)
        refusals = output / "refusals"
        refusals.mkdir(mode=0o700)
        refusal_and_renewal(refusals, binary, env, mail_pki, oauth_pki)
        mutant = output / "noko-gmail-mutant"
        compile_fixture(scratch / "mutant", mutant, output / "mutant-build.log", env, True)
        partial_and_complete(output / "cross-login-control", mutant, env, mail_pki, oauth_pki, True)
    print(f"Gmail workflow journeys and cross-login control passed. Logs: {output}")


if __name__ == "__main__":
    main()
