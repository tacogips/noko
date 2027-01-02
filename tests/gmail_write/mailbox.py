"""Socket-free mailbox command and wire contract tests."""

from copy import deepcopy
import fcntl
import json
import os
from pathlib import Path
import subprocess
from urllib.parse import urlsplit


LABEL = '{"name":"Blue"}'
ROWS = (
    ("modify-message-labels", ("--id", "m1", "--add", "L1"), "modify", "m1"),
    ("modify-thread-labels", ("--id", "t1", "--add", "L1"), "modify", "t1"),
    ("batch-modify-message-labels", ("--ids", "m1,m2", "--add", "L1"), "modify", "m1,m2"),
    ("trash-message", ("--id", "m1"), "modify", "m1"),
    ("untrash-message", ("--id", "m1"), "modify", "m1"),
    ("trash-thread", ("--id", "t1"), "modify", "t1"),
    ("untrash-thread", ("--id", "t1"), "modify", "t1"),
    ("delete-message", ("--id", "m1"), "delete", "m1"),
    ("delete-thread", ("--id", "t1"), "delete", "t1"),
    ("batch-delete-messages", ("--ids", "m1,m2"), "delete", "m1,m2"),
    ("create-label", ("--label", LABEL), "labels", "Blue"),
    ("update-label", ("--id", "L1", "--label", LABEL), "labels", "L1"),
    ("delete-label", ("--id", "L1"), "labels", "L1"),
)


def arguments(row):
    name, operands, grant, target = row
    return ("mailbox", name, *operands, "--allow-" + grant, "--confirm", target)


ORIGIN = "https://gmail.googleapis.com"
BASE = "/gmail/v1/users/me/"
MODIFY = "https://www.googleapis.com/auth/gmail.modify"
FULL = "https://mail.google.com/"
ACCESS = "canary-mailbox-primary"
WORK = "canary-mailbox-work"
RENEWED = "canary-mailbox-renewed"
REFRESH = "canary-mailbox-refresh"
PRIMARY = "google-personal"

# Independent wire expectations in the same order as the public consumer rows.
DELTA = {"addLabelIds": ["L1"], "removeLabelIds": []}
WIRES = (
    ("POST", "messages/m1/modify", DELTA, "m1", ("m1",)),
    ("POST", "threads/t1/modify", DELTA, "t1", ("m1", "m3")),
    ("POST", "messages/batchModify", {**DELTA, "ids": ["m1", "m2"]}, None, ("m1", "m2")),
    ("POST", "messages/m1/trash", None, "m1", ("m1",)),
    ("POST", "messages/m1/untrash", None, "m1", ("m1",)),
    ("POST", "threads/t1/trash", None, "t1", ("m1", "m3")),
    ("POST", "threads/t1/untrash", None, "t1", ("m1", "m3")),
    ("DELETE", "messages/m1", None, None, ("m1",)),
    ("DELETE", "threads/t1", None, None, ("m1", "m3")),
    ("POST", "messages/batchDelete", {"ids": ["m1", "m2"]}, None, ("m1", "m2")),
    ("POST", "labels", json.loads(LABEL), "Lnew", ()),
    ("PATCH", "labels/L1", json.loads(LABEL), "L1", ()),
    ("DELETE", "labels/L1", None, None, ("m3", "m4")),
)


class Fixture:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.home = directory / "home"
        self.home.mkdir(mode=0o700)
        self.store = directory / "credentials"
        self.trace = directory / "exchanges.jsonl"
        self.trace.touch()
        self.config = directory / "command.json"
        self.env = {**os.environ, "HOME": str(self.home), "TMPDIR": str(directory), "TMP": str(directory),
                    "TEMP": str(directory)}

    def command(self, mode, args=(), **fields):
        self.config.write_text(json.dumps({"root": str(self.store), "args": args,
                                           "mailbox_trace": str(self.trace), **fields}))
        return [self.driver, mode, self.config]

    def put(self, scope, account=PRIMARY, access=ACCESS, expires=0):
        command = self.command("put", account=account, scopes=scope, expires_at=expires)
        process = subprocess.run(command, env=self.env, text=True, capture_output=True, timeout=20,
                                 input=json.dumps({"access": access, "refresh": REFRESH}))
        assert process.returncode == 0, process.stderr

    def calls(self):
        text = self.trace.read_text()
        assert "canary-" not in text, "secret in trace"
        return [json.loads(line) for line in text.splitlines()]

    def driver_run(self, args, *, code=0, status=None, reply="", fault="", bearer=ACCESS, broken=False,
                   mode="write"):
        self.trace.write_text("")
        command = self.command(mode, args, mailbox_reply=reply, mailbox_fault=fault, mailbox_bearer=bearer)
        if broken:
            read_fd, write_fd = os.pipe()
            os.close(read_fd)
            try:
                process = subprocess.run(command, env=self.env, stdout=write_fd, stderr=subprocess.PIPE,
                                         text=True, timeout=20)
            finally:
                os.close(write_fd)
        else:
            process = subprocess.run(command, env=self.env, text=True, capture_output=True, timeout=20)
        check_exit(process, code, status, args)
        return process, self.calls()

    def cli(self, *args, code=0, status=None):
        process = subprocess.run([self.noko, "gmail", *args], env=self.env, text=True,
                                 capture_output=True, timeout=20)
        check_exit(process, code, status, args)
        return process


def check_exit(process, code, status, args):
    assert process.returncode == code, (args, process.returncode, process.stdout, process.stderr)
    assert "canary-" not in (process.stdout or "") + process.stderr, "secret in output"
    if status:
        assert json.loads(process.stdout) == {"ok": False, "status": status}, (args, process.stdout)


def snapshot(trashed=()):
    def account():
        return {
            "messages": {
                "m1": {"thread": "t1", "labels": {"INBOX", "L2"}, "trashed": "m1" in trashed},
                "m2": {"thread": "t2", "labels": {"L2"}, "trashed": "m2" in trashed},
                "m3": {"thread": "t1", "labels": {"L1", "L2"}, "trashed": "m3" in trashed},
                "m4": {"thread": "t3", "labels": {"L1", "L3"}, "trashed": True},
            },
            "labels": {"L1": {"name": "Old", "type": "user"}, "L2": {"name": "Other"}, "L3": {"name": "Keep"}},
            "drafts": {"draft1": {"thread": "t1", "text": "Keep this draft"}},
        }
    return {PRIMARY: account(), "work": account()}


def apply_wire(state, account, call):
    """A mailbox that only sees HTTP method, URL, and body."""
    target = urlsplit(call["url"])
    assert target.scheme == "https" and target.netloc == "gmail.googleapis.com"
    assert target.path.startswith(BASE) and not target.query and not target.fragment
    collection, *parts = target.path[len(BASE):].split("/")
    method = call["method"]
    data = json.loads(call["body"]) if call["body"] else None
    labels, messages = state[account]["labels"], state[account]["messages"]
    if collection == "labels":
        if method == "POST" and not parts:
            assert "Lnew" not in labels
            labels["Lnew"] = data
        elif method == "PATCH" and len(parts) == 1:
            labels[parts[0]].update(data)
        elif method == "DELETE" and len(parts) == 1:
            del labels[parts[0]]
            for message in messages.values():
                message["labels"].discard(parts[0])
        else:
            raise AssertionError((method, parts))
        return

    assert collection in {"messages", "threads"} and parts
    if collection == "messages" and parts[0] in {"batchModify", "batchDelete"}:
        assert method == "POST" and len(parts) == 1
        ids, action = data["ids"], parts[0]
    else:
        ident, *suffix = parts
        assert len(suffix) <= 1
        if collection == "messages":
            ids = [ident]
        else:
            ids = [mid for mid, message in messages.items() if message["thread"] == ident]
        if suffix:
            assert method == "POST"
            action = suffix[0]
        else:
            assert method == "DELETE"
            action = "delete"
    assert ids and all(mid in messages for mid in ids)
    for mid in ids:
        if action in {"modify", "batchModify"}:
            messages[mid]["labels"] = (messages[mid]["labels"] | set(data["addLabelIds"])) - set(data["removeLabelIds"])
        elif action in {"trash", "untrash"}:
            messages[mid]["trashed"] = action == "trash"
        else:
            assert action in {"delete", "batchDelete"}
            del messages[mid]


def expected_snapshot(op, state, account, changed, *, remove=False):
    expected = deepcopy(state)
    mail = expected[account]
    if "modify" in op:
        for mid in changed:
            mail["messages"][mid]["labels"].add("L1")
            if remove:
                mail["messages"][mid]["labels"].discard("L2")
    elif "trash" in op:
        for mid in changed:
            mail["messages"][mid]["trashed"] = op.startswith("trash")
    elif op == "create-label":
        mail["labels"]["Lnew"] = {"name": "Blue"}
    elif op == "update-label":
        mail["labels"]["L1"] = {"name": "Blue", "type": "user"}
    elif op == "delete-label":
        del mail["labels"]["L1"]
        for mid in changed:
            mail["messages"][mid]["labels"].remove("L1")
    else:
        for mid in changed:
            del mail["messages"][mid]
    return expected


def wire_matches(calls, wire):
    method, path, body, _, _ = wire
    assert len(calls) == 1, calls
    call = calls[0]
    assert call["kind"] == "mailbox"
    assert (call["method"], call["url"]) == (method, ORIGIN + BASE + path), call
    if body is None:
        assert call["body"] == "" and not call["headers"], call
    else:
        assert json.loads(call["body"]) == body, call
        assert call["headers"] == [{"name": "Content-Type", "value": "application/json"}], call
    assert (call["host"], call["header"], call["prefix"]) == ("gmail.googleapis.com", "Authorization", "Bearer ")
    assert call["bearer_matches"] and call["has_cancel"]
    assert not call["repeatable"] and not call["repeat_refused"]
    limits = call["limits"]
    assert limits["attempts"] == 1 and limits["redirects"] == 0
    assert limits["body"] == 1 << 20 and limits["error_body"] == 16 << 10
    assert limits["connect"] == limits["idle"] == 30_000_000_000
    total = (60 + (len(call["body"].encode()) + 65535) // 65536) * 1_000_000_000
    assert limits["head"] == limits["total"] == total, limits
    return call


def check_effect(calls, wire, before, account, expected, apply=apply_wire):
    call = wire_matches(calls, wire)
    state = deepcopy(before)
    apply(state, account, call)
    assert state == expected, (state, expected)
    return call


def receipt(ident):
    return "" if ident is None else json.dumps({"id": ident, "discard": "not projected"})


def effect_rows(fixture):
    fixture.put(MODIFY + " " + FULL)
    fixture.put(MODIFY, "work", WORK)
    for row, wire in zip(ROWS, WIRES, strict=True):
        op, _, _, _ = row
        _, _, _, ident, changed = wire
        state = snapshot(trashed=changed if op.startswith("untrash") else ())
        expected = expected_snapshot(op, state, PRIMARY, changed)
        process, calls = fixture.driver_run(arguments(row), reply=receipt(ident))
        check_effect(calls, wire, state, PRIMARY, expected)
        assert json.loads(process.stdout) == {"ok": True, "data": None if ident is None else {"id": ident}}
        assert not process.stderr

    row = ROWS[2]
    op, _, _, _ = row
    wire = (*WIRES[2][:2], {**WIRES[2][2], "removeLabelIds": ["L2"]}, *WIRES[2][3:])
    before = snapshot()
    expect = expected_snapshot(op, before, "work", ("m1", "m2"), remove=True)
    process, calls = fixture.driver_run((*arguments(row), "--remove", "L2", "--account", "work"), bearer=WORK)
    call = check_effect(calls, wire, before, "work", expect)
    assert json.loads(process.stdout) == {"ok": True, "data": None}

    # Each changed wire or state is checked against the same independent
    # expectations used by the clean case.
    def refused(probe):
        try:
            probe()
        except AssertionError:
            return
        raise AssertionError("oracle accepted a corrupted operation")

    refused(lambda: check_effect([{**call, "method": "DELETE"}], wire, before, "work", expect))
    refused(lambda: check_effect([{**call, "body": json.dumps({**wire[2], "ids": ["m1"]})}],
                                 wire, before, "work", expect))
    refused(lambda: check_effect([call, call], wire, before, "work", expect))
    def also_change_sibling(state, account, wire_request):
        apply_wire(state, account, wire_request)
        state[account]["messages"]["m3"]["trashed"] = True

    refused(lambda: check_effect([call], wire, before, "work", expect, also_change_sibling))

    empty = ("mailbox", "modify-message-labels", "--id", "m1", "--allow-modify", "--confirm", "m1")
    _, calls = fixture.driver_run(empty, reply=receipt("m1"))
    empty_wire = (*WIRES[0][:2], {"addLabelIds": [], "removeLabelIds": []}, *WIRES[0][3:])
    check_effect(calls, empty_wire, before, PRIMARY, before)


def denied_and_malformed(fixture):
    principal = "https://www.googleapis.com/auth/gmail."
    weak = (principal + "readonly", principal + "compose", principal + "send")
    for scope in (weak[0], " ".join(weak[:2]), " ".join(weak)):
        fixture.put(scope)
        for row in ROWS:
            _, calls = fixture.driver_run(arguments(row), code=3, status="denied")
            assert not calls
    for index, row in enumerate(ROWS):
        fixture.put(MODIFY if row[2] == "delete" else FULL)
        _, calls = fixture.driver_run(arguments(row), code=3, status="denied")
        assert not calls, index
    fixture.put(MODIFY + " " + FULL, expires=900)
    for row in ROWS:
        argv = arguments(row)
        for wrong_grant in ("modify", "delete", "labels"):
            if wrong_grant == row[2]:
                continue
            wrong = "--allow-" + wrong_grant
            for denied in ((*argv[:-3], wrong, *argv[-2:]), (*argv, wrong)):
                _, calls = fixture.driver_run(denied, code=3, status="denied")
                assert not calls
        wrong_target = ",".join(reversed(row[3].split(","))) if "," in row[3] else row[3][:-1]
        for denied in (argv[:-2], (*argv[:-1], wrong_target), (*argv[:-1], "true"),
                       (*argv[:-3], *argv[-2:])):
            _, calls = fixture.driver_run(denied, code=3, status="denied")
            assert not calls

    batch = arguments(ROWS[2])
    bad = []
    for text in ("m1,m1", "m1,", "m1,,m2", "m1, m2", "m1,m%32", "m1,../m2", "m1," + "z" * 129,
                 ",".join(f"m{i}" for i in range(1001))):
        bad.append((*batch[:3], text, *batch[4:-1], text))
    for text in ("", "L1,L1", "L1,L%32", ",".join(f"L{i}" for i in range(101))):
        bad.append((*batch[:5], text, *batch[6:]))
    bad += [(*batch, "--remove", "L1"), (*batch, "--ids", "m1"), (*batch, "--id", "m1"),
            (*batch, "--allow-modify"), (*batch, "--account", "Bad Account"), (*batch, "--stray"),
            batch[:-1], ("mailbox", "trash-message", "--allow-modify", "--confirm", "m1")]
    for text in ("[]", '{"name":"Blue"}{}', '{"name":"Blue","name":"Other"}', r'{"name":"Blue","\u006eame":"Other"}',
                 '{"name":"Blue","meta":{"x":1,"x":2}}', '{"name":"Blue",}', '/*comment*/{"name":"Blue"}',
                 '{"name":"Blue","id":"L1"}', '{"name":true}', '{"name":""}', '{"name":"Blue', '\ufeff{"name":"Blue"}'):
        bad.append(("mailbox", "create-label", "--label", text, "--allow-labels", "--confirm", "Blue"))
    bad.append(("mailbox", "update-label", "--id", "L1", "--label", '{"id":"L2"}',
                "--allow-labels", "--confirm", "L1"))
    for label in ("CATEGORY_OTHER", "INBOX", "SPAM", "TRASH", "UNREAD", "STARRED", "IMPORTANT", "SENT",
                  "DRAFT", "CHAT", "ALL_MAIL"):
        bad.extend((("mailbox", "delete-label", "--id", label, "--allow-labels", "--confirm", label),
                    ("mailbox", "update-label", "--id", label, "--label", LABEL, "--allow-labels", "--confirm", label)))
    for argv in bad:
        _, calls = fixture.driver_run(argv, code=2, status="invalid")
        assert not calls

    fixture.put(MODIFY)
    ids = [f"m{i}" for i in range(1000)]
    add = [f"L{i}" for i in range(100)]
    remove = [f"R{i}" for i in range(100)]
    _, calls = fixture.driver_run(("mailbox", "batch-modify-message-labels", "--ids", ",".join(ids),
                                   "--add", ",".join(add), "--remove", ",".join(remove), "--allow-modify",
                                   "--confirm", ",".join(ids)))
    wire_matches(calls, ("POST", "messages/batchModify",
                        {"ids": ids, "addLabelIds": add, "removeLabelIds": remove}, None, ()))
    escaped = r' {"name":"\u0042lue"} '
    _, calls = fixture.driver_run(("mailbox", "create-label", "--label", escaped,
                                   "--allow-labels", "--confirm", "Blue"), reply=receipt("Lnew"))
    assert wire_matches(calls, WIRES[10])["body"] == escaped


def replaced_in_lock(fixture, scopes, wait_for_lock):
    fixture.put(MODIFY, expires=900)
    fixture.trace.write_text("")
    record = fixture.store / "google" / (PRIMARY + ".cred")
    lock = record.with_suffix(".lock")
    command = fixture.command("write", arguments(ROWS[3]), mailbox_reply=receipt("m1"), mailbox_bearer=RENEWED)
    with subprocess.Popen(command[:1] + ["mailbox-parse", command[-1]], env=fixture.env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as parser:
        out, err = parser.communicate(timeout=20)
        assert parser.returncode == 0, (out, err)
    with open(lock, "rb+") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        process = subprocess.Popen(command, env=fixture.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            wait_for_lock(process, lock)
            swaps = {"login": "f" * 32, "scopes": scopes}
            lines = record.read_text().splitlines(keepends=True)
            replacement = record.with_name("replacement.cred")
            replacement.write_text("".join(
                f"{key} {swaps[key]}\n" if (key := line.partition(" ")[0]) in swaps else line for line in lines))
            replacement.chmod(0o600)
            replacement.replace(record)
        except BaseException:
            process.kill()
            process.communicate()
            raise
    try:
        out, err = process.communicate(timeout=20)
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()
    assert process.returncode == 3 and json.loads(out) == {"ok": False, "status": "denied"}, (out, err)
    assert not fixture.calls()


def single_attempt(fixture, wait_for_lock):
    row, wire = ROWS[3], WIRES[3]
    args = arguments(row)
    before = snapshot()
    expect = expected_snapshot(row[0], before, PRIMARY, ("m1",))
    fixture.put(MODIFY, expires=900)
    _, calls = fixture.driver_run(args, reply=receipt("m1"), bearer=RENEWED)
    assert calls[0] == {"kind": "refresh", "url": "https://oauth2.googleapis.com/token", "refresh_matches": True}, calls
    check_effect(calls[1:], wire, before, PRIMARY, expect)
    for scopes in (MODIFY, "https://www.googleapis.com/auth/gmail.readonly"):
        replaced_in_lock(fixture, scopes, wait_for_lock)

    fixture.put(MODIFY)
    for fault in ("disconnect", "timeout", "503", "cancel-inside"):
        process, calls = fixture.driver_run(args, code=5, status="outcome_unknown", fault=fault)
        assert "Inspect the mailbox before" in process.stderr
        check_effect(calls, wire, before, PRIMARY, expect)
        fixture.cli("mailbox", "--help")
        fixture.cli("message", "get", "--id", "m1", code=3, status="denied")
        assert fixture.calls() == calls
    for raw in ('{"id":"other"}', '{"id":"m1"', '{"id":"m1","note":"' + ACCESS + '"}'):
        process, calls = fixture.driver_run(args, code=5, status="bad_response", reply=raw)
        assert "Do not repeat it" in process.stderr
        check_effect(calls, wire, before, PRIMARY, expect)
    process, calls = fixture.driver_run(args, code=5, reply=receipt("m1"), broken=True)
    assert "Do not repeat it" in process.stderr
    check_effect(calls, wire, before, PRIMARY, expect)
    _, calls = fixture.driver_run(args, code=6, status="cancelled", fault="cancel-before")
    assert not calls
    for fault, code, status in (("unsent-cancel", 6, "cancelled"), ("401", 5, "auth")):
        process, calls = fixture.driver_run(args, code=code, status=status, fault=fault)
        assert "Inspect the mailbox before" not in process.stderr
        wire_matches(calls, wire)


def run(driver, noko, directory, wait_for_lock):
    fixture = Fixture(driver, noko, Path(directory).resolve().with_name(Path(directory).name + "-mailbox"))
    failures = []
    for row in ROWS:
        try:
            argv = arguments(row)
            process, calls = fixture.driver_run(argv, code=3, status="denied")
            assert not calls and "Sign in" in process.stderr
            fixture.driver_run(argv, mode="mailbox-parse")
        except AssertionError as failure:
            failures.append((row[0], str(failure)))
    assert not failures, failures
    fixture.driver_run(("message", "get", "--id", "m1"), mode="mailbox-parse")
    fixture.driver_run(("draft", "delete", "--id", "m1"), mode="mailbox-parse")

    args = arguments(ROWS[3])
    assert "gmail:threads" in fixture.cli(*args, code=3, status="denied").stderr
    assert "gmail:message-box" in fixture.cli(*arguments(ROWS[7]), code=3, status="denied").stderr
    fixture.cli(*args[:-1], code=2, status="invalid")
    fixture.cli(*args[:-3], *args[-2:], code=3, status="denied")
    fixture.cli(*args[:-1], "other", code=3, status="denied")
    fixture.cli("mailbox", code=3, status="denied")
    fixture.cli("mailbox", "unknown", code=3, status="denied")
    help_text = fixture.cli("mailbox", "--help").stdout
    assert all(row[0] in help_text for row in ROWS)
    assert not list(fixture.home.iterdir()), "unsigned CLI touched HOME"
    effect_rows(fixture)
    denied_and_malformed(fixture)
    single_attempt(fixture, wait_for_lock)
    print("Mailbox wire, state, authority and single-attempt checks passed")
