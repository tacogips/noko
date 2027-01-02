"""Offline crossed-approval control for publication replay."""
import json
from pathlib import Path

from publication_fixtures import Draft, load, private_env


def crossed_grant(stack, original, binaries, root):
    legacy = Draft(stack, original.case.run, binaries, "crossed-draft")
    action = load("publication_gmail_action", "tests/productivitynative/gmail_action/journey.py")
    run = legacy.case.run
    suite = action.Suite(root, binaries.gmail_action, {}, run.pki[legacy.lib.gmail.GMAIL], run.pki[legacy.lib.gmail.GOOGLE])
    mail_peer, oauth_peer = suite.peers([action.fixture.json_reply(action.MESSAGE)])
    with mail_peer as mail, oauth_peer as oauth:
        # Retain the real legacy draft and its reviewed bytes next to the
        # genuine send review under the same private application root.
        j = action.Journey.__new__(action.Journey)
        j.home = legacy.case.home
        j.binary = binaries.gmail_action
        j.logs = root / "crossed-send"
        j.run_root = j.home / "send-runs"
        j.env = action.fixture.endpoints(
            private_env({"HOME": str(j.home), "TMPDIR": str(root), "PATH": "/usr/bin:/bin",
                         "GMAIL_TEST_NOW": str(action.fixture.TEST_NOW)}),
            mail, oauth, suite.mail_pki, suite.oauth_pki)
        for folder in (j.logs, j.run_root, *(j.home / name for name in ("config", "store", "project"))):
            Path(folder).mkdir(mode=0o700)
        j.catalog("catalog-init", "catalog", "init")
        j.sign_in("sender")
        token = j.register("send_message", {"mailSha256": legacy.lib.MAIL_HASH}, name="crossed-send")
        flags = ["--allow-send"]
        approval = j.review("send_message", token, flags + ["--mail", "-"], legacy.lib.MAIL)
        if approval.get("operation") != "send_message" or mail.requests or oauth.requests:
            raise ValueError("crossed send snapshot did not produce a local send approval")
        original_body = legacy.case.body(legacy.approval).read_bytes()
        frozen = action.frozen(j, approval).read_bytes()
        j.run("send_message", token, flags, legacy.approval, rid=901, label="crossed-draft-id", exit_code=1)
        if mail.requests or oauth.requests or legacy.claim.exists() or legacy.case.body(legacy.approval).read_bytes() != original_body:
            raise ValueError("crossed Gmail draft approval issued a provider request or consumed its draft")
        if j.status("send_message", approval, label="before-genuine-send")["status"] != "ready":
            raise ValueError("crossed refusal changed the independent send approval")
        j.run("send_message", token, flags, approval, rid=902, label="genuine-send")
        wire = action.requests(mail)
        if wire != [("POST", action.API + "messages/send", frozen)] or oauth.requests:
            raise ValueError("genuine Send approval did not issue exactly the frozen message")
        if j.status("send_message", approval, label="after-genuine-send")["status"] != "applied":
            raise ValueError("genuine Send approval did not publish durable family evidence")
        data = json.loads(j.result(902))
        if data.get("ok") is not True:
            raise ValueError("genuine Send approval did not commit a native result")
