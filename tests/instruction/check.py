"""Process acceptance of the local instruction inbox.

Usage: check.py NOKO FORGE ENROLL DRIVER

Every command is a separate foreground process over synthetic private
directories below RAVEN_RUN_DIR. Nothing uses the network, a provider or user
state. FORGE signs delegation envelopes, ENROLL signs enrollment records and
DRIVER is an independent consumer of the public boundary that counts runner
entries and injects faults.
"""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time

NOKO, FORGE, ENROLL, DRIVER = (str(Path(a).resolve()) for a in sys.argv[1:5])
TOPIC = "topic:alpha"
BOT = "42"
OWNER, WORKER, REVIEWER, STRANGER = 1, 2, 3, 4
SENTINEL = "SENTINEL-INPUT"
SERIAL = [0]


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def serial():
    SERIAL[0] += 1
    return SERIAL[0]


def drone_id():
    n = serial()
    return f"{n:08x}-0000-7000-8000-{n:012x}"


def environment():
    return {"HOME": str(BASE), "TMPDIR": str(BASE), "XDG_CONFIG_HOME": str(BASE / "xdg"), "PATH": "/usr/bin:/bin"}


def execute(argv, code):
    proc = subprocess.run([str(a) for a in argv], capture_output=True, timeout=60, env=environment(), cwd=BASE)
    require(proc.returncode == code, f"{argv[1:]} exit {proc.returncode} want {code}: {proc.stdout!r} {proc.stderr!r}")
    return proc


def noko(args, code=0):
    return execute([NOKO, *args], code)


def forge(*args):
    proc = subprocess.run([FORGE, *map(str, args)], capture_output=True, timeout=60, check=True)
    return proc.stdout.decode().split()


def private(name):
    path = BASE / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def identity(path):
    st = os.stat(path)
    return st.st_dev & 0xFFFFFFFF, st.st_ino


def quoted(text):
    return json.dumps(text, ensure_ascii=False)


def bare_snapshot(text):
    data = text.encode()
    pre = hashlib.sha256(b"NKPRED1").digest()
    return hashlib.sha256(b"NKSNAP1" + len(data).to_bytes(4, "little") + data + b"noko.literal.v1" + pre).hexdigest()


class World:
    def __init__(self, tag, tasks=1):
        self.tag = tag
        self.host = private(f"host-{tag}")
        self.board = private(f"board-{tag}")
        self.topics = private(f"topics-{tag}")
        self.work = private(f"work-{tag}")
        self.log = BASE / f"entries-{tag}"
        self.slots = 0
        noko(["topic", "create", "--store", self.topics, "--bot", BOT, "--topic", TOPIC, "--title", "Alpha", "--order", 0,
              "--profile", "local", "--target", "local", "--operation", "noko.topic.create", "--write", "--expected", 0])
        self.edit_board("register", 0)
        for index in range(tasks):
            self.edit_board("create", 1 + index, "task", f"task {index}")
        for index in range(tasks):
            self.edit_board("status", 1 + tasks + index, 2 + index, "todo", 0)

    def edit_board(self, action, expected, *positional):
        noko(["work", action, "--store", self.board, "--topic", TOPIC, "--profile", "local", "--target", "local",
              "--operation", f"noko.work.{action}", "--write", "--expected", expected, *positional])

    def pause(self):
        noko(["topic", "pause", "--store", self.topics, "--bot", BOT, "--topic", TOPIC, "--profile", "local",
              "--target", "local", "--operation", "noko.topic.pause", "--write", "--expected", 1])

    def base(self, group, action, task, name):
        return [group, action, "--store", self.board, "--topics", self.topics, "--bot", BOT, "--topic", TOPIC,
                "--task", task, "--name", name]

    def status(self, task, name):
        return json.loads(noko(self.base("drone", "status", task, name) + ["--json"]).stdout)

    def envelope(self, route, seed, fences, **fields):
        keep = ("task", "bot", "name", "topic_device", "topic_inode", "policy", "device", "inode", "nonce",
                "version", "revision", "edit_version", "content", "generation", "attempt", "epoch", "head")
        values = {k: fences[k] for k in keep}
        values.update(route=route, id=serial(), topic=TOPIC, prior_deadline=fences["deadline"], deadline=0,
                      owner=fences.get("owner", KEYS[0]), worker=fences.get("worker", KEYS[1]),
                      reviewer=fences.get("reviewer", KEYS[2]))
        if "snapshot" in fences:
            values["snapshot"] = fences["snapshot"]
        values.update(fields)
        return forge("sign", seed, *[f"{k}={v}" for k, v in values.items()]), values

    def signed_edit(self, group, action, seed, fences, **fields):
        (request, signature), values = self.envelope(action, seed, fences, **fields)
        noko(self.base(group, action, values["task"], values["name"]) + [
            "--profile", "local", "--target", "local", "--operation", f"noko.{group}.{action}", "--write",
            "--expected", values["version"], "--request", request, "--signature", signature, "--json"])

    def delegate(self, task, text, name, ttl=600, chained=False):
        # A preview refuses control characters, so a task without predecessors
        # computes the signed snapshot itself.
        shown = text if chained else "placeholder"
        fences = json.loads(noko(self.base("specialist", "preview", task, name) + [
            "--worker", KEYS[1], "--reviewer", KEYS[2], "--ttl", ttl, "--input", shown, "--json"]).stdout)
        require(fences["eligible"], fences)
        extra = {} if chained else {"snapshot": bare_snapshot(text)}
        self.signed_edit("specialist", "delegate", OWNER, fences, payload=text, deadline=fences["now"] + ttl, **extra)

    def accept(self, task, name):
        fences = self.status(task, name)
        self.signed_edit("work", "accept", REVIEWER, fences, ref=fences["delivery"])

    def authorize(self, task, text, name, seed=OWNER, drone=None, after=(), slot=None, **overrides):
        """Sign the worker Run and the owner record. Returns (drone, slot path, bytes)."""
        fences = self.status(task, name)
        (request, signature), _ = self.envelope("run", WORKER, fences, payload=text)
        drone = drone or drone_id()
        host, board, topics, work = map(identity, (self.host, self.board, self.topics, self.work))
        fields = dict(revision=1, revoked=0, expires=int(time.time()) + 3600,
                      host_device=host[0], host_inode=host[1], board_device=board[0], board_inode=board[1],
                      topics_device=topics[0], topics_inode=topics[1], work_device=work[0], work_inode=work[1],
                      bot=BOT, topic=TOPIC, operation="noko.literal.v1", modes="ordinary,detach,immediate,resume",
                      placement="local,default", drone=drone, task=task, generation=fences["generation"],
                      attempt=fences["attempt"], epoch=fences["epoch"], board_path=self.board,
                      topics_path=self.topics, work_path=self.work, text=text, envelope=request,
                      worker_signature=signature)
        if after:
            fields["after"] = ",".join(after)
        fields.update(overrides)
        record = self.sign_record(seed, fields)
        if slot is None:
            slot = self.slots
            self.slots += 1
        path = self.host / f"grant-{slot:02d}.nks"
        self.put(path, record)
        return drone, path, fields

    def sign_record(self, seed, fields):
        proc = subprocess.run([ENROLL, str(seed), *[f"{k}={v}" for k, v in fields.items()]],
                              capture_output=True, timeout=60, check=True)
        return bytes.fromhex(proc.stdout.decode().strip())

    def put(self, path, data):
        path.write_bytes(data)
        os.chmod(path, 0o600)

    def ready(self, text="report ready", task=2, name="builder", **overrides):
        self.delegate(task, text, name)
        return self.authorize(task, text, name, **overrides)

    def send(self, *args, code=0):
        return noko(["send", *args, "--host", self.host], code)

    def drive(self, fault, *args, code=0):
        return execute([DRIVER, self.log, fault, *args, "--host", self.host], code)

    def entries(self):
        return len(self.log.read_bytes()) if self.log.exists() else 0

    def database(self, sql, args=(), write=False):
        path = self.host / "inbox.db"
        if not path.exists():
            return []
        db = sqlite3.connect(path.as_uri() + ("?mode=rw" if write else "?mode=ro"), uri=True)
        try:
            out = db.execute(sql, args).fetchall()
            db.commit()
            return out
        finally:
            db.close()

    def row(self, drone):
        key = bytes.fromhex(drone.replace("-", ""))
        found = self.database("SELECT r.state, i.input, r.evidence, r.digest FROM intake i JOIN receipt r "
                              "ON r.drone=i.drone WHERE i.drone=?", (key,))
        return found[0] if found else None

    def rows(self):
        out = self.database("SELECT (SELECT count(*) FROM intake), (SELECT count(*) FROM edge), "
                            "(SELECT count(*) FROM receipt)")
        return out[0] if out else (0, 0, 0)


PENDING, CLAIMED, STARTED, COMPLETED, DENIED, FAILED, CANCELLED = range(1, 8)


def verify_completed(w, drone, text, task=2, name="builder"):
    """Independent check of the inbox row against the signed board evidence."""
    state, stored, evidence, digest = w.row(drone)
    shown = w.status(task, name)
    require(state == COMPLETED and stored == text.encode(), (state, stored))
    require(evidence.hex() == shown["delivery"], "evidence is not the board delivery")
    require(digest == hashlib.sha256(text.encode()).digest(), "digest")
    require(shown["phase"] == "pending", shown)


def refused(w, reason, *args, fault=None):
    proc = w.drive(fault, *args, "--output", "jsonl", code=1) if fault else w.send(*args, "--output", "jsonl", code=1)
    frame = f'{{"message":{quoted(reason)},"type":"error"}}\n'.encode()
    require(proc.stdout == frame and proc.stderr == b"", (reason, proc.stdout, proc.stderr))


def status_of(w, drone, state):
    proc = w.send("--status", drone, "--output", "json")
    require(proc.stdout == f'{{"drone_id":"{drone}","state":"{state}"}}\n'.encode(), proc.stdout)


def usage_and_refusals_before_io():
    w = World("usage")
    require(noko(["send", "--help"]).stdout.startswith(b"noko send:"), "help")
    nine = []
    for _ in range(9):
        nine += ["--after", drone_id()]
    one = drone_id()
    cases = [[], ["x", "y"], ["-x"], ["x", "--bot", "1"], ["x", "--local", "--node", "n"],
             ["x", "--node", "n", "--local"], ["x", "--detach", "--immediate"], ["x", "--immediate", "--detach"],
             ["x", "--output", "xml"], ["x", "--after", "nope"], ["x", "--after", one, "--after", one],
             ["x", *nine], ["x", "--topic", ""], ["x", "--resume", one], ["--status", one, "--detach"], [" "]]
    for args in cases:
        proc = w.send(*args, code=2)
        require(proc.stdout == b"", (args, proc.stdout))
    noko(["send", "x"], 2)
    refused(w, "placement_unavailable", "x", "--node", "local")
    refused(w, "placement_unavailable", "x", "--node", "far")
    refused(w, "unsupported_workflow", "x", "--workflow", "other")
    require(list(w.host.iterdir()) == [], "a refusal wrote to the host")
    refused(w, "no_authorization", SENTINEL)
    require(not (w.host / "inbox.db").exists(), "refusal created the inbox")


def ordinary_formats():
    texts = ['say "hi" \\ now', "line one\nline two\ttab", "こんにちは ✓ report"]
    for index, text in enumerate(texts):
        for fmt in ("text", "json", "jsonl"):
            w = World(f"formats-{index}-{fmt}")
            drone, _, _ = w.ready(text)
            args = [text, "--output", fmt, "--working-dir", w.work, "--topic", "alpha", "--workflow", "delegated"]
            first = w.drive("none", *args)
            routing = f'{{"bot_id":42,"drone_id":"{drone}","placement_node":"local","topic":"{TOPIC}"}}'
            if fmt == "text":
                want = text.encode()
                require(first.stderr == f"drone_id: {drone}\nstate: completed\n".encode(), first.stderr)
            elif fmt == "json":
                want = f'{{"drone_id":"{drone}","output":{quoted(text)}}}\n'.encode()
            else:
                want = (f'{{"data":{routing},"type":"routing"}}\n'
                        f'{{"drone_id":"{drone}","state":"started","type":"progress"}}\n'
                        f'{{"body":{quoted(text)},"type":"output"}}\n'
                        f'{{"drone_id":"{drone}","type":"completed"}}\n').encode()
            require(first.stdout == want, (fmt, first.stdout, want))
            verify_completed(w, drone, text)
            # An exact repeat returns the same result without computing again.
            again = w.send(*args)
            require(again.stdout == want and w.entries() == 1, (again.stdout, w.entries()))
            status_of(w, drone, "completed")


def detached_resume_and_immediate():
    w = World("detach")
    text = "resume me"
    drone, _, _ = w.ready(text)
    proc = w.drive("none", text, "--detach")
    require(proc.stdout == f"bot_id: 42\ntopic: {TOPIC}\ndrone_id: {drone}\nplacement_node: local\n".encode(), proc.stdout)
    routing = f'{{"bot_id":42,"drone_id":"{drone}","placement_node":"local","topic":"{TOPIC}"}}'
    require(w.send(text, "--detach", "--output", "json").stdout == (routing + "\n").encode(), "detached json")
    require(w.send(text, "--detach", "--output", "jsonl").stdout
            == f'{{"data":{routing},"type":"detached"}}\n'.encode(), "detached jsonl")
    require(w.entries() == 0 and w.row(drone)[0] == PENDING and w.rows() == (1, 0, 1), "detach computed")
    status_of(w, drone, "pending")
    require(w.status(2, "builder")["phase"] == "active", "detach delivered")
    require(w.drive("none", "--resume", drone).stdout == text.encode(), "resume")
    require(w.drive("none", "--resume", drone).stdout == text.encode() and w.entries() == 1, "second resume")
    verify_completed(w, drone, text)

    now = World("immediate")
    drone, _, _ = now.ready("right away")
    require(now.send("right away", "--immediate", "--local").stdout == b"right away", "immediate")
    verify_completed(now, drone, "right away")

    gone = World("lost-host")
    drone_b, _, _ = gone.ready("keep")
    gone.send("keep", "--detach")
    empty = private("host-empty")
    proc = noko(["send", "--resume", drone_b, "--host", empty, "--output", "jsonl"], 1)
    require(proc.stdout == b'{"message":"unknown_id","type":"error"}\n', proc.stdout)
    noko(["send", "--resume", drone_b, "--host", BASE / "no-such-host"], 1)


def authorization_and_scope():
    w = World("scope")
    text = f"{SENTINEL} scope"
    drone, path, fields = w.ready(text)
    good = path.read_bytes()
    other = private("work-other")
    for reason, args in (("no_authorization", ["different"]), ("no_authorization", [text, "--topic", "beta"]),
                         ("no_authorization", [text, "--working-dir", other]),
                         ("no_authorization", [text, "--after", drone_id()])):
        refused(w, reason, *args)
    for reason, changes, seed, args in (
            ("revoked", {"revoked": 1}, OWNER, []),
            ("expired", {"expires": int(time.time()) - 1}, OWNER, []),
            ("denied_consent", {}, STRANGER, []),
            ("binding_changed", {"host_inode": int(fields["host_inode"]) + 1}, OWNER, []),
            ("binding_changed", {"work_inode": int(fields["work_inode"]) + 1}, OWNER, []),
            ("unsupported_operation", {"operation": "noko.shell.v1"}, OWNER, []),
            ("denied_placement", {"placement": "local"}, OWNER, []),
            ("denied_placement", {"placement": "default"}, OWNER, ["--local"]),
            ("denied_mode", {"modes": "ordinary"}, OWNER, ["--detach"]),
            ("denied_mode", {"modes": "ordinary"}, OWNER, ["--immediate"]),
            ("malformed_authorization", {"bot": 7}, OWNER, []),
            ("aliased_store", {"work_path": w.host, "work_device": identity(w.host)[0],
                               "work_inode": identity(w.host)[1]}, OWNER, [])):
        w.put(path, w.sign_record(seed, dict(fields, **changes)))
        refused(w, reason, text, *args)
        require(w.rows() == (0, 0, 0), (reason, "left a row"))
    w.put(path, good)
    second = w.host / "grant-07.nks"
    w.put(second, w.sign_record(OWNER, dict(fields, drone=drone_id())))
    refused(w, "ambiguous_authorization", text)
    w.put(second, b"NKSEND01 not a record")
    refused(w, "malformed_authorization", text)
    second.unlink()
    for target, mode, restore, reason in ((w.host, 0o755, 0o700, "unsafe_host"),
                                          (path, 0o644, 0o600, "malformed_authorization"),
                                          (w.board, 0o755, 0o700, "unsafe_store"),
                                          (w.work, 0o777, 0o700, "unsafe_store")):
        os.chmod(target, mode)
        refused(w, reason, text)
        os.chmod(target, restore)
    link = BASE / "host-link"
    link.symlink_to(w.host)
    noko(["send", text, "--host", link], 1)
    require(w.rows() == (0, 0, 0) and w.entries() == 0, "refusals changed the inbox")
    require(w.send(text, "--local").stdout == text.encode(), "restored")
    # A changed record under one Run identity conflicts.
    w.put(path, w.sign_record(OWNER, dict(fields, revision=2)))
    refused(w, "conflict", text)

    # A board edit after signing makes the signed Run stale.
    stale = World("stale-board")
    stale.ready("stale")
    stale.edit_board("create", stale.status(2, "builder")["version"], "task", "later")
    stale.send("stale", code=1)
    require(stale.rows() == (0, 0, 0), "stale run recorded")


def consent_and_policy_after_intake():
    w = World("paused")
    drone, _, _ = w.ready("pause me")
    w.send("pause me", "--detach")
    w.pause()
    refused(w, "inactive_policy", "--resume", drone)
    require(w.row(drone)[0] == DENIED, "pause was not recorded")
    refused(w, "inactive_policy", "--status", drone)

    fresh = World("paused-early")
    fresh.ready("never")
    fresh.pause()
    refused(fresh, "inactive_policy", "never")
    require(fresh.rows() == (0, 0, 0), "paused intake")

    for case, reason in (("revoke", "revoked"), ("remove", "no_authorization")):
        w = World(f"grant-{case}", tasks=2)
        drone, path, fields = w.ready("grant")
        good = path.read_bytes()
        w.send("grant", "--detach")
        if case == "revoke":
            w.put(path, w.sign_record(OWNER, dict(fields, revoked=1, revision=2)))
        else:
            path.unlink()
        refused(w, reason, "--resume", drone)
        require(w.row(drone)[0] == DENIED, (case, w.row(drone)))
        # Restoring the old grant never revives the row.
        w.put(path, good)
        refused(w, "denied", "--resume", drone, fault="none")
        status_of(w, drone, "denied")
        require(w.entries() == 0, "denied row computed")
        # Fresh authority over another lease works and leaves the denial alone.
        denied = w.row(drone)
        w.ready("fresh grant", task=3, name="second")
        require(w.drive("none", "fresh grant").stdout == b"fresh grant" and w.entries() == 1, "fresh authority")
        require(w.row(drone) == denied, "fresh authority changed the denied row")

    w = World("cancel")
    drone, _, _ = w.ready("cancel me")
    w.send("cancel me", "--detach")
    w.signed_edit("drone", "cancel", OWNER, w.status(2, "builder"))
    refused(w, "cancelled", "--resume", drone, fault="none")
    require(w.row(drone)[0] == CANCELLED and w.entries() == 0, "cancel")
    status_of(w, drone, "cancelled")

    w = World("late")
    drone, _, _ = w.ready("late")
    w.send("late", "--detach")
    refused(w, "lease_expired", "--resume", drone, fault="clock-late")
    require(w.row(drone)[0] == DENIED and w.entries() == 0, "expiry")

    w = World("no-clock")
    w.ready("tick")
    refused(w, "clock_regressed", "tick", fault="clock-fail")
    require(w.rows() == (0, 0, 0), "clock")


def dependencies():
    w = World("chain", tasks=3)
    ids = []
    for task, name in ((2, "first"), (3, "second")):
        text = f"step {task}"
        drone, _, _ = w.ready(text, task=task, name=name)
        require(w.send(text).stdout == text.encode(), text)
        w.accept(task, name)
        ids.append(drone)
    for source in (2, 3):
        w.edit_board("link", w.status(2, "first")["version"], source, 4)
    w.delegate(4, "joined", "third", chained=True)
    drone, _, _ = w.authorize(4, "joined", "third", after=ids)
    for args in ([], ["--after", ids[0]], ["--after", ids[1], "--after", ids[0]]):
        refused(w, "no_authorization", "joined", *args)
    require(w.send("joined", "--after", ids[0], "--after", ids[1]).stdout == b"joined", "joined")
    require(w.rows() == (3, 2, 3), w.rows())
    edges = w.database("SELECT position, pred FROM edge ORDER BY position")
    require([p.hex() for _, p in edges] == [i.replace("-", "") for i in ids], edges)

    w = World("pending-chain", tasks=2)
    first, _, _ = w.ready("one", task=2, name="first")
    w.send("one")
    w.delegate(3, "two", "second")
    w.edit_board("link", w.status(3, "second")["version"], 2, 3)
    drone, path, _ = w.authorize(3, "two", "second", after=[first])
    refused(w, "dependency_unverified", "two", "--after", first)
    path.unlink()
    missing = drone_id()
    w.authorize(3, "two", "second", after=[missing])
    refused(w, "dependency_missing", "two", "--after", missing)
    require(w.rows() == (1, 0, 1), "refused dependency recorded")

    w = World("eight")
    eight = [drone_id() for _ in range(8)]
    w.ready("many", after=eight)
    args = []
    for one in eight:
        args += ["--after", one]
    refused(w, "dependency_mismatch", "many", *args)


def chained(tag):
    """One accepted predecessor and a signed, not yet sent successor."""
    w = World(tag, tasks=2)
    first, _, _ = w.ready("earlier", task=2, name="first")
    require(w.send("earlier").stdout == b"earlier", "predecessor")
    w.accept(2, "first")
    w.edit_board("link", w.status(2, "first")["version"], 2, 3)
    w.delegate(3, "later", "second", chained=True)
    later, _, _ = w.authorize(3, "later", "second", after=[first])
    return w, first, later


def dependency_refusals():
    # A real owner reopen withdraws the accepted evidence.
    w, first, _ = chained("reopened")
    fences = w.status(2, "first")
    w.signed_edit("work", "reopen", OWNER, fences, deadline=fences["now"] + 600)
    require(w.status(2, "first")["phase"] == "active", "reopen")
    refused(w, "dependency_unverified", "later", "--after", first)
    require(w.rows() == (1, 0, 1), "reopened predecessor recorded")

    # No command can build these two rows, so the stored predecessor is altered.
    w, first, later = chained("cycle")
    pred, succ = (bytes.fromhex(i.replace("-", "")) for i in (first, later))
    w.database("INSERT INTO edge VALUES(?,0,?)", (pred, succ), write=True)
    refused(w, "dependency_cycle", "later", "--after", first)
    require(w.rows() == (1, 1, 1), "cycle recorded")
    w.database("DELETE FROM edge WHERE drone=?", (pred,), write=True)
    require(w.send("later", "--after", first).stdout == b"later", "restored cycle")

    w, first, _ = chained("foreign-topic")
    pred = bytes.fromhex(first.replace("-", ""))
    w.database("UPDATE intake SET topic=? WHERE drone=?", (b"topic:beta", pred), write=True)
    refused(w, "dependency_scope", "later", "--after", first)
    require(w.rows() == (1, 0, 1), "foreign predecessor recorded")
    w.database("UPDATE intake SET topic=? WHERE drone=?", (TOPIC.encode(), pred), write=True)
    require(w.send("later", "--after", first).stdout == b"later", "restored scope")


def faults():
    for fault, want in (("runner-fail", FAILED), ("wrong-output", FAILED), ("interrupt-before", CANCELLED),
                        ("interrupt-after", CANCELLED)):
        w = World(f"fault-{fault}")
        text = f"{SENTINEL} {fault}"
        drone, _, _ = w.ready(text)
        proc = w.drive(fault, text, code=1)
        require(proc.stdout == b"" and b"SENTINEL" not in proc.stderr, (fault, proc.stdout, proc.stderr))
        require(w.row(drone)[0] == want, (fault, w.row(drone)))
        require(w.entries() == (0 if fault == "interrupt-before" else 1), (fault, w.entries()))
        require(w.status(2, "builder")["phase"] == "active", "a refused run delivered")
        w.drive("none", "--resume", drone, code=1)
        require(w.entries() <= 1, "terminal row computed again")

    for cut in ("Intake_Request", "Intake_Edges"):
        w = World(f"cut-{cut}")
        drone, _, _ = w.ready("atomic")
        w.drive(f"cut:{cut}", "atomic", code=1)
        require(w.rows() == (0, 0, 0) and w.entries() == 0, (cut, w.rows()))
        require(w.drive("none", "atomic").stdout == b"atomic", cut)

    w = World("lost-ack")
    drone, _, _ = w.ready("ack")
    require(w.drive("cut:Intake_Committed", "ack").stdout == b"ack" and w.entries() == 1, "reconciled intake")

    for name, state, shown in (("Intake_Committed", PENDING, "pending"), ("Claim_Committed", CLAIMED, "pending")):
        w = World(f"die-{name}")
        drone, _, _ = w.ready("again")
        w.drive(f"die:{name}", "again", code=87)
        require(w.row(drone)[0] == state and w.entries() == 0, (name, w.row(drone)))
        status_of(w, drone, shown)
        require(w.drive("none", "--resume", drone).stdout == b"again" and w.entries() == 1, name)

    for fault, entered in (("die:Start_Committed", 0), ("die-in-runner", 1)):
        w = World(f"indeterminate-{entered}")
        drone, _, _ = w.ready("once")
        w.drive(fault, "once", code=87)
        require(w.row(drone)[0] == STARTED, (fault, w.row(drone)))
        for _ in range(2):
            proc = w.drive("none", "--resume", drone, code=1)
            require(proc.stdout == b"" and proc.stderr.startswith(b"noko: send: indeterminate\n"), proc.stderr)
        require(w.entries() == entered and w.row(drone)[0] == STARTED, (fault, w.entries()))
        status_of(w, drone, "indeterminate")

    for fault, code, state in (("die:Complete_Before", 87, STARTED), ("cut:Complete_Before", 1, STARTED),
                               ("die:Complete_Committed", 87, COMPLETED)):
        w = World("between-" + fault.replace(":", "-"))
        drone, _, _ = w.ready("sealed")
        proc = w.drive(fault, "sealed", code=code)
        require(proc.stdout == b"" and w.row(drone)[0] == state, (fault, proc.stdout, w.row(drone)))
        require(w.status(2, "builder")["phase"] == "pending", "delivery missing")
        require(w.drive("none", "--resume", drone).stdout == b"sealed" and w.entries() == 1, fault)
        verify_completed(w, drone, "sealed")


def stale_records_and_race():
    w = World("damaged")
    drone, path, _ = w.ready("damage")
    w.send("damage")
    w.database("UPDATE receipt SET digest=zeroblob(32)", write=True)
    refused(w, "evidence_mismatch", "--status", drone)
    refused(w, "evidence_mismatch", "--resume", drone)

    w = World("stale-record")
    drone, path, _ = w.ready("record")
    w.send("record", "--detach")
    duplicate = w.host / "grant-09.nks"
    w.put(duplicate, path.read_bytes())
    refused(w, "ambiguous_authorization", "--resume", drone)
    require(w.row(drone)[0] == PENDING, "ambiguity is not a denial")
    duplicate.unlink()
    w.database("UPDATE intake SET binding=zeroblob(32)", write=True)
    refused(w, "stale_authorization", "--resume", drone)
    require(w.row(drone)[0] == DENIED, "stale record")

    w = World("race")
    drone, _, _ = w.ready("contended")
    w.send("contended", "--detach")
    command = [DRIVER, str(w.log), "none", "--resume", drone, "--host", str(w.host)]
    procs = [subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment(), cwd=BASE)
             for _ in range(4)]
    results = []
    try:
        for proc in procs:
            out, err = proc.communicate(timeout=60)
            results.append((proc.returncode, out, err))
    finally:
        for proc in procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    require(any(code == 0 for code, _, _ in results), results)
    for code, out, err in results:
        require((code == 0 and out == b"contended") or (code == 1 and out == b"" and err.startswith(b"noko: send: busy\n")),
                results)
    require(w.entries() == 1, "duplicate invocation")
    verify_completed(w, drone, "contended")


with tempfile.TemporaryDirectory(dir=os.environ["RAVEN_RUN_DIR"]) as scratch:
    BASE = Path(scratch).resolve()
    KEYS = forge("keys")
    for case in (usage_and_refusals_before_io, ordinary_formats, detached_resume_and_immediate,
                 authorization_and_scope, consent_and_policy_after_intake, dependencies, dependency_refusals,
                 faults, stale_records_and_race):
        case()
        print("ok", case.__name__, flush=True)
print("instruction inbox process acceptance passed")
