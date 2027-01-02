"""Process acceptance of local specialist delegation.

Usage: check.py NOKO FORGE CUTS

Every command is a separate foreground process over synthetic private
directories below RAVEN_RUN_DIR. Nothing uses the network, a provider or user
state. Each case asserts the exit code, the reported reason and, for refusals
and reads, that no byte of either store changed.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

# The deadlines of a held commit: until it reports its locks, and until its exit.
HOLD_SECONDS = 60.0

NOKO, FORGE, CUTS = (str(Path(a).resolve()) for a in sys.argv[1:4])
TOPIC = "topic:alpha"
BOT = "42"


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def run(args, code=0):
    env = {"HOME": str(BASE), "TMPDIR": str(BASE), "PATH": "/usr/bin:/bin"}
    proc = subprocess.run([NOKO, *map(str, args)], capture_output=True, timeout=60, env=env, cwd=BASE)
    require(proc.returncode == code, f"{args} exit {proc.returncode} want {code}: {proc.stdout!r} {proc.stderr!r}")
    return proc


def forge(*args):
    proc = subprocess.run([FORGE, *map(str, args)], capture_output=True, timeout=60, check=True)
    return proc.stdout.decode().split()


def private(name):
    path = BASE / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def tree(*dirs):
    return {str(p): p.read_bytes() for d in dirs for p in sorted(d.rglob("*")) if p.is_file()}


class World:
    def __init__(self, tag):
        self.board = private(f"board-{tag}")
        self.topics = private(f"topics-{tag}")
        self.ids = 0
        self.topic_write("create", 0, "--title", "Alpha", "--order", 0)
        self.work("register", 0)
        self.work("create", 1, "task", "first")
        self.work("create", 2, "task", "second")
        for task, version in ((2, 3), (3, 4)):
            self.work("status", version, task, "todo", 0)

    def topic_write(self, action, expected, *extra):
        run(["topic", action, "--store", self.topics, "--bot", BOT, "--topic", TOPIC, *extra,
             "--profile", "local", "--target", "local", "--operation", f"noko.topic.{action}",
             "--write", "--expected", expected])

    def work(self, action, expected, *positional):
        run(["work", action, "--store", self.board, "--topic", TOPIC, "--profile", "local", "--target", "local",
             "--operation", f"noko.work.{action}", "--write", "--expected", expected, *positional])

    def base(self, group, action, task=None, name="builder"):
        args = [group, action, "--store", self.board, "--topics", self.topics, "--bot", BOT, "--topic", TOPIC]
        if task is not None:
            args += ["--task", task, "--name", name]
        return args

    def read(self, group, action, task=None, name="builder", *extra, code=0):
        before = tree(self.board, self.topics)
        proc = run(self.base(group, action, task, name) + [*extra, "--json"], code)
        require(tree(self.board, self.topics) == before, f"{group} {action} changed a store")
        return json.loads(proc.stdout)

    def status(self, task=2, name="builder"):
        return self.read("drone", "status", task, name)

    def preview(self, task=2, name="builder", text="report ready", ttl=60):
        return self.read("specialist", "preview", task, name, "--worker", KEYS[1], "--reviewer", KEYS[2],
                         "--ttl", ttl, "--input", text)

    def envelope(self, route, seed, fences, **fields):
        self.ids += 1
        keep = ("task", "bot", "name", "topic_device", "topic_inode", "policy", "device", "inode", "nonce",
                "version", "revision", "edit_version", "content", "generation", "attempt", "epoch", "head")
        values = {k: fences[k] for k in keep}
        values.update(route=route, id=self.ids, topic=TOPIC, prior_deadline=fences["deadline"], deadline=0,
                      owner=fences.get("owner", KEYS[0]), worker=fences.get("worker", KEYS[1]),
                      reviewer=fences.get("reviewer", KEYS[2]))
        if "snapshot" in fences:
            values["snapshot"] = fences["snapshot"]
        values.update(fields)
        return forge("sign", seed, *[f"{k}={v}" for k, v in values.items()]), values

    def command(self, group, action, signed, values, operation=None):
        request, signature = signed
        return self.base(group, action, values["task"], values["name"]) + [
            "--profile", "local", "--target", "local", "--operation", operation or f"noko.{group}.{action}",
            "--write", "--expected", values["version"], "--request", request, "--signature", signature, "--json"]

    def send(self, group, action, signed, values, code=0, operation=None):
        before = tree(self.board, self.topics)
        proc = run(self.command(group, action, signed, values, operation), code)
        if code != 0:
            require(tree(self.board, self.topics) == before, f"refused {action} changed a store")
        return json.loads(proc.stdout) if proc.stdout else {}

    def edit(self, group, action, seed, fences, code=0, **fields):
        signed, values = self.envelope(action if group != "work" else action, seed, fences, **fields)
        return self.send(group, action, signed, values, code)

    def delegate(self, task=2, name="builder", text="report ready", ttl=60):
        p = self.preview(task, name, text, ttl)
        require(p["eligible"] is True, f"not eligible {p}")
        return self.edit("specialist", "delegate", 1, p, payload=text, deadline=p["now"] + ttl)


OWNER, WORKER, REVIEWER = 1, 2, 3


def journeys():
    w = World("journey")
    # Preview writes nothing and reports the signing fields.
    p = w.preview()
    require(p["eligible"] and p["operation"] == "noko.specialist.delegate" and len(p["input_digest"]) == 64, p)
    require(w.preview(ttl=600)["eligible"], "upper ttl")
    run(w.base("specialist", "preview", 2) + ["--worker", KEYS[1], "--reviewer", KEYS[2], "--ttl", 601, "--input", "x"], 2)

    # Delegate, then an exact repeat in a new process returns the receipt.
    signed, values = w.envelope("delegate", OWNER, p, payload="report ready", deadline=p["now"] + 60)
    first = w.send("specialist", "delegate", signed, values)
    require(first["outcome"] == "ok" and first["replayed"] is False, first)
    before = tree(w.board, w.topics)
    again = w.send("specialist", "delegate", signed, values)
    require(again["replayed"] is True and again["version"] == first["version"], again)
    require(tree(w.board, w.topics) == before, "repeat wrote")

    s = w.status()
    require(s["phase"] == "active" and s["epoch"] == 1 and s["attempt"] == 1, s)
    require(w.read("drone", "list")["count"] == 1, "list")
    m = w.read("drone", "monitor", 2, "builder", "--attempt", 1, "--epoch", 1)
    require(m["phase"] == "active" and m["cancelled"] is False, m)
    require(w.read("drone", "monitor", 2, "builder", "--attempt", 1, "--epoch", 9, code=1)["reason"] == "stale_lease", "monitor")

    # Grants, route and fences refuse without a write.
    signed, values = w.envelope("renew", WORKER, s, deadline=s["now"] + 120)
    require(w.send("specialist", "renew", signed, values, 1, "noko.specialist.run")["reason"] == "denied_operation", "route")
    require(w.edit("specialist", "renew", REVIEWER, s, 1, deadline=s["now"] + 120)["reason"] == "not_authorized", "signer")
    require(w.edit("specialist", "renew", WORKER, s, 1, deadline=s["now"] + 120, epoch=7)["reason"] == "stale_lease", "epoch")
    require(w.edit("specialist", "renew", WORKER, s, 1, deadline=s["now"] + 1200)["reason"] == "invalid", "ttl")
    require(w.edit("specialist", "renew", WORKER, s, 1, deadline=s["deadline"])["reason"] == "invalid", "no extension")
    w.send("specialist", "renew", signed, values)
    renewed = w.status()
    require(renewed["deadline"] > s["deadline"] and renewed["epoch"] == 1, renewed)

    # A second claim on the held name loses visibly.
    busy = w.preview(3)
    require(busy["eligible"] is False and busy["reason"] == "name_busy", busy)

    # Run the literal operation once, then review with the designated reviewer.
    require(w.edit("specialist", "run", WORKER, renewed, 1, payload="other text")["reason"] == "bad_evidence", "result")
    w.edit("specialist", "run", WORKER, renewed, payload="report ready")
    delivered = w.status()
    require(delivered["phase"] == "pending" and delivered["deadline"] == 0, delivered)
    w.edit("work", "reject", REVIEWER, delivered, ref=delivered["delivery"], finding="redo")
    returned = w.status()
    require(returned["phase"] == "returned", returned)
    w.edit("specialist", "retry", WORKER, returned, finding_seq=returned["finding_seq"], deadline=returned["now"] + 60)
    second = w.status()
    require(second["attempt"] == 2 and second["epoch"] == 2, second)
    w.edit("specialist", "run", WORKER, second, payload="report ready")
    pending = w.status()
    w.edit("work", "accept", REVIEWER, pending, ref=pending["delivery"])
    done = w.status()
    require(done["phase"] == "accepted", done)
    require(w.edit("drone", "cancel", OWNER, done, 1)["reason"] == "illegal_transition", "cancel after accept")
    shown = json.loads(run(["work", "show", "--store", w.board, "--topic", TOPIC, "--json", 2]).stdout)
    require("done" in json.dumps(shown), shown)
    require(b"report ready" not in run(w.base("drone", "status", 2) + ["--json"]).stdout, "input leaked")


def interruptions():
    w = World("interrupt")
    w.delegate(ttl=60)
    s = w.status()
    w.edit("specialist", "handover", WORKER, s, payload="continue?", question_id=5, choices=1)
    asked = w.status()
    require(asked["phase"] == "suspended" and asked["question_id"] == 5 and asked["question"] == "continue?", asked)
    w.edit("drone", "answer", OWNER, asked, question_id=5, choice="continue", payload="yes", deadline=asked["now"] + 60)
    resumed = w.status()
    require(resumed["phase"] == "active" and resumed["epoch"] == 2, resumed)
    late = w.edit("drone", "answer", OWNER, resumed, 1, question_id=5, choice="stop", payload="no")
    require(late["reason"] == "illegal_transition", late)
    w.edit("specialist", "release", WORKER, resumed)
    released = w.status()
    require(released["phase"] == "interrupted" and released["interrupted"] == "released", released)
    w.edit("specialist", "resume", OWNER, released, deadline=released["now"] + 60)
    live = w.status()
    require(live["epoch"] == 3, live)
    # Cancel against delivery on the same head has one winner.
    run_signed, run_values = w.envelope("run", WORKER, live, payload="report ready")
    w.edit("drone", "cancel", OWNER, live)
    lost = w.send("specialist", "run", run_signed, run_values, 1)
    require(lost["outcome"] in ("stale_store", "stale_task"), lost)
    require(w.status()["phase"] == "cancelled", "cancel")


def expiry_and_policy():
    w = World("expiry")
    w.delegate(ttl=3)
    old = w.status()
    stale_signed, stale_values = w.envelope("run", WORKER, old, payload="report ready")
    deadline = time.monotonic() + 30
    while not w.status()["expired"]:
        require(time.monotonic() < deadline, "lease never expired")
        time.sleep(0.2)
    lost = w.send("specialist", "run", stale_signed, stale_values, 1)
    require(lost["reason"] == "lease_expired", lost)
    expired = w.status()
    require(expired["phase"] == "expired" and expired["interrupted"] == "expired", expired)
    w.edit("specialist", "resume", OWNER, expired, deadline=expired["now"] + 60)
    require(w.status()["epoch"] == 2, "takeover")

    # Policy drift blocks work, keeps reads and revocation.
    live = w.status()
    w.topic_write("pause", 1)
    paused = w.status()
    require(paused["policy_active"] is False, paused)
    require(w.edit("specialist", "run", WORKER, paused, 1, payload="report ready")["reason"] == "inactive_policy", "paused")
    require(w.edit("specialist", "run", WORKER, live, 1, payload="report ready")["reason"] == "stale_policy", "old policy")
    w.edit("specialist", "release", WORKER, paused)
    require(w.status()["phase"] == "interrupted", "revoked while paused")


def scope_and_predecessors():
    w = World("scope")
    w.work("link", 5, 3, 2)
    blocked = w.preview(2)
    require(blocked["eligible"] is False and blocked["reason"] == "bad_predecessor", blocked)
    w.delegate(3, "builder")
    other = World("other")
    refused = run(["drone", "status", "--store", w.board, "--topics", other.topics, "--bot", BOT, "--topic", TOPIC,
                   "--task", 3, "--name", "builder", "--json"], 1)
    require(json.loads(refused.stdout)["reason"] == "foreign_store", refused.stdout)
    wrong = run(["drone", "status", "--store", w.board, "--topics", w.topics, "--bot", 7, "--topic", TOPIC,
                 "--task", 3, "--name", "builder", "--json"], 1)
    require(json.loads(wrong.stdout)["outcome"] == "denied", wrong.stdout)
    # Generic edits cannot bypass the signed table.
    run(["work", "status", "--store", w.board, "--topic", TOPIC, "--profile", "local", "--target", "local",
         "--operation", "noko.work.status", "--write", "--expected", w.status(3)["version"], 3, "done", 1], 1)


def race(w, contenders):
    """Start every signed edit at once. The order is left to the scheduler."""
    env = {"HOME": str(BASE), "TMPDIR": str(BASE), "PATH": "/usr/bin:/bin"}
    commands = [w.command(group, action, *w.envelope(action, seed, fences, **fields))
                for group, action, seed, fences, fields in contenders]
    procs = [subprocess.Popen([NOKO, *map(str, c)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=BASE)
             for c in commands]
    results = []
    try:
        for proc in procs:
            out, err = proc.communicate(timeout=60)
            results.append((proc.returncode, json.loads(out), err))
    finally:
        for proc in procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    require(sorted(r[0] for r in results) == [0, 1], f"race needs one winner {results}")
    winner = next(i for i, r in enumerate(results) if r[0] == 0)
    loser = results[1 - winner][1]
    require(loser["outcome"] in ("busy", "stale_store", "stale_task"), loser)
    return winner, results[winner][1]


def suspended(tag):
    w = World(tag)
    w.delegate()
    w.edit("specialist", "handover", WORKER, w.status(), payload="continue?", question_id=5, choices=1)
    return w, w.status()


def delivered(tag):
    w = World(tag)
    w.delegate()
    w.edit("specialist", "run", WORKER, w.status(), payload="report ready")
    return w, w.status()


def races():
    for round_ in range(3):
        w = World(f"claims-{round_}")
        claims = [("specialist", "delegate", OWNER, p, {"payload": "report ready", "deadline": p["now"] + 60})
                  for p in (w.preview(2), w.preview(3))]
        winner, _ = race(w, claims)
        require(w.read("drone", "list")["count"] == 1, "one claim")
        require(w.status((2, 3)[winner])["phase"] == "active", "claim winner")

        w, asked = suspended(f"answer-cancel-{round_}")
        more = {"question_id": 5, "choice": "continue", "payload": "yes", "deadline": asked["now"] + 60}
        winner, reply = race(w, [("drone", "answer", OWNER, asked, more), ("drone", "cancel", OWNER, asked, {})])
        end = w.status()
        require(end["phase"] == ("active", "cancelled")[winner] and end["version"] == reply["version"], end)

        w, pending = delivered(f"review-cancel-{round_}")
        winner, reply = race(w, [("work", "accept", REVIEWER, pending, {"ref": pending["delivery"]}),
                                 ("drone", "cancel", OWNER, pending, {})])
        end = w.status()
        require(end["phase"] == ("accepted", "cancelled")[winner] and end["version"] == reply["version"], end)


def both_orders():
    for first, second in ((0, 1), (1, 0)):
        w, asked = suspended(f"order-answer-{first}")
        edits = [("drone", "answer", w.envelope("answer", OWNER, asked, question_id=5, choice="continue",
                                                payload="yes", deadline=asked["now"] + 60)),
                 ("drone", "cancel", w.envelope("cancel", OWNER, asked))]
        for index, code in ((first, 0), (second, 1)):
            group, action, signed = edits[index]
            w.send(group, action, *signed, code=code)

        w, pending = delivered(f"order-review-{first}")
        edits = [("work", "accept", w.envelope("accept", REVIEWER, pending, ref=pending["delivery"])),
                 ("drone", "cancel", w.envelope("cancel", OWNER, pending))]
        for index, code in ((first, 0), (second, 1)):
            group, action, signed = edits[index]
            w.send(group, action, *signed, code=code)


def historical():
    w = World("history")
    w.work("create", 5, "task", "draft")
    draft = w.preview(4)
    require(draft["eligible"] is False and draft["reason"] == "illegal_transition", draft)
    refused = w.edit("specialist", "delegate", OWNER, draft, 1, payload="report ready", deadline=draft["now"] + 60)
    require(refused["reason"] == "illegal_transition", refused)

    # A refused snapshot reserves neither the task nor the name.
    version = w.preview(2)["version"]
    w.work("link", version, 3, 2)
    broken = w.preview(2)
    refused = w.edit("specialist", "delegate", OWNER, broken, 1, payload="report ready", deadline=broken["now"] + 60)
    require(refused["reason"] == "bad_predecessor", refused)
    w.delegate(3, ttl=3)

    # Takeover fences the old renew, release, delivery and monitor binding.
    old = w.status(3)
    stale = {
        "renew": w.envelope("renew", WORKER, old, deadline=old["now"] + 300),
        "release": w.envelope("release", WORKER, old),
        "run": w.envelope("run", WORKER, old, payload="report ready"),
    }
    limit = time.monotonic() + 30
    while not w.status(3)["expired"]:
        require(time.monotonic() < limit, "lease never expired")
        time.sleep(0.2)
    expired = w.status(3)
    w.edit("specialist", "resume", OWNER, expired, deadline=expired["now"] + 60)
    for action, signed in stale.items():
        w.send("specialist", action, *signed, code=1)
    gone = w.read("drone", "monitor", 3, "builder", "--attempt", old["attempt"], "--epoch", old["epoch"], code=1)
    require(gone["reason"] == "stale_lease", gone)

    # Started work with evidence cannot be claimed again.
    w.edit("specialist", "run", WORKER, w.status(3), payload="report ready")
    pending = w.status(3)
    again = w.edit("specialist", "delegate", OWNER, pending, 1, payload="report ready", deadline=pending["now"] + 60)
    require(again["reason"] == "illegal_transition", again)

    # A wrong binding is refused before cancellation is disclosed.
    w.edit("drone", "cancel", OWNER, pending)
    wrong = run(["drone", "monitor", "--store", w.board, "--topics", w.topics, "--bot", 7, "--topic", TOPIC,
                 "--task", 3, "--name", "builder", "--attempt", pending["attempt"], "--epoch", pending["epoch"],
                 "--json"], 1)
    require(b"cancel" not in wrong.stdout, wrong.stdout)
    cancelled = w.status(3)
    for action, seed, fields in (("resume", OWNER, {"deadline": cancelled["now"] + 60}),
                                 ("renew", WORKER, {"deadline": cancelled["now"] + 60}),
                                 ("run", WORKER, {"payload": "report ready"})):
        w.edit("specialist", action, seed, cancelled, 1, **fields)


def damaged_and_unsafe():
    w = World("storage")
    # A renewal must extend the deadline. The shorter first lease keeps the
    # renewal below strictly later even within the same trusted second.
    w.delegate(ttl=300)
    s = w.status()
    renew = w.envelope("renew", WORKER, s, deadline=s["now"] + 600)
    image = w.board / "board.img"
    good = image.read_bytes()
    require(good.startswith(b"NKWB0003"), good[:8])
    flipped = bytearray(good)
    flipped[-20] ^= 1  # inside the last signature
    for bad in (bytes(flipped), good[:-1], good + b"\0", b"NKWB0002" + good[8:]):
        image.write_bytes(bad)
        shown = w.read("drone", "status", 2, code=1)
        require(shown["reason"] == "corrupt", shown)
        w.send("specialist", "renew", *renew, code=1)
    image.write_bytes(good)

    clone = private("board-clone")
    (clone / "board.img").write_bytes(good)
    os.chmod(clone / "board.img", 0o600)
    copied = run(["drone", "status", "--store", clone, "--topics", w.topics, "--bot", BOT, "--topic", TOPIC,
                  "--task", 2, "--name", "builder", "--json"], 1)
    require(json.loads(copied.stdout)["reason"] == "foreign_store", copied.stdout)

    link = BASE / "board-link"
    link.symlink_to(w.board)
    before = tree(w.board, w.topics)
    run(["drone", "status", "--store", link, "--topics", w.topics, "--bot", BOT, "--topic", TOPIC,
         "--task", 2, "--name", "builder", "--json"], 1)
    for path, mode, restore in ((w.board, 0o755, 0o700), (w.topics, 0o755, 0o700), (image, 0o644, 0o600)):
        os.chmod(path, mode)
        w.read("drone", "status", 2, code=1)
        w.send("specialist", "renew", *renew, code=1)
        os.chmod(path, restore)
    require(tree(w.board, w.topics) == before, "unsafe paths wrote")
    w.send("specialist", "renew", *renew)


def guarded(w, signed, mode, cut=0, code=0):
    proc = subprocess.run([CUTS, str(w.board), str(w.topics), *signed, mode, str(cut)], capture_output=True, timeout=60)
    require(proc.returncode == code, f"cuts {mode} {cut} exit {proc.returncode}: {proc.stdout!r} {proc.stderr!r}")
    return dict(line.split("=", 1) for line in proc.stdout.decode().split())


def interrupted_publication():
    for route, cut in [("run", n) for n in range(1, 8)] + [("delegate", 4), ("delegate", 5)]:
        w = World(f"cut-{route}-{cut}")
        if route == "run":
            w.delegate()
            signed, values = w.envelope("run", WORKER, w.status(), payload="report ready")
        else:
            p = w.preview()
            signed, values = w.envelope("delegate", OWNER, p, payload="report ready", deadline=p["now"] + 60)
        image = w.board / "board.img"
        before = image.read_bytes()
        out = guarded(w, signed, "ok", cut)
        if cut <= 4:
            require(out["reason"] == "IO" and out["changed"] == "false" and image.read_bytes() == before, out)
        else:
            require(out["reason"] == "Indeterminate" and out["again"] == "Indeterminate", out)
            require(out["calls"] == ("1" if route == "run" else "0") and image.read_bytes() != before, out)
        # New processes retry twice. One commit exists in every case.
        first = w.send("specialist", route, signed, values)
        require(first["replayed"] is (cut > 4), first)
        committed = image.read_bytes()
        second = w.send("specialist", route, signed, values)
        require(second["replayed"] is True and second["version"] == first["version"], second)
        require(image.read_bytes() == committed, "retry wrote")
        end = w.status()
        require(end["phase"] == ("pending" if route == "run" else "active"), end)
        require(end["attempt"] == 1 and end["epoch"] == 1, end)


def runner_and_clock_faults():
    w = World("faults")
    w.delegate(ttl=600)
    signed, values = w.envelope("run", WORKER, w.status(), payload="report ready")
    before = tree(w.board, w.topics)
    for mode, reason in (("runner-fail", "Bad_Evidence"), ("wrong-output", "Bad_Evidence"),
                         ("clock-fail", "Clock_Regressed"), ("seal-regress", "Clock_Regressed"),
                         ("seal-expired", "Lease_Expired")):
        out = guarded(w, signed, mode)
        require(out["reason"] == reason and out["changed"] == "false", (mode, out))
        require(tree(w.board, w.topics) == before, f"{mode} wrote")
    # The process dies after computation starts and before publication.
    guarded(w, signed, "exit-in-runner", code=7)
    require(tree(w.board, w.topics) == before, "crash wrote")
    require(w.send("specialist", "run", signed, values)["replayed"] is False, "rerun")


def settings(tags=("rust",), nodes=("node-a",), workflows=("wf",), local_only=False):
    args = [part for tag in tags for part in ("--allow-delegate-tag", tag)]
    args += ["--local-only"] if local_only else [part for node in nodes for part in ("--allow-node", node)]
    return args + [part for workflow in workflows for part in ("--preferred-workflow", workflow)]


def settings_fences():
    """Every settings change fences signed work, and only local work runs."""
    w = World("settings")
    plain = w.preview()
    require(plain["node_restriction"] == "unrestricted" and plain["allow_delegate_nodes"] is None
            and plain["execution"] == "local" and plain["delegatable_tags"] == [], plain)
    w.topic_write("set-policy", 1, *settings())
    revision = 2
    changes = (settings(tags=("go",)), settings(nodes=("node-b",)), settings(local_only=True),
               settings(nodes=()), settings(workflows=("other",)))
    for change in changes:
        seen = w.preview()
        require(seen["eligible"] is True and seen["policy"] == revision, seen)
        signed = w.envelope("delegate", OWNER, seen, payload="report ready", deadline=seen["now"] + 60)
        w.topic_write("set-policy", revision, *change)
        require(w.send("specialist", "delegate", *signed, code=1)["reason"] == "stale_policy", change)
        # Restoring identical settings never revives the signed revision.
        w.topic_write("set-policy", revision + 1, *settings())
        require(w.send("specialist", "delegate", *signed, code=1)["reason"] == "stale_policy", change)
        revision += 2
    named = w.preview()
    require(named["node_restriction"] == "listed" and named["allow_delegate_nodes"] == ["node-a"]
            and named["delegatable_tags"] == ["rust"] and named["preferred_workflows"] == ["wf"], named)
    # Maximal settings are reported whole within the output bound.
    most = tuple(str(i) * 64 for i in range(8))
    w.topic_write("set-policy", revision, *settings(tags=most, nodes=most, workflows=most))
    revision += 1
    full = w.preview()
    require(full["eligible"] is True and full["delegatable_tags"] == list(most)
            and full["allow_delegate_nodes"] == list(most) and full["preferred_workflows"] == list(most), full)
    # A local-only topic still runs local work, once, with exact replay.
    w.topic_write("set-policy", revision, *settings(local_only=True))
    local = w.preview()
    require(local["eligible"] is True and local["node_restriction"] == "local_only"
            and local["allow_delegate_nodes"] == [], local)
    signed, values = w.envelope("delegate", OWNER, local, payload="report ready", deadline=local["now"] + 600)
    first = w.send("specialist", "delegate", signed, values)
    live = w.status()
    run_signed, run_values = w.envelope("run", WORKER, live, payload="report ready")
    board = tree(w.board)
    w.topic_write("set-policy", revision + 1, *settings(nodes=("builder",)))
    stale = guarded(w, run_signed, "ok")
    require(stale["reason"] == "Stale_Policy" and stale["calls"] == "0" and tree(w.board) == board, stale)
    again = w.send("specialist", "delegate", signed, values)
    require(again["replayed"] is True and again["version"] == first["version"] and tree(w.board) == board, again)
    require(w.edit("specialist", "run", WORKER, w.status(), 1, payload="report ready")["reason"] == "stale_policy", "owner")


def held_commit(argv, compete):
    """Starts a command that holds both locks, runs compete while it does, then
    releases it. It is collected on every path. Returns what it left."""
    held = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    with owned.exchanging(held):
        line = owned.read_line(held.stderr, HOLD_SECONDS)
        require(line == b"holding\n", f"the commit never took the locks: {line[:200]!r}")
        compete()
        # stdin stayed open until here, so the locks were held all along.
        held.stdin.write(b"x")
        held.stdin.flush()
        return owned.settle(held, HOLD_SECONDS)


def settings_lock_orders():
    """Both orders of a settings edit against a guarded commit."""
    w = World("settings-order")
    w.delegate(ttl=600)
    signed, values = w.envelope("run", WORKER, w.status(), payload="report ready")
    change = ["topic", "set-policy", "--store", w.topics, "--bot", BOT, "--topic", TOPIC, "--local-only",
              "--profile", "local", "--target", "local", "--operation", "noko.topic.set-policy", "--write",
              "--expected", 1]
    def compete():
        topics = tree(w.topics)
        require(b"locked" in run(change, 1).stderr and tree(w.topics) == topics, "edit was not Busy")

    ended = held_commit([CUTS, str(w.board), str(w.topics), *signed, "hold", "0"], compete)
    require(not ended.timed_out and not ended.errors and ended.code == 0 and b"reason=None" in ended.out
            and b"calls=1" in ended.out, ended)
    # The commit came first. The original edit inputs now succeed once.
    board = tree(w.board)
    run(change)
    require(tree(w.board) == board and w.status()["phase"] == "pending", "the edit moved the board")
    require(w.send("specialist", "run", signed, values)["replayed"] is True, "replay after edit")

    w = World("settings-first")
    w.delegate(ttl=600)
    signed, _ = w.envelope("run", WORKER, w.status(), payload="report ready")
    w.topic_write("set-policy", 1, "--local-only")
    board = tree(w.board)
    out = guarded(w, signed, "ok")
    require(out["reason"] == "Stale_Policy" and out["calls"] == "0" and tree(w.board) == board, out)


def help_and_usage():
    for group, actions in (("specialist", "preview delegate renew run handover release resume retry"),
                           ("drone", "list status monitor answer cancel")):
        text = run([group, "--help"]).stdout.decode()
        require(f"noko.{group}" in text and "Remote workers" in text, text)
        for action in actions.split():
            require(f"noko {group} {action} " in run([group, action, "--help"]).stdout.decode(), action)
        require(run([group, "-h"]).stdout.decode() == text, "-h")
    review = run(["specialist", "--help"]).stdout.decode()
    for action in ("accept", "reject", "supersede", "reopen"):
        require(f"noko work {action} " in review, action)
    root = run(["--help"]).stdout.decode()
    require("noko.specialist " in root and "noko.drone " in root, "discovery")
    for args in (["specialist"], ["specialist", "nope"], ["drone", "monitor"], ["drone", "list", "--bogus"],
                 ["specialist", "serve", "--generation", "1"]):
        require(run(args, 2).stdout == b"", args)
    # `drone list` without a store lists the drones of `noko send`; it creates nothing.
    before = sorted(str(p) for p in BASE.rglob("*"))
    require(run(["drone", "list"]).stdout == b"", "drone list")
    require(sorted(str(p) for p in BASE.rglob("*")) == before, "drone list wrote")


def main():
    global BASE, KEYS
    with tempfile.TemporaryDirectory(dir=os.environ["RAVEN_RUN_DIR"]) as scratch:
        BASE = Path(scratch).resolve()
        KEYS = forge("keys")
        for case in (help_and_usage, journeys, interruptions, expiry_and_policy, scope_and_predecessors, races,
                     both_orders, historical, damaged_and_unsafe, interrupted_publication, runner_and_clock_faults,
                     settings_fences, settings_lock_orders):
            case()
            print("ok", case.__name__, flush=True)
    print("topic delegation process acceptance passed")


if __name__ == "__main__":
    main()
