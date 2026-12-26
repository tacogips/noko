#!/usr/bin/env python3
"""Drive the real noko binary through claim, heartbeat, settlement and retry.

Every process restarts between calls. Boards, digests, the durable image and
the second GraphQL client are built here, independently of production code.
All inputs are synthetic and stay inside the private directory given by argv.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
import struct
import subprocess
import sys
import threading

sys.path.append(str(Path(__file__).resolve().parents[1]))
import one_shot  # noqa: E402
import owned  # noqa: E402

# Deadlines of an announcement, of one exchange and of the exit of a child.
ANNOUNCE_SECONDS = 20.0
EXCHANGE_SECONDS = 20.0
EXIT_SECONDS = 70.0

TOPIC = "topic:alpha"
FIELDS = ("attempt", "session", "decision", "actor", "host")
LAUNCH = ("import os,sys\nfd=int(sys.argv[1])\nos.dup2(fd,3)\nos.set_inheritable(3,True)\n"
          "os.execv(sys.argv[2],sys.argv[2:])\n")


def need(cond, message):
    if not cond:
        raise SystemExit(f"task attempt process check failed: {message}")


def filled_pipe(raw):
    """The read end of a pipe that holds raw and then ends."""
    read_end, write_end = os.pipe()
    try:
        os.write(write_end, raw)
    except BaseException:
        os.close(read_end)
        raise
    finally:
        os.close(write_end)
    return read_end


def with_fd3(binary, args, fd, env):
    return subprocess.Popen([sys.executable, "-I", "-c", LAUNCH, str(fd), str(binary), *args], pass_fds=(fd,),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)


class Suite:
    def __init__(self, binary, base):
        self.binary, self.base = binary, base
        base.mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(base), "TMPDIR": str(base), "XDG_CONFIG_HOME": str(base),
                    "XDG_DATA_HOME": str(base), "XDG_STATE_HOME": str(base)}
        self.store = base / "board"
        self.store.mkdir(mode=0o700)
        os.chmod(self.store, 0o700)
        # The hosts and clients that are not collected yet. close() collects them.
        self.children = []
        # The hosts by announced URL, until the URL is handed to its one client.
        self.hosts = {}

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        """Ends and collects every child that still runs. Safe to repeat."""
        owned.reap(self.children, grace=0.0)
        self.children.clear()
        self.hosts.clear()

    def retire(self, proc):
        """A collected child leaves the registry. One with unread output stays."""
        if owned.collected(proc) is not None and proc in self.children:
            self.children.remove(proc)

    def communicate(self, proc, raw):
        """Feeds and collects one child, which then leaves the registry. One
        that does not end stays for close()."""
        got = proc.communicate(raw, timeout=EXIT_SECONDS)
        self.children.remove(proc)
        return got

    def cli(self, *args):
        done = subprocess.run([str(self.binary), *args], capture_output=True, text=True, env=self.env, timeout=60)
        return done.returncode, done.stdout, done.stderr

    def edit(self, action, version, *pos):
        code, out, err = self.cli("work", action, "--store", str(self.store), "--topic", TOPIC, "--json", "--profile",
                                  "local", "--target", "local", "--operation", f"noko.work.{action}", "--write",
                                  "--expected", str(version), *pos)
        return code, out, err

    def build_board(self):
        for action, version, pos in (("register", 0, ()), ("create", 1, ("task", "work")),
                                     ("status", 2, ("2", "in-progress", "0")),
                                     ("status", 3, ("2", "waiting-user", "1"))):
            code, out, err = self.edit(action, version, *pos)
            need(code == 0, f"fixture {action}: {code} {out} {err}")

    def image(self):
        return (self.store / "board.img").read_bytes()

    def decode(self):
        """Independent reader of the board image."""
        data, at = self.image(), [0]

        def take(n):
            need(at[0] + n <= len(data), "image is short")
            out = data[at[0]:at[0] + n]
            at[0] += n
            return out

        def u8():
            return take(1)[0]

        def u32():
            return struct.unpack("<I", take(4))[0]

        def u64():
            return struct.unpack("<Q", take(8))[0]

        def text():
            return take(u8()).decode()

        def names():
            return [text() for _ in range(u8())]

        magic = take(8)
        version = u64()
        take(24)
        counts = [u32() for _ in range(4)]
        for _ in range(counts[0]):
            text()
        tasks = {}
        for _ in range(counts[1]):
            ident = u64()
            text()
            kind, status, revision, edit = u8(), u8(), u64(), u64()
            title = take(u32())
            take(u8() * 17)
            tasks[ident] = {"kind": kind, "status": status, "revision": revision, "edit": edit, "title": title}
        need(counts[2] == 0 and counts[3] == 0, "unexpected comments or links")
        out = {"version": version, "tasks": tasks, "records": []}
        if magic == b"NKWB0001":
            need(at[0] == len(data), "trailing bytes")
            return out
        need(magic == b"NKWB0006" and u8() == 0, "unexpected image kind")
        for _ in range(u32()):
            r = {"topic": text(), "task": u64(), "source_revision": u64(), "edit_version": u64(), "content": take(32),
                 "device": u64(), "inode": u64(), "handover": text(), "source_attempt": text(),
                 "source_session": text(), "source_generation": u64(), "source_fence": u64(), "superseded": u64(),
                 "workflow": text(), "resume": text(), "outcome": text(), "open_claim": u8(), "live_lease": u8(),
                 "required": names(), "deliverables": names(), "prior": names(), "digest": take(32)}
            for name in FIELDS:
                r[name] = text()
            r.update(hops=u64(), generation=u64(), fence=u64(), phase=u8(), reserved=u64(), authorized=u64(),
                     expiry=u64(), verifier=take(32), receipt_verifier=take(32), old_fence=u64(),
                     receipt_expiry=u64(), successor=u64(), receipt_revision=u64(), disposition=u8(),
                     payload=take(32), settled=u64())
            out["records"].append(r)
        need(at[0] == len(data), "trailing bytes")
        return out

    def grant(self, operation, **extra):
        state = self.decode()
        st = os.stat(self.store)
        grant = {"operation": operation, "topic": TOPIC, "task": "2",
                 "revision": str(state["tasks"][2]["revision"]), "expected": str(state["version"]),
                 "principal": "alice", "host": "host-1", "device": str(st.st_dev & 0xffffffff),
                 "inode": str(st.st_ino)}
        return {"grant": grant, **extra}

    def source(self):
        def u64(v):
            return struct.pack("<Q", v)

        def text(s):
            return bytes([len(s.encode())]) + s.encode()

        def names(items):
            return bytes([len(items)]) + b"".join(text(i) for i in items)

        row = self.decode()["tasks"][2]
        st = os.stat(self.store)
        content = hashlib.sha256(u64(2) + text(TOPIC) + bytes([row["kind"], row["status"]]) + u64(row["revision"])
                                 + u64(row["edit"]) + struct.pack("<I", len(row["title"])) + row["title"]).digest()
        source = {"handoverId": "h1", "sourceAttemptId": "old-attempt", "sourceSessionId": "old-session",
                  "workflowId": "flow", "resumeStepId": "implement", "outcome": "reconciled",
                  "taskRevision": row["revision"], "editVersion": row["edit"], "generation": 1, "fence": 4,
                  "supersededFence": 4, "openClaim": False, "liveLease": False, "requiredSteps": ["implement"],
                  "deliverables": ["report"], "priorExecutionIds": ["e0"], "contentDigest": content.hex()}
        body = (b"NKTAS001" + text(TOPIC) + u64(2) + u64(row["revision"]) + u64(row["edit"]) + content
                + u64(st.st_dev & 0xffffffff) + u64(st.st_ino) + text("h1") + text("old-attempt")
                + text("old-session") + u64(1) + u64(4) + u64(4) + text("flow") + text("implement")
                + text("reconciled") + b"\x00\x00" + names(["implement"]) + names(["report"]) + names(["e0"]))
        source["digest"] = hashlib.sha256(body).hexdigest()
        return source

    def serve(self, operation, binding):
        """Start one host. Returns the process, its bearer and its URL."""
        state = binding["grant"]
        args = ["task", "serve", "--attempts", "--store", str(self.store), "--topic", TOPIC, "--task", "2",
                "--revision", state["revision"], "--profile", "local", "--target", "local", "--operation", operation,
                "--write", "--expected", state["expected"], "--principal", "alice", "--host", "host-1", "--once"]
        read_end = filled_pipe(json.dumps(binding).encode())
        try:
            proc = with_fd3(self.binary, args, read_end, self.env)
        finally:
            os.close(read_end)
        self.children.append(proc)
        bearer = secrets.token_hex(32)
        try:
            announced = owned.announce(proc, bearer.encode() + b"\n", seconds=ANNOUNCE_SECONDS)
        finally:
            self.retire(proc)
        need(announced.port is not None, f"{operation} did not announce: {announced.line!r} {announced.failure}")
        url = announced.line.strip()
        self.hosts[url] = proc
        return proc, bearer, url

    def collect(self, proc):
        """Drains and collects one host under one deadline, once."""
        ended = owned.settle(proc, EXIT_SECONDS)
        self.retire(proc)
        need(not ended.timed_out and not ended.errors, owned.evidence("host did not end", ended))
        return ended

    def hand_off(self, url):
        """The host of an announced URL. Its one client now has the URL, so it
        leaves the URL registry; children holds it until it is collected."""
        return self.hosts.pop(url)

    def finish_host(self, proc, code=0):
        ended = self.collect(proc)
        err = ended.err.decode("utf-8", "replace")
        need(ended.code == code, f"host exit {ended.code}, wanted {code}: {err}")
        return err

    def post(self, url, bearer, document, variables):
        port = int(url.split(":")[2].split("/")[0])
        body = json.dumps({"query": document, "variables": variables}).encode()
        head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {bearer}\r\n"
                f"Content-Type: application/json\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n")
        host = self.hand_off(url)
        try:
            (reply, failure), _ = owned.drained(
                host, lambda: one_shot.exchange(port, head.encode() + body, EXCHANGE_SECONDS), EXIT_SECONDS)
        finally:
            self.retire(host)
        need(failure is None, f"exchange: {failure}")
        head, _, reply = reply.partition(b"\r\n\r\n")
        status = re.match(rb"HTTP/1\.[01] ([0-9]{3}) ", head)
        need(status is not None, f"no HTTP status: {head[:200]!r}")
        return int(status.group(1)), reply

    def call(self, operation, binding, document, variables, code=0):
        proc, bearer, url = self.serve(operation, binding)
        status, reply = self.post(url, bearer, document, variables)
        self.finish_host(proc, code)
        need(status == 200, f"{operation} status {status} {reply!r}")
        need(bearer.encode() not in reply, "bearer echoed")
        return json.loads(reply)

    def argv(self, binding, operation):
        grant = binding["grant"]
        return ["task", "serve", "--attempts", "--store", str(self.store), "--topic", TOPIC, "--task", "2",
                "--revision", grant["revision"], "--profile", "local", "--target", "local", "--operation", operation,
                "--write", "--expected", grant["expected"], "--principal", "alice", "--host", "host-1", "--once"]

    def bad_binding(self, label, args, raw):
        """A broken FD 3 object stops the host before it announces anything."""
        before = self.image()
        read_end, write_end = os.pipe()

        def feed():
            try:
                with os.fdopen(write_end, "wb") as pipe:
                    pipe.write(raw)
            except BrokenPipeError:
                pass

        writer = threading.Thread(target=feed)
        proc = None
        try:
            try:
                proc = with_fd3(self.binary, args, read_end, self.env)
                self.children.append(proc)
            finally:
                os.close(read_end)
            writer.start()
            out, _ = self.communicate(proc, (secrets.token_hex(32) + "\n").encode())
        finally:
            # The end of the only reader lets a blocked writer return.
            if proc in self.children:
                owned.reap([proc], grace=0.0)
                self.retire(proc)
            if writer.ident is None:
                os.close(write_end)
            else:
                writer.join(timeout=20)
        need(not writer.is_alive(), f"{label} binding: the writer did not end")
        need(proc.returncode == 1 and not out and self.image() == before, f"{label} binding: {proc.returncode}")

    def denied(self, label, operation, binding, document, variables):
        """The request gets errors and no data, and the board is untouched."""
        before = self.image()
        proc, bearer, url = self.serve(operation, binding)
        _, reply = self.post(url, bearer, document, variables)
        need(self.collect(proc).code in (0, 1), f"{label}: host exit {proc.returncode}")
        parsed = json.loads(reply)
        need(bool(parsed.get("errors")) and not any((parsed.get("data") or {}).values()), f"{label}: {reply!r}")
        need(self.image() == before, f"{label} changed the board")

    def claim_cli(self, document_binding):
        proc, bearer, url = self.serve("takeoverTask", document_binding)
        read_end, write_end = os.pipe()
        with os.fdopen(read_end, "rb") as pipe:
            try:
                client = with_fd3(self.binary, ["task", "takeover", "2", "--handover-id", "h1", "--endpoint", url],
                                  write_end, self.env)
                self.children.append(client)
                self.hand_off(url)
            finally:
                os.close(write_end)
            try:
                (out, err), _ = owned.drained(
                    proc, lambda: self.communicate(client, bearer.encode() + b"\n"), EXIT_SECONDS)
            finally:
                self.retire(proc)
            token = pipe.read().decode()
        self.finish_host(proc)
        need(client.returncode == 0, f"takeover exit {client.returncode} {err!r}")
        need(re.fullmatch(r"[A-Za-z0-9_-]{43}\n", token) is not None, "token shape on FD 3")
        token = token.strip()
        need(token.encode() not in out + err and bearer.encode() not in out + err, "credential in CLI output")
        return token, out.decode()


TAKE = ("mutation Take($input: TakeoverTaskInput!) { takeoverTask(input: $input) "
        "{ attemptId fence heartbeatToken errors { code message } } }")
BEAT = ("mutation Beat($id: String!, $token: String!) { heartbeatAttempt(attemptId: $id, token: $token) "
        "{ attemptId fence expiresAt fenced errors { code message } } }")
FINISH = ("mutation Finish($input: ReportAttemptInput!) { reportAttempt(input: $input) "
          "{ attemptId taskState decisionKind handoverId errors { code message } } }")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def codes(reply, field):
    return [e["code"] for e in reply["data"][field]["errors"]]


def launch_refusals(t):
    binding = t.grant("takeoverTask", source=t.source())
    args = t.argv(binding, "takeoverTask")
    before = t.image()
    swapped = args[:5] + args[7:9] + args[5:7] + args[9:]
    for label, argv in (("reordered", swapped), ("extra", args + ["--once"]), ("mixed", args[:-1] + ["--serve"]),
                        ("missing", args[:-1])):
        code, out, _ = t.cli(*argv)
        need(code == 2 and not out, f"{label} operands: {code}")
    code, out, _ = t.cli(*args)
    need(code == 1 and not out, f"serve without FD 3: {code}")
    need(t.image() == before, "launch refusal changed the board")

    raw = json.dumps(binding)
    t.bad_binding("duplicate key", args, ('{"grant":' + json.dumps(binding["grant"]) + "," + raw[1:]).encode())
    t.bad_binding("unknown key", args, json.dumps(dict(binding, extra=1)).encode())
    t.bad_binding("truncated", args, raw[:-1].encode())
    t.bad_binding("trailing value", args, (raw + "{}").encode())
    t.bad_binding("oversized", args, (raw + " " * (32 * 1024)).encode())


def request_refusals(t):
    def take():
        return t.grant("takeoverTask", source=t.source())

    good = {"input": {"taskId": "2"}}
    head = "mutation Take($input: TakeoverTaskInput!) { "
    errors = " errors { code message } }"
    root = "takeoverTask(input: $input) { "
    for label, document, variables in (
            ("token twice", head + root + "a: heartbeatToken b: heartbeatToken" + errors + " }", good),
            ("token in fragment", head + root + "heartbeatToken ...F" + errors + " } "
             "fragment F on TakeoverTaskPayload { again: heartbeatToken }", good),
            ("two roots", head + "a: " + root + "heartbeatToken" + errors + " b: " + root + "attemptId" + errors + " }",
             good),
            ("query", "{ attemptUnavailable }", {}),
            ("ungranted field", BEAT, {"id": "a", "token": "b"}),
            ("number for ID", TAKE, {"input": {"taskId": 2}}),
            ("unknown input", TAKE, {"input": {"taskId": "2", "extra": True}})):
        t.denied(label, "takeoverTask", take(), document, variables)

    # Request data can confirm the grant and never widen it.
    before = t.image()
    for code, extras in (("unauthorized", ({"principal": "mallory"}, {"hostId": "host-2"}, {"traits": ["gpu"]})),
                         ("invalid_input", ({"handoverId": "h2"}, {"backend": "other"}, {"forceOrphan": True},
                                            {"taskId": "3"}))):
        for extra in extras:
            reply = t.call("takeoverTask", take(), TAKE, {"input": dict({"taskId": "2"}, **extra)})
            need(codes(reply, "takeoverTask") == [code] and t.image() == before, f"widened {extra}: {reply}")

    stale = take()
    stale["grant"]["revision"] = str(int(stale["grant"]["revision"]) - 1)
    reply = t.call("takeoverTask", stale, TAKE, good)
    need(codes(reply, "takeoverTask") == ["conflict"] and t.image() == before, "stale revision claimed")

    disconnected(t, take(), before)


def disconnected(t, binding, before):
    """A client that leaves mid request spends the shot."""
    proc, _, url = t.serve("takeoverTask", binding)
    port = int(url.split(":")[2].split("/")[0])
    with socket.create_connection(("127.0.0.1", port), timeout=EXCHANGE_SECONDS) as s:
        t.hand_off(url)
        s.sendall(b"POST /graphql HTTP/1.1\r\n")
    need(t.collect(proc).code in (0, 1) and t.image() == before, "disconnect")


def independent_claim(binary, base):
    """A claim by the second client, without the noko client."""
    with Suite(binary, base) as t:
        claim_without_client(t)


def claim_without_client(t):
    t.build_board()
    reply = t.call("takeoverTask", t.grant("takeoverTask", source=t.source()), TAKE, {"input": {"taskId": "2"}})
    need(codes(reply, "takeoverTask") == [], f"independent claim {reply}")
    got = reply["data"]["takeoverTask"]
    record = t.decode()["records"][0]
    need(got["attemptId"] == record["attempt"] and got["fence"] == record["fence"] == 5, "independent claim ids")
    need(record["verifier"] == hashlib.sha256(got["heartbeatToken"].encode()).digest(), "independent verifier")
    need(got["heartbeatToken"].encode() not in t.image(), "independent token stored")


def unselected_token(binary, base):
    """A claim may omit the token. It still spends the seal and recovers nothing."""
    with Suite(binary, base) as t:
        claim_without_token(t)


def claim_without_token(t):
    t.build_board()
    document = ("mutation Take($input: TakeoverTaskInput!) { takeoverTask(input: $input) "
                "{ attemptId fence errors { code message } } }")
    reply = t.call("takeoverTask", t.grant("takeoverTask", source=t.source()), document, {"input": {"taskId": "2"}})
    need(codes(reply, "takeoverTask") == [] and reply["data"]["takeoverTask"]["fence"] == 5, f"omitted token {reply}")
    need(len(t.decode()["records"]) == 1, "omitted token did not claim")
    spent = t.image()
    reply = t.call("takeoverTask", t.grant("takeoverTask", source=t.source()), TAKE, {"input": {"taskId": "2"}})
    need(codes(reply, "takeoverTask") == ["conflict"] and t.image() == spent, "spent seal claimed again")


def suite(binary, base):
    with Suite(binary, base) as t:
        lifecycle(t)


def lifecycle(t):
    t.build_board()

    # Offline help and usage. Neither needs FD 3, stdin or a store.
    for args in (("task", "serve", "--attempts", "--help"), ("task", "takeover", "--help")):
        code, out, _ = t.cli(*args)
        need(code == 0 and "noko task takeover" in out, f"help {args}")
    for args in (("task", "serve", "--attempts"), ("task", "serve", "--attempts", "--once"), ("task", "takeover", "2")):
        code, out, _ = t.cli(*args)
        need(code == 2 and not out, f"usage {args}: {code}")

    # A binding that disagrees with the operands stops before any bind.
    before = t.image()
    bad = t.grant("takeoverTask", source=t.source())
    good_expected = bad["grant"]["expected"]
    bad["grant"]["principal"] = "mallory"
    args = ["task", "serve", "--attempts", "--store", str(t.store), "--topic", TOPIC, "--task", "2", "--revision",
            bad["grant"]["revision"], "--profile", "local", "--target", "local", "--operation", "takeoverTask",
            "--write", "--expected", good_expected, "--principal", "alice", "--host", "host-1", "--once"]
    read_end = filled_pipe(json.dumps(bad).encode())
    try:
        proc = with_fd3(t.binary, args, read_end, t.env)
        t.children.append(proc)
    finally:
        os.close(read_end)
    out, _ = t.communicate(proc, (secrets.token_hex(32) + "\n").encode())
    need(proc.returncode == 1 and not out and t.image() == before, "mismatched binding was served")

    # A wrong bearer consumes the shot and changes nothing.
    proc, _, url = t.serve("takeoverTask", t.grant("takeoverTask", source=t.source()))
    status, _ = t.post(url, "0" * 64, "{ x }", {})
    t.collect(proc)
    need(status == 401 and t.image() == before, "wrong bearer")

    launch_refusals(t)
    request_refusals(t)

    # Two hosts hold the same grant. Only the first claim publishes.
    racing = t.grant("takeoverTask", source=t.source())
    loser, loser_bearer, loser_url = t.serve("takeoverTask", racing)
    token, report = t.claim_cli(racing)
    claimed = t.image()
    _, reply = t.post(loser_url, loser_bearer, TAKE, {"input": {"taskId": "2"}})
    t.finish_host(loser)
    need(codes(json.loads(reply), "takeoverTask") == ["conflict"] and t.image() == claimed, "competing claim")
    reply = t.call("takeoverTask", t.grant("takeoverTask", source=t.source()), TAKE, {"input": {"taskId": "2"}})
    need(codes(reply, "takeoverTask") == ["conflict"] and t.image() == claimed, "second activation")
    code, out, err = t.cli("work", "list", "--store", str(t.store), "--topic", TOPIC, "--json")
    need(code == 0 and t.image() == claimed, f"work list on an attempt board: {code} {out} {err}")
    state = t.decode()
    record = state["records"][0]
    need(state["version"] == 5 and state["tasks"][2]["revision"] == 3 and state["tasks"][2]["status"] == 3,
         f"claim board {state['version']}")
    need(record["phase"] == 0 and record["fence"] == 5 and record["generation"] == 2, "claim record")
    need(record["expiry"] == record["authorized"] + 300000, "claim ttl")
    need(record["verifier"] == hashlib.sha256(token.encode()).digest(), "verifier")
    need(token.encode() not in t.image(), "token stored")
    need(f"attempt {record['attempt']}\n" in report and "fence 5\n" in report, "claim report")
    code, _, _ = t.edit("retitle", state["version"], "2", "bypass")
    need(code == 1, "a running task accepted a generic edit")

    lease = {"attemptId": record["attempt"], "sessionId": record["session"], "generation": 2, "fence": 5}
    before = t.image()
    reply = t.call("heartbeatAttempt", t.grant("heartbeatAttempt", lease=lease), BEAT,
                   {"id": record["attempt"], "token": "A" * 43})
    need(codes(reply, "heartbeatAttempt") == ["unauthorized"] and t.image() == before, "wrong lease token")
    reply = t.call("heartbeatAttempt", t.grant("heartbeatAttempt", lease=lease), BEAT,
                   {"id": record["attempt"], "token": token})
    need(codes(reply, "heartbeatAttempt") == [], f"heartbeat {reply}")
    beat = reply["data"]["heartbeatAttempt"]
    need(beat["fence"] == 5 and beat["fenced"] is False, "heartbeat payload")
    held = t.image()
    reply = t.call("heartbeatAttempt", t.grant("heartbeatAttempt", lease=lease), BEAT,
                   {"id": "other-attempt", "token": token})
    need(codes(reply, "heartbeatAttempt") == ["unauthorized"] and t.image() == held, "foreign attempt")
    for label, wrong in (("session", {"sessionId": "other"}), ("generation", {"generation": 1}), ("fence", {"fence": 4})):
        reply = t.call("heartbeatAttempt", t.grant("heartbeatAttempt", lease=dict(lease, **wrong)), BEAT,
                       {"id": record["attempt"], "token": token})
        need(codes(reply, "heartbeatAttempt") == ["unauthorized"] and t.image() == held, f"wrong {label}")
    need(t.decode()["records"][0]["expiry"] >= record["expiry"], "expiry shortened")

    output = "implemented"
    snapshot = {"schema": "local-terminal-1", "sessionId": record["session"], "parentSessionId": None,
                "workflowId": "flow", "status": "completed", "startedMs": record["authorized"],
                "endedMs": record["authorized"] + 1, "priorExecutionIds": ["e0"],
                "steps": [{"stepId": "implement", "executionId": "e1", "status": "completed", "output": output,
                           "outputDigest": hashlib.sha256(output.encode()).hexdigest()}]}
    deliverables = [{"id": "report", "content": "all done ✓\n"}]

    def settle_report(shot):
        content = deliverables[0]["content"].encode()
        return {"mode": "settle", "snapshotDigest": hashlib.sha256(canonical(shot)).hexdigest(),
                "deliverables": [{"id": "report", "length": len(content),
                                  "digest": hashlib.sha256(content).hexdigest()}]}

    def variables(shot, items):
        return {"input": {"attemptId": record["attempt"], "token": token, "snapshot": shot, "deliverables": items}}

    incomplete = dict(snapshot, steps=[])
    before = t.image()
    reply = t.call("reportAttempt", t.grant("reportAttempt", lease=lease, report=settle_report(incomplete)), FINISH,
                   variables(incomplete, deliverables))
    need(codes(reply, "reportAttempt") == ["invalid_input"] and t.image() == before, "incomplete work settled")
    reply = t.call("reportAttempt", t.grant("reportAttempt", lease=lease, report={"mode": "receipt"}), FINISH,
                   variables(snapshot, deliverables))
    need(codes(reply, "reportAttempt") == ["conflict"] and t.image() == before, "receipt before settlement")

    # Three hosts hold one settle grant. One report publishes.
    settling = t.grant("reportAttempt", lease=lease, report=settle_report(snapshot))
    same = t.serve("reportAttempt", settling)
    other = t.serve("reportAttempt", settling)
    reply = t.call("reportAttempt", settling, FINISH, variables(snapshot, deliverables))
    settled = t.image()
    for (proc, bearer, url), items, wanted in ((same, deliverables, []),
                                               (other, [{"id": "report", "content": "changed"}], ["conflict"])):
        _, raced = t.post(url, bearer, FINISH, variables(snapshot, items))
        t.finish_host(proc)
        need(codes(json.loads(raced), "reportAttempt") == wanted and t.image() == settled, "competing report")
    need(codes(reply, "reportAttempt") == [], f"report {reply}")
    need(reply["data"]["reportAttempt"]["taskState"] == "done", "report payload")
    state = t.decode()
    done = state["records"][0]
    need(state["tasks"][2]["status"] == 9 and state["tasks"][2]["revision"] == 4, "settled board")
    need(done["phase"] == 1 and done["fence"] == 6 and done["successor"] == 6 and done["old_fence"] == 5, "receipt")
    need(done["verifier"] == bytes(32) and token.encode() not in t.image(), "lease not released")

    before = t.image()
    retry = {"mode": "receipt"}
    reply = t.call("reportAttempt", t.grant("reportAttempt", lease=lease, report=retry), FINISH,
                   variables(snapshot, deliverables))
    need(codes(reply, "reportAttempt") == [] and t.image() == before, f"exact retry {reply}")
    reply = t.call("reportAttempt", t.grant("reportAttempt", lease=lease, report=retry), FINISH,
                   variables(snapshot, [{"id": "report", "content": "changed"}]))
    need(codes(reply, "reportAttempt") == ["conflict"] and t.image() == before, "changed retry")

    # Another edit of the topic moves V. An exact retry stays idempotent with the
    # old receipt grant and with the original settle grant.
    old = t.grant("reportAttempt", lease=lease, report=retry)
    code, out, err = t.edit("create", t.decode()["version"], "task", "other")
    need(code == 0, f"unrelated edit: {code} {out} {err}")
    before = t.image()
    for label, grant in (("receipt grant", old), ("settle grant", settling)):
        reply = t.call("reportAttempt", grant, FINISH, variables(snapshot, deliverables))
        need(codes(reply, "reportAttempt") == [] and t.image() == before, f"replay with {label}: {reply}")
    reply = t.call("reportAttempt", settling, FINISH, variables(snapshot, [{"id": "report", "content": "changed"}]))
    need(codes(reply, "reportAttempt") == ["conflict"] and t.image() == before, "changed settle replay")
    wrong = t.grant("reportAttempt", lease=lease, report=retry)
    wrong["grant"]["revision"] = "3"
    reply = t.call("reportAttempt", wrong, FINISH, variables(snapshot, deliverables))
    need(codes(reply, "reportAttempt") == ["conflict"] and t.image() == before, "stale revision retry")

    # A damaged receipt fails closed. The restored image serves the retry again.
    current = t.grant("reportAttempt", lease=lease, report=retry)
    damaged = bytearray(before)
    damaged[len(damaged) - 57] ^= 1  # low byte of the successor fence
    (t.store / "board.img").write_bytes(damaged)
    reply = t.call("reportAttempt", current, FINISH, variables(snapshot, deliverables))
    need(codes(reply, "reportAttempt") == ["internal"] and t.image() == bytes(damaged), "damaged receipt")
    (t.store / "board.img").write_bytes(before)
    reply = t.call("reportAttempt", current, FINISH, variables(snapshot, deliverables))
    need(codes(reply, "reportAttempt") == [] and t.image() == before, "restored retry")
    print(f"task attempt process check passed for {t.binary}")


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: process.py SCRATCH BINARY [BINARY ...]")
    scratch = Path(sys.argv[1])
    scratch.mkdir(mode=0o700)
    for index, binary in enumerate(sys.argv[2:]):
        suite(Path(binary).resolve(), scratch / f"suite-{index}")
        independent_claim(Path(binary).resolve(), scratch / f"client-{index}")
        unselected_token(Path(binary).resolve(), scratch / f"omitted-{index}")


if __name__ == "__main__":
    main()
