#!/usr/bin/env python3
"""Durable noko-plan-1 admission through the real CLI (R1-F1).

Usage: python durable_plan_check.py ABSOLUTE_PATH_TO_NOKO
           [--driver ABSOLUTE_PATH_TO_DRIVER_NOKO] [--legacy ABSOLUTE_PATH_TO_PRE_CHANGE_NOKO]

Offline only: the scripted Claude fixture, synthetic files, private roots and
an isolated HOME. Expectations come from independent oracles: SHA-256 of the
source bytes, `workflow validate` digests, the fixture launch log and a full
store inventory taken before and after each invalid create.

The same script runs against the debug and the -o:speed binary. Cut cases need
the driver build (-define:RUNHOST_DRIVER=true, deterministic RH_CRASH_POINT
exits). Legacy cases need a genuine pre-change binary to create the old
stores. A missing prerequisite is a failure, never a silent skip.
"""
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

USAGE = "usage: durable_plan_check.py ABSOLUTE_PATH_TO_NOKO [--driver ABS] [--legacy ABS]"
if len(sys.argv) < 2 or len(sys.argv) % 2 != 0 or not all(os.path.isabs(a) for a in sys.argv[1:2] + sys.argv[3::2]):
    sys.exit(USAGE)
BIN = sys.argv[1]
OPTS = dict(zip(sys.argv[2::2], sys.argv[3::2]))
if set(OPTS) - {"--driver", "--legacy"}:
    sys.exit(USAGE)
DRIVER = OPTS.get("--driver")
LEGACY = OPTS.get("--legacy")
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run

WORK = Path(tempfile.mkdtemp(prefix="durable-plan-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = {"PATH": "/usr/bin:/bin"}
failures, checked = [], 0


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, binary=None, crash=None):
    env = dict(ENV, RH_CRASH_POINT=crash) if crash else ENV
    return subprocess.run([binary or BIN, *args], capture_output=True, text=True, timeout=60, env=env)


def sha(b):
    return hashlib.sha256(b).hexdigest()


def inventory(root):
    out = {}
    for p in sorted(root.rglob("*")):
        out[str(p.relative_to(root))] = p.read_bytes() if p.is_file() else None
    return out


class Case:
    n = 0

    def __init__(self):
        Case.n += 1
        self.dir = WORK / f"case{Case.n}"
        self.dir.mkdir()
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        claude = self.dir / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o755)
        self.claude = claude
        (self.home / "script.json").write_text(json.dumps({"rules": [{"prompt": "ask-seed", "action": "reply", "text": "done"}]}))

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self, claude=None, wd=None, home=None):
        return ["--authorize-launch", "--claude", str(claude or self.claude),
                "--workdir", str(wd or self.wd), "--home", str(home or self.home)]

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()] if log.exists() else []

    def write(self, name, obj):
        p = self.dir / name
        p.write_text(obj if isinstance(obj, str) else json.dumps(obj))
        return p


def plan(default="ask-", literal="seed"):
    return {
        "format": "noko-plan-1", "id": "root", "extends": "base",
        "parameters": [{"name": "p", "type": "text", "default": default}],
        "steps": [{"id": "work", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": "p"}}}],
        "bases": [{"id": "base", "entryStepId": "seed",
                   "nodes": [{"id": "n", "kind": "literal", "text": literal}, {"id": "a", "kind": "agent"}],
                   "steps": [{"id": "seed", "nodeId": "n"}],
                   "transitions": [{"fromStepId": "seed", "target": {"kind": "local", "toStepId": "work"}}]}],
    }


# ---------------------------------------------------------------------------
# Durable identity, cut and corruption cases.
# ---------------------------------------------------------------------------

# Binding envelope: magic, header, boot UUID, fingerprint, then SHA-256 of all
# preceding bytes (pure.odin). Only these named fields are touched.
MAGIC_LEN, CHECKED_LEN, BINDING_LEN = 8, 200, 232
BOOT_FIELD, FINGERPRINT_FIELD = slice(152, 168), slice(168, 200)
MAGIC_PLAN = {"ordinary": b"NOKOPLN1", "model": b"NOKOPLN2", "profile": b"NOKOPLN3"}
MAGIC_LEGACY = {"ordinary": b"NOKOHST1", "model": b"NOKOHST2", "profile": b"NOKOHST3"}
BASE_MODEL, ALT_MODEL = "fixture-plan", "fixture-plan-alt"
MODEL_FLAGS = ["--model", BASE_MODEL, "--allow-model", ALT_MODEL]
ERROR_LINE = r"noko: workflow {verb}: [a-z_0-9]+\n"


def host_dir(c, rid=1):
    return c.store / ("h-%016x" % rid)


def journal_dir(c, rid=1):
    return c.store / ("%016x" % rid)


def seal(binding):
    b = bytearray(binding)
    b[CHECKED_LEN:BINDING_LEN] = hashlib.sha256(bytes(b[:CHECKED_LEN])).digest()
    return bytes(b)


def flip(data, at=0):
    b = bytearray(data)
    b[at] ^= 1
    return bytes(b)


def full_inventory(root):
    """Names, kinds, modes, link counts and exact bytes of everything below root."""
    out = {}
    for p in sorted(root.rglob("*")):
        s = p.lstat()
        mode = stat.S_IMODE(s.st_mode)
        if p.is_symlink():
            out[str(p.relative_to(root))] = (mode, 0, ("link", os.readlink(p)))
        elif p.is_file():
            out[str(p.relative_to(root))] = (mode, s.st_nlink, ("file", p.read_bytes()))
        else:
            out[str(p.relative_to(root))] = (mode, 0, ("dir", None))
    return out


def restore_store(store, backup):
    for child in list(store.iterdir()):
        if child.is_symlink() or child.is_file():
            child.unlink()
        else:
            shutil.rmtree(child)
    for child in backup.iterdir():
        if child.is_dir() and not child.is_symlink():
            shutil.copytree(child, store / child.name, symlinks=True)
        else:
            shutil.copy2(child, store / child.name, follow_symlinks=False)


def vectors(f, what):
    v = run(["workflow", "validate", "--check-agent", "--file", str(f)])
    i = run(["workflow", "inspect", "--check-agent", "--file", str(f)])
    check(v.returncode == 0 and i.returncode == 0, f"{what}: validate and inspect accept: {v.stderr!r} {i.stderr!r}")
    vd = json.loads(v.stdout) if v.returncode == 0 else {}
    idd = json.loads(i.stdout) if i.returncode == 0 else {}
    check(vd.get("revision") == sha(f.read_bytes()), f"{what}: revision is the SHA-256 of the exact source")
    check(re.fullmatch(r"[0-9a-f]{64}", vd.get("instance", "")) is not None, f"{what}: instance is lowercase hex")
    check(idd.get("revision") == vd.get("revision") and idd.get("instance") == vd.get("instance"),
          f"{what}: inspect agrees with validate")
    return vd.get("revision"), vd.get("instance")


def view_of(r):
    try:
        return json.loads(r.stdout)
    except ValueError:
        return {}


def diag(r, c):
    """Actual terminal cause, active step names and launch counts of a result."""
    v = view_of(r)
    terminal = v.get("terminal", {}) if isinstance(v.get("terminal"), dict) else {}
    active = [a.get("step", a) if isinstance(a, dict) else a for a in v.get("active", [])]
    prompts = [str(l.get("stdin", ""))[:40] for l in c.launches()]
    return (f"rc={r.returncode} cause={terminal.get('cause')!r} active={active!r} "
            f"launches={len(prompts)} prompts={prompts!r} stdout={r.stdout[:120]!r} stderr={r.stderr!r}")


def refused(r, verb, what, c, prior=None):
    """Exact refusal: nonzero exit, one compact error line, no payload or pin leak.

    `prior` is the launch snapshot taken before the refused call. A relabelled
    store legitimately holds earlier launches; the refusal must add none.
    """
    want = [] if prior is None else prior
    check(r.returncode != 0, f"{what}: {verb} refused: rc={r.returncode}")
    check(re.fullmatch(ERROR_LINE.format(verb=verb), r.stderr) is not None, f"{what}: {verb} error line: {r.stderr!r}")
    structural = r.stdout == "" or view_of(r).get("verification") == "structural"
    check(structural, f"{what}: {verb} stdout is empty or structural: {r.stdout[:80]!r}")
    check("seed" not in r.stdout + r.stderr, f"{what}: {verb} leaks no payload")
    check(c.launches() == want, f"{what}: {verb} launched nothing new: {c.launches()} != {want}")


def crashed(point, mode, build=plan, rules=None, extra=(), post=(), ready=None):
    """Run on the driver build until `point` exits 42 with the wanted launch count.

    mode "last": the largest occurrence that still stops before any launch (the
    agent step itself). mode "first": the first stop after exactly one launch.
    Hit numbers are not assumed, so the search is stable across plan shapes.
    """
    if DRIVER is None:
        check(False, f"driver build supplied for the {point} cut")
        return None
    best = None
    for n in range(1, 7):
        c = Case()
        if rules is not None:
            c.script(rules)
        f = c.write("plan.json", build())
        r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *extra, *c.grant(), *post, str(f)],
                binary=DRIVER, crash=f"{point}:{n}")
        stopped = r.returncode == 42
        if mode == "first" and stopped and len(c.launches()) == 1:
            return c, f
        if mode == "last" and stopped and not c.launches():
            if ready is None or ready(c):
                best = (c, f)
        elif mode == "last":
            break
    check(best is not None or mode == "first", f"{point} cut found")
    if mode == "first":
        check(False, f"{point} cut after one launch found")
    return best


def resume_args(c, *grant):
    return ["workflow", "resume", "--store", str(c.store), "--run-id", "1", *grant]


def status_args(c):
    return ["workflow", "status", "--store", str(c.store), "--run-id", "1"]


def case_new_identity():
    """New runs: distinct magic, immutable pin, journal-bound policy."""
    c = Case()
    f = c.write("plan.json", plan())
    revision, instance = vectors(f, "identity")
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(f)])
    rv = view_of(r)
    check(r.returncode == 0 and rv.get("planRevision") == revision and rv.get("planInstance") == instance,
          f"identity: run reports both vectors: {r.stderr!r}")
    h = host_dir(c)
    binding = (h / "binding").read_bytes()
    check(len(binding) == BINDING_LEN and binding[:MAGIC_LEN] == MAGIC_PLAN["ordinary"],
          f"identity: ordinary new binding magic: {binding[:MAGIC_LEN]!r}")
    check(binding[CHECKED_LEN:] == hashlib.sha256(binding[:CHECKED_LEN]).digest(), "identity: outer checksum holds")
    check((h / "instance").read_bytes() == bytes.fromhex(instance), "identity: stored pin is the canonical instance")
    check((h / "source").read_bytes() == f.read_bytes() and rv.get("definition") == revision,
          "identity: frozen source and definition are the revision")
    check(re.fullmatch(r"[0-9a-f]{64}", rv.get("policy", "")) and rv.get("policy") != rv.get("definition"),
          "identity: policy is a distinct digest")
    for name in ("source", "instance", "binding"):
        s = (h / name).lstat()
        check(stat.S_IMODE(s.st_mode) == 0o600 and s.st_nlink == 1, f"identity: {name} is private and single-link")
    check(stat.S_IMODE(h.lstat().st_mode) == 0o700, "identity: host directory is private")
    # The same bytes give the same pin in another run. Other bytes give another pin.
    r2 = run(["workflow", "run", "--store", str(c.store), "--run-id", "2", *c.grant(), str(f)])
    check(r2.returncode == 0 and (host_dir(c, 2) / "instance").read_bytes() == (h / "instance").read_bytes(),
          "identity: equal bytes pin the equal instance")
    g = c.write("other.json", plan("bsk-"))
    other_revision, other_instance = vectors(g, "identity other")
    check(other_revision != revision and other_instance != instance, "identity: edited source changes both vectors")

    # Model-mode runs get their own magic and the same pin.
    m = crashed("after_reserve", "last", post=MODEL_FLAGS)
    if m:
        mc, mf = m
        mb = (host_dir(mc) / "binding").read_bytes()
        check(mb[:MAGIC_LEN] == MAGIC_PLAN["model"], f"identity: model binding magic: {mb[:MAGIC_LEN]!r}")
        check((host_dir(mc) / "instance").read_bytes() == bytes.fromhex(vectors(mf, "identity model")[1]),
              "identity: model run pins the instance")


def case_cut_matrix():
    """Controlled corruption of a run cut after a committed reservation."""
    got = crashed("after_reserve", "last")
    if not got:
        return
    c, f = got
    revision, instance = vectors(f, "matrix")
    s = run(status_args(c))
    sv = view_of(s)
    check(s.returncode == 0 and sv.get("planRevision") == revision and sv.get("planInstance") == instance,
          f"matrix: status of the cut run needs no grant: {s.stderr!r}")
    pristine = full_inventory(c.store)
    check(run(status_args(c)).returncode == 0 and full_inventory(c.store) == pristine, "matrix: status mutates nothing")
    backup = c.dir / "backup"
    shutil.copytree(c.store, backup, symlinks=True)
    # A donor run of a same-length edit supplies valid foreign material.
    donor = Case()
    donor.script([{"prompt": "bsk-seed", "action": "reply", "text": "done"}])
    dfile = donor.write("plan.json", plan("bsk-"))
    dr = run(["workflow", "run", "--store", str(donor.store), "--run-id", "1", *donor.grant(), str(dfile)])
    check(dr.returncode == 0, f"matrix: donor run: {dr.stderr!r}")
    dh = host_dir(donor)
    h, j = host_dir(c), journal_dir(c)
    pin, src, bnd = h / "instance", h / "source", h / "binding"
    other_pin, other_src, other_bnd = (dh / "instance").read_bytes(), (dh / "source").read_bytes(), (dh / "binding").read_bytes()
    check(len(other_src) == len(src.read_bytes()) and len(other_pin) == 32, "matrix: donor is same length")

    def rewrite(p, fn):
        p.write_bytes(fn(p.read_bytes()))

    def pin_symlink():
        copy = h / "pin.copy"
        copy.write_bytes(pin.read_bytes())
        pin.unlink()
        pin.symlink_to(copy.name)

    def src_symlink():
        copy = h / "source.copy"
        copy.write_bytes(src.read_bytes())
        src.unlink()
        src.symlink_to(copy.name)

    def foreign_pair():
        src.write_bytes(other_src)
        pin.write_bytes(other_pin)

    cuts = [
        ("pin missing", lambda: pin.unlink()),
        ("pin zeroed, same length", lambda: pin.write_bytes(bytes(32))),
        ("pin one bit, same length", lambda: rewrite(pin, flip)),
        ("pin short", lambda: rewrite(pin, lambda d: d[:-1])),
        ("pin long", lambda: rewrite(pin, lambda d: d + bytes(1))),
        ("pin empty", lambda: pin.write_bytes(b"")),
        ("pin foreign valid instance", lambda: pin.write_bytes(other_pin)),
        ("pin group readable", lambda: pin.chmod(0o644)),
        ("pin second link", lambda: os.link(pin, h / "pin.link")),
        ("pin symlink", pin_symlink),
        ("source missing", lambda: src.unlink()),
        ("source same-length valid edit", lambda: rewrite(src, lambda d: d.replace(b"ask-", b"bsk-"))),
        ("source short", lambda: rewrite(src, lambda d: d[:-1])),
        ("source long", lambda: rewrite(src, lambda d: d + b" ")),
        ("source empty", lambda: src.write_bytes(b"")),
        ("source group readable", lambda: src.chmod(0o644)),
        ("source symlink", src_symlink),
        ("source and pin both foreign", foreign_pair),
        ("binding missing", lambda: bnd.unlink()),
        ("binding short", lambda: rewrite(bnd, lambda d: d[:-1])),
        ("binding long", lambda: rewrite(bnd, lambda d: d + bytes(1))),
        ("binding checksum bit", lambda: rewrite(bnd, lambda d: flip(d, BINDING_LEN - 1))),
        ("binding magic unknown, stale checksum", lambda: rewrite(bnd, lambda d: b"NOKOPLN9" + d[MAGIC_LEN:])),
        ("binding magic unknown, resealed", lambda: rewrite(bnd, lambda d: seal(b"NOKOPLN9" + d[MAGIC_LEN:]))),
        ("binding magic legacy, resealed", lambda: rewrite(bnd, lambda d: seal(MAGIC_LEGACY["ordinary"] + d[MAGIC_LEN:]))),
        ("binding magic other kind, resealed", lambda: rewrite(bnd, lambda d: seal(MAGIC_PLAN["model"] + d[MAGIC_LEN:]))),
        ("binding boot bit, resealed", lambda: rewrite(bnd, lambda d: seal(flip(d, BOOT_FIELD.start)))),
        ("binding fingerprint bit, resealed", lambda: rewrite(bnd, lambda d: seal(flip(d, FINGERPRINT_FIELD.start)))),
        ("binding from another run", lambda: bnd.write_bytes(other_bnd)),
        ("journal directory missing", lambda: j.rename(j.with_name(j.name + ".away"))),
    ]
    for name, mutate in cuts:
        mutate()
        mutated = full_inventory(c.store)
        check(mutated != pristine, f"matrix {name}: the cut changed the store")
        refused(run(status_args(c)), "status", f"matrix {name}", c)
        refused(run(resume_args(c, *c.grant())), "resume", f"matrix {name}", c)
        check(full_inventory(c.store) == mutated, f"matrix {name}: refusals mutate nothing")
        restore_store(c.store, backup)
        check(full_inventory(c.store) == pristine, f"matrix {name}: restoration is exact")
        check(run(status_args(c)).returncode == 0, f"matrix {name}: restored store reopens")
    check(c.launches() == [], "matrix: no launch across every cut")
    # With everything restored the original reservation dispatches exactly once.
    r = run(resume_args(c, *c.grant()))
    rv = view_of(r)
    check(r.returncode == 0 and rv.get("terminal", {}).get("cause") == "succeeded"
          and rv.get("planRevision") == revision and rv.get("planInstance") == instance,
          f"matrix: restored run completes with the original pair: {r.stdout[:120]!r} {r.stderr!r}")
    ls = c.launches()
    check(len(ls) == 1 and "ask-seed" in ls[0].get("stdin", ""), f"matrix: exactly one projected launch: {ls}")
    check(run(resume_args(c, *c.grant())).returncode == 0 and len(c.launches()) == 1, "matrix: no reissue after completion")


def case_file_drift_and_recovery():
    """FILE is not consulted after create. Reservations and results survive cuts."""
    for variant in ("edited", "absent"):
        got = crashed("after_reserve", "last")
        if not got:
            return
        c, f = got
        original = f.read_bytes()
        revision, instance = vectors(f, f"drift {variant}")
        if variant == "edited":
            f.write_text(json.dumps(plan("changed-", "sprout")))
            er, ei = vectors(f, "drift edited file")
            check(er != revision and ei != instance, "drift: edited file has other hashes")
        else:
            f.unlink()
        r = run(resume_args(c, *c.grant()))
        rv = view_of(r)
        ls = c.launches()
        check(r.returncode == 0 and rv.get("terminal", {}).get("cause") == "succeeded"
              and rv.get("planRevision") == revision and rv.get("planInstance") == instance,
              f"drift {variant}: resume uses the original pair: {r.stdout[:120]!r} {r.stderr!r}")
        check(len(ls) == 1 and "ask-seed" in ls[0].get("stdin", "") and "changed-" not in ls[0].get("stdin", "")
              and "sprout" not in ls[0].get("stdin", ""), f"drift {variant}: original projected bytes once: {ls}")
        f.write_bytes(original)
        check(vectors(f, f"drift {variant} restored") == (revision, instance), f"drift {variant}: restored file matches again")
        before = full_inventory(c.store)
        check(view_of(run(status_args(c))).get("planInstance") == instance and full_inventory(c.store) == before
              and len(c.launches()) == 1, f"drift {variant}: recheck after restore changes nothing")

    # Cut after create, before any reservation: one launch on resume.
    got = crashed("after_create", "last")
    if got:
        c, f = got
        r = run(resume_args(c, *c.grant()))
        check(r.returncode == 0 and len(c.launches()) == 1 and "ask-seed" in c.launches()[0].get("stdin", ""),
              f"after_create cut: one projected launch on resume: {r.stderr!r}")
    # Result staged but the completion not committed: the journal still holds the
    # dispatched entry, so the attempt is uncertain. It is never reissued and
    # never reported as success; the pin is still reported.
    got = crashed("after_result_sync", "first")
    if got:
        c, f = got
        revision, instance = vectors(f, "result recovery")
        r = run(resume_args(c, *c.grant()))
        rv = view_of(r)
        term = rv.get("terminal", {})
        check(r.returncode == 1 and term.get("cause") == "ambiguous" and len(term.get("uncertain", [])) == 1
              and rv.get("planInstance") == instance, f"result recovery: ambiguous with the pin: {diag(r, c)}")
        # The projected literal step legitimately holds a success receipt. Only
        # the uncertain agent attempt may never be reported as a success.
        uncertain = term.get("uncertain", [])
        uncertain_serials = {k[0] for k in uncertain}
        agent_success = [x for x in rv.get("receipts", [])
                         if x.get("disposition") == "success" and x.get("key", [None])[0] in uncertain_serials]
        literal_success = [x for x in rv.get("receipts", [])
                           if x.get("disposition") == "success" and x.get("key", [None])[0] not in uncertain_serials]
        check(len(c.launches()) == 1 and not agent_success and len(literal_success) == 1,
              f"result recovery: zero reissue, literal confirmed once, agent never success: {diag(r, c)} "
              f"receipts={rv.get('receipts')!r}")
        r = run(resume_args(c, *c.grant()))
        check(view_of(r).get("terminal", {}).get("cause") == "ambiguous" and len(c.launches()) == 1,
              f"result recovery: second resume stays ambiguous: {diag(r, c)}")
    # Dispatch committed, child never confirmed: ambiguous, never relaunched.
    got = crashed("after_dispatch", "last")
    if got:
        c, f = got
        r = run(resume_args(c, *c.grant()))
        check(view_of(r).get("terminal", {}).get("cause") == "ambiguous" and c.launches() == [],
              f"dispatch gap: ambiguous with zero launches: {r.stdout[:160]!r} {r.stderr!r}")


def case_authority():
    """Fresh authority for executing resume, none for status or safety recovery."""
    got = crashed("after_reserve", "last")
    if not got:
        return
    c, f = got
    check(run(status_args(c)).returncode == 0, "authority: status needs no grant")
    pristine = full_inventory(c.store)
    other_claude = c.dir / "claude-other"
    shutil.copy2(c.claude, other_claude)
    other_wd = c.dir / "wd-other"
    other_wd.mkdir()
    other_home = c.dir / "home-other"
    other_home.mkdir()
    for name, grant in (("none", []), ("other launcher", c.grant(claude=other_claude)),
                        ("other workdir", c.grant(wd=other_wd)), ("other home", c.grant(home=other_home))):
        r = run(resume_args(c, *grant))
        check((r.returncode, r.stdout, r.stderr) == (1, "", "noko: workflow resume: denied\n"),
              f"authority {name}: exact denial: {(r.returncode, r.stdout, r.stderr)}")
        check(c.launches() == [] and full_inventory(c.store) == pristine, f"authority {name}: no launch, no mutation")
    check(run(resume_args(c, *c.grant())).returncode == 0 and len(c.launches()) == 1, "authority: matching grant launches once")

    # Expired deadline: grant-free safety recovery ends the run, a wrong grant is still denied.
    got = crashed("after_reserve", "last", extra=["--deadline-ms", "1500"])
    if got:
        c, f = got
        time.sleep(2.0)
        pristine = full_inventory(c.store)
        r = run(resume_args(c, *c.grant(home=c.dir)))
        check((r.returncode, r.stdout, r.stderr) == (1, "", "noko: workflow resume: denied\n")
              and full_inventory(c.store) == pristine, f"expired: wrong grant denied without mutation: {r.stderr!r}")
        r = run(resume_args(c))
        rv = view_of(r)
        check(r.returncode == 124 and rv.get("terminal", {}).get("cause") == "timeout" and c.launches() == [],
              f"expired: grant-free recovery times out with zero launches: {r.returncode} {r.stdout[:120]!r} {r.stderr!r}")
        check(view_of(run(status_args(c))).get("planInstance") == rv.get("planInstance"), "expired: pin survives recovery")

    # Model mode: the whole sealed group is fresh authority.
    got = crashed("after_reserve", "last", post=MODEL_FLAGS)
    if got:
        c, f = got
        pristine = full_inventory(c.store)
        r = run(resume_args(c, *c.grant()))
        check((r.returncode, r.stderr) == (1, "noko: workflow resume: denied\n") and c.launches() == []
              and full_inventory(c.store) == pristine, "model: base grant without the alternate is denied")
        pin = host_dir(c) / "instance"
        pin.write_bytes(flip(pin.read_bytes()))
        refused(run(resume_args(c, *c.grant(), *MODEL_FLAGS)), "resume", "model pin cut", c)
        pin.write_bytes(flip(pin.read_bytes()))
        r = run(resume_args(c, *c.grant(), *MODEL_FLAGS))
        ls = c.launches()
        check(r.returncode == 0 and len(ls) == 1 and ls[0]["argv"][ls[0]["argv"].index("--model") + 1] == BASE_MODEL,
              f"model: restored run launches once with the sealed base: {r.stderr!r} {ls}")


def case_invalid_creates():
    """Denied or malformed input leaves the store and launcher untouched."""
    base = plan()
    missing_param = plan()
    missing_param["steps"][0]["input"]["value"]["param"] = "nope"
    bad_inherited = plan()
    bad_inherited["bases"][0]["steps"][0]["nodeId"] = "absent"
    reviewer = {"format": "noko-plan-1", "id": "r", "entryStepId": "s",
                "nodes": [{"id": "a", "kind": "reviewer"}], "steps": [{"id": "s", "nodeId": "a"}]}
    ceiling_free = dict(base)
    cases = [
        ("malformed inherited step", json.dumps(bad_inherited), []),
        ("missing parameter", json.dumps(missing_param), []),
        ("escaped duplicate key", '{"format":"noko-plan-1","id":"a","\\u0069d":"b"}', []),
        ("null format", json.dumps({"format": None, "id": "x"}), []),
        ("unknown format", json.dumps({"format": "noko-plan-9", "id": "x"}), []),
        ("preview only input", json.dumps({"format": "noko-preview-1", "id": "x", "steps": []}), []),
        ("reviewer node", json.dumps(reviewer), []),
        ("empty file", "", []),
        ("trailing bytes", json.dumps(ceiling_free) + "x", []),
    ]
    for name, text, extra in cases:
        c = Case()
        bf = c.write("bad.json", text)
        before = full_inventory(c.store)
        r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *extra, *c.grant(), str(bf)])
        check(r.returncode == 1 and r.stdout == "" and re.fullmatch(ERROR_LINE.format(verb="run"), r.stderr) is not None,
              f"invalid {name}: exact class: {r.returncode} {r.stderr!r}")
        check(full_inventory(c.store) == before and c.launches() == [], f"invalid {name}: no store write, no launch")
    # Overflowing numeric arguments are usage errors with no effects.
    for name, flag, value in (("steps", "--max-steps", "4294967296"), ("deadline", "--deadline-ms", "18446744073709551616")):
        c = Case()
        bf = c.write("plan.json", plan())
        before = full_inventory(c.store)
        r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", flag, value, *c.grant(), str(bf)])
        check(r.returncode == 2 and r.stdout == "" and r.stderr.startswith("noko: workflow run: usage"),
              f"overflow {name}: usage: {r.returncode} {r.stderr!r}")
        check(full_inventory(c.store) == before and c.launches() == [], f"overflow {name}: no effects")
    # Ordinary and agent mismatch paths keep their exact denial.
    c = Case()
    af = c.write("plan.json", plan())
    before = full_inventory(c.store)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", str(af)])
    check((r.returncode, r.stdout, r.stderr) == (1, "", "noko: workflow run: denied\n"),
          f"agent plan without consent: exact denial: {(r.returncode, r.stdout, r.stderr)}")
    check(full_inventory(c.store) == before and c.launches() == [], "agent plan without consent: no effects")
    literal = {"format": "noko-plan-1", "id": "lit", "entryStepId": "s",
               "nodes": [{"id": "n", "kind": "literal", "text": "seed"}], "steps": [{"id": "s", "nodeId": "n"}]}
    lf = c.write("literal.json", literal)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(lf)])
    check((r.returncode, r.stdout, r.stderr) == (1, "", "noko: workflow run: denied\n"),
          f"literal plan with a grant: exact denial: {(r.returncode, r.stdout, r.stderr)}")
    check(full_inventory(c.store) == before and c.launches() == [], "literal plan with a grant: no effects")
    # Advisory outcome is unsupported before any effect.
    adv = {"format": "noko-plan-1", "id": "adv", "entryStepId": "s", "nodes": [{"id": "a", "kind": "agent"}],
           "steps": [{"id": "s", "nodeId": "a", "failurePolicy": {"kind": "advisory", "text": "x"}}]}
    af2 = c.write("advisory.json", adv)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(af2)])
    check(r.returncode == 1 and r.stdout == "" and re.fullmatch(r"noko: workflow run: (unsupported|invalid_plan)\n", r.stderr) is not None
          and full_inventory(c.store) == before and c.launches() == [], f"advisory: refused before effects: {r.stderr!r}")


def fanout_plan():
    return {"format": "noko-plan-1", "id": "fan", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}]}


def case_shapes():
    """Wave items and a join survive a cut and resume once. The issue ceiling bounds the run."""
    rules = [{"prompt": "left", "action": "reply", "text": "done"}, {"prompt": "right", "action": "reply", "text": "done"}]
    c = Case()
    c.script(rules)
    f = c.write("fan.json", fanout_plan())
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(f)])
    check(r.returncode == 0 and len(c.launches()) == 2, f"fanout: both wave items launch once: {r.returncode} {len(c.launches())} {r.stderr!r}")
    check(run(resume_args(c, *c.grant())).returncode == 0 and len(c.launches()) == 2, "fanout: terminal resume reissues nothing")
    def only_reserved(c):
        """No wave item is dispatched yet: every active entry is a plain reservation."""
        act = view_of(run(status_args(c))).get("active", [])
        return len(act) > 0 and all(a.get("phase") == "reserved" for a in act)

    got = crashed("after_reserve", "last", build=fanout_plan, rules=rules, ready=only_reserved)
    if got:
        c, f = got
        r = run(resume_args(c, *c.grant()))
        check(r.returncode == 0 and len(c.launches()) == 2, f"fanout: cut run finishes with two launches: {diag(r, c)}")
        stdins = sorted("left" if "left" in l.get("stdin", "") else "right" if "right" in l.get("stdin", "") else "?"
                        for l in c.launches())
        check(stdins == ["left", "right"], f"fanout: each wave item issued exactly once: {stdins}")
        r2 = run(resume_args(c, *c.grant()))
        check(r2.returncode == 0 and len(c.launches()) == 2, f"fanout: second resume reissues nothing: {diag(r2, c)}")
    # The plan ceiling bounds the effective limit even for a larger request.
    capped = plan()
    capped["maxIssues"] = 1
    c = Case()
    f = c.write("capped.json", capped)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", "--max-steps", "50", *c.grant(), str(f)])
    check(view_of(r).get("terminal", {}).get("cause") == "step_limit" and c.launches() == [],
          f"ceiling: step_limit before the second unit: {r.stdout[:120]!r} {r.stderr!r}")
    before = full_inventory(c.store)
    r = run(resume_args(c, *c.grant()))
    check(view_of(r).get("terminal", {}).get("cause") == "step_limit" and full_inventory(c.store) == before
          and c.launches() == [], "ceiling: resume stays at the limit with no launch")


def profile_grant(c):
    """Launch grant with one profile whose launcher is the offline profile fake."""
    priv = c.dir / "priv"
    priv.mkdir(mode=0o700)
    root = priv / "claude"
    root.mkdir(mode=0o700)
    rec = c.dir / "record"
    rec.mkdir()
    # The fake takes its role from its base name, so it must be called `claude`.
    bindir = c.dir / "bin-claude"
    bindir.mkdir()
    exe = bindir / "claude"
    fake = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(rec))
    # A path with whitespace or a long shebang cannot sit in a `#!` line; a fixed
    # /bin/sh header re-executes the interpreter from a quoted path instead.
    interp = sys.executable
    if len(interp) < 100 and not any(ch.isspace() for ch in interp):
        header = f"#!{interp}\n"
    else:
        check(not any(ch in interp for ch in '"\\$`\n'), "profile fake: interpreter path quotable")
        header = f'#!/bin/sh\n"exec" "{interp}" "$0" "$@"\n'
    exe.write_text(header + fake)
    exe.chmod(0o755)
    return ["--authorize-launch", "--workdir", str(c.wd), "--default-profile", "claude",
            "--profile", "claude", str(exe), str(root)]


def case_legacy():
    """Stores written by the pre-change binary reopen under their original rules."""
    if LEGACY is None:
        check(False, "pre-change binary supplied for legacy stores")
        return
    wf = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
          "nodes": [{"id": "seed", "kind": "literal", "text": "ask-seed"}, {"id": "ag", "kind": "agent"}],
          "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
          "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]}
    for kind, post in (("ordinary", []), ("model", MODEL_FLAGS), ("profile", [])):
        c = Case()
        f = c.write("legacy.json", wf)
        grant = profile_grant(c) if kind == "profile" else c.grant()
        r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *grant, *post, str(f)], binary=LEGACY)
        check(r.returncode == 0, f"legacy {kind}: pre-change run: {r.stderr!r}")
        h = host_dir(c)
        check((h / "binding").read_bytes()[:MAGIC_LEN] == MAGIC_LEGACY[kind] and not (h / "instance").exists(),
              f"legacy {kind}: old magic and no pin")
        old_status = run(status_args(c), binary=LEGACY)
        new_status = run(status_args(c))
        # noko-full-access.md, rule 4: the one added field reports the old run as locked.
        legacy_access = ',"agentAccess":[{"node":"ag","agentSandbox":"no-tools","source":"legacy"}]}\n'
        expected = old_status.stdout.removesuffix("}\n") + legacy_access
        check(old_status.stdout.endswith("}\n") and new_status.returncode == 0 and new_status.stdout == expected
              and "planInstance" not in new_status.stdout,
              f"legacy {kind}: status adds only the locked access, no plan fields: {new_status.stderr!r}")
        pristine = full_inventory(c.store)
        launched = len(c.launches())
        r = run(resume_args(c, *grant, *post))
        check(r.returncode == 0 and "planInstance" not in r.stdout and len(c.launches()) == launched
              and full_inventory(c.store) == pristine, f"legacy {kind}: terminal resume changes nothing: {r.stderr!r}")
        # A stray pin is never read and a legacy binding is never rewritten.
        (h / "instance").write_bytes(bytes(32))
        stray = full_inventory(c.store)
        check(run(status_args(c)).stdout == expected and full_inventory(c.store) == stray, f"legacy {kind}: stray pin is ignored")
        (h / "instance").unlink()
        # Relabelling it as a new binding is refused and never retried as old.
        backup = c.dir / "legacy-backup"
        shutil.copytree(c.store, backup, symlinks=True)
        bnd = h / "binding"
        bnd.write_bytes(seal(MAGIC_PLAN[kind] + bnd.read_bytes()[MAGIC_LEN:]))
        prior = c.launches()
        refused(run(status_args(c)), "status", f"legacy {kind} relabelled", c, prior=prior)
        # The genuine pre-change binary never accepts the new marker either.
        check(run(status_args(c), binary=LEGACY).returncode != 0, f"legacy {kind}: pre-change binary refuses the new marker")
        restore_store(c.store, backup)
        check(full_inventory(c.store) == pristine and run(status_args(c)).stdout == expected,
              f"legacy {kind}: restoration reopens")


SESSION_ERROR = r"noko session: error: [a-z ]+\n"


def session_args(c, rid=1):
    """Every confirmed reader of one run: name -> argv."""
    s = ["session"]
    return {
        "status json": [*s, "status", str(rid), "--store", str(c.store), "--output", "json"],
        "status text": [*s, "status", str(rid), "--store", str(c.store)],
        "result": [*s, "result", str(rid), "--store", str(c.store)],
        "events": [*s, "events", str(rid), "--store", str(c.store)],
        "diff 1 2 json": [*s, "diff", "1", "2", "--store", str(c.store), "--output", "json"],
        "diff 2 1 text": [*s, "diff", "2", "1", "--store", str(c.store)],
    }


def case_session_reads():
    """Committed typed runs read back through every session reader, then pin refusal."""
    c = Case()
    f = c.write("plan.json", plan())
    revision, instance = vectors(f, "reads")
    for rid in (1, 2):
        r = run(["workflow", "run", "--store", str(c.store), "--run-id", str(rid), *c.grant(), str(f)])
        check(r.returncode == 0 and view_of(r).get("terminal", {}).get("cause") == "succeeded",
              f"reads: typed run {rid} confirmed: {diag(r, c)}")
    check(len(c.launches()) == 2, f"reads: one launch per run: {len(c.launches())}")
    pristine = full_inventory(c.store)

    baseline = {}
    for rid in (1, 2):
        args = session_args(c, rid)
        st = run(args["status json"])
        sv = view_of(st).get("session", {})
        check(st.returncode == 0 and st.stderr == "" and sv.get("sessionId") == str(rid)
              and sv.get("definition") == revision and re.fullmatch(r"[1-9][0-9]*", sv.get("revision", "")) is not None
              and sv.get("terminal") is not None and "succeeded" in st.stdout,
              f"reads {rid}: status id, revision and terminal: {st.stdout[:200]!r} {st.stderr!r}")
        res = run(args["result"])
        check(res.returncode == 0 and res.stderr == "" and res.stdout.rstrip("\n") == "done" and len(res.stdout) <= 5,
              f"reads {rid}: sink result is the scripted reply: {res.stdout!r} {res.stderr!r}")
        ev = run(args["events"])
        evv = view_of(ev)
        rows = evv.get("events", [])
        revs = [int(e["revision"]) for e in rows if str(e.get("revision", "")).isdigit()]
        check(ev.returncode == 0 and ev.stderr == "" and evv.get("sessionId") == str(rid) and len(rows) > 0
              and len(revs) == len(rows) and revs == sorted(set(revs)) and evv.get("headRevision") == sv.get("revision"),
              f"reads {rid}: events project the same head revision: {ev.stdout[:200]!r} {ev.stderr!r}")
        check(all(e.get("kind") for e in rows), f"reads {rid}: every event has a kind")
        baseline[rid] = (st.stdout, res.stdout, ev.stdout)
        txt = run(args["status text"])
        check(txt.returncode == 0 and f"sessionId: {rid}\n" in txt.stdout and f"definition: {revision}\n" in txt.stdout,
              f"reads {rid}: text status agrees: {txt.stdout[:120]!r}")
    check(baseline[1][1] == baseline[2][1], "reads: both runs produced the same result bytes")

    dj = run(session_args(c)["diff 1 2 json"])
    dt = run(session_args(c)["diff 2 1 text"])
    check(dj.returncode == 0 and dj.stderr == "" and dj.stdout != "" and view_of(dj) != {},
          f"reads: json diff of two confirmed runs: {dj.stdout[:200]!r} {dj.stderr!r}")
    check(dt.returncode == 0 and dt.stderr == "" and dt.stdout != "", f"reads: text diff: {dt.stdout[:200]!r} {dt.stderr!r}")
    check(run(session_args(c)["diff 1 2 json"]).stdout == dj.stdout, "reads: diff is repeatable")
    check(full_inventory(c.store) == pristine and len(c.launches()) == 2, "reads: readers mutate and launch nothing")
    r = run(resume_args(c, *c.grant()))
    check(r.returncode == 0 and len(c.launches()) == 2 and full_inventory(c.store) == pristine,
          f"reads: terminal resume keeps the launch count: {diag(r, c)}")

    # A pin that is missing, swapped for another plan's pin or altered refuses on every reader.
    donor = Case()
    donor.script([{"prompt": "bsk-seed", "action": "reply", "text": "done"}])
    dr = run(["workflow", "run", "--store", str(donor.store), "--run-id", "1", *donor.grant(),
              str(donor.write("plan.json", plan("bsk-")))])
    check(dr.returncode == 0, f"reads: donor run: {dr.stderr!r}")
    foreign = (host_dir(donor) / "instance").read_bytes()
    pin = host_dir(c, 1) / "instance"
    mutations = (("missing pin", lambda: pin.unlink()),
                 ("swapped pin", lambda: pin.write_bytes(foreign)),
                 ("altered pin", lambda: pin.write_bytes(flip(pin.read_bytes()))))
    backup = c.dir / "reads-backup"
    shutil.copytree(c.store, backup, symlinks=True)
    for name, mutate in mutations:
        mutate()
        mutated = full_inventory(c.store)
        check(mutated != pristine, f"reads {name}: the cut changed the store")
        for reader, argv in session_args(c, 1).items():
            r = run(argv)
            check(r.returncode != 0 and r.stdout == "" and re.fullmatch(SESSION_ERROR, r.stderr) is not None,
                  f"reads {name}: {reader} refused with empty stdout: {r.returncode} {r.stdout[:60]!r} {r.stderr!r}")
            check(full_inventory(c.store) == mutated and len(c.launches()) == 2,
                  f"reads {name}: {reader} leaves the evidence and launch count untouched")
        # The other run keeps its own pin and still reads exactly as before.
        check(run(session_args(c, 2)["status json"]).stdout == baseline[2][0], f"reads {name}: the other run still reads")
        restore_store(c.store, backup)
        check(full_inventory(c.store) == pristine, f"reads {name}: restoration is exact")
        check(run(session_args(c, 1)["status json"]).stdout == baseline[1][0]
              and run(session_args(c, 1)["result"]).stdout == baseline[1][1]
              and run(session_args(c, 1)["events"]).stdout == baseline[1][2], f"reads {name}: restored run reads as before")
    check(len(c.launches()) == 2, "reads: no launch across every pin cut")


def case_legacy_reads():
    """Old stores and a parked legacy question keep their session reads and their legacy binding."""
    if LEGACY is None:
        check(False, "pre-change binary supplied for legacy reads")
        return
    wf = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
          "nodes": [{"id": "seed", "kind": "literal", "text": "ask-seed"}, {"id": "ag", "kind": "agent"}],
          "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
          "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]}
    c = Case()
    f = c.write("legacy.json", wf)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(f)], binary=LEGACY)
    check(r.returncode == 0, f"legacy reads: pre-change run: {r.stderr!r}")
    pristine = full_inventory(c.store)
    args = session_args(c, 1)
    st = run(args["status json"])
    check(st.returncode == 0 and "planInstance" not in st.stdout and view_of(st).get("session", {}).get("sessionId") == "1"
          and "succeeded" in st.stdout, f"legacy reads: status of an old store: {st.stdout[:160]!r} {st.stderr!r}")
    old = run(args["status json"], binary=LEGACY)
    if old.returncode == 0:
        check(old.stdout == st.stdout, "legacy reads: status equals the pre-change reader")
    res = run(args["result"])
    check(res.returncode == 0 and res.stdout.rstrip("\n") == "done", f"legacy reads: result of an old store: {res.stdout!r} {res.stderr!r}")
    ev = run(args["events"])
    check(ev.returncode == 0 and len(view_of(ev).get("events", [])) > 0, f"legacy reads: events of an old store: {ev.stdout[:120]!r} {ev.stderr!r}")
    n = len(c.launches())
    r = run(resume_args(c, *c.grant()))
    check(r.returncode == 0 and len(c.launches()) == n and full_inventory(c.store) == pristine,
          f"legacy reads: terminal resume keeps the launch count: {r.stderr!r}")

    # A real legacy question session still parks on the shared compiler, with no pin.
    q = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
         "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
         "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
         "transitions": [{"fromStepId": "start", "target": {
             "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
             "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                            "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}}}]}
    c = Case()
    c.script([{"prompt": "left", "action": "reply", "text": "left-out"}, {"prompt": "right", "action": "reply", "text": "right-out"}])
    f = c.write("question.json", q)
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(f)])
    v = view_of(r)
    check(r.returncode == 0 and v.get("pending_question") is not None and "planInstance" not in r.stdout and len(c.launches()) == 1,
          f"question: parks without plan fields: {r.stdout[:160]!r} {r.stderr!r}")
    h = host_dir(c)
    check((h / "binding").read_bytes()[:MAGIC_LEN] == MAGIC_LEGACY["ordinary"] and not (h / "instance").exists(),
          "question: legacy binding and no pin")
    st = run(session_args(c, 1)["status json"])
    check(st.returncode == 0 and "planInstance" not in st.stdout, f"question: parked session status: {st.stdout[:120]!r} {st.stderr!r}")
    ev = run(session_args(c, 1)["events"])
    check(ev.returncode == 0 and len(view_of(ev).get("events", [])) > 0, f"question: parked session events: {ev.stderr!r}")
    before = full_inventory(c.store)
    r = run(resume_args(c, *c.grant()))
    check(r.returncode == 0 and view_of(r).get("pending_question") == v.get("pending_question") and len(c.launches()) == 1
          and full_inventory(c.store) == before, f"question: resume redisplays the same question: {r.stderr!r}")


def extra_cases():
    for case in (case_new_identity, case_cut_matrix, case_file_drift_and_recovery, case_authority,
                 case_invalid_creates, case_shapes, case_legacy, case_session_reads, case_legacy_reads):
        try:
            case()
        except Exception as exc:  # a crashed case is a failed gate, never a skip
            check(False, f"{case.__name__} raised {type(exc).__name__}: {exc}")


def main():
    c = Case()
    f = c.write("plan.json", plan())
    v = run(["workflow", "validate", "--check-agent", "--file", str(f)])
    check(v.returncode == 0, f"validate accepts inherited plan: {v.returncode} {v.stderr!r}")
    vd = json.loads(v.stdout) if v.returncode == 0 else {}
    check(vd.get("revision") == sha(f.read_bytes()), "validate revision is the source hash")

    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "1", *c.grant(), str(f)])
    check(r.returncode == 0 and r.stderr == "", f"durable run of noko-plan-1: {r.returncode} {r.stderr!r}")
    rv = json.loads(r.stdout) if r.returncode == 0 else {}
    check(rv.get("terminal", {}).get("cause") == "succeeded", f"terminal succeeded: {rv.get('terminal')}")
    check(rv.get("planRevision") == vd.get("revision") and rv.get("planInstance") == vd.get("instance"),
          "run plan digests equal validate digests")
    ls = c.launches()
    check(len(ls) == 1 and "ask-seed" in ls[0].get("stdin", ""), f"one launch with projected prompt: {ls}")
    s = run(["workflow", "status", "--store", str(c.store), "--run-id", "1"])
    check(s.returncode == 0 and json.loads(s.stdout).get("planInstance") == vd.get("instance"), "status carries instance")
    # Edit the file, then resume: stored material wins, no extra launch.
    f.write_text(json.dumps(plan("changed-")))
    e = run(["workflow", "validate", "--check-agent", "--file", str(f)])
    check(json.loads(e.stdout).get("revision") != vd.get("revision"), "edited file has another revision")
    rr = run(["workflow", "resume", "--store", str(c.store), "--run-id", "1"])
    check(rr.returncode == 0 and json.loads(rr.stdout).get("planInstance") == vd.get("instance"),
          f"resume keeps original instance: {rr.returncode} {rr.stderr!r}")
    check(len(c.launches()) == 1, "resume of terminal run launches nothing")
    # Replace the pin: reopen must refuse and launch nothing.
    pin = next(c.store.glob("h-*/instance"))
    good = pin.read_bytes()
    pin.chmod(0o600)
    pin.write_bytes(bytes(32))
    bad = run(["workflow", "status", "--store", str(c.store), "--run-id", "1"])
    check(bad.returncode != 0 and bad.stdout == "", f"substituted pin refused: {bad.returncode} {bad.stderr!r}")
    pin.write_bytes(good)
    ok = run(["workflow", "status", "--store", str(c.store), "--run-id", "1"])
    check(ok.returncode == 0, "restored pin reopens")
    check(len(c.launches()) == 1, "pin cuts caused no launch")

    # Invalid plans: zero store entries, zero launches.
    for name, text in [
        ("malformed.json", "{"),
        ("noformat.json", json.dumps({"id": "x"})),
        ("cycle.json", json.dumps({"format": "noko-plan-1", "id": "r", "extends": "a",
                                    "bases": [{"id": "a", "extends": "a"}]})),
    ]:
        ci = Case()
        bf = ci.write(name, text)
        before = inventory(ci.store)
        rb = run(["workflow", "run", "--store", str(ci.store), "--run-id", "1", *ci.grant(), str(bf)])
        check(rb.returncode != 0 and rb.stdout == "", f"{name} rejected: {rb.returncode} {rb.stderr!r}")
        check(inventory(ci.store) == before, f"{name} left the store untouched")
        check(ci.launches() == [], f"{name} launched nothing")

    # Advisory recovery is unsupported before any effect.
    ca = Case()
    advf = ca.write("advisory.json", {
        "format": "noko-plan-1", "id": "adv", "entryStepId": "s",
        "nodes": [{"id": "a", "kind": "agent"}],
        "steps": [{"id": "s", "nodeId": "a", "failurePolicy": {"kind": "advisory", "text": "x"}}]})
    before = inventory(ca.store)
    ra = run(["workflow", "run", "--store", str(ca.store), "--run-id", "1", *ca.grant(), str(advf)])
    check(ra.returncode != 0 and inventory(ca.store) == before and ca.launches() == [],
          f"advisory refused with zero effects: {ra.returncode} {ra.stderr!r}")

    extra_cases()
    print(f"checked={checked} failures={len(failures)}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
