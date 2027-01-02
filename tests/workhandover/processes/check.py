"""Real operator process tests of the R5 task handover (acceptance item 3).

Run with `.raven/raven builds run -- python -B tests/workhandover/processes/check.py`
so RAVEN_RUN_DIR names a private scratch directory. The suite builds the debug
and `-o:speed` noko executables and an ephemeral signing helper there, then
drives one fresh noko process per action over real private stores. Every
process reopens the store from disk, so every verdict is followed by a reopen.

Covered: create through reject, retry, accept and reopen, supersede of pending
work with obsolete delivery and review, two-process races behind a barrier
(competing first owners, conflicting and duplicate verdicts, an unrelated edit
against a handover edit), process loss by SIGKILL before every action with
reconciliation from disk, and the refusal paths of the plan: missing grants,
wrong operation, wrong topic, wrong scope, a foreign directory with identical
IDs, self review, forged signer, duplicate verdict, stale task revision and
generic status bypass. Each result is checked for exit code, output and the
bytes on disk. Keys are synthetic seeds, nothing leaves the machine, and no
private key, payload or signature may appear in any output.

Complete logs and a summary stay under .raven/work-handover-process.*.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
TESTS = ROOT / "tests/workhandover/processes"
CANARY = "CANARY-handover-payload-6d41"
PAYLOAD = CANARY.encode() + b" report v1\x00\xff"
OWNER, WORKER, REVIEW, OTHER, SPARE, RIVAL = 10, 50, 90, 130, 170, 200
ZERO32 = "00" * 32
OTHER_TOPIC = "topic:unrelated"
BARRIER = 'read go; exec "$@"'
KILL_DELAYS = [0.0, 0.001, 0.002, 0.004, 0.008, 0.016, 0.03]
MAX_TEXT = 4096
ACTIONS = ["assign", "deliver", "reject", "retry", "supersede", "accept", "reopen"]
OUTCOME = {
    "stale_version": "stale_store", "stale_revision": "stale_task", "stale_generation": "stale_task",
    "stale_attempt": "stale_task", "stale_history": "stale_task", "not_authorized": "denied",
    "bad_signature": "denied", "bad_evidence": "denied", "foreign_store": "denied", "managed_task": "denied",
    "illegal_transition": "rejected", "invalid_text": "rejected", "missing_task": "missing_task",
    "scope_mismatch": "rejected",
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


class Gate:
    def __init__(self):
        raw = os.environ.get("RAVEN_RUN_DIR")
        if not raw:
            sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
        self.run_dir = Path(raw).resolve()
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="work-handover-process.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="work-handover-proc-bin.", dir=self.run_dir)).resolve()
        self.summary = {"steps": [], "journeys": {}}
        print("evidence", self.evidence.relative_to(ROOT), flush=True)

    def run(self, name, argv):
        log = self.evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=2400, env=dict(os.environ), cwd=ROOT)
        self.summary["steps"].append({"name": name, "exit": result.returncode, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, flush=True)
        if result.returncode != 0:
            raise RuntimeError(name + " failed:\n" + log.read_text(errors="replace")[-3000:])


def snap(path):
    seen = {}
    for name in sorted(os.listdir(path)):
        st = os.lstat(os.path.join(path, name))
        digest = ""
        if stat.S_ISREG(st.st_mode):
            with open(os.path.join(path, name), "rb") as handle:
                digest = hashlib.sha256(handle.read()).hexdigest()
        seen[name] = (st.st_mode, st.st_ino, st.st_size, st.st_nlink, digest)
    return seen


def image_of(path):
    with open(os.path.join(path, "board.img"), "rb") as handle:
        return handle.read()


def flip_hex(text, at):
    return text[:at] + ("0" if text[at] != "0" else "1") + text[at + 1:]


class Lab:
    """One executable, private HOME and cwd, and leak checks on every output."""

    def __init__(self, g, exe, label, signer):
        self.g, self.exe, self.label, self.signer = g, Path(exe), label, Path(signer)
        self.base = (g.work / ("lab-" + label)).resolve()
        self.base.mkdir(mode=0o700)
        self.home, self.cwd = self.base / "home", self.base / "cwd"
        for d in (self.home, self.cwd):
            d.mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.base)}
        self.secrets = []
        self.keys = {}
        self.calls = 0
        self.stores = 0
        self.forbidden = [str(self.base).encode(), CANARY.encode(), CANARY.encode().hex().encode(), b"/Users",
                          b"\x1b", b"\xc2\x9b", b"\xe2\x80\xae"]

    # -- processes ---------------------------------------------------------
    def leak_check(self, args, *blobs):
        for blob in blobs:
            for bad in (*self.forbidden, *(s.encode() for s in self.secrets)):
                require(bad not in blob, f"{self.label}: output leaked {bad[:24]!r} for {args[:2]}")

    def run(self, args):
        self.calls += 1
        held_read, held_write = os.pipe()
        try:
            proc = subprocess.run([str(self.exe), *args], stdin=held_read, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=self.env, cwd=self.cwd, timeout=60)
        finally:
            os.close(held_read)
            os.close(held_write)
        self.leak_check(args, proc.stdout, proc.stderr)
        return proc

    def start_held(self, args):
        """Start a process that waits at a barrier. Returns (popen, release_fd)."""
        read_end, write_end = os.pipe()
        proc = subprocess.Popen(["/bin/sh", "-c", BARRIER, "sh", str(self.exe), *args], stdin=read_end,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env, cwd=self.cwd)
        os.close(read_end)
        return proc, write_end

    def obj(self, proc, code, args=()):
        require(proc.returncode == code, f"{self.label}: exit {proc.returncode} != {code} for {list(args)[:2]}: "
                f"{proc.stdout[:300]!r} {proc.stderr[:300]!r}")
        require(proc.stderr == b"", f"{self.label}: stderr {proc.stderr!r}")
        text = proc.stdout.decode()
        require(text.endswith("}\n") and text.count("\n") == 1, "json is one line")
        data = json.loads(text)
        require(data["schema"] == "noko.work.v1", "schema")
        return data

    def new_store(self, name):
        self.stores += 1
        path = self.base / f"{name}-{self.stores}"
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    # -- the signing helper --------------------------------------------------
    def helper(self, *args):
        proc = subprocess.run([str(self.signer), *[str(a) for a in args]], capture_output=True, timeout=60,
                              env={"PATH": "/usr/bin:/bin"}, cwd=self.cwd)
        require(proc.returncode == 0, f"signer failed: {proc.stderr[:200]!r}")
        return proc.stdout.decode().split()

    def key(self, seed):
        if seed not in self.keys:
            self.keys[seed] = self.helper("pub", seed)[0]
        return self.keys[seed]


class Board:
    """A private store and the offline signing and process driving around it."""

    def __init__(self, lab, name, topic="topic:handover"):
        self.lab, self.topic = lab, topic
        self.path = lab.new_store(name)

    # -- grants and plain edits -------------------------------------------------
    @staticmethod
    def grants(action, expected, profile="local", target="local", operation=None, write=True):
        out = []
        if profile is not None:
            out += ["--profile", profile]
        if target is not None:
            out += ["--target", target]
        out += ["--operation", operation or f"noko.work.{action}"]
        if write:
            out.append("--write")
        if expected is not None:
            out += ["--expected", str(expected)]
        return out

    def read_json(self, action, *pos, topic=None):
        args = ["work", action, "--store", str(self.path), "--topic", topic or self.topic, "--json", *pos]
        return self.lab.obj(self.lab.run(args), 0, args)

    def sv(self):
        """The store version, read through the main topic. An empty store has none."""
        args = ["work", "list", "--store", str(self.path), "--topic", self.topic, "--json"]
        proc = self.lab.run(args)
        j = json.loads(proc.stdout.decode())
        return 0 if j["store_version"] is None else int(j["store_version"])

    def show(self, task, topic=None):
        j = self.read_json("handover-show", str(task), topic=topic)
        require(j["outcome"] == "ok" and j["handover"] is not None, f"show failed: {j}")
        h = dict(j["handover"])
        h["store_version"] = int(j["store_version"])
        return h

    def plain(self, action, *pos, topic=None, expected=None, want="ok", reason=None):
        topic = topic or self.topic
        exp = self.sv() if expected is None else expected
        before = snap(self.path)
        args = ["work", action, "--store", str(self.path), "--topic", topic, "--json",
                *self.grants(action, exp), *pos]
        j = self.lab.obj(self.lab.run(args), 0 if want == "ok" else 1, args)
        require(j["outcome"] == want, f"{action} {pos}: outcome {j['outcome']} ({j['reason']}) != {want}")
        if reason is not None:
            require(j["reason"] == reason, f"{action} {pos}: reason {j['reason']} != {reason}")
        if want != "ok":
            require(snap(self.path) == before, f"{action} {pos}: refusal changed the directory")
            require(j["changed"] is False, "changed must be false")
        return j

    def task(self, title, status="todo", topic=None):
        j = self.plain("create", "task", title, topic=topic)
        task, rev = int(j["task"]), int(j["revision"])
        if status == "todo":
            j = self.plain("status", str(task), "todo", str(rev), topic=topic)
            rev = int(j["revision"])
        return task, rev

    # -- signed requests ---------------------------------------------------------
    def request(self, action, signer, task, *, actor=None, worker=None, reviewer=None, payload=None,
                finding=None, state=None, topic=None, **over):
        """Sign one request from the current fences, as an offline signer would
        read them from handover-show. Seeds name the identities."""
        h = state or self.show(task)
        f = {"topic": topic or self.topic, "task": task, "version": h["store_version"], "device": h["device"],
             "inode": h["inode"], "nonce": h.get("nonce") or h["nonce_offered"], "revision": h["revision"],
             "content": h["content"]}
        m = h["managed"]
        if m:
            f.update(generation=m["generation"], attempt=m["attempt"], prev=m["head"])
            if action in ("reject", "accept"):
                f["ref"] = m["delivery"] or ZERO32
            if action == "retry":
                f["ref_seq"] = m["finding_seq"] or 0
        f.update(over)
        f["actor"] = self.lab.key(signer if actor is None else actor)
        if worker is not None:
            f["worker"] = self.lab.key(worker)
        if reviewer is not None:
            f["reviewer"] = self.lab.key(reviewer)
        if payload is not None:
            f["payload"] = payload.hex()
        if finding is not None:
            f["finding"] = finding
        argv = ["sign", "--signer", signer, "--action", action]
        for name, value in f.items():
            argv += ["--" + name.replace("_", "-"), value]
        req, sig = self.lab.helper(*argv)
        self.lab.secrets += [req, sig]
        return req, sig

    def argv(self, action, signed, expected, topic=None, **grant):
        req, sig = signed
        return ["work", action, "--store", str(self.path), "--topic", topic or self.topic, "--json",
                *self.grants(action, expected, **grant), "--request", req, "--signature", sig]

    def submit(self, action, signed, *, expected=None, topic=None, want="ok", reason=None, task=None, **grant):
        """One signed edit in its own process. A refusal must leave the directory
        byte for byte as it was, in both result formats."""
        exp = self.sv() if expected is None else expected
        before = snap(self.path)
        args = self.argv(action, signed, exp, topic, **grant)
        proc = self.lab.run(args)
        if want == "usage":
            require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko work: usage: "),
                    f"usage expected for {action}: {proc.returncode} {proc.stderr[:200]!r}")
            require(snap(self.path) == before, "a usage error changed the directory")
            return None
        j = self.lab.obj(proc, 0 if want == "ok" else 1, args)
        require(j["outcome"] == want, f"{action}: outcome {j['outcome']} ({j['reason']}) != {want}")
        if want == "ok":
            require(j["changed"] is True and j["store_version"] == str(exp + 1), f"{action}: version after: {j}")
            require(j.get("fence") is not None and re.fullmatch("[0-9a-f]{64}", j["fence"]["entry"]), "fence missing")
            after = snap(self.path)
            # A stage file left by an earlier killed writer is tolerated only if it
            # already existed before this edit and is unchanged; this edit adds none.
            leftover = {n for n in after if n != "board.img"}
            require("board.img" in after and leftover <= set(before) and all(
                n.startswith("board.stage.") and stat.S_ISREG(after[n][0]) and after[n] == before[n] for n in leftover),
                f"unexpected directory entries {sorted(after)}")
            require(after["board.img"][0] == stat.S_IFREG | 0o600 and after["board.img"][3] == 1, "image mode or links")
            old = before.get("board.img")
            require(old is None or old[1] != after["board.img"][1], "image was not atomically replaced")
            return j
        if reason is not None:
            require(j["reason"] == reason, f"{action}: reason {j['reason']} != {reason}")
        require(j["changed"] is False, "changed must be false")
        require("fence" not in j or j["fence"] is None, "a refusal must not report a fence")
        if reason in OUTCOME:
            require(want == OUTCOME[reason], f"{reason} should be {OUTCOME[reason]}")
        require(snap(self.path) == before, f"{action} {reason}: a refusal changed the directory")
        human = self.lab.run([a for a in args if a != "--json"])
        require(human.returncode == 1 and human.stderr == b"", f"human exit for {action} {reason}")
        first = human.stdout.decode().splitlines()[0]
        require(first.startswith(f"noko.work.{action}: {want}") and (reason is None or reason in first),
                f"human line {first!r}")
        require(snap(self.path) == before, f"{action} {reason}: the human run changed the directory")
        return j

    def fence(self, j, generation, attempt, phase):
        f = j["fence"]
        require(f["phase"] == phase and (generation is None or f["generation"] == str(generation))
                and (attempt is None or f["attempt"] == str(attempt)), f"fence {f} != {generation}/{attempt}/{phase}")
        return f["entry"]

    def step(self, action, signer, task, **kw):
        """Sign from fresh state and submit with the current outer version."""
        return self.submit(action, self.request(action, signer, task, **kw), task=task)

    def history(self, task):
        m = self.show(task)["managed"]
        return [] if m is None else m["history"]

    def list_view(self, topic):
        return self.read_json("list", topic=topic)["view"]


def race(lab, argvs):
    """Start every process behind a barrier, release them together, collect
    results as (json or None, exit code)."""
    held = [lab.start_held(a) for a in argvs]
    time.sleep(0.3)
    for _, write_end in held:
        os.write(write_end, b"go\n")
    for _, write_end in held:
        os.close(write_end)
    out = []
    for (proc, _), args in zip(held, argvs):
        stdout, stderr = proc.communicate(timeout=60)
        lab.leak_check(args, stdout, stderr)
        j = json.loads(stdout.decode()) if stdout else None
        out.append((j, proc.returncode))
    return out


def lost(j, code):
    """A race loser is stale or busy, never a half result."""
    require(code == 1 and j is not None and j["changed"] is False and j["outcome"] in ("stale_store", "busy")
            and j["reason"] in ("stale_version", "busy"), f"loser result {j}")


# --------------------------------------------------------------------------
# Journeys

def setup_store(lab, name):
    """Task 1 in Todo, a Backlog sibling, and an unrelated topic with a comment."""
    b = Board(lab, name)
    t1, _ = b.task("deliver the report")
    sibling, _ = b.task("sibling", status="backlog")
    ot, _ = b.task("keep me", status="backlog", topic=OTHER_TOPIC)
    b.plain("comment", str(ot), "a remark", topic=OTHER_TOPIC)
    return b, t1, sibling, ot, OTHER_TOPIC


def usage_and_grants(b, t1, sibling, ot, label):
    """Every refusal that must leave an unenrolled store unchanged."""
    lab = b.lab
    show = b.show(t1)
    require(show["bound"] is False and show["managed"] is None, "store starts unbound")
    offer = show["nonce_offered"]
    require(re.fullmatch("[0-9a-f]{32}", offer) and b.show(t1)["nonce_offered"] != offer, "offers are fresh and random")
    require(image_of(b.path)[:8] == b"NKWB0001", "unmanaged magic before enrollment")
    base_image = snap(b.path)

    signed = b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
    # Missing or wrong grants, one at a time.
    b.submit("assign", signed, want="denied", reason="denied_profile", profile=None)
    b.submit("assign", signed, want="denied", reason="denied_profile", profile="other")
    b.submit("assign", signed, want="denied", reason="denied_target", target=None)
    b.submit("assign", signed, want="denied", reason="denied_target", target="remote")
    b.submit("assign", signed, want="denied", reason="denied_write", write=False)
    b.submit("assign", signed, want="denied", reason="denied_operation", operation="noko.work.deliver")
    b.submit("assign", signed, want="denied", reason="denied_operation", operation="noko.work.bogus")
    args = b.argv("assign", signed, 0)
    i = args.index("--expected")
    args = args[:i] + args[i + 2:]
    j = lab.obj(lab.run(args), 1, args)
    require(j["reason"] == "denied_version" and snap(b.path) == base_image, "missing --expected")
    # Wrong topic: signed for one topic, granted for another.
    b.submit("assign", signed, want="denied", reason="denied_topic", topic="topic:elsewhere")
    # Outer version: stale, or different from the signed version.
    cur = b.sv()
    b.submit("assign", signed, expected=cur + 1, want="stale_store", reason="stale_version")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, version=cur + 1),
             want="stale_store", reason="stale_version")
    # Malformed input is a usage error and never reaches the store.
    req, sig = signed
    for bad_req, bad_sig in [(req + "00", sig), (req[:-2], sig), (req[:-1], sig), (req.upper(), sig), ("", sig),
                             ("zz" + req[2:], sig), (flip_hex(req, 0), sig), (req[:16] + "00" + req[18:], sig),
                             (req[:16] + "09" + req[18:], sig), (req, sig[:-2]), (req, sig + "00"),
                             (req, sig.upper()), (req, "zz" + sig[2:]), (req, ""),
                             (req[:16] + "02" + req[18:], sig)]:
        b.submit("assign", (bad_req, bad_sig), want="usage")
    full = b.argv("assign", signed, cur)
    for flag in ("--request", "--signature"):
        i = full.index(flag)
        proc = lab.run(full[:i] + full[i + 2:])
        require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko work: usage: "),
                f"missing {flag}")
        proc = lab.run(full + [flag, "x"])
        require(proc.returncode == 2 and proc.stdout == b"", f"repeated {flag}")
    proc = lab.run(b.argv("assign", signed, cur) + ["extra"])
    require(proc.returncode == 2 and proc.stdout == b"", "positional on a signed edit")
    proc = lab.run(["work", "create", "--store", str(b.path), "--topic", b.topic, "--request", req, "task", "x"])
    require(proc.returncode == 2 and proc.stdout == b"", "request option on an unsigned edit")
    proc = lab.run(["work", "handover-show", "--store", str(b.path), "--topic", b.topic, "--write", str(t1)])
    require(proc.returncode == 2 and proc.stdout == b"", "write option on handover-show")
    require(snap(b.path) == base_image, "usage errors changed the directory")
    # Signature and signer.
    b.submit("assign", (req, flip_hex(sig, 10)), want="denied", reason="bad_signature")
    b.submit("assign", b.request("assign", RIVAL, t1, actor=OWNER, worker=WORKER, reviewer=REVIEW),
             want="denied", reason="bad_signature")
    swapped = b.request("assign", OWNER, t1, worker=WORKER, reviewer=OTHER)
    b.submit("assign", (req, swapped[1]), want="denied", reason="bad_signature")
    # Role keys.
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=WORKER),
             want="denied", reason="not_authorized")
    b.submit("assign", b.request("assign", OWNER, t1, worker=OWNER, reviewer=REVIEW),
             want="denied", reason="not_authorized")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=OWNER),
             want="denied", reason="not_authorized")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, generation="1"),
             want="stale_task", reason="stale_generation")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, attempt="1"),
             want="stale_task", reason="stale_generation")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, prev="11" * 32),
             want="stale_task", reason="stale_generation")
    # Identity: another inode, zero nonce, a task or topic that is not there.
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW,
                                 inode=str(int(show["inode"]) + 1)), want="denied", reason="foreign_store")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW,
                                 device=str(int(show["device"]) + 1)), want="denied", reason="foreign_store")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, nonce="00" * 16),
             want="denied", reason="foreign_store")
    b.submit("assign", b.request("assign", OWNER, 999, worker=WORKER, reviewer=REVIEW, state=show),
             want="missing_task", reason="missing_task")
    # Scope: a task of another topic under this topic, and the other topic's grant.
    b.submit("assign", b.request("assign", OWNER, ot, worker=WORKER, reviewer=REVIEW, state=b.show(ot, topic=OTHER_TOPIC)),
             want="rejected", reason="scope_mismatch")
    # Task content and revision.
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW,
                                 revision=str(int(show["revision"]) + 1)), want="stale_task", reason="stale_revision")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, content=flip_hex(show["content"], 3)),
             want="stale_task", reason="stale_revision")
    # A request signed before an ordinary edit is stale after it.
    before_edit = b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
    b.plain("retitle", str(t1), "deliver the report!")
    b.submit("assign", before_edit, expected=b.sv(), want="stale_store", reason="stale_version")
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, revision=show["revision"],
                                 content=show["content"]), want="stale_task", reason="stale_revision")
    # Not Todo, and not an assignment at all.
    b.submit("assign", b.request("assign", OWNER, sibling, worker=WORKER, reviewer=REVIEW),
             want="rejected", reason="illegal_transition")
    for action in ("deliver", "reject", "retry", "supersede", "accept", "reopen"):
        kw = {"payload": PAYLOAD} if action == "deliver" else {"finding": "x"} if action == "reject" else \
            {"worker": WORKER, "reviewer": REVIEW} if action in ("supersede", "reopen") else {}
        signer = {"deliver": WORKER, "retry": WORKER, "reject": REVIEW, "accept": REVIEW}.get(action, OWNER)
        b.submit(action, b.request(action, signer, t1, **kw), want="rejected", reason="illegal_transition")
    # Nothing above enrolled the store, wrote a nonce or touched the image.
    after = b.show(t1)
    require(after["bound"] is False and after["managed"] is None, "refusals enrolled the store")
    require(image_of(b.path)[:8] == b"NKWB0001", "refusals upgraded the image")
    lab.g.summary["journeys"].setdefault(label, {})["refusals_unbound"] = True


def unrelated_snapshot(b, ot, other_topic):
    view = b.list_view(other_topic)
    show = b.read_json("show", str(ot), topic=other_topic)["view"]
    return view, show


def main_flow(lab, label):
    b, t1, sibling, ot, other_topic = setup_store(lab, "main")
    unrelated_before = unrelated_snapshot(b, ot, other_topic)
    usage_and_grants(b, t1, sibling, ot, label)
    t1_title_ok = b.list_view(b.topic)

    # -- a second identical directory, for the foreign directory cases -----------------
    twin = Board(lab, "twin")
    tt1, _ = twin.task("deliver the report")
    require(tt1 == t1, "the twin store has the same IDs")
    twin_sibling, _ = twin.task("sibling", status="backlog")
    require(twin_sibling == sibling, "same sibling ID")
    twin_show = twin.show(tt1)
    require(twin_show["inode"] != b.show(t1)["inode"], "distinct directory identity")
    # Signed for this directory, with the twin's outer version so only identity differs.
    for_a = b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, version=twin.sv())
    twin.submit("assign", for_a, want="denied", reason="foreign_store")

    # -- enrollment ------------------------------------------------------------------------
    pre = b.show(t1)
    offer = pre["nonce_offered"]
    signed = b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, state=pre)
    j = b.submit("assign", signed)
    entry_assign = b.fence(j, 1, 1, "active")
    image = image_of(b.path)
    require(image[:8] == b"NKWB0002", "managed magic after enrollment")
    h = b.show(t1)
    m = h["managed"]
    require(h["bound"] is True and h["nonce"] == offer and "nonce_offered" not in h, "the offered nonce is bound")
    require(m["owner"] == lab.key(OWNER) and m["worker"] == lab.key(WORKER) and m["reviewer"] == lab.key(REVIEW),
            "rights recorded")
    require(m["phase"] == "active" and h["status"] == "in-progress" and m["head"] == entry_assign, "assigned state")
    require(h["nonce"] == b.show(t1)["nonce"], "the nonce is retained")
    # Replaying the committed bytes, with a fresh outer version, is stale.
    b.submit("assign", signed, want="stale_store", reason="stale_version")
    # Another owner cannot take over, with or without a refreshed version.
    b.submit("assign", b.request("assign", RIVAL, t1, worker=WORKER, reviewer=REVIEW), want="rejected",
             reason="illegal_transition")
    b.submit("assign", b.request("assign", RIVAL, t1, worker=OTHER, reviewer=SPARE), want="rejected",
             reason="illegal_transition")
    # The twin and a wrong nonce are foreign now that the store is bound.
    b.submit("assign", b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW, nonce="01" * 16),
             want="denied", reason="foreign_store")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD, inode=twin_show["inode"]),
             want="denied", reason="foreign_store")
    # The same IDs in the twin, bound there with its own nonce, refuse this directory's requests.
    twin.step("assign", OWNER, tt1, worker=WORKER, reviewer=REVIEW)
    from_a = b.request("deliver", WORKER, t1, payload=PAYLOAD, version=twin.sv())
    twin.submit("deliver", from_a, want="denied", reason="foreign_store")
    require(twin.show(tt1)["managed"]["phase"] == "active", "the twin took nothing from the other directory")

    # -- generic edits cannot bypass the table ---------------------------------------------
    rev = b.show(t1)["revision"]
    for pos in (("status", str(t1), "done", rev), ("status", str(t1), "pending_review", rev),
                ("status", str(t1), "todo", rev), ("retitle", str(t1), "other"), ("move", str(t1), "none"),
                ("locate", str(t1), str(sibling)), ("unlocate", str(t1), str(sibling))):
        b.plain(*pos, want="denied", reason="managed_task")
    # Comments and links stay open and keep the handover state.
    head = b.show(t1)["managed"]["head"]
    b.plain("comment", str(t1), "a note about the report")
    b.plain("link", str(t1), str(sibling))
    require(b.show(t1)["managed"]["head"] == head, "ordinary edits keep the head")

    # -- worker, reviewer and owner roles, then fences ---------------------------------------
    b.submit("deliver", b.request("deliver", REVIEW, t1, payload=PAYLOAD), want="denied", reason="not_authorized")
    b.submit("deliver", b.request("deliver", OWNER, t1, payload=PAYLOAD), want="denied", reason="not_authorized")
    b.submit("deliver", b.request("deliver", RIVAL, t1, payload=PAYLOAD), want="denied", reason="not_authorized")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=b""), want="denied", reason="bad_evidence")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=b"x" * (MAX_TEXT + 1)), want="usage")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD, generation="2"), want="stale_task",
             reason="stale_generation")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD, attempt="2"), want="stale_task",
             reason="stale_attempt")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD, prev="22" * 32), want="stale_task",
             reason="stale_history")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD, revision=str(int(rev) - 1)),
             want="stale_task", reason="stale_revision")
    b.submit("accept", b.request("accept", REVIEW, t1), want="rejected", reason="illegal_transition")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="too early"), want="rejected",
             reason="illegal_transition")
    before_deliver = snap(b.path)
    j = b.step("deliver", WORKER, t1, payload=PAYLOAD)
    entry_deliver1 = b.fence(j, 1, 1, "pending")
    img = image_of(b.path)
    require(PAYLOAD in img, "the delivery bytes are stored inline on disk")
    require(snap(b.path) != before_deliver, "the image changed")
    h = b.show(t1)
    require(h["status"] == "pending_review" and h["managed"]["delivery"] == entry_deliver1, "pending review")
    hist = h["managed"]["history"]
    require([e["action"] for e in hist] == ["assign", "deliver"] and hist[1]["payload_bytes"] == len(PAYLOAD)
            and hist[1]["id"] == entry_deliver1, "history shows provenance without the payload")
    # A second delivery, and a verdict from the wrong party.
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD), want="rejected", reason="illegal_transition")
    b.submit("accept", b.request("accept", WORKER, t1), want="denied", reason="not_authorized")
    b.submit("accept", b.request("accept", OWNER, t1), want="denied", reason="not_authorized")
    b.submit("reject", b.request("reject", OWNER, t1, finding="no"), want="denied", reason="not_authorized")
    b.submit("reject", b.request("reject", WORKER, t1, finding="no"), want="denied", reason="not_authorized")
    b.submit("reject", b.request("reject", RIVAL, t1, finding="no"), want="denied", reason="not_authorized")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="   "), want="rejected", reason="invalid_text")
    b.submit("reject", b.request("reject", REVIEW, t1, finding=""), want="rejected", reason="invalid_text")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="x", ref="33" * 32), want="denied", reason="bad_evidence")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="x", ref=ZERO32), want="denied", reason="bad_evidence")
    b.submit("accept", b.request("accept", REVIEW, t1, ref=entry_assign), want="denied", reason="bad_evidence")
    b.submit("retry", b.request("retry", WORKER, t1), want="rejected", reason="illegal_transition")
    b.submit("supersede", b.request("supersede", WORKER, t1, worker=OTHER, reviewer=SPARE), want="denied",
             reason="not_authorized")
    b.submit("supersede", b.request("supersede", REVIEW, t1, worker=OTHER, reviewer=SPARE), want="denied",
             reason="not_authorized")
    for pos in (("status", str(t1), "done", b.show(t1)["revision"]), ("status", str(t1), "todo", b.show(t1)["revision"])):
        b.plain(*pos, want="denied", reason="managed_task")

    # -- reject, duplicate verdict, restart, retry ------------------------------------------
    first = b.request("reject", REVIEW, t1, finding="needs the second table")
    dup = first
    j = b.submit("reject", first, task=t1)
    entry_reject = b.fence(j, 1, 1, "returned")
    h = b.show(t1)
    require(h["status"] == "todo" and h["managed"]["worker"] == lab.key(WORKER) and h["managed"]["finding_seq"] == "3",
            "returned to Todo for the same worker")
    require(h["managed"]["history"][-1]["finding"] == "needs the second table", "finding visible in history")
    b.submit("reject", dup, want="stale_store", reason="stale_version")  # the same bytes again
    b.submit("reject", dup, expected=b.sv() - 1, want="stale_store", reason="stale_version")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="again"), want="rejected", reason="illegal_transition")
    b.submit("accept", b.request("accept", REVIEW, t1), want="rejected", reason="illegal_transition")
    b.submit("deliver", b.request("deliver", WORKER, t1, payload=PAYLOAD), want="rejected", reason="illegal_transition")
    b.submit("retry", b.request("retry", OTHER, t1), want="denied", reason="not_authorized")
    b.submit("retry", b.request("retry", REVIEW, t1), want="denied", reason="not_authorized")
    b.submit("retry", b.request("retry", OWNER, t1), want="denied", reason="not_authorized")
    b.submit("retry", b.request("retry", WORKER, t1, ref_seq="0"), want="stale_task", reason="stale_history")
    b.submit("retry", b.request("retry", WORKER, t1, ref_seq="4"), want="stale_task", reason="stale_history")
    b.submit("retry", b.request("retry", WORKER, t1, generation="2"), want="stale_task", reason="stale_generation")
    j = b.step("retry", WORKER, t1)
    entry_retry = b.fence(j, 2, 2, "active")
    h = b.show(t1)
    require(h["status"] == "in-progress" and h["managed"]["reviewer"] == lab.key(REVIEW)
            and h["managed"]["worker"] == lab.key(WORKER) and h["managed"]["delivery"] is None, "retry keeps the reviewer")
    # The retired attempt cannot supply evidence for the new one.
    j = b.step("deliver", WORKER, t1, payload=PAYLOAD + b" v2")
    entry_deliver2 = b.fence(j, 2, 2, "pending")
    b.submit("accept", b.request("accept", REVIEW, t1, ref=entry_deliver1), want="denied", reason="bad_evidence")
    b.submit("accept", b.request("accept", REVIEW, t1, ref=entry_retry), want="denied", reason="bad_evidence")
    b.submit("accept", b.request("accept", REVIEW, t1, ref=entry_reject), want="denied", reason="bad_evidence")
    j = b.step("accept", REVIEW, t1)
    entry_accept = b.fence(j, 2, 2, "accepted")
    h = b.show(t1)
    require(h["status"] == "done", "accepted work is Done")
    b.submit("accept", b.request("accept", REVIEW, t1), want="rejected", reason="illegal_transition")
    b.submit("reject", b.request("reject", REVIEW, t1, finding="late"), want="rejected", reason="illegal_transition")
    b.submit("reopen", b.request("reopen", WORKER, t1, worker=WORKER, reviewer=REVIEW), want="denied",
             reason="not_authorized")
    b.submit("reopen", b.request("reopen", REVIEW, t1, worker=OTHER, reviewer=SPARE), want="denied",
             reason="not_authorized")
    b.submit("reopen", b.request("reopen", OWNER, t1, worker=OWNER, reviewer=REVIEW), want="denied",
             reason="not_authorized")
    b.submit("reopen", b.request("reopen", OWNER, t1, worker=OTHER, reviewer=OTHER), want="denied",
             reason="not_authorized")
    b.submit("reopen", b.request("reopen", OWNER, t1, worker=OTHER, reviewer=SPARE, prev="44" * 32), want="stale_task",
             reason="stale_history")
    b.plain("status", str(t1), "in-progress", b.show(t1)["revision"], want="denied", reason="managed_task")
    j = b.step("reopen", OWNER, t1, worker=OTHER, reviewer=SPARE)
    entry_reopen = b.fence(j, 3, 3, "active")
    h = b.show(t1)
    require(h["status"] == "in-progress" and h["managed"]["worker"] == lab.key(OTHER)
            and h["managed"]["reviewer"] == lab.key(SPARE) and h["managed"]["owner"] == lab.key(OWNER), "reopened")
    hist = h["managed"]["history"]
    require([e["action"] for e in hist] == ["assign", "deliver", "reject", "retry", "deliver", "accept", "reopen"]
            and [e["id"] for e in hist] == [entry_assign, entry_deliver1, entry_reject, entry_retry, entry_deliver2,
                                            entry_accept, entry_reopen], "closed history is kept in order")
    require(hist[2]["finding"] == "needs the second table" and hist[1]["payload_bytes"] == len(PAYLOAD)
            and hist[4]["payload_bytes"] == len(PAYLOAD) + 3, "history provenance")

    # -- supersede pending work, reopen, submit the obsolete delivery and review ----------
    t2, _ = b.task("second handover")
    b.step("assign", OWNER, t2, worker=WORKER, reviewer=REVIEW)
    j = b.step("deliver", WORKER, t2, payload=PAYLOAD)
    first_attempt = int(j["fence"]["attempt"])
    deliver_bytes = b.request("deliver", WORKER, t2, payload=PAYLOAD)  # an old delivery, never submitted
    old_accept = b.request("accept", REVIEW, t2)
    old_reject = b.request("reject", REVIEW, t2, finding="late")
    old_state = b.show(t2)
    b.submit("supersede", b.request("supersede", WORKER, t2, worker=OTHER, reviewer=SPARE), want="denied",
             reason="not_authorized")
    b.submit("supersede", b.request("supersede", OWNER, t2, worker=OWNER, reviewer=SPARE), want="denied",
             reason="not_authorized")
    b.submit("supersede", b.request("supersede", OWNER, t2, worker=OTHER, reviewer=OTHER), want="denied",
             reason="not_authorized")
    j = b.step("supersede", OWNER, t2, worker=OTHER, reviewer=SPARE)
    require(j["fence"]["generation"] == "2" and j["fence"]["phase"] == "active"
            and int(j["fence"]["attempt"]) > first_attempt, "supersede starts a fresh attempt")
    h = b.show(t2)
    require(h["status"] == "in-progress" and h["managed"]["worker"] == lab.key(OTHER)
            and h["managed"]["delivery"] is None and h["managed"]["finding_seq"] is None, "superseded rights")
    sealed = snap(b.path)
    # Every submission below uses the freshest outer version and must be denied.
    now = b.sv()
    b.submit("accept", old_accept, expected=now, want="stale_store", reason="stale_version")
    b.submit("reject", old_reject, expected=now, want="stale_store", reason="stale_version")
    b.submit("deliver", deliver_bytes, expected=now, want="stale_store", reason="stale_version")
    # Re-signed against the current outer fields but the old attempt fences.
    for action, signer, kw in (("accept", REVIEW, {}), ("reject", REVIEW, {"finding": "late"}),
                               ("deliver", WORKER, {"payload": PAYLOAD})):
        stale = b.request(action, signer, t2, generation=old_state["managed"]["generation"],
                          attempt=old_state["managed"]["attempt"], **kw)
        b.submit(action, stale, want="stale_task", reason="stale_generation")
        # Current fences, retired keys.
        b.submit(action, b.request(action, signer, t2, **kw), want="denied", reason="not_authorized")
        # Old attempt only, current generation.
        b.submit(action, b.request(action, signer, t2, attempt=old_state["managed"]["attempt"], **kw),
                 want="stale_task", reason="stale_attempt")
    b.submit("accept", b.request("accept", SPARE, t2), want="rejected", reason="illegal_transition")
    require(snap(b.path) == sealed, "obsolete work and review changed the directory")
    # The new assignment finishes. The old evidence is not accepted for it.
    j = b.step("deliver", OTHER, t2, payload=PAYLOAD + b" fresh")
    new_delivery = j["fence"]["entry"]
    b.submit("accept", b.request("accept", SPARE, t2, ref=old_state["managed"]["delivery"]), want="denied",
             reason="bad_evidence")
    b.submit("accept", b.request("accept", REVIEW, t2), want="denied", reason="not_authorized")
    b.step("accept", SPARE, t2)
    require(b.show(t2)["status"] == "done" and b.show(t2)["managed"]["delivery"] == new_delivery, "done after supersede")
    b.submit("reject", old_reject, expected=b.sv(), want="stale_store", reason="stale_version")
    b.submit("reject", b.request("reject", REVIEW, t2, finding="late", generation="1", attempt=old_state["managed"]["attempt"]),
             want="stale_task", reason="stale_generation")

    # -- scope on a managed store ----------------------------------------------------------------
    b.submit("deliver", b.request("deliver", OTHER, ot, payload=PAYLOAD, state=b.show(ot, topic=other_topic)),
             want="rejected", reason="scope_mismatch")
    b.submit("deliver", b.request("deliver", OTHER, t1, payload=PAYLOAD, topic=other_topic), want="denied",
             reason="denied_topic")
    b.submit("deliver", b.request("deliver", OTHER, 999, payload=PAYLOAD, state=b.show(t1)), want="missing_task",
             reason="missing_task")

    # -- unrelated data survived and ordinary writes keep the extension ---------------------------
    require(unrelated_snapshot(b, ot, other_topic) == unrelated_before, "unrelated topic changed by handover edits")
    sibling_row = [r for r in b.list_view(b.topic)["rows"] if r["id"] == str(sibling)][0]
    require(sibling_row["status"] == "backlog" and sibling_row["title"] == "sibling", "unrelated task untouched")
    require(not b.show(sibling)["managed"], "the sibling is not managed")
    head = b.show(t1)["managed"]["head"]
    b.plain("comment", str(ot), "after the upgrade", topic=other_topic)
    b.plain("create", "task", "later work", topic=other_topic)
    require(b.show(t1)["managed"]["head"] == head and image_of(b.path)[:8] == b"NKWB0002", "extension kept by ordinary writes")
    require(b.show(t1)["bound"] is True, "still bound")

    # -- a foreign copy of the managed image ------------------------------------------------------
    copy_dir = lab.new_store("copy")
    with open(copy_dir / "board.img", "wb") as handle:
        handle.write(image_of(b.path))
    os.chmod(copy_dir / "board.img", 0o600)
    before = snap(copy_dir)
    for action, pos in (("list", ()), ("handover-show", (str(t1),))):
        args = ["work", action, "--store", str(copy_dir), "--topic", b.topic, "--json", *pos]
        proc = lab.run(args)
        j = lab.obj(proc, 1, args)
        require(j["outcome"] != "ok" and j["view"] is None and j.get("handover") is None, "copied image must not be served")
    proc = lab.run(["work", "comment", "--store", str(copy_dir), "--topic", b.topic, "--json",
                    *Board.grants("comment", b.sv()), str(t1), "from a copy"])
    require(proc.returncode == 1 and json.loads(proc.stdout)["outcome"] != "ok", "copy takes no edit")
    require(snap(copy_dir) == before, "the copy changed")
    lab.g.summary["journeys"].setdefault(label, {})["main_flow"] = {"calls": lab.calls}
    return b, t1


def damage_flow(lab, label):
    """Damage bytes in place on a managed store. Reads and edits refuse each one
    and restoring the original bytes restores the store."""
    b, t1, _, _, _ = setup_store(lab, "damage")
    b.step("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
    b.step("deliver", WORKER, t1, payload=PAYLOAD)
    original = image_of(b.path)
    good = b.show(t1)
    signed = b.request("reject", REVIEW, t1, finding="check")
    expected = b.sv()

    def put(data):
        tmp = b.path / "stage.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp, b.path / "board.img")

    variants = {"signature": len(original) - 1, "length": len(original) - 69, "evidence": len(original) - 100,
                "magic": 0, "payload": original.index(PAYLOAD) + 3,
                "history": original.index(bytes.fromhex(lab.key(OWNER))) + 5,
                "identity": original.index(bytes.fromhex(good["nonce"])) + 2}
    for name, at in variants.items():
        damaged = bytearray(original)
        damaged[at] ^= 0x01
        put(bytes(damaged))
        before = snap(b.path)
        for action, pos in (("list", ()), ("handover-show", (str(t1),))):
            args = ["work", action, "--store", str(b.path), "--topic", b.topic, "--json", *pos]
            j = lab.obj(lab.run(args), 1, args)
            require(j["outcome"] != "ok" and j["view"] is None and j.get("handover") is None, f"{name}: served damaged image")
        args = b.argv("reject", signed, expected)
        j = lab.obj(lab.run(args), 1, args)
        require(j["outcome"] != "ok" and j["changed"] is False, f"{name}: damaged image took an edit")
        require(snap(b.path) == before, f"{name}: refusal rewrote the damaged image")
    for name, data in (("truncated", original[:-1]), ("trailing", original + b"\x00")):
        put(data)
        before = snap(b.path)
        args = ["work", "list", "--store", str(b.path), "--topic", b.topic, "--json"]
        proc = lab.run(args)
        require(proc.returncode == 1, f"{name}: damaged image was served")
        require(snap(b.path) == before, f"{name}: a read changed the image")
    put(original)
    require(b.show(t1) == good, "restoring the bytes restores the store")
    b.submit("reject", signed)
    lab.g.summary["journeys"].setdefault(label, {})["damage"] = sorted(variants) + ["truncated", "trailing"]


def race_flow(lab, label, rounds=4):
    outcomes = {"owners": [], "verdicts": [], "duplicate": [], "unrelated": []}
    for round_no in range(rounds):
        # Two owners enroll at once, with independent nonces.
        b, t1, _, _, _ = setup_store(lab, f"race-owners-{round_no}")
        va = b.request("assign", OWNER, t1, worker=WORKER, reviewer=REVIEW)
        vb = b.request("assign", RIVAL, t1, worker=WORKER, reviewer=REVIEW)
        expected = b.sv()
        res = race(lab, [b.argv("assign", va, expected), b.argv("assign", vb, expected)])
        winners = [i for i, (j, code) in enumerate(res) if code == 0 and j["outcome"] == "ok"]
        require(len(winners) == 1, f"two owners: winners {winners} in {[r[0] for r in res]}")
        for i, (j, code) in enumerate(res):
            if i not in winners:
                lost(j, code)
        win_seed = (OWNER, RIVAL)[winners[0]]
        lose_seed = (OWNER, RIVAL)[1 - winners[0]]
        h = b.show(t1)
        require(h["managed"]["owner"] == lab.key(win_seed) and len(h["managed"]["history"]) == 1, "single owner on disk")
        snap_one = snap(b.path)
        b.submit("assign", b.request("assign", lose_seed, t1, worker=WORKER, reviewer=REVIEW), want="rejected",
                 reason="illegal_transition")
        b.plain("retitle", str(t1), "taken over", want="denied", reason="managed_task")
        require(snap(b.path) == snap_one, "no takeover by refresh")
        outcomes["owners"].append(winners[0])

        # Conflicting verdicts on one delivery.
        b.step("deliver", WORKER, t1, payload=PAYLOAD)
        acc, rej = b.request("accept", REVIEW, t1), b.request("reject", REVIEW, t1, finding="not good enough")
        expected = b.sv()
        res = race(lab, [b.argv("accept", acc, expected), b.argv("reject", rej, expected)])
        winners = [i for i, (j, code) in enumerate(res) if code == 0 and j["outcome"] == "ok"]
        require(len(winners) == 1, f"verdicts: winners {winners} in {[r[0] for r in res]}")
        for i, (j, code) in enumerate(res):
            if i not in winners:
                lost(j, code)
        h = b.show(t1)
        winner = ("accept", "reject")[winners[0]]
        require(h["managed"]["phase"] == ("accepted", "returned")[winners[0]]
                and h["status"] == ("done", "todo")[winners[0]]
                and [e["action"] for e in h["managed"]["history"]][-1] == winner and len(h["managed"]["history"]) == 3,
                "one verdict on disk")
        loser = ("reject", "accept")[winners[0]]
        b.submit(loser, b.request(loser, REVIEW, t1, **({"finding": "again"} if loser == "reject" else {})),
                 want="rejected", reason="illegal_transition")
        b.submit(winner, b.request(winner, REVIEW, t1, **({"finding": "again"} if winner == "reject" else {})),
                 want="rejected", reason="illegal_transition")
        outcomes["verdicts"].append(winner)

        # The same verdict twice.
        b2, u1, _, _, _ = setup_store(lab, f"race-duplicate-{round_no}")
        b2.step("assign", OWNER, u1, worker=WORKER, reviewer=REVIEW)
        b2.step("deliver", WORKER, u1, payload=PAYLOAD)
        verdict = b2.request("reject", REVIEW, u1, finding="once")
        expected = b2.sv()
        res = race(lab, [b2.argv("reject", verdict, expected)] * 2)
        winners = [i for i, (j, code) in enumerate(res) if code == 0 and j["outcome"] == "ok"]
        require(len(winners) == 1, f"duplicate verdict: winners {winners}")
        for i, (j, code) in enumerate(res):
            if i not in winners:
                lost(j, code)
        require([e["action"] for e in b2.history(u1)] == ["assign", "deliver", "reject"], "verdict consumed once")
        b2.submit("reject", verdict, want="stale_store", reason="stale_version")
        outcomes["duplicate"].append(winners[0])

        # An unrelated edit against a handover edit. Neither may be lost after a refresh.
        b3, w1, _, _, other_topic = setup_store(lab, f"race-unrelated-{round_no}")
        rows_before = b3.list_view(other_topic)["items"]
        signed = b3.request("assign", OWNER, w1, worker=WORKER, reviewer=REVIEW)
        expected = b3.sv()
        grants = Board.grants("create", expected)
        create_args = ["work", "create", "--store", str(b3.path), "--topic", other_topic, "--json", *grants,
                       "task", "raced unrelated"]
        res = race(lab, [b3.argv("assign", signed, expected), create_args] if round_no % 2 == 0
                   else [create_args, b3.argv("assign", signed, expected)])
        ok = [i for i, (j, code) in enumerate(res) if code == 0 and j["outcome"] == "ok"]
        require(len(ok) >= 1, "one of the racing edits must win")
        for i, (j, code) in enumerate(res):
            if i not in ok:
                lost(j, code)
        assign_idx = 0 if round_no % 2 == 0 else 1
        if assign_idx not in ok:
            b3.step("assign", OWNER, w1, worker=WORKER, reviewer=REVIEW)
        if (1 - assign_idx) not in ok:
            b3.plain("create", "task", "raced unrelated", topic=other_topic)
        require(b3.list_view(other_topic)["items"] == rows_before + 1, "the unrelated edit is kept exactly once")
        h = b3.show(w1)
        require(h["managed"] is not None and h["managed"]["owner"] == lab.key(OWNER)
                and h["status"] == "in-progress", "the handover edit is kept")
        outcomes["unrelated"].append(len(ok))
    lab.g.summary["journeys"].setdefault(label, {})["races"] = outcomes


def crash_flow(lab, label, rounds=2):
    """SIGKILL a real process around each action, reopen, reconcile from disk
    and go on. Nothing is retried blindly: every resubmission is signed from
    the freshly read fences."""
    landed = {"landed": 0, "absent": 0, "acknowledged": 0}
    for round_no in range(rounds):
        b, t1, _, _, _ = setup_store(lab, f"crash-{round_no}")
        plan = [("assign", OWNER, {"worker": WORKER, "reviewer": REVIEW}), ("deliver", WORKER, {"payload": PAYLOAD}),
                ("reject", REVIEW, {"finding": "redo it"}), ("retry", WORKER, {}),
                ("deliver", WORKER, {"payload": PAYLOAD + b" v2"}), ("accept", REVIEW, {}),
                ("reopen", OWNER, {"worker": OTHER, "reviewer": SPARE})]
        for i, (action, signer, kw) in enumerate(plan):
            delay = KILL_DELAYS[(i + round_no * 3) % len(KILL_DELAYS)]
            signed = b.request(action, signer, t1, **kw)
            expected = b.sv()
            before = snap(b.path)
            before_log = len(b.history(t1))
            proc, release = lab.start_held(b.argv(action, signed, expected))
            time.sleep(0.2)
            os.write(release, b"go\n")
            os.close(release)
            time.sleep(delay)
            proc.send_signal(signal.SIGKILL)
            stdout, stderr = proc.communicate(timeout=60)
            lab.leak_check([action], stdout, stderr)
            # Reopen from disk. The image is one complete old or new image.
            now = snap(b.path)
            extra = [n for n in now if n != "board.img"]
            for name in extra:
                require(name.startswith("board.stage.") and stat.S_ISREG(now[name][0]), f"stray entry {name}")
            version = b.sv()
            require(version in (expected, expected + 1), f"torn version {version} after {action}")
            log = b.history(t1)
            if version == expected:
                require(now["board.img"] == before["board.img"] and len(log) == before_log, "unchanged image differs")
                landed["absent"] += 1
                b.submit(action, b.request(action, signer, t1, **kw), task=t1)
            else:
                require(len(log) == before_log + 1 and log[-1]["action"] == action
                        and log[-1]["actor"] == lab.key(signer), "committed edit is the signed one")
                landed["landed"] += 1
                if stdout:
                    landed["acknowledged"] += 1
                # A lost acknowledgement is reconciled, not repeated.
                b.submit(action, signed, expected=b.sv(), want="stale_store", reason="stale_version")
            require(len(b.history(t1)) == before_log + 1, f"{action} must be committed exactly once")
        h = b.show(t1)
        require([e["action"] for e in h["managed"]["history"]] == ["assign", "deliver", "reject", "retry", "deliver",
                "accept", "reopen"] and h["managed"]["generation"] == "3" and h["managed"]["attempt"] == "3"
                and h["managed"]["phase"] == "active" and h["status"] == "in-progress", "crash journey end state")
    lab.g.summary["journeys"].setdefault(label, {})["crashes"] = landed


def help_and_reads(lab):
    for action in ACTIONS + ["handover-show"]:
        proc = lab.run(["work", action, "--help"])
        require(proc.returncode == 0 and f"noko.work.{action}".encode() in proc.stdout and b"example:" in proc.stdout,
                f"{action} --help")
    text = lab.run(["work", "--help"]).stdout.decode()
    for action in ACTIONS + ["handover-show"]:
        require(f"noko.work.{action}" in text, f"work help lacks {action}")


def journeys(g, exe, label, signer):
    lab = Lab(g, exe, label, signer)
    help_and_reads(lab)
    main_flow(lab, label)
    damage_flow(lab, label)
    race_flow(lab, label)
    crash_flow(lab, label)
    g.summary["journeys"][label]["processes"] = lab.calls
    print(label, "ok, processes", lab.calls, flush=True)


def main():
    os.chdir(ROOT)
    g = Gate()
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    g.run("deps-signer", [sys.executable, "-B", deps, "tests/workhandover/processes/signer", "--require", "odin/workboard",
                          "--forbid", "odin/workboard/store", "--forbid", "odin/adapter", "--forbid", "vendor/miko",
                          "--forbid", "odin/cmd", "--forbid", "odin/aicli", "--forbid", "odin/runhost",
                          "--forbid", "vendor/raven"])
    signer = g.work / "signer"
    g.run("build-signer", ["odin", "build", TESTS / "signer", "-vet", check_modes.tool(), f"-out:{signer}"])
    exes = {}
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        out = g.work / f"noko-{label}"
        g.run(f"build-noko-{label}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                      "-vet-packages:main,workcli,workplan,workview,operator", *flags, f"-out:{out}"])
        exes[label] = out
    for label, exe in exes.items():
        journeys(g, exe, label, signer)
    (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=2))
    print("work handover process check passed", (g.evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, subprocess.TimeoutExpired, KeyError, json.JSONDecodeError) as error:
        print("work handover process check failed:", repr(error), file=sys.stderr)
        sys.exit(1)
