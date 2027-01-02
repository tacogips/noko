"""Real operator process tests of the local work deliverables.

Run with `.raven/raven builds run -- python -B tests/workdeliverables/processes/check.py`
so RAVEN_RUN_DIR names a private scratch directory. The suite builds the debug
and `-o:speed` noko executables here, reuses the ephemeral signing helper and
the board driver of the handover process tests, then drives one fresh noko
process per action over real private stores. Covered: signed create through
accept, record from a bounded stdin frame, fresh process list and verify,
byte exact export, exact repeats, paging, denial before acceptance and without
grants, stale fences and board versions, forged metadata, same size
substitution, truncated and oversize frames, corrupt storage, an unsafe link,
a failed output pipe, concurrent writers and the retirement of a reopened
parent. The board image never changes. Keys are synthetic, nothing leaves the
machine and no label, path, payload or signature may appear in a diagnostic.
Complete logs and a summary stay under .raven/work-deliverables-process.*.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
HP_PATH = ROOT / "tests/workhandover/processes/check.py"
spec = importlib.util.spec_from_file_location("handover_processes", HP_PATH)
hp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hp)

require = hp.require
snap = hp.snap
TOPIC = "topic:handover"
PAYLOAD = hp.PAYLOAD
SAME_SIZE = PAYLOAD[:-3] + b"X\x00\xff"
MAX_PAYLOAD = 4096
OWNER, WORKER, REVIEW, OTHER, SPARE = hp.OWNER, hp.WORKER, hp.REVIEW, hp.OTHER, hp.SPARE
ACTIONS = ["deliverable-record", "deliverable-list", "deliverable-verify"]


def meta(i, label="scratch"):
    return json.dumps({"kind": "localOnly", "localOnly": {"kind": label, "path": f"/private/p{i}"}},
                      separators=(",", ":")).encode()


def frame(meta_bytes, payload):
    return struct.pack(">I", len(meta_bytes)) + meta_bytes + payload


class Gate:
    def __init__(self):
        raw = os.environ.get("RAVEN_RUN_DIR")
        if not raw:
            sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
        self.run_dir = Path(raw).resolve()
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="work-deliverables-process.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="work-deliverables-proc-bin.", dir=self.run_dir)).resolve()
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


class Rig:
    """One accepted delivery on a private store and the processes around it."""

    def __init__(self, lab, name, accept=True):
        self.lab = lab
        self.b = hp.Board(lab, name, TOPIC)
        self.t, _ = self.b.task("deliver the report")
        self.b.step("assign", OWNER, self.t, worker=WORKER, reviewer=REVIEW)
        self.b.step("deliver", WORKER, self.t, payload=PAYLOAD)
        self.pending = self.fence()
        if accept:
            self.b.step("accept", REVIEW, self.t)
        self.f = self.fence()

    @property
    def path(self):
        return self.b.path

    def fence(self):
        h = self.b.show(self.t)
        m = h["managed"]
        return {"task": str(self.t), "revision": str(h["revision"]), "generation": str(m["generation"]),
                "attempt": str(m["attempt"]), "delivery": m["delivery"] or "11" * 32, "accept": m["head"]}

    def args(self, action, fence=None, extra=(), topic=TOPIC, json_out=True):
        f = fence or self.f
        out = ["work", action, "--store", str(self.path), "--topic", topic]
        if json_out:
            out.append("--json")
        for k in ("task", "revision", "generation", "attempt", "delivery", "accept"):
            out += ["--" + k, f[k]]
        return out + list(extra)

    def grants(self, expected=None, operation="noko.work.deliverable-record"):
        return ["--profile", "local", "--target", "local", "--operation", operation, "--write", "--expected",
                str(self.b.sv() if expected is None else expected)]

    def call(self, args, data=b"", code=0, leak=True):
        lab = self.lab
        lab.calls += 1
        proc = subprocess.run([str(lab.exe), *args], input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=lab.env, cwd=lab.cwd, timeout=60)
        if leak:
            lab.leak_check(args, proc.stdout, proc.stderr)
        else:
            lab.leak_check(args, proc.stderr)
        require(proc.returncode == code, f"{lab.label}: exit {proc.returncode} != {code} for {args[:2]}: "
                f"{proc.stdout[:300]!r} {proc.stderr[:300]!r}")
        return proc

    def obj(self, proc, outcome, reason=None):
        text = proc.stdout.decode()
        require(text.endswith("}\n") and text.count("\n") == 1, f"one json line: {text!r}")
        j = json.loads(text)
        require(j["outcome"] == outcome, f"outcome {j['outcome']} != {outcome}: {j}")
        if reason is not None:
            require(j.get("reason") == reason, f"reason {j.get('reason')} != {reason}")
        for forbidden in ("/private/p", "scratch", "signature", "request"):
            require(forbidden not in text, f"output leaks {forbidden}")
        return j

    def record(self, i, payload=PAYLOAD, fence=None, expected=None, code=0, outcome="ok", reason=None,
               meta_bytes=None, operation="noko.work.deliverable-record"):
        before = hp.image_of(self.path)
        data = frame(meta(i) if meta_bytes is None else meta_bytes, payload)
        proc = self.call(self.args("deliverable-record", fence, self.grants(expected, operation)), data, code)
        j = self.obj(proc, outcome, reason)
        require(hp.image_of(self.path) == before, "the board image changed")
        return j

    def listing(self, *extra, fence=None, code=0, outcome="ok", reason=None):
        proc = self.call(self.args("deliverable-list", fence, extra), b"", code)
        return self.obj(proc, outcome, reason)

    def verify(self, rid, *extra, fence=None, code=0, outcome="ok", reason=None):
        proc = self.call(self.args("deliverable-verify", fence, ["--id", rid, *extra]), b"", code)
        return self.obj(proc, outcome, reason)

    def has_dir(self):
        return (self.path / "deliverables").exists()

    def edit_parent_with_rows(self, action, signer, **fields):
        version = self.b.sv()
        signed = self.b.request(action, signer, self.t, **fields)
        argv = self.b.argv(action, signed, version)
        before = snap(self.path)
        rows = snap(self.path / "deliverables")
        result = self.lab.obj(self.lab.run(argv), 0, argv)
        require(result["outcome"] == "ok" and result["changed"] is True
                and result["store_version"] == str(version + 1), f"{action}: board version")
        require(re.fullmatch(r"[0-9a-f]{64}", result["fence"]["entry"]), f"{action}: signed entry")
        after = snap(self.path)
        require(set(before) == set(after) == {"board.img", "deliverables"}, f"{action}: directory entries")
        mode, inode, _, links, _ = after["board.img"]
        require(mode == stat.S_IFREG | 0o600 and links == 1 and inode != before["board.img"][1],
                f"{action}: atomic private board replacement")
        require(after["deliverables"] == before["deliverables"] and snap(self.path / "deliverables") == rows,
                f"{action}: changed stored deliverables")


def help_and_usage(lab):
    for action in ACTIONS:
        proc = lab.run(["work", action, "--help"])
        require(proc.returncode == 0 and f"noko.work.{action}".encode() in proc.stdout and b"example:" in proc.stdout,
                f"{action} --help")
    text = lab.run(["work", "--help"]).stdout.decode()
    for action in ACTIONS:
        require(f"noko.work.{action}" in text, f"work help lacks {action}")
    for args in (["work", "deliverable-list"], ["work", "deliverable-list", "--store", "relative", "--topic", TOPIC],
                 ["work", "deliverable-record", "--bogus"], ["work", "deliverable-verify", "--help", "--json"]):
        proc = lab.run(args)
        require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko work: usage: "),
                f"usage for {args}: {proc.returncode} {proc.stderr[:120]!r}")


def journey(lab, label):
    rig = Rig(lab, "main")
    image = hp.image_of(rig.path)
    before = snap(rig.path)

    # Denials come before any IO. Reads create nothing.
    rig.call(rig.args("deliverable-record"), frame(meta(1), PAYLOAD), 1)
    for grants, reason in ((["--write", "--expected", "1"], "denied_profile"),
                           (["--profile", "local", "--write", "--expected", "1"], "denied_target"),
                           (["--profile", "local", "--target", "local", "--expected", "1"], "denied_write"),
                           (["--profile", "local", "--target", "local", "--write", "--expected", "1",
                             "--operation", "noko.work.deliverable-list"], "denied_operation"),
                           (["--profile", "local", "--target", "local", "--write", "--operation",
                             "noko.work.deliverable-record"], "denied_version")):
        proc = rig.call(rig.args("deliverable-record", None, grants), frame(meta(1), PAYLOAD), 1)
        rig.obj(proc, "denied", reason)
    read_write = rig.call(rig.args("deliverable-list", None, ["--write"]), b"", 2)
    require(read_write.stdout == b"" and read_write.stderr.startswith(
        b"noko work: usage: write options are not accepted by a read action\n"), "write option on read")
    require(snap(rig.path) == before and not rig.has_dir(), "denials changed the directory")
    j = rig.listing(outcome="empty")
    require(j["items"] == [] and j["more"] is False and j["high"] == 0, "empty list")
    require(not rig.has_dir(), "a read created storage")
    rig.verify("ab" * 32, code=1, outcome="rejected", reason="absent")

    pending = Rig(lab, "pending", accept=False)
    pending_before = snap(pending.path)
    pending.record(1, code=1, outcome="denied", reason="denied")
    require(snap(pending.path) == pending_before and not pending.has_dir(), "pending parent changed storage")
    rig.record(1, fence=rig.pending, code=1, outcome="stale_task", reason="stale")

    # Record, repeat, second row, paging and fresh process reads.
    first = rig.record(1)
    item = first["item"]
    require(item["digest"] == hashlib.sha256(PAYLOAD).hexdigest() and item["length"] == len(PAYLOAD)
            and item["sequence"] == 1 and first["duplicate"] is False and first["checkpoint_failed"] is False, f"first {first}")
    rid = item["id"]
    require(len(rid) == 64 and rig.has_dir(), "record created the store")
    mode = (rig.path / "deliverables").stat().st_mode
    require(stat.S_IMODE(mode) == 0o700, "directory mode")
    require(stat.S_IMODE((rig.path / "deliverables/deliverables.db").stat().st_mode) == 0o600, "database mode")
    again = rig.record(1)
    require(again["duplicate"] is True and again["item"]["id"] == rid and again["item"]["sequence"] == 1, "exact repeat")
    second = rig.record(2)
    require(second["item"]["sequence"] == 2 and second["item"]["id"] != rid, "second row")
    failed = rig.record(3, meta_bytes=json.dumps({"kind": "repository", "repository": {
        "root": "/r", "remote": "o", "branch": "b", "baseRevision": "r", "dirtyPaths": [],
        "state": {"kind": "checkpointFailed", "reason": "disk"}}}, separators=(",", ":")).encode())
    require(failed["checkpoint_failed"] is True and failed["item"]["sequence"] == 3, "a failure flag grants nothing")
    listed = rig.listing()
    require([i["sequence"] for i in listed["items"]] == [1, 2, 3] and listed["more"] is False and listed["high"] == 3
            and listed["items"][0]["id"] == rid and listed["board_version"] == rig.b.sv(), f"list {listed}")
    page = rig.listing("--limit", "2")
    require([i["sequence"] for i in page["items"]] == [1, 2] and page["more"] is True, "page one")
    page = rig.listing("--limit", "2", "--after", "2")
    require([i["sequence"] for i in page["items"]] == [3] and page["more"] is False, "page two")
    text = rig.call(rig.args("deliverable-list", None, [], json_out=False)).stdout.decode()
    require(text.count("id: ") == 3 and "sequence: 3" in text and "/private" not in text, "text list")
    v = rig.verify(rid)
    require(v["item"]["id"] == rid and v["item"]["digest"] == item["digest"], "verify")

    # Byte exact export goes to standard output alone.
    exported = rig.call(rig.args("deliverable-verify", None, ["--id", rid, "--export"], json_out=False), b"", 0,
                        leak=False)
    require(exported.stdout == PAYLOAD and exported.stderr == b"", "export bytes")
    both = rig.call(rig.args("deliverable-verify", None, ["--id", rid, "--export", "--json"]), b"", 2)
    require(both.stdout == b"" and both.stderr.startswith(b"noko work: usage: "), "export with json")
    bad = rig.call(rig.args("deliverable-verify", None, ["--id", "cd" * 32, "--export"], json_out=False), b"", 1)
    require(bad.stdout == b"" and bad.stderr != b"", "a failed export keeps standard output empty")
    r, w = os.pipe()
    os.close(r)
    broken = subprocess.run([str(lab.exe), *rig.args("deliverable-verify", None, ["--id", rid, "--export"],
                                                     json_out=False)], stdout=w, stderr=subprocess.PIPE,
                            env=lab.env, cwd=lab.cwd, timeout=60)
    os.close(w)
    require(broken.returncode == 1 and b"writing the result failed" in broken.stderr, "output failure is nonzero")

    # Forged and stale inputs.
    sv = rig.b.sv()
    rig.record(1, expected=sv - 1, code=1, outcome="stale_task", reason="stale")
    stale = dict(rig.f, revision=str(int(rig.f["revision"]) + 1))
    rig.record(4, fence=stale, code=1, outcome="stale_task", reason="stale")
    rig.listing(fence=stale, code=1, outcome="stale_task", reason="stale")
    rig.verify(rid, fence=stale, code=1, outcome="stale_task", reason="stale")
    wrong_head = dict(rig.f, accept=hp.flip_hex(rig.f["accept"], 0))
    rig.record(4, fence=wrong_head, code=1, outcome="stale_task", reason="stale")
    wrong_task = dict(rig.f, task=str(rig.t + 9))
    rig.record(4, fence=wrong_task, code=1, outcome="rejected", reason="absent")
    rig.record(4, payload=SAME_SIZE, code=1, outcome="rejected", reason="invalid")
    rig.record(4, payload=PAYLOAD[:4], code=1, outcome="rejected", reason="invalid")
    rig.record(4, meta_bytes=b'{"kind":"localOnly","localOnly":{"kind":"k","path":"p"},"x":1}', code=1,
               outcome="rejected", reason="invalid")
    rig.record(4, meta_bytes=b'{"kind":"localOnly","kind":"localOnly"}', code=1, outcome="rejected", reason="invalid")
    rig.record(4, payload=b"A" * (MAX_PAYLOAD + 1), code=1, outcome="rejected", reason="limit")
    proc = rig.call(rig.args("deliverable-record", None, rig.grants()), b"\x00\x00", 1)
    rig.obj(proc, "rejected", "invalid")
    proc = rig.call(rig.args("deliverable-record", None, rig.grants()), struct.pack(">I", 50) + b"{}", 1)
    rig.obj(proc, "rejected", "invalid")
    proc = rig.call(rig.args("deliverable-record", None, rig.grants()), frame(meta(5), b""), 1)
    rig.obj(proc, "rejected", "invalid")
    proc = rig.call(rig.args("deliverable-record", None, rig.grants()), b"\x00\x00\x00\x00", 1)
    rig.obj(proc, "rejected", "invalid")
    proc = rig.call(rig.args("deliverable-record", None, rig.grants()), b"\x00" * (2 * 1024 * 1024), 1)
    rig.obj(proc, "rejected", "limit")
    require([i["sequence"] for i in rig.listing()["items"]] == [1, 2, 3], "refusals added rows")
    require(hp.image_of(rig.path) == image, "the board changed")

    # Prerequisite edits and fresh processes keep the accepted parent and its rows.
    kept = rig.listing()["items"]
    later, _ = rig.b.task("follow up")

    def edge(action):
        rig.call(["work", action, "--store", str(rig.path), "--topic", TOPIC, "--json",
                  *rig.grants(None, f"noko.work.{action}"), str(rig.t), str(later)])

    for action in ("depend", "undepend"):
        edge(action)
        edited = hp.image_of(rig.path)
        require(rig.listing()["items"] == kept, f"{action} changed the deliverable history")
        require(rig.verify(rid)["item"]["id"] == rid, f"verify after {action}")
        require(rig.record(1)["duplicate"] is True, f"exact repeat after {action}")
        require(hp.image_of(rig.path) == edited, "a deliverable action edited the board")

    # Concurrent writers serialize behind the work lock. A loser is busy.
    held = []
    for i in range(10, 14):
        data = b"go\n" + frame(meta(i), PAYLOAD)
        args = rig.args("deliverable-record", None, rig.grants())
        read_end, write_end = os.pipe()
        proc = subprocess.Popen(["/bin/sh", "-c", hp.BARRIER, "sh", str(lab.exe), *args], stdin=read_end,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=lab.env, cwd=lab.cwd)
        os.close(read_end)
        held.append((proc, write_end, data))
    time.sleep(0.3)
    for proc, write_end, data in held:
        os.write(write_end, data)
        os.close(write_end)
    landed = 0
    for proc, _, _ in held:
        out, err = proc.communicate(timeout=60)
        j = json.loads(out.decode())
        require((proc.returncode == 0 and j["outcome"] == "ok") or (proc.returncode == 1 and j["outcome"] == "busy"),
                f"race result {j}")
        landed += proc.returncode == 0
    require(landed >= 1, "no writer won")
    rows = rig.listing()["items"]
    require([i["sequence"] for i in rows] == list(range(1, 4 + landed)), "sequence stays contiguous after a race")

    # Corrupt storage is reported and never repaired.
    db = rig.path / "deliverables/deliverables.db"
    raw = bytearray(db.read_bytes())
    at = bytes(raw).find(PAYLOAD)
    require(at >= 0, "payload bytes inline")
    flipped = 0
    while at >= 0:
        raw[at] ^= 1
        flipped += 1
        at = bytes(raw).find(PAYLOAD, at + 1)
    require(flipped >= 3, "every stored copy is damaged")
    db.write_bytes(bytes(raw))
    rig.listing(code=1, outcome="corrupt", reason="corrupt")
    rig.verify(rid, code=1, outcome="corrupt", reason="corrupt")
    # An exact repeat meets the damaged row and never repairs it.
    rig.record(1, code=1, outcome="corrupt", reason="corrupt")
    require(db.read_bytes() == bytes(raw), "corruption was repaired")

    # A linked child directory is refused before it is followed.
    link = Rig(lab, "link")
    link.record(1)
    child = link.path / "deliverables"
    child.rename(link.path / "elsewhere")
    os.symlink("elsewhere", child)
    link.listing(code=1, outcome="unsafe", reason="unsafe")
    link.record(2, code=1, outcome="unsafe", reason="unsafe")

    # Reopened work retires the old parent. The rows stay stored.
    ret = Rig(lab, "retire")
    ret.record(1)
    old = ret.f
    ret.edit_parent_with_rows("reopen", OWNER, worker=OTHER, reviewer=SPARE)
    ret.listing(fence=old, code=1, outcome="denied", reason="denied")
    ret.record(2, fence=old, code=1, outcome="denied", reason="denied")
    ret.edit_parent_with_rows("deliver", OTHER, payload=SAME_SIZE)
    ret.edit_parent_with_rows("accept", SPARE)
    new = ret.fence()
    ret.listing(fence=old, code=1, outcome="stale_task", reason="stale")
    require(ret.listing(fence=new, outcome="empty")["items"] == [], "retired rows are not served")
    ret.record(2, payload=PAYLOAD, fence=new, code=1, outcome="rejected", reason="invalid")
    j = ret.record(1, payload=SAME_SIZE, fence=new)
    require(j["item"]["sequence"] == 2 and j["item"]["id"] != rid, "a new parent gets a new row")
    exported = ret.call(ret.args("deliverable-verify", new, ["--id", j["item"]["id"], "--export"], json_out=False),
                        b"", 0, leak=False)
    require(exported.stdout == SAME_SIZE, "export of the new parent")
    lab.g.summary["journeys"][label] = {"processes": lab.calls}


def main():
    os.chdir(ROOT)
    g = Gate()
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    signer = g.work / "signer"
    g.run("build-signer", ["odin", "build", ROOT / "tests/workhandover/processes/signer", "-vet", check_modes.tool(),
                           f"-out:{signer}"])
    exes = {}
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        out = g.work / f"noko-{label}"
        g.run(f"build-noko-{label}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                      "-vet-packages:main,workcli,workplan,workview,operator,workdeliverables",
                                      *flags, f"-out:{out}"])
        exes[label] = out
    for label, exe in exes.items():
        lab = hp.Lab(g, exe, label, signer)
        lab.g = g
        help_and_usage(lab)
        journey(lab, label)
        print(label, "ok, processes", lab.calls, flush=True)
    (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=2))
    print("work deliverables process check passed", (g.evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, subprocess.TimeoutExpired, KeyError, json.JSONDecodeError) as error:
        print("work deliverables process check failed:", repr(error), file=sys.stderr)
        sys.exit(1)
