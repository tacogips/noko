"""Mutation controls for Gmail drafts and sending: each seeded defect builds and
makes exactly its named cases fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import types

import check
import evidence

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "flag_ignored": {"needs_the_flag": "needs_the_flag/send-message/sent"},
    "wide_scope": {
        "needs_the_send_scope": "needs_the_send_scope/modify-only/sent",
        "send_scope_swapped_in_lock_wait": "send_scope_swapped_in_lock_wait/expired-replacement/refreshed",
    },
    "repeat_unknown": {"lost_answer": "lost_answer/send/repeated"},
    "update_sends": {
        "draft_change": "draft_change/update/target",
        "drafts_never_send": "drafts_never_send/update/sent",
        "upload": "upload/sending-session/piece-sent",
    },
    "loss_forgotten": {
        "upload_lost": "upload_lost/lost-piece/forgotten",
        "upload_cut": "upload_cut/cut-308/forgotten",
        "upload_conflicts": "upload_conflicts/two-ranges/forgotten",
        "upload_doubt": "upload_doubt/spent/forgotten",
    },
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def lost_answer_stub():
    """lost_answer against stubbed wires and outcomes: only the repeat of the
    lost send credits repeat_unknown. No process, file or socket."""
    raw = check.base64.urlsafe_b64encode(check.plain_message()).decode().rstrip("=")
    mail = json.dumps({"raw": raw}).encode()
    send = {"method": "POST", "path": check.SEND_REQUEST[1], "body": mail}
    draft = {"method": "POST", "path": check.BASE + "drafts", "body": b"{}"}
    lost = (5, check.status_line("outcome_unknown"), check.SENDING_LOST)
    drafted = (5, check.status_line("outcome_unknown"), check.DRAFT_LOST)
    # One per row, in order: send lost, send 503, create lost, create 503.
    clean = [([send], lost), ([send], lost), ([draft], drafted), ([draft], drafted)]

    class Stub:
        refusal = check.base.Case.refusal

        def __init__(self, rows):
            self.rows, self.gmail = iter(rows), type("Wire", (), {"requests": []})()

        def put(self, **values):
            pass

        def mail_file(self):
            return "mail.json"

        def observe(self, *args):
            requests, ran = next(self.rows)
            self.gmail.requests.extend(requests)
            return ran

    def observed(at=None, row=None):
        rows = list(clean)
        if at is not None:
            rows[at] = row
        failed = evidence.run([check.lost_answer], lambda name: Stub(rows), lambda *_, **__: None)
        return {name: (f.phase, f.observation) for name, f in failed.items()}, failed

    if observed()[0]:
        raise RuntimeError("lost answer stub: clean rows failed")
    evidence.expect("repeat_unknown", observed(0, ([send, send], lost))[1], MUTANTS["repeat_unknown"])

    def twice(**change):
        return ([send, {**send, **change}], lost)

    other = {**send, "body": json.dumps({"raw": raw[:-4]}).encode()}
    for what, at, row in (
            ("a repeat of the 503 send", 1, ([send, send], lost)),
            ("a repeat of the lost draft", 2, ([draft, draft], drafted)),
            ("a repeat of the 503 draft", 3, ([draft, draft], drafted)),
            ("another method", 0, twice(method="PUT")), ("another path", 0, twice(path=draft["path"])),
            ("another second body", 0, twice(body=other["body"])), ("another mail twice", 0, ([other, other], lost)),
            ("no mail twice", 0, ([{**send, "body": b"x"}] * 2, lost)),
            ("three sends", 0, ([send] * 3, lost)), ("no send", 0, ([], lost)),
            ("another exit", 0, ([send, send], (3, lost[1], lost[2]))),
            ("another status", 0, ([send, send], (5, check.status_line("transport"), lost[2]))),
            ("another warning", 0, ([send, send], (5, lost[1], check.DRAFT_LOST)))):
        got = observed(at, row)[0]
        if got != {"lost_answer": ("case", None)}:
            raise RuntimeError(f"lost answer stub: {what} gave {got}")


class Wire:
    """A stubbed write case. script_of and the case set script, which no stub
    calls; the requests are what the test gives."""

    def __init__(self, requests=()):
        self.gmail = types.SimpleNamespace(requests=[])
        self.google = types.SimpleNamespace(requests=[])
        self.coming, self.dir, self.script = list(requests), evidence.NullDir(), None

    def put(self, *args, **values):
        pass

    def mail_file(self, *args):
        return "mail.json"

    def arrive(self):
        self.gmail.requests = list(self.coming)


def sent(token, method="POST", path="", body=b""):
    return {"method": method, "path": path, "body": body,
            "headers": [("Authorization", f"Bearer {token}")]}


def secrecy_stub():
    """Real cases whose bearers or upload targets differ fail uncredited with
    the label alone; neither the trace nor the report shows either value. Equal
    values pass. No process, file or socket is used."""
    hidden = ("canary", "Bearer")

    class Anything:
        def __eq__(self, other):
            return True

        __hash__ = None

    def fails(case, label, make):
        evidence.private_failure(case, lambda name: make(), label, hidden)

    def passes(case, make):
        evidence.expect("equal values", evidence.run([case], lambda name: make(), lambda *_, **__: None), {})

    class Create(Wire):
        def ok(self, *args):
            self.arrive()
            return Anything()

    fails(check.draft_create, "bearer",
          lambda: Create([sent("canary-access-z", path=check.BASE + "drafts")]))

    class Renewed(Wire):
        def ok(self, *args):
            self.arrive()
            return Anything()

    fails(check.rejected_token, "bearers", lambda: Renewed([sent("canary-access-0"), sent("canary-access-z")]))

    def only_first(c):
        check.only_the_first_login(c, 2)

    def logins(second):
        def make():
            wire = Wire([sent("canary-access-0"), sent(second)])
            wire.arrive()
            return wire
        return make

    fails(only_first, "bearers", logins("canary-access-b"))
    passes(only_first, logins("canary-access-0"))

    message = b"message"

    def piece(c):
        check.check_piece(c.gmail.requests[0], message, 0)

    def uploaded(session):
        def make():
            path = session[len("https://gmail.googleapis.com"):]
            wire = Wire([sent("canary-access-0", "PUT", path, message)])
            wire.coming[0]["headers"] += [("Content-Type", "message/rfc822"),
                                          ("Content-Range", f"bytes 0-6/{len(message)}")]
            wire.arrive()
            return wire
        return make

    fails(piece, "session", uploaded(check.DRAFT_SESSION))
    passes(piece, uploaded(check.SESSION))

    def opening(c):
        check.check_opening(c.gmail.requests[0], check.UPLOAD + "messages/send?uploadType=resumable", 7, b"{}")

    def opened_at(path):
        def make():
            wire = Wire([sent("canary-access-0", path=path)])
            wire.arrive()
            return wire
        return make

    fails(opening, "opening", opened_at(check.DRAFT_SESSION[len("https://gmail.googleapis.com"):]))


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GMAIL_WRITE_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/gmail_read/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    lost_answer_stub()
    secrecy_stub()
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
