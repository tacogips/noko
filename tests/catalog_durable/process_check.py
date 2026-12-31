#!/usr/bin/env python3
"""Process-level acceptance of the durable catalog start (R2-F1, design lines 38-45).

Usage: python3 -B tests/catalog_durable/process_check.py DEBUG SPEED DRIVER

DEBUG and SPEED are the real Darwin CLI (debug and -o:speed) built without
NOKO_CATALOG_PROBE. DRIVER is the same CLI built separately with
-define:RUNHOST_DRIVER=true. Every path is absolute and the three differ.

Every scenario runs once per real binary in a fresh private root below the
checkout-hashed build root (scripts/odin_paths.py): a real Hako SQLite catalog,
a separate runstore, the scripted Claude fixture bound as the real launcher and
an isolated HOME. No network, provider, user folder or live data is touched.
Only the owned run directory is removed on exit.

Oracles are independent of production code: SHA-256 of the exact source, the
noko-instance-1 stream, the snapshot byte layout, the catalog policy preimage,
the fixture launch log, full runstore inventories and read-only SQLite row
dumps of the catalog.

Why DRIVER exists here. The barrier after durable step 1 and before step 2
dispatch with zero agent starts cannot be observed in a release process without
a race: the first agent launch is the next effect. The existing test-only hook
RH_CRASH_POINT=after_receipt_commit:1 is therefore used on DRIVER only, to
create the cut store. DEBUG and SPEED then perform every resume, refusal and
reader step, so both real binaries are covered end to end. No hook exists in the
release binaries and no race is used as proof; the one blocked-step case uses
the fixture's file-gated agent, which is deterministic.

Remaining gaps, labelled and printed at the end:
  GAP-HOOK   cuts before rename, during unknown acknowledgement, after commit
             before release, before receipt, close and finish failure
             injection, a race during publication and a tamper between
             hydration and launch need hooks the driver does not have yet.
  GAP-COUNT  zero catalog opens and snapshot reads on resume is proven by
             resuming with the catalog directories renamed away and no catalog
             environment (any open would fail the run), not by an open counter.
  GAP-RIGHTS wrong rights and a Read-only caller are not reachable from the
             CLI, which always maps to the local export rights.
  GAP-LEGACY genuine old ordinary, model, profile, file and question stores
             need a pre-change binary that is not an input here.
  GAP-NATIVE tracking allocator, bad-memory, mutation after copy, descriptor
             and slot release counts and dependency probes are native tests.
  GAP-ROUTE  narrowed. The grant fingerprint is now recomputed here from the
             launcher config alone (executable, workdir, home and model of
             the grant, the sealed model manifest, the profile executable
             digest and private root) and the stored fingerprint and policy
             are compared with those values for the ordinary, model, profile
             and no-grant routes (scenario_fingerprint). Still taken from the
             stored header, because they are clock and host dependent: boot
             UUID, limit and the start, deadline and stall times of the base
             policy. A resealed fingerprint-and-policy swap is shown refused
             on resume, but the journal's own bound policy may be what refuses
             it, so that refusal is not attributed to the fingerprint alone.
             The profile route covers one fixed Claude profile only.
"""
import fcntl
import hashlib
import json
import os
import re
import select
import shutil
import signal
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

sys.dont_write_bytecode = True
USAGE = "usage: process_check.py DEBUG SPEED DRIVER (three distinct absolute paths)"
ROOT = Path(__file__).resolve().parents[2]
TIMEOUT = 90
GATE_WAIT = 30.0

# ---------------------------------------------------------------------------
# Fixed vocabulary. Each name is used wherever its value appears.
# ---------------------------------------------------------------------------
ID = "durable1"
OTHER_ID = "durable2"
TOPIC = "tópic=ünï=1日本語"
OVERRIDE_LEAD = "ü=2:"
DEFAULT_LEAD = "v1:"
V2_LEAD = "v2:"
V2_LITERAL = "v2-literal"
DEP = "audit"
SURPLUS_DEP = "obsolete"
REASON = "durable"
CRASH_POINT = "after_receipt_commit:1"
CRASH_EXIT = 42
RUN = 1
MAGIC_ORDINARY, MAGIC_MODEL, MAGIC_PROFILE = b"NOKOCAT1", b"NOKOCAT2", b"NOKOCAT3"
MAGIC_NATIVE = b"NOKONAT1"
MAGIC_PLAN, MAGIC_LEGACY, MAGIC_UNKNOWN = b"NOKOPLN1", b"NOKOHST1", b"NOKOCAT9"
POLICY_TAG = b"noko-catalog-durable-1"
POLICY_PREFIX = b"noko-local-v1/runhost-2/node-access/stated-or-default"
# Binding layout (pure.odin): magic, 144-byte header, boot, fingerprint, checksum.
BINDING_LEN, CHECKED_LEN = 232, 200
HDR = slice(8, 152)
RUN_ID_AT, DEF_AT, POL_AT = slice(20, 28), slice(28, 60), slice(60, 92)
LIMIT_AT, TIMES_AT, HDR_SUM_AT = slice(92, 96), slice(96, 120), slice(120, 152)
BOOT_AT, FP_AT = slice(152, 168), slice(168, 200)
HDR_BODY = slice(8, 120)
ERR_RE = r"noko: workflow {verb}: [a-z_0-9]+\n"
OVERLAP_LINE = "noko: store root overlaps the catalog or is unavailable\n"
NO_ROOT_LINE = "noko: catalog root unavailable\n"
VIEW_KEYS = {"id", "definition", "policy", "revision", "digest", "planRevision", "planInstance", "snapshot",
             "used", "highest_attempt", "active", "receipts", "terminal"}
SESSION_ERR = r"noko session: error: [a-z ]+\n"

failures, checked = [], 0


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def sha(b):
    return hashlib.sha256(b).digest()


# ---------------------------------------------------------------------------
# Independent vectors.
# ---------------------------------------------------------------------------
def dumps(doc):
    return json.dumps(doc, separators=(",", ":"), ensure_ascii=False).encode()


def edge(origin, target, **cond):
    return {"fromStepId": origin, "target": {"kind": "local", "toStepId": target, **cond}}


def params_decl(lead):
    return [{"name": "topic", "type": "text"}, {"name": "lead", "type": "text", "default": lead}]


def plan_v1(ident=ID, lead=DEFAULT_LEAD):
    """A literal that produces the seed, then a scripted Assistant that projects a v1 prefix."""
    return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "seed", "parameters": params_decl(lead),
                  "nodes": [{"id": "seed", "kind": "literal", "text": {"param": "topic"}},
                            {"id": "a", "kind": "agent", "requires": [DEP]}],
                  "steps": [{"id": "seed", "nodeId": "seed"},
                            {"id": "work", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": "lead"}}}],
                  "transitions": [edge("seed", "work")]})


def plan_v2(ident=ID):
    """Different literal, different edges and an extra agent on an untaken branch."""
    return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "seed", "parameters": params_decl(DEFAULT_LEAD),
                  "nodes": [{"id": "seed", "kind": "literal", "text": V2_LITERAL}, {"id": "a", "kind": "agent", "requires": [DEP]},
                            {"id": "b", "kind": "agent"}],
                  "steps": [{"id": "seed", "nodeId": "seed"},
                            {"id": "work", "nodeId": "a", "input": {"kind": "prefix", "value": V2_LEAD}},
                            {"id": "extra", "nodeId": "b"}],
                  "transitions": [edge("seed", "work", equals=V2_LITERAL), edge("seed", "extra", otherwise=True)]})


def plan_reviewer(ident):
    """Takes the pass branch. The untaken branch is a Reviewer node, which a run never admits."""
    return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": "a"}, {"id": "t", "kind": "pass"},
                            {"id": "off", "kind": "agent", "role": "reviewer"}],
                  "steps": [{"id": "s", "nodeId": "n"}, {"id": "t", "nodeId": "t"}, {"id": "u", "nodeId": "off"}],
                  "transitions": [edge("s", "t", equals="a"), edge("s", "u", otherwise=True)]})


def plan_literal_only(ident):
    return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": "seed"}], "steps": [{"id": "s", "nodeId": "n"}]})


def revision_of(source):
    return sha(source)


def instance_of(source, pairs):
    """noko-instance-1: tag, revision, u32 count, then length-prefixed names and values in declaration order."""
    h = hashlib.sha256()
    h.update(b"noko-instance-1")
    h.update(revision_of(source))
    h.update(struct.pack(">I", len(pairs)))
    for pair in pairs:
        for part in pair:
            raw = part.encode()
            h.update(struct.pack(">I", len(raw)))
            h.update(raw)
    return h.digest()


def pairs_of(topic=TOPIC, lead=DEFAULT_LEAD):
    return [("topic", topic), ("lead", lead)]


def snapshot_bytes(token):
    authority, ident, seq = token.split("/")
    raw = ident.encode()
    return bytes.fromhex(authority) + bytes([len(raw)]) + raw + struct.pack(">q", int(seq))


def base_policy(binding, fingerprint=None):
    """Fixed prefix, grant fingerprint, boot, limit and times. `fingerprint` replaces the stored one."""
    limit, = struct.unpack("<I", binding[LIMIT_AT])
    start, deadline, stall = struct.unpack("<QQQ", binding[TIMES_AT])
    return sha(POLICY_PREFIX + (binding[FP_AT] if fingerprint is None else fingerprint) + binding[BOOT_AT]
               + struct.pack("<I", limit) + struct.pack("<QQQ", start, deadline, stall))


def catalog_policy(binding, magic, token, source, pairs, fingerprint=None):
    return sha(POLICY_TAG + magic + snapshot_bytes(token) + revision_of(source) + instance_of(source, pairs)
               + base_policy(binding, fingerprint))


# ---------------------------------------------------------------------------
# Grant fingerprint oracle (pure.odin grant_fingerprint, model.odin manifest,
# profile.odin profile fingerprint and manifest). Derived only from the launcher
# config below, never from a stored binding.
# ---------------------------------------------------------------------------
GRANT_PRESENT, GRANT_ABSENT = b"\x01", b"\x00"
GRANT_FIELDS = ("executable", "workdir", "home", "model")
BASE_MODEL, ALT_MODEL = "opus-5.5", "opus-5.5-medium"
MODEL_MANIFEST_MAGIC, MODEL_MANIFEST_DOMAIN, MODEL_ROUTE_CLAUDE = b"NOKOMDL1", b"noko-model-manifest-v1", 1
PROFILE_MANIFEST_MAGIC, PROFILE_MANIFEST_DOMAIN = b"NOKOPRF2", b"noko-profile-manifest-v1"
PROFILE_FP_DOMAIN = b"noko-launch-profile-v1"
PROFILE_LAUNCH_POLICY = b"deny-all/no-tools/fresh-turn/private-child/empty-env"
# Closed table row of the fixed Claude profile (modelswitch profile_spec): tag, adapter, effort, name.
# The model is the one this harness names with --grant-model.
PROFILE_CLAUDE_ID, PROFILE_CLAUDE_ADAPTER, PROFILE_CLAUDE_EFFORT = 1, 1, 1
PROFILE_CLAUDE_NAME, PROFILE_CLAUDE_MODEL = "claude", "fake-profile-model"


def le32(n):
    return struct.pack("<I", n)


def framed(raw):
    """u32 little-endian length, then the exact bytes."""
    return le32(len(raw)) + raw


def grant_fingerprint_of(grant):
    """None is the absent grant. Otherwise a dict with the four GRANT_FIELDS ('' for no model)."""
    if grant is None:
        return sha(GRANT_ABSENT)
    return sha(GRANT_PRESENT + b"".join(framed(str(grant[f]).encode()) for f in GRANT_FIELDS))


def model_commitment_of(grant, alt_model):
    """Sealed model manifest: both names and both full grant fingerprints, digest, then the domain commitment."""
    base = {**grant}
    alt = {**grant, "model": alt_model}
    body = (MODEL_MANIFEST_MAGIC + bytes([MODEL_ROUTE_CLAUDE]) + framed(base["model"].encode()) + framed(alt_model.encode())
            + grant_fingerprint_of(base) + grant_fingerprint_of(alt))
    encoded = body + sha(body)
    return sha(MODEL_MANIFEST_DOMAIN + framed(encoded))


def profile_fingerprint_of(executable, exe_bytes, workdir, private_root):
    return sha(PROFILE_FP_DOMAIN + framed(bytes([PROFILE_CLAUDE_ADAPTER, PROFILE_CLAUDE_EFFORT]))
               + framed(PROFILE_CLAUDE_MODEL.encode()) + framed(PROFILE_CLAUDE_NAME.encode()) + framed(PROFILE_LAUNCH_POLICY)
               + framed(str(executable).encode()) + framed(sha(exe_bytes)) + framed(str(workdir).encode())
               + framed(str(private_root).encode()))


def profile_commitment_of(executable, exe_bytes, workdir, private_root):
    """One-entry profile manifest (default is that entry), digest, then the domain commitment."""
    body = (PROFILE_MANIFEST_MAGIC + bytes([1, PROFILE_CLAUDE_ID, PROFILE_CLAUDE_ID, PROFILE_CLAUDE_ADAPTER, PROFILE_CLAUDE_EFFORT])
            + framed(PROFILE_CLAUDE_MODEL.encode()) + profile_fingerprint_of(executable, exe_bytes, workdir, private_root))
    encoded = body + sha(body)
    return sha(PROFILE_MANIFEST_DOMAIN + framed(encoded))


def reseal(binding, header=False):
    b = bytearray(binding)
    if header:
        b[HDR_SUM_AT] = sha(bytes(b[HDR_BODY]))
    b[CHECKED_LEN:BINDING_LEN] = sha(bytes(b[:CHECKED_LEN]))
    return bytes(b)


def flip(data, at=0):
    b = bytearray(data)
    b[at] ^= 1
    return bytes(b)


def token_parts(token):
    authority, ident, seq = token.split("/")
    return authority, ident, int(seq)


def make_token(authority, ident, seq):
    return f"{authority}/{ident}/{seq}"


# ---------------------------------------------------------------------------
# Scratch root and one private job per scenario.
# ---------------------------------------------------------------------------
def scratch_root():
    done = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], cwd=ROOT,
                          capture_output=True, timeout=30, check=True)
    base = Path(done.stdout.decode().strip())
    run = Path(tempfile.mkdtemp(prefix="run.", dir=base)).resolve()
    run.chmod(0o700)
    return run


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


def restore_tree(store, backup):
    """Put the backed-up bytes back. A regular file that still exists is rewritten in
    place, because the authority record binds the database to its device and inode and
    a recreated file would be refused as a swapped database."""
    wanted = {c.name for c in backup.iterdir()}
    for child in list(store.iterdir()):
        if child.name in wanted and child.is_file() and not child.is_symlink() \
                and (backup / child.name).is_file() and not (backup / child.name).is_symlink():
            continue
        if child.is_symlink() or child.is_file():
            child.unlink()
        else:
            shutil.rmtree(child)
    for child in backup.iterdir():
        target = store / child.name
        if child.is_dir() and not child.is_symlink():
            shutil.copytree(child, target, symlinks=True)
        elif target.exists() and not target.is_symlink() and not child.is_symlink():
            with open(target, "r+b") as f:
                f.truncate(0)
                f.write(child.read_bytes())
                f.flush()
                os.fsync(f.fileno())
            os.chmod(target, stat.S_IMODE(child.stat().st_mode))
            st = child.stat()
            os.utime(target, ns=(st.st_atime_ns, st.st_mtime_ns))
        else:
            shutil.copy2(child, target, follow_symlinks=False)


def view_of(r):
    try:
        v = json.loads(r.stdout)
        return v if isinstance(v, dict) else {}
    except ValueError:
        return {}


class Job:
    """One fresh isolated root: catalog, runstore, launcher, agent home and fixture descriptors."""

    count = 0

    def __init__(self, run, label, binary, driver, name):
        Job.count += 1
        self.label, self.binary, self.driver, self.name = label, binary, driver, name
        self.dir = Path(tempfile.mkdtemp(prefix=f"{label}-{name}.", dir=run)).resolve()
        self.dir.chmod(0o700)
        for sub in ("config", "store", "project", "cwd", "home", "agent", "wd", "runs", "tmp"):
            (self.dir / sub).mkdir(mode=0o700)
        self.config, self.store, self.project = self.dir / "config", self.dir / "store", self.dir / "project"
        self.runs, self.agent, self.wd = self.dir / "runs", self.dir / "agent", self.dir / "wd"
        self.fds = [os.open(self.dir / n, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW) for n in ("config", "store", "project")]
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.dir / "home"), "TMPDIR": str(self.dir / "tmp"),
                    "TMP": str(self.dir / "tmp"), "TEMP": str(self.dir / "tmp"),
                    "NOKO_CATALOG_CONFIG_FD": str(self.fds[0]), "NOKO_CATALOG_STORE_FD": str(self.fds[1]),
                    "NOKO_CATALOG_PROJECT_FD": str(self.fds[2])}
        self.bare_env = {k: v for k, v in self.env.items() if not k.startswith("NOKO_CATALOG_")}
        self.claude = self.dir / "claude"
        interp = sys.executable
        if len(interp) < 100 and not any(ch.isspace() for ch in interp):
            header = f"#!{interp}\n"
        else:
            header = f'#!/bin/sh\n"exec" "{interp}" "$0" "$@"\n'
        self.claude.write_text(header + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        self.counter = 0
        self.script([])

    def close(self):
        for fd in self.fds:
            try:
                os.close(fd)
            except OSError:
                pass

    # ---- fixture ----------------------------------------------------------
    def script(self, rules):
        (self.agent / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self, claude=None, wd=None, home=None):
        return ["--authorize-launch", "--claude", str(claude or self.claude),
                "--workdir", str(wd or self.wd), "--home", str(home or self.agent)]

    def launches(self):
        log = self.agent / "launches.log"
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()] if log.exists() else []

    def prompts(self):
        return [l.get("prompt") for l in self.launches()]

    def key(self):
        self.counter += 1
        return f"{self.counter:032x}"

    def write(self, name, data):
        p = self.project / name
        p.write_bytes(data)
        p.chmod(0o600)
        return name

    def host(self, rid=RUN):
        return self.runs / ("h-%016x" % rid)

    def journal(self, rid=RUN):
        return self.runs / ("%016x" % rid)

    # ---- process ----------------------------------------------------------
    def noko(self, args, binary=None, catalog=True, crash=None):
        env = dict(self.env if catalog else self.bare_env)
        if crash:
            env["RH_CRASH_POINT"] = crash
        return subprocess.run([binary or self.binary, *args], env=env, cwd=self.dir / "cwd", capture_output=True, text=True,
                              encoding="utf-8", timeout=TIMEOUT, pass_fds=tuple(self.fds) if catalog else ())

    def cat(self, *args):
        return self.noko(["workflow", "catalog", *args])

    def cat_ok(self, *args):
        r = self.cat(*args)
        check(r.returncode == 0, f"{self.label}/{self.name}: catalog {args[0]} succeeds: rc={r.returncode} {r.stderr[:80]!r}")
        return r

    def cat_json(self, *args):
        return view_of(self.cat_ok(*args))

    def db(self):
        path = self.store / "catalog.sqlite"
        with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as db:
            names = [n for (n,) in db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
            return [(n, sorted(db.execute('SELECT * FROM "' + n.replace('"', '""') + '"').fetchall(), key=repr)) for n in names]

    def register(self, ident, source, params=None, deps=(DEP,), request=None):
        path = self.write(ident + ".json", source)
        r = self.cat_ok("import", ident, path, *input_flags(pairs_of() if params is None else params, deps),
                        "--request", request or self.key(), "--reason", REASON)
        snaps = view_of(r).get("snapshots", [])
        check(len(snaps) == 1 and re.fullmatch(r"[0-9a-f]{32}/[A-Za-z0-9._-]+/[1-9][0-9]*", snaps[0] if snaps else "") is not None,
              f"{self.label}/{self.name}: import receipt carries one canonical snapshot token: {snaps!r}")
        return snaps[0] if snaps else ""

    def update(self, ident, source, expected, params=None, deps=(DEP,)):
        path = self.write(ident + "-u.json", source)
        r = self.cat_ok("update", ident, path, "--expected", expected, *input_flags(pairs_of() if params is None else params, deps),
                        "--request", self.key(), "--reason", REASON)
        snaps = view_of(r).get("snapshots", [])
        return snaps[0] if snaps else ""

    def delete(self, ident, expected):
        self.cat_ok("delete", ident, "--expected", expected, "--request", self.key(), "--reason", REASON)

    def effects(self):
        return (full_inventory(self.runs), len(self.launches()), self.db())

    def unchanged(self, before, what):
        after = self.effects()
        check(after[0] == before[0], f"{what}: no runstore write")
        check(after[1] == before[1], f"{what}: no agent start")
        check(after[2] == before[2], f"{what}: catalog rows unchanged")

    def catalog_free(self, what):
        """Both catalog resources are released: a writer opens at once."""
        r = self.cat("list")
        check(r.returncode == 0, f"{what}: catalog reopens after the command: rc={r.returncode} {r.stderr[:80]!r}")

    # ---- durable commands -------------------------------------------------
    def start_args(self, token, params, deps, rid=RUN, grant=None, extra=()):
        return ["workflow", "run", "--store", str(self.runs), "--run-id", str(rid), "--catalog-snapshot", token,
                *extra, *input_flags(params, deps), *(self.grant() if grant is None else grant)]

    def resume_args(self, params, deps, rid=RUN, grant=None):
        return ["workflow", "resume", "--store", str(self.runs), "--run-id", str(rid),
                *input_flags(params, deps), *(self.grant() if grant is None else grant)]

    def status_args(self, rid=RUN):
        return ["workflow", "status", "--store", str(self.runs), "--run-id", str(rid)]

    def hide_catalog(self):
        """Rename both catalog directories away. Any open of the catalog fails afterwards."""
        for n in ("config", "store"):
            (self.dir / n).rename(self.dir / (n + ".away"))

    def readers(self, rid=RUN):
        s = ["session"]
        r, o = str(self.runs), ["--output", "json"]
        return {"session status json": [*s, "status", str(rid), "--store", r, *o],
                "session status text": [*s, "status", str(rid), "--store", r],
                "session result": [*s, "result", str(rid), "--store", r],
                "session events": [*s, "events", str(rid), "--store", r],
                "session diff": [*s, "diff", str(rid), str(rid), "--store", r, *o],
                "workflow status": self.status_args(rid)}


def input_flags(params, deps):
    out = []
    for k, v in params:
        out += ["--param", f"{k}={v}"]
    for d in deps:
        out += ["--allow-dependency", d]
    return out


# ---------------------------------------------------------------------------
# Expectation helpers.
# ---------------------------------------------------------------------------
def refused(job, r, verb, what, before, rcs=(1, 2), codes=None, stdout_ok=("",)):
    """Nonzero exit, one redacted error line, no protected output and no effect of any kind."""
    check(r.returncode in rcs, f"{what}: exit class {rcs}: rc={r.returncode} stderr={r.stderr[:80]!r}")
    m = re.fullmatch(ERR_RE.format(verb=verb), r.stderr)
    check(m is not None, f"{what}: one error line: {r.stderr[:100]!r}")
    if codes and m:
        check(r.stderr.rsplit(": ", 1)[1].strip() in codes, f"{what}: error class in {codes}: {r.stderr!r}")
    check(r.stdout in stdout_ok or view_of(r).get("verification") == "structural", f"{what}: no protected output: {r.stdout[:60]!r}")
    for secret in (TOPIC, OVERRIDE_LEAD):
        check(secret not in r.stdout + r.stderr, f"{what}: values stay out of output")
    job.unchanged(before, what)


def usage_refused(job, args, what, binary=None, rc=2):
    before = job.effects()
    r = job.noko(args, binary=binary)
    check(r.returncode == rc and r.stdout == "", f"{what}: usage exit {rc} with no stdout: rc={r.returncode} {r.stdout[:40]!r}")
    check(r.stderr == "" or re.fullmatch(r"noko: workflow [a-z]+: usage\n", r.stderr) is not None, f"{what}: no echo of input: {r.stderr[:80]!r}")
    check(TOPIC not in r.stderr, f"{what}: values stay out of the error")
    job.unchanged(before, what)


def verify_private(job, rid, token, source, pairs, magic=MAGIC_ORDINARY, what="", expected_fp=None):
    """Compare the private host files with independent source, instance, snapshot and policy vectors.
    With `expected_fp` (derived from launcher config) the stored fingerprint and the policy are checked against it."""
    h = job.host(rid)
    w = f"{job.label}/{job.name} {what}".strip()
    check(stat.S_IMODE(h.lstat().st_mode) == 0o700, f"{w}: host directory is private")
    files = {n: (h / n).read_bytes() for n in ("source", "instance", "snapshot", "binding") if (h / n).exists()}
    check(set(files) == {"source", "instance", "snapshot", "binding"}, f"{w}: host files are exactly source, instance, snapshot, binding: {sorted(files)}")
    if set(files) != {"source", "instance", "snapshot", "binding"}:
        return None
    for n in files:
        s = (h / n).lstat()
        check(stat.S_IMODE(s.st_mode) == 0o600 and s.st_nlink == 1, f"{w}: {n} is private and single-link")
    binding = files["binding"]
    check(files["source"] == source, f"{w}: stored source is the exact catalog bytes")
    check(files["instance"] == instance_of(source, pairs), f"{w}: stored instance is the independent instance vector")
    check(files["snapshot"] == snapshot_bytes(token), f"{w}: stored snapshot is authority, length, ID and big-endian sequence")
    check(len(binding) == BINDING_LEN and binding[:8] == magic, f"{w}: binding is {magic!r} of the fixed size: {binding[:8]!r} {len(binding)}")
    if len(binding) != BINDING_LEN:
        return None
    check(binding[CHECKED_LEN:] == sha(binding[:CHECKED_LEN]), f"{w}: outer checksum holds")
    check(binding[HDR_SUM_AT] == sha(binding[HDR_BODY]), f"{w}: header checksum holds")
    check(binding[DEF_AT] == revision_of(source), f"{w}: definition is the SHA-256 of the source")
    check(struct.unpack("<Q", binding[RUN_ID_AT])[0] == rid, f"{w}: header run ID")
    check(binding[POL_AT] == catalog_policy(binding, magic, token, source, pairs), f"{w}: policy is the independent catalog policy digest")
    check(binding[POL_AT] != binding[DEF_AT], f"{w}: policy differs from definition")
    if expected_fp is not None:
        check(binding[FP_AT] == expected_fp, f"{w}: stored grant fingerprint equals the one derived from the launcher config")
        check(binding[POL_AT] == catalog_policy(binding, magic, token, source, pairs, expected_fp),
              f"{w}: policy equals the catalog policy over the config-derived fingerprint")
    return binding


def verify_view(job, r, rid, token, source, pairs, binding, what, launches):
    """Exact terminal JSON of a completed catalog run."""
    w = f"{job.label}/{job.name} {what}"
    v = view_of(r)
    check(r.returncode == 0 and r.stderr == "", f"{w}: exit 0 and empty stderr: rc={r.returncode} {r.stderr[:120]!r}")
    # A newly created run reports the level of every agent node; these sources
    # state none, so each is the default.
    access = [{"node": n["id"], "agentSandbox": "danger-full-access", "source": "default"}
              for n in json.loads(source)["nodes"] if n["kind"] == "agent"]
    keys = VIEW_KEYS | ({"agentAccess"} if access else set())
    check(set(v) == keys, f"{w}: exact report keys: {sorted(set(v) ^ keys)}")
    check(v.get("agentAccess", []) == access, f"{w}: effective agent access: {v.get('agentAccess')}")
    check(v.get("id") == str(rid) and v.get("planRevision") == revision_of(source).hex()
          and v.get("planInstance") == instance_of(source, pairs).hex() and v.get("snapshot") == token,
          f"{w}: reports id, planRevision, planInstance and the exact snapshot token")
    if binding:
        check(v.get("definition") == revision_of(source).hex() and v.get("policy") == binding[POL_AT].hex(),
              f"{w}: reported definition and policy equal the journal-bound vectors")
    check(re.fullmatch(r"[0-9a-f]{64}", v.get("digest", "")) is not None and re.fullmatch(r"[1-9][0-9]*", v.get("revision", "")) is not None
          and v.get("digest") != v.get("planRevision"), f"{w}: journal revision and digest stay distinct")
    term = v.get("terminal") or {}
    check(term.get("cause") == "succeeded", f"{w}: terminal success: {term.get('cause')!r}")
    receipts = sorted(v.get("receipts", []), key=lambda x: int(x.get("revision", "0")))
    check(len(receipts) == 2 and all(x.get("disposition") == "success" for x in receipts) and v.get("active") == []
          and v.get("used") == "2", f"{w}: two confirmed steps in order, nothing active: {len(receipts)}")
    serials = [int(x["key"][0]) for x in receipts] if all("key" in x for x in receipts) else []
    check(serials == sorted(set(serials)) and len(serials) == 2, f"{w}: receipt serials ascend: {serials}")
    check(job.prompts() == launches, f"{w}: exactly the expected agent starts: {job.prompts()!r}")
    return v


def cut_run(job, token, params, deps, source, pairs, what="cut"):
    """Create a durable run with the driver and stop it after step 1. Returns the verified binding."""
    r = job.noko(job.start_args(token, params, deps), binary=job.driver, crash=CRASH_POINT)
    check(r.returncode == CRASH_EXIT and r.stdout == "", f"{job.label}/{job.name}: driver stops at {CRASH_POINT}: rc={r.returncode} {r.stderr[:100]!r}")
    check(job.launches() == [], f"{job.label}/{job.name}: zero agent starts at the barrier")
    binding = verify_private(job, RUN, token, source, pairs, what=what)
    check(job.journal().is_dir(), f"{job.label}/{job.name}: journal published")
    job.catalog_free(f"{job.label}/{job.name} after the cut")
    return binding


def resume_ok(job, params, deps, token, source, pairs, binding, what, launches, catalog=True, grant=None):
    r = job.noko(job.resume_args(params, deps, grant=grant), catalog=catalog)
    return r, verify_view(job, r, RUN, token, source, pairs, binding, what, launches)


def setup(job, deps=(DEP,)):
    """Import v1 and compare the independent vectors with the catalog's own show output."""
    source = plan_v1()
    token = job.register(ID, source, deps=deps)
    shown = job.cat_json("show", ID, token, *input_flags(pairs_of(), deps))
    check(shown.get("revision") == revision_of(source).hex() and shown.get("instance") == instance_of(source, pairs_of()).hex(),
          f"{job.label}/{job.name}: independent vectors equal the catalog show digests")
    job.script([{"prompt": DEFAULT_LEAD + TOPIC, "action": "reply", "text": "done"}])
    return source, token


def v1_ok(job, token, source, binding, what, pairs=None):
    """The v1 resume result shared by the v2, tombstone and delete scenarios."""
    pairs = pairs or pairs_of()
    r, v = resume_ok(job, pairs, (DEP,), token, source, pairs, binding, what, [DEFAULT_LEAD + TOPIC])
    return r, v


# ---------------------------------------------------------------------------
# Scenarios.
# ---------------------------------------------------------------------------
def scenario_happy(run, label, binary, driver):
    """Real start to completion, exact output, private bytes, terminal resume and every reader."""
    job = Job(run, label, binary, driver, "happy")
    other = Job(run, label, binary, driver, "authority")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        before = job.effects()
        r = job.noko(job.start_args(token, pairs_of(), (DEP,)))
        binding = verify_private(job, RUN, token, source, pairs_of(), what="start")
        verify_view(job, r, RUN, token, source, pairs_of(), binding, "start", [DEFAULT_LEAD + TOPIC])
        check(job.db() == before[2], f"{label}/happy: start leaves every catalog row unchanged")
        job.catalog_free(f"{label}/happy after start")
        check(job.launches()[0]["stdin"] != "" and job.launches()[0]["prompt"] == DEFAULT_LEAD + TOPIC,
              f"{label}/happy: the Assistant received the projected v1 prefix and seed once")
        # Terminal resume and reopen with equivalent reordered effective inputs start nothing.
        inv = full_inventory(job.runs)
        for params in (pairs_of(), list(reversed(pairs_of()))):
            rr = job.noko(job.resume_args(params, (DEP,)))
            vv = view_of(rr)
            check(rr.returncode == 0 and vv.get("planInstance") == instance_of(source, pairs_of()).hex() and vv.get("snapshot") == token
                  and (vv.get("terminal") or {}).get("cause") == "succeeded" and job.prompts() == [DEFAULT_LEAD + TOPIC]
                  and full_inventory(job.runs) == inv, f"{label}/happy: terminal resume reports the pin and starts nothing: {rr.stderr[:80]!r}")
        # Every reader: exact success or explicit refusal, never a mutation or a start.
        supported = {}
        for name, argv in job.readers().items():
            rr = job.noko(argv)
            ok = rr.returncode == 0
            if name == "session result":
                check((rr.returncode, rr.stdout, rr.stderr) ==
                      (1, "", "noko session: error: result unavailable\n"),
                      f"{label}/happy: ordinary catalog binding refuses root result")
            check(ok or (rr.stdout == "" and re.fullmatch(r"noko( workflow [a-z]+:|: workflow [a-z]+:| session: error:)[ a-z_0-9]*\n", rr.stderr) is not None),
                  f"{label}/happy: reader {name} succeeds or refuses explicitly: rc={rr.returncode} {rr.stderr[:80]!r}")
            check(full_inventory(job.runs) == inv and job.prompts() == [DEFAULT_LEAD + TOPIC], f"{label}/happy: reader {name} changes and starts nothing")
            supported[name] = ok
        print(f"{label}/happy: readers supporting a verified catalog run: {sorted(k for k, ok in supported.items() if ok)}", flush=True)
        # Override: an explicit lead is a different effective instance and must be resupplied.
        job.script([{"prompt": DEFAULT_LEAD + TOPIC, "action": "reply", "text": "done"},
                    {"prompt": OVERRIDE_LEAD + TOPIC, "action": "reply", "text": "done"}])
        over = pairs_of(lead=OVERRIDE_LEAD)
        # The catalog refuses inputs other than the reviewed ones (selection compares the resolved instance),
        # so the override is reviewed and imported as its own entry, then started with exactly those inputs.
        source_o = plan_v1(OTHER_ID)
        token_o = job.register(OTHER_ID, source_o, params=over)
        r2 = job.noko(job.start_args(token_o, over, (DEP,), rid=2))
        check(r2.returncode == 0, f"{label}/happy: override start succeeds: rc={r2.returncode} {r2.stderr[:80]!r}")
        b2 = verify_private(job, 2, token_o, source_o, over, what="override")
        verify_view(job, r2, 2, token_o, source_o, over, b2, "override start", [DEFAULT_LEAD + TOPIC, OVERRIDE_LEAD + TOPIC])
        check(b2 is not None and binding is not None and instance_of(source_o, over) != instance_of(source_o, pairs_of()),
              f"{label}/happy: an override changes the pinned instance only")
        # The reviewed instance is exact: other inputs for the same key are refused with no effect.
        before = job.effects()
        refused(job, job.noko(job.start_args(token_o, pairs_of(), (DEP,), rid=4)), "run", f"{label}/happy: inputs other than the reviewed ones", before)
        # Same bytes under another authority: different token, same revision and instance, distinct snapshot bytes.
        other.cat_ok("init")
        other.script([{"prompt": DEFAULT_LEAD + TOPIC, "action": "reply", "text": "done"}])
        token2 = other.register(ID, source)
        a1, a2 = token_parts(token)[0], token_parts(token2)[0]
        check(a1 != a2 and token_parts(token)[1:] == token_parts(token2)[1:], f"{label}/happy: a second catalog has another authority for the same ID and sequence")
        r3 = other.noko(other.start_args(token2, pairs_of(), (DEP,)))
        b3 = verify_private(other, RUN, token2, source, pairs_of(), what="other authority")
        verify_view(other, r3, RUN, token2, source, pairs_of(), b3, "other authority start", [DEFAULT_LEAD + TOPIC])
        if binding and b3:
            check(binding[POL_AT] != b3[POL_AT], f"{label}/happy: another authority gives another policy for equal bytes")
        # A start at another authority's token against this catalog is refused with no effect.
        before = job.effects()
        refused(job, job.noko(job.start_args(token2, pairs_of(), (DEP,), rid=3)), "run", f"{label}/happy: foreign authority token", before)
    finally:
        job.close()
        other.close()


def scenario_cut_resume(run, label, binary, driver, variant):
    """Barrier after step 1, then a v2 update, a tombstone or a direct v1 delete, then resume once on v1."""
    job = Job(run, label, binary, driver, variant)
    try:
        job.cat_ok("init")
        source, token = setup(job)
        binding = cut_run(job, token, pairs_of(), (DEP,), source, pairs_of())
        # Status of the cut run: success with the pin or an explicit refusal, never a start or write.
        inv = full_inventory(job.runs)
        st = job.noko(job.status_args())
        sv = view_of(st)
        check((st.returncode == 0 and sv.get("snapshot") == token and sv.get("planInstance") == instance_of(source, pairs_of()).hex())
              or (st.returncode != 0 and st.stdout == "" and re.fullmatch(ERR_RE.format(verb="status"), st.stderr) is not None),
              f"{label}/{variant}: status of the cut run reports the pin or refuses explicitly: rc={st.returncode} {st.stderr[:80]!r}")
        check(full_inventory(job.runs) == inv and job.launches() == [], f"{label}/{variant}: status writes and starts nothing")
        v2 = plan_v2()
        if variant == "v2":
            s2 = job.update(ID, v2, token)
            check(token_parts(s2)[2] == token_parts(token)[2] + 1 and token_parts(s2)[:2] == token_parts(token)[:2],
                  f"{label}/v2: update by CAS moves the live head to the next sequence")
            # The CAS is exact: a second update against the old head is a stale refusal and changes nothing.
            rows = job.db()
            r = job.cat("update", ID, ID + "-u.json", "--expected", token, *input_flags(pairs_of(), (DEP,)), "--request", job.key(), "--reason", "stale")
            check(r.returncode != 0 and r.stdout == "" and job.db() == rows, f"{label}/v2: stale CAS update refused with no row change")
            # The v2 head is not what the run started from: a new start at the old key is a stale refusal.
            before = job.effects()
            refused(job, job.noko(job.start_args(token, pairs_of(), (DEP,), rid=2)), "run", f"{label}/v2: stale start", before, codes=("conflict",))
            check(job.cat_json("show", ID, *input_flags(pairs_of(), (DEP,))).get("snapshot") == s2, f"{label}/v2: head is v2")
        elif variant == "tombstone":
            s2 = job.update(ID, v2, token)
            job.delete(ID, s2)
            check(job.cat("show", ID, *input_flags(pairs_of(), (DEP,))).returncode != 0, f"{label}/tombstone: the deleted head no longer shows")
            before = job.effects()
            refused(job, job.noko(job.start_args(s2, pairs_of(), (DEP,), rid=2)), "run", f"{label}/tombstone: start at the tombstoned head", before, codes=("missing",))
            refused(job, job.noko(job.start_args(token, pairs_of(), (DEP,), rid=2)), "run", f"{label}/tombstone: start at the old key", before)
        else:
            job.delete(ID, token)
            before = job.effects()
            refused(job, job.noko(job.start_args(token, pairs_of(), (DEP,), rid=2)), "run", f"{label}/delete: start at the deleted key", before, codes=("missing",))
        # The private files of the cut run are untouched by any catalog change.
        verify_private(job, RUN, token, source, pairs_of(), what="after catalog change")
        # Bad resumes first. None may start, write or read protected data, and each leaves the cut resumable.
        wrong = job.dir / "other-claude"
        shutil.copy2(job.claude, wrong)
        wd2, home2 = job.dir / "wd-other", job.dir / "home-other"
        wd2.mkdir(mode=0o700)
        home2.mkdir(mode=0o700)
        cases = [
            ("no inputs", job.resume_args([], ()), None),
            ("no dependency", job.resume_args(pairs_of(), ()), None),
            ("surplus dependency", job.resume_args(pairs_of(), (DEP, SURPLUS_DEP)), None),
            ("changed topic", job.resume_args(pairs_of(topic=TOPIC + "x"), (DEP,)), None),
            ("changed lead override", job.resume_args(pairs_of(lead=OVERRIDE_LEAD), (DEP,)), None),
            ("missing topic only", job.resume_args([("lead", DEFAULT_LEAD)], (DEP,)), None),
            ("unknown parameter", job.resume_args([*pairs_of(), ("bogus", "x")], (DEP,)), None),
            ("no grant", job.resume_args(pairs_of(), (), grant=[]), None),
            ("other launcher", job.resume_args(pairs_of(), (DEP,), grant=job.grant(claude=wrong)), "denied"),
            ("other workdir", job.resume_args(pairs_of(), (DEP,), grant=job.grant(wd=wd2)), "denied"),
            ("other home", job.resume_args(pairs_of(), (DEP,), grant=job.grant(home=home2)), "denied"),
        ]
        for name, argv, exact in cases:
            before = job.effects()
            r = job.noko(argv)
            refused(job, r, "resume", f"{label}/{variant}: resume {name}", before, codes=(exact,) if exact else None)
            if exact:
                check((r.returncode, r.stdout, r.stderr) == (1, "", "noko: workflow resume: denied\n"), f"{label}/{variant}: resume {name} exact denial")
        # A catalog selector on resume is a usage error. Nothing else changes.
        usage_refused(job, [*job.resume_args(pairs_of(), (DEP,)), "--catalog-snapshot", token], f"{label}/{variant}: selector on resume")
        # Resume once on v1 with equivalent reordered inputs and an explicit value equal to the default.
        hidden = variant != "v2"
        if hidden:
            job.hide_catalog()
        reordered = [("lead", DEFAULT_LEAD), ("topic", TOPIC)]
        r, v = resume_ok(job, reordered, (DEP,), token, source, pairs_of(), binding, f"resume on v1 ({'catalog inaccessible' if hidden else 'catalog readable'})",
                         [DEFAULT_LEAD + TOPIC], catalog=not hidden)
        check(all(V2_LEAD not in p and V2_LITERAL not in p for p in job.prompts()) and len(job.launches()) == 1,
              f"{label}/{variant}: no v2 step and exactly one projected v1 stdin")
        check(job.launches()[0]["stdin"].count(DEFAULT_LEAD) >= 1 if job.launches() else False, f"{label}/{variant}: launch stdin carries the v1 prefix")
        verify_private(job, RUN, token, source, pairs_of(), what="after resume")
        # Terminal resume and status: no additional start, same reported coordinates.
        inv = full_inventory(job.runs)
        again = job.noko(job.resume_args(pairs_of(), (DEP,)), catalog=not hidden)
        av = view_of(again)
        check(again.returncode == 0 and av.get("snapshot") == token and av.get("planInstance") == v.get("planInstance")
              and av.get("policy") == v.get("policy") and len(job.launches()) == 1 and full_inventory(job.runs) == inv,
              f"{label}/{variant}: terminal resume starts nothing and keeps the pin: {again.stderr[:80]!r}")
        if hidden:
            for n in ("config", "store"):
                check(not (job.dir / n).exists(), f"{label}/{variant}: catalog stayed inaccessible for the whole resume")
    finally:
        job.close()


def mutations(job, token, source, binding):
    """Independent private-file replacements. Each returns the store to a damaged state."""
    h, j = job.host(), job.journal()
    snap, src, pin, bnd = h / "snapshot", h / "source", h / "instance", h / "binding"
    authority, ident, seq = token_parts(token)
    other_pin = instance_of(source, pairs_of(topic=TOPIC + "x"))
    edited = source.replace(DEFAULT_LEAD.encode(), b"w1:")
    assert len(edited) == len(source) and edited != source

    def write(p, data):
        return lambda: p.write_bytes(data)

    def rewrite(p, fn):
        return lambda: p.write_bytes(fn(p.read_bytes()))

    def symlink(p):
        def go():
            copy = p.with_name(p.name + ".copy")
            copy.write_bytes(p.read_bytes())
            p.unlink()
            p.symlink_to(copy.name)
        return go

    def other_snapshot(**kw):
        return snapshot_bytes(make_token(kw.get("authority", authority), kw.get("ident", ident), kw.get("seq", seq)))

    def reseal_with(fn, header=False):
        return lambda: bnd.write_bytes(reseal(fn(bnd.read_bytes()), header))

    def patch(at, data):
        def fn(b):
            b = bytearray(b)
            b[at] = data
            return bytes(b)
        return fn

    flipped_auth = authority[:-1] + ("0" if authority[-1] != "0" else "1")
    return [
        ("snapshot missing", lambda: snap.unlink()),
        ("snapshot sequence swapped", write(snap, other_snapshot(seq=seq + 1))),
        ("snapshot ID swapped, same length", write(snap, other_snapshot(ident=OTHER_ID))),
        ("snapshot authority swapped", write(snap, other_snapshot(authority=flipped_auth))),
        ("snapshot sequence zero", write(snap, other_snapshot(seq=0)[:-8] + bytes(8))),
        ("snapshot trailing byte", rewrite(snap, lambda d: d + b"\0")),
        ("snapshot short", rewrite(snap, lambda d: d[:-1])),
        ("snapshot empty", write(snap, b"")),
        ("snapshot length byte wrong", rewrite(snap, lambda d: d[:16] + bytes([d[16] + 1]) + d[17:])),
        ("snapshot group readable", lambda: snap.chmod(0o644)),
        ("snapshot second link", lambda: os.link(snap, h / "snapshot.link")),
        ("snapshot symlink", symlink(snap)),
        ("pin missing", lambda: pin.unlink()),
        ("pin one bit", rewrite(pin, flip)),
        ("pin zeroed", write(pin, bytes(32))),
        ("pin foreign valid instance", write(pin, other_pin)),
        ("pin short", rewrite(pin, lambda d: d[:-1])),
        ("pin symlink", symlink(pin)),
        ("source missing", lambda: src.unlink()),
        ("source same-length valid substitution", write(src, edited)),
        ("source one bit", rewrite(src, flip)),
        ("source long", rewrite(src, lambda d: d + b" ")),
        ("source empty", write(src, b"")),
        ("source group readable", lambda: src.chmod(0o644)),
        ("source symlink", symlink(src)),
        ("binding missing", lambda: bnd.unlink()),
        ("binding checksum bit", rewrite(bnd, lambda d: flip(d, BINDING_LEN - 1))),
        ("binding short", rewrite(bnd, lambda d: d[:-1])),
        ("binding long", rewrite(bnd, lambda d: d + bytes(1))),
        ("binding magic model, resealed", reseal_with(lambda d: MAGIC_MODEL + d[8:])),
        ("binding magic profile, resealed", reseal_with(lambda d: MAGIC_PROFILE + d[8:])),
        ("binding magic plan, resealed", reseal_with(lambda d: MAGIC_PLAN + d[8:])),
        ("binding magic legacy, resealed", reseal_with(lambda d: MAGIC_LEGACY + d[8:])),
        ("binding magic unknown, resealed", reseal_with(lambda d: MAGIC_UNKNOWN + d[8:])),
        ("binding magic unknown, stale checksum", rewrite(bnd, lambda d: MAGIC_UNKNOWN + d[8:])),
        ("binding policy bit, resealed", reseal_with(lambda d: flip(d, POL_AT.start), header=True)),
        ("binding definition bit, resealed", reseal_with(lambda d: flip(d, DEF_AT.start), header=True)),
        ("binding run ID changed, resealed", reseal_with(patch(RUN_ID_AT.start, RUN + 1), header=True)),
        ("binding boot bit, resealed", reseal_with(lambda d: flip(d, BOOT_AT.start))),
        ("binding fingerprint bit, resealed", reseal_with(lambda d: flip(d, FP_AT.start))),
        ("binding header checksum bit, outer resealed", reseal_with(lambda d: flip(d, HDR_SUM_AT.start))),
        ("binding group readable", lambda: bnd.chmod(0o644)),
        ("host directory group readable", lambda: h.chmod(0o750)),
        ("journal directory missing", lambda: j.rename(j.with_name(j.name + ".away"))),
    ]


def scenario_tamper(run, label, binary, driver):
    """Each private file replaced on its own, for every reader and resume, then restored exactly."""
    job = Job(run, label, binary, driver, "tamper")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        binding = cut_run(job, token, pairs_of(), (DEP,), source, pairs_of())
        pristine = full_inventory(job.runs)
        backup = job.dir / "backup"
        shutil.copytree(job.runs, backup, symlinks=True)
        rows = job.db()
        for name, mutate in mutations(job, token, source, binding):
            mutate()
            mutated = full_inventory(job.runs)
            check(mutated != pristine, f"{label}/tamper {name}: the mutation changed the store")
            r = job.noko(job.resume_args(pairs_of(), (DEP,)))
            check(r.returncode != 0 and r.stdout == "" and re.fullmatch(ERR_RE.format(verb="resume"), r.stderr) is not None,
                  f"{label}/tamper {name}: resume refused with one error line and no output: rc={r.returncode} {r.stderr[:80]!r}")
            for reader, argv in job.readers().items():
                rr = job.noko(argv)
                check(rr.returncode != 0 and rr.stdout == "", f"{label}/tamper {name}: {reader} refuses a damaged catalog binding: rc={rr.returncode} {rr.stdout[:40]!r}")
                check(TOPIC not in rr.stdout + rr.stderr and source.decode() not in rr.stdout, f"{label}/tamper {name}: {reader} leaks no protected data")
            check(full_inventory(job.runs) == mutated and job.launches() == [] and job.db() == rows,
                  f"{label}/tamper {name}: no write, no start and unchanged catalog rows across every reader")
            restore_tree(job.runs, backup)
            check(full_inventory(job.runs) == pristine, f"{label}/tamper {name}: restoration is exact")
        # The restored store still completes once with the original vectors.
        r, v = v1_ok(job, token, source, binding, "restored resume")
        check(len(job.launches()) == 1, f"{label}/tamper: one start after every cut")
    finally:
        job.close()


def native_result_mutations(store, rid, intermediate, prefix_receipt, prefix_journal):
    """Independent mutations of a successful native copy. The caller restores per case.

    The sealed alternatives deliberately remain well formed at their own layer.
    They must lose to exact agreement with the other persisted evidence.
    """
    host, run = store / f"h-{rid:016x}", store / f"{rid:016x}"
    token, source, pin = (host / name for name in ("snapshot", "source", "instance"))
    binding, receipt, journal, blob = host / "binding", host / "receipt", run / "journal", host / intermediate
    b, r, snap, image = (p.read_bytes() for p in (binding, receipt, token, journal))

    def patch(data, offset, value):
        return data[:offset] + value + data[offset + len(value):]

    def sealed_receipt(changed):
        return changed[:733] + sha(changed[:733])

    def binding_and_receipt(changed):
        # Change the receipt's binding too, so pair inequality is no shortcut.
        binding.write_bytes(changed)
        receipt.write_bytes(sealed_receipt(patch(r, 8, changed)))

    def stale_pair():
        receipt.write_bytes(prefix_receipt)
        journal.write_bytes(prefix_journal)

    def foreign_run():
        host.rename(store / f"h-{rid + 1:016x}")
        run.rename(store / f"{rid + 1:016x}")

    def false_sink():
        # The last frame, its seal and the receipt agree on a false digest.
        # Only replay against the original plan can rule out that closure.
        frame_size, = struct.unpack_from("<H", image, 10)
        start = len(image) - 80 - frame_size
        frame = image[start:-80]
        terminal_hash = 14 + 597 + 201
        closure_hash = 14 + 415 + 45
        forged = flip(frame[terminal_hash:terminal_hash + 32])
        frame = patch(patch(frame, terminal_hash, forged), closure_hash, forged)
        chain = sha(image[start - 32:start] + frame[:-32])
        seal = image[-80:-48] + chain
        journal.write_bytes(image[:start] + frame[:-32] + chain + seal + sha(seal))
        receipt.write_bytes(sealed_receipt(patch(patch(r, 288 + 201, forged), 248, chain)))

    # NKORCP01 offsets are the fixed binding/chain/terminal wire layout.
    decisive = 288 + 81
    for description, offset in (("decisive identity run", decisive),
                                ("decisive ticket run", decisive + 72),
                                ("decisive serial", decisive + 80),
                                ("decisive index", decisive + 84),
                                ("decisive wave", decisive + 88),
                                ("decisive attempt", decisive + 96),
                                ("sink length", 288 + 197), ("sink digest", 288 + 201),
                                ("chain", 248)):
        yield description + " with valid receipt checksum", rid, (
            lambda offset=offset: receipt.write_bytes(sealed_receipt(flip(r, offset)))
        )
    for magic in (MAGIC_ORDINARY, MAGIC_MODEL, MAGIC_PROFILE, MAGIC_UNKNOWN):
        yield f"crossed magic {magic!r}", rid, lambda magic=magic: binding_and_receipt(reseal(magic + b[8:]))
    yield "foreign binding policy with valid checksums", rid, lambda: binding_and_receipt(reseal(flip(b, POL_AT.start), header=True))
    yield "receipt binding differs", rid, lambda: receipt.write_bytes(
        sealed_receipt(patch(r, 8, reseal(flip(b, FP_AT.start)))))
    yield "receipt checksum", rid, lambda: receipt.write_bytes(flip(r, len(r) - 1))
    yield "snapshot authority", rid, lambda: token.write_bytes(flip(snap, 0))
    yield "snapshot ID, same length", rid, lambda: token.write_bytes(flip(snap, 17))
    yield "snapshot sequence", rid, lambda: token.write_bytes(patch(snap, len(snap) - 8, struct.pack(">q", 2)))
    yield "instance pin, same length", rid, lambda: pin.write_bytes(flip(pin.read_bytes()))
    yield "frozen source, same length", rid, lambda: source.write_bytes(source.read_bytes().replace(b'"ready"', b'"other"'))
    yield "intermediate result, same length", rid, lambda: blob.write_bytes(flip(blob.read_bytes()))
    yield "journal frame, same length", rid, lambda: journal.write_bytes(flip(image, 144 + 14))
    yield "journal closure and terminal with matching resealed false sink", rid, false_sink
    yield "journal prefix with valid seal", rid, lambda: journal.write_bytes(prefix_journal)
    yield "stale receipt with valid checksum", rid, lambda: receipt.write_bytes(prefix_receipt)
    yield "stale confirmed pair", rid, stale_pair
    yield "copied evidence under another run", rid + 1, foreign_run
    for path in (token, source, pin, binding, receipt, journal, blob):
        yield f"missing {path.name}", rid, path.unlink


def damage_database(job, data, needle):
    """Flip one byte inside the stored source in the catalog database file or its WAL."""
    for name in ("catalog.sqlite", "catalog.sqlite-wal"):
        p = job.store / name
        if p.exists():
            raw = p.read_bytes()
            at = raw.find(needle)
            if at >= 0:
                p.write_bytes(raw[:at + len(needle) // 2] + bytes([raw[at + len(needle) // 2] ^ 1]) + raw[at + len(needle) // 2 + 1:])
                return True
    return False


def scenario_denials(run, label, binary, driver):
    """Starts that must be refused before any run file, start or catalog change."""
    job = Job(run, label, binary, driver, "denials")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        authority = token_parts(token)[0]
        base = job.start_args(token, pairs_of(), (DEP,))

        def deny(what, argv, codes=None, rcs=(1, 2)):
            before = job.effects()
            r = job.noko(argv)
            refused(job, r, "run", f"{label}/denials: {what}", before, rcs=rcs, codes=codes)
            job.catalog_free(f"{label}/denials: {what}")
            return r

        # Grants and inputs.
        deny("no launch consent", job.start_args(token, pairs_of(), (DEP,), grant=[]))
        deny("missing required parameter", job.start_args(token, [("lead", DEFAULT_LEAD)], (DEP,)))
        deny("unknown parameter", job.start_args(token, [*pairs_of(), ("bogus", "x")], (DEP,)))
        deny("missing dependency", job.start_args(token, pairs_of(), ()))
        deny("surplus dependency", job.start_args(token, pairs_of(), (DEP, SURPLUS_DEP)))
        deny("launcher is not executable", job.start_args(token, pairs_of(), (DEP,), grant=job.grant(claude=job.dir / "absent")))
        deny("workdir is missing", job.start_args(token, pairs_of(), (DEP,), grant=job.grant(wd=job.dir / "absent-wd")))
        deny("home is missing", job.start_args(token, pairs_of(), (DEP,), grant=job.grant(home=job.dir / "absent-home")))
        # Keys that do not name the live head.
        absent = deny("unknown ID", job.start_args(make_token(authority, "nothing", 1), pairs_of(), (DEP,)), codes=("missing",))
        check((absent.returncode, absent.stdout) == (1, ""), f"{label}/denials: missing is exit 1 with no output")
        deny("sequence beyond the head", job.start_args(make_token(authority, ID, 2), pairs_of(), (DEP,)), codes=("conflict", "missing"))
        flipped = authority[:-1] + ("0" if authority[-1] != "0" else "1")
        deny("another authority", job.start_args(make_token(flipped, ID, 1), pairs_of(), (DEP,)))
        # Roles and shapes that a durable run never admits. Both register, neither starts.
        rv = job.register("rev1", plan_reviewer("rev1"), params=[], deps=())
        deny("Reviewer on an untaken branch", job.start_args(rv, [], ()))
        lit = job.register("lit1", plan_literal_only("lit1"), params=[], deps=())
        deny("literal-only plan with a launch grant", job.start_args(lit, [], ()))
        # A damaged row is refused with no run file and the database is restored byte for byte afterwards.
        backup = job.dir / "catalog-backup"
        shutil.copytree(job.store, backup, symlinks=True)
        if damage_database(job, source, source):
            damaged = job.effects()
            r = job.noko(base)
            check(r.returncode in (1, 2) and r.stdout == "" and re.fullmatch(ERR_RE.format(verb="run"), r.stderr) is not None,
                  f"{label}/denials: damaged catalog row refused: rc={r.returncode} {r.stderr[:80]!r}")
            check(full_inventory(job.runs) == damaged[0] and len(job.launches()) == 0, f"{label}/denials: damaged row writes and starts nothing")
        else:
            check(False, f"{label}/denials: the stored source bytes were found in the catalog database to damage")
        restore_tree(job.store, backup)
        # Positive baseline, then a duplicate run ID, a stale head, a tombstone and an old key.
        r = job.noko(base)
        check(r.returncode == 0 and (job.host(RUN)).is_dir(),
              f"{label}/denials: baseline start commits run 1: rc={r.returncode} stderr={r.stderr[:100]!r}")
        if not job.host(RUN).is_dir():
            return
        binding = verify_private(job, RUN, token, source, pairs_of(), what="baseline")
        verify_view(job, r, RUN, token, source, pairs_of(), binding, "baseline start", [DEFAULT_LEAD + TOPIC])
        before = job.effects()
        refused(job, job.noko(base), "run", f"{label}/denials: run ID already published", before)
        s2 = job.update(ID, plan_v2(), token)
        before = job.effects()
        refused(job, job.noko(job.start_args(token, pairs_of(), (DEP,), rid=2)), "run", f"{label}/denials: stale head", before, codes=("conflict",))
        job.delete(ID, s2)
        before = job.effects()
        refused(job, job.noko(job.start_args(s2, pairs_of(), (DEP,), rid=2)), "run", f"{label}/denials: tombstoned head", before, codes=("missing",))
        refused(job, job.noko(job.start_args(token, pairs_of(), (DEP,), rid=2)), "run", f"{label}/denials: tombstoned old key", before)
        # Run 1 is unaffected by every later catalog change.
        verify_private(job, RUN, token, source, pairs_of(), what="after catalog changes")
    finally:
        job.close()


def scenario_misuse(run, label, binary, driver):
    """Selector grammar and routing misuse: exit 2, no output, no effect, no catalog access that changes anything."""
    job = Job(run, label, binary, driver, "misuse")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        authority = token_parts(token)[0]
        good = job.start_args(token, pairs_of(), (DEP,))
        bad_tokens = {
            "latest alias": make_token(authority, ID, "latest"), "partial key": f"{authority}/{ID}", "authority only": authority,
            "zero sequence": make_token(authority, ID, 0), "padded sequence": make_token(authority, ID, "01"),
            "negative sequence": make_token(authority, ID, "-1"), "overflow sequence": make_token(authority, ID, 2 ** 63),
            "uppercase authority": make_token("A" * 32, ID, 1),
            "zero authority": make_token("0" * 32, ID, 1), "short authority": make_token(authority[:30], ID, 1),
            "empty ID": f"{authority}//1", "extra component": make_token(authority, ID, "1/2"), "empty token": "",
            "dotted ID": make_token(authority, "a..b", 1), "leading dot ID": make_token(authority, ".a", 1),
        }
        for name, bad in bad_tokens.items():
            argv = list(good)
            argv[argv.index(token)] = bad
            usage_refused(job, argv, f"{label}/misuse: {name}")
        usage_refused(job, [*good, "--catalog-snapshot", token], f"{label}/misuse: duplicate selector")
        usage_refused(job, [*good, str(job.project / "plan.json")], f"{label}/misuse: selector mixed with a FILE operand")
        usage_refused(job, [a for a in good if a not in ("--run-id", "1")], f"{label}/misuse: missing run ID")
        usage_refused(job, [*good, "--param", "noequals"], f"{label}/misuse: parameter without equals")
        usage_refused(job, [*good, "--param", "=value"], f"{label}/misuse: empty parameter name")
        usage_refused(job, [*good, "--param", "topic=other"], f"{label}/misuse: duplicate parameter name")
        usage_refused(job, [*good, "--allow-dependency", ""], f"{label}/misuse: empty dependency")
        usage_refused(job, [*good, "--allow-dependency", DEP], f"{label}/misuse: duplicate dependency")
        usage_refused(job, [*good, "--max-steps", "4294967296"], f"{label}/misuse: step overflow")
        usage_refused(job, [*good, "--deadline-ms", "18446744073709551616"], f"{label}/misuse: deadline overflow")
        usage_refused(job, [*good, "--param"], f"{label}/misuse: dangling option")
        # Inputs on a FILE run, a selector on status or resume, and a typed run without a store.
        usage_refused(job, ["workflow", "run", "--store", str(job.runs), "--run-id", "1", "--param", "a=b", *job.grant(), str(job.project / "x.json")],
                      f"{label}/misuse: inputs on a FILE run")
        usage_refused(job, [*job.status_args(), "--catalog-snapshot", token], f"{label}/misuse: selector on status")
        # Overlap: the runstore may not contain, equal or sit inside either catalog directory.
        link = job.dir / "alias"
        link.symlink_to(job.store)
        nested = job.store / "nested"
        nested.mkdir(mode=0o700)
        stores = {"catalog store itself": job.store, "catalog config itself": job.config, "inside the catalog store": nested,
                  "parent of both": job.dir, "symlink to the catalog store": link, "absent root": job.dir / "absent-store"}
        for name, path in stores.items():
            argv = list(good)
            argv[argv.index(str(job.runs))] = str(path)
            before = (job.db(), full_inventory(job.runs), len(job.launches()))
            r = job.noko(argv)
            check((r.returncode, r.stdout, r.stderr) == (1, "", OVERLAP_LINE), f"{label}/misuse: overlap {name}: {(r.returncode, r.stdout, r.stderr)!r}")
            check((job.db(), full_inventory(job.runs), len(job.launches())) == before and not (job.dir / "absent-store").exists(),
                  f"{label}/misuse: overlap {name} changes nothing")
        nested.rmdir()
        r = job.noko(good, catalog=False)
        check((r.returncode, r.stdout, r.stderr) == (1, "", NO_ROOT_LINE), f"{label}/misuse: no catalog root is refused: {(r.returncode, r.stderr)!r}")
        check(full_inventory(job.runs) == {} and job.launches() == [], f"{label}/misuse: no run file and no start without a catalog root")
        # After every refusal the same request is accepted.
        r = job.noko(good)
        binding = verify_private(job, RUN, token, source, pairs_of(), what="after misuse")
        verify_view(job, r, RUN, token, source, pairs_of(), binding, "start after misuse", [DEFAULT_LEAD + TOPIC])
    finally:
        job.close()


def scenario_blocked(run, label, binary, driver):
    """Update and delete both finish while a scripted step blocks, and cannot redirect or revoke the run."""
    job = Job(run, label, binary, driver, "blocked")
    proc = None
    try:
        job.cat_ok("init")
        source, token = setup(job)
        job.script([{"prompt": DEFAULT_LEAD + TOPIC, "action": "gate", "key": "gate", "text": "done"}])
        argv = [job.binary, *job.start_args(token, pairs_of(), (DEP,))]
        proc = subprocess.Popen(argv, env=job.env, cwd=job.dir / "cwd", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, encoding="utf-8", pass_fds=tuple(job.fds))
        end = time.monotonic() + GATE_WAIT
        launched = job.agent / "launch-gate"
        while time.monotonic() < end and not launched.exists() and proc.poll() is None:
            time.sleep(0.02)
        check(launched.exists() and proc.poll() is None, f"{label}/blocked: the scripted step is blocked inside the run")
        if launched.exists() and proc.poll() is None:
            binding = verify_private(job, RUN, token, source, pairs_of(), what="blocked")
            s2 = job.update(ID, plan_v2(), token)
            job.delete(ID, s2)
            job.catalog_free(f"{label}/blocked after update and delete")
            check(job.prompts() == [DEFAULT_LEAD + TOPIC], f"{label}/blocked: catalog changes started nothing")
            (job.agent / "release-gate").write_text("")
            out, err = proc.communicate(timeout=TIMEOUT)
            r = subprocess.CompletedProcess(argv, proc.returncode, out, err)
            verify_view(job, r, RUN, token, source, pairs_of(), binding, "blocked run completes on v1", [DEFAULT_LEAD + TOPIC])
            check(binding is not None, f"{label}/blocked: pinned binding was verified while blocked")
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.communicate(timeout=30)
        job.close()


def grant_config(job, model=""):
    """The trusted launcher config of Job.grant(): the four fingerprinted grant fields."""
    return {"executable": str(job.claude), "workdir": str(job.wd), "home": str(job.agent), "model": model}


def profile_install(job):
    """Offline profile fake as the fixed Claude profile. Returns (grant argv, executable, its bytes, workdir, private root, record dir)."""
    root = job.dir / "priv" / "claude"
    root.mkdir(parents=True, mode=0o700)
    rec = job.dir / "record"
    rec.mkdir(mode=0o700)
    bindir = job.dir / "bin-claude"
    bindir.mkdir(mode=0o700)
    exe = bindir / "claude"  # the fake takes its role from its base name
    interp = sys.executable
    if len(interp) < 100 and not any(ch.isspace() for ch in interp):
        header = f"#!{interp}\n"
    else:
        header = f'#!/bin/sh\n"exec" "{interp}" "$0" "$@"\n'
    exe.write_text(header + (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(rec)))
    exe.chmod(0o755)
    grant = ["--authorize-launch", "--workdir", str(job.wd), "--default-profile", PROFILE_CLAUDE_NAME,
             "--profile", PROFILE_CLAUDE_NAME, str(exe), str(root), "--grant-model", PROFILE_CLAUDE_MODEL]
    return grant, exe, exe.read_bytes(), job.wd, root, rec


def started_ok(job, r, rid, token, binding, what):
    """Success, terminal cause, pinned snapshot and the policy reported equal to the journal-bound one."""
    w = f"{job.label}/{job.name} {what}"
    v = view_of(r)
    check(r.returncode == 0, f"{w}: start succeeds: rc={r.returncode} {r.stderr[:100]!r}")
    check((v.get("terminal") or {}).get("cause") == "succeeded" and v.get("snapshot") == token and v.get("id") == str(rid),
          f"{w}: terminal success on the pinned snapshot")
    if binding:
        check(v.get("policy") == binding[POL_AT].hex(), f"{w}: reported policy equals the bound policy")


def field_toggles(grant):
    """One variant per fingerprinted field, each with that field's bytes changed (an empty model becomes one byte)."""
    return {f: {**grant, f: grant[f] + "x"} for f in GRANT_FIELDS}


def fingerprint_mismatches(job, binding, magic, token, source, pairs, grant, what):
    """Changing any grant field changes both the recomputed fingerprint and the recomputed policy."""
    w = f"{job.label}/{job.name} {what}"
    check(binding[FP_AT] == grant_fingerprint_of(grant), f"{w}: baseline fingerprint recomputes from the config")
    seen = {binding[FP_AT]}
    for f, changed in field_toggles(grant).items():
        fp = grant_fingerprint_of(changed)
        check(fp not in seen and catalog_policy(binding, magic, token, source, pairs, fp) != binding[POL_AT],
              f"{w}: toggling {f} changes the fingerprint and the policy")
        seen.add(fp)
    # Length framing: a byte moved across a field boundary is a different fingerprint.
    moved = {**grant, "executable": grant["executable"] + grant["workdir"][:1], "workdir": grant["workdir"][1:]}
    check(grant_fingerprint_of(moved) != binding[FP_AT], f"{w}: a byte moved between adjacent fields changes the fingerprint")
    check(grant_fingerprint_of(None) != binding[FP_AT], f"{w}: the absent grant has another fingerprint")


def scenario_fingerprint(run, label, binary, driver):
    """Grant fingerprint recomputed from launcher config for no-grant, ordinary (absent and explicit model), model and profile."""
    job = Job(run, label, binary, driver, "fingerprint")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        pairs = pairs_of()
        reply = {"prompt": DEFAULT_LEAD + TOPIC, "action": "reply", "text": "done"}
        job.script([reply] * 4)
        # Ordinary, no model.
        base_cfg = grant_config(job)
        r1 = job.noko(job.start_args(token, pairs, (DEP,), rid=1))
        b1 = verify_private(job, 1, token, source, pairs, what="ordinary", expected_fp=grant_fingerprint_of(base_cfg))
        started_ok(job, r1, 1, token, b1, "ordinary start")
        # Ordinary with an explicit model but no alternate: a different value, still the ordinary magic.
        explicit_cfg = grant_config(job, BASE_MODEL)
        r2 = job.noko(job.start_args(token, pairs, (DEP,), rid=2, grant=[*job.grant(), "--model", BASE_MODEL]))
        b2 = verify_private(job, 2, token, source, pairs, what="ordinary explicit model", expected_fp=grant_fingerprint_of(explicit_cfg))
        started_ok(job, r2, 2, token, b2, "ordinary explicit model start")
        # Model route: base and alternate sealed in a manifest, committed in the fingerprint field.
        r3 = job.noko(job.start_args(token, pairs, (DEP,), rid=3, grant=[*job.grant(), "--model", BASE_MODEL, "--allow-model", ALT_MODEL]))
        b3 = verify_private(job, 3, token, source, pairs, magic=MAGIC_MODEL, what="model",
                            expected_fp=model_commitment_of(explicit_cfg, ALT_MODEL))
        started_ok(job, r3, 3, token, b3, "model start")
        # No grant: a plan without agents runs with the absent fingerprint.
        lit_source = plan_literal_only("lit1")
        lit = job.register("lit1", lit_source, params=[], deps=())
        r4 = job.noko(job.start_args(lit, [], (), rid=4, grant=[]))
        b4 = verify_private(job, 4, lit, lit_source, [], what="no grant", expected_fp=grant_fingerprint_of(None))
        started_ok(job, r4, 4, lit, b4, "no-grant start")
        # Profile route: one fixed Claude profile, executable content digest and private root.
        pgrant, exe, exe_bytes, wd, root, rec = profile_install(job)
        r5 = job.noko(job.start_args(token, pairs, (DEP,), rid=5, grant=pgrant))
        b5 = verify_private(job, 5, token, source, pairs, magic=MAGIC_PROFILE, what="profile",
                            expected_fp=profile_commitment_of(exe, exe_bytes, wd, root))
        started_ok(job, r5, 5, token, b5, "profile start")
        log = rec / "launches.log"
        check(log.exists() and len([l for l in log.read_text().splitlines() if l.strip()]) == 1,
              f"{label}/fingerprint: the profile fake started exactly once")
        before_reads = job.effects()
        profile_log = log.read_bytes()
        for rid in (1, 2, 3, 4, 5):
            read = job.noko(job.readers(rid)["session result"], catalog=False)
            check((read.returncode, read.stdout, read.stderr) ==
                  (1, "", "noko session: error: result unavailable\n"),
                  f"{label}/fingerprint: catalog result remains refused for run {rid}")
        job.unchanged(before_reads, f"{label}/fingerprint: unsupported result readers")
        check(log.read_bytes() == profile_log, f"{label}/fingerprint: no additional profile launch")
        # The routes are pairwise distinct and none is the absent fingerprint.
        bindings = {"ordinary": b1, "explicit": b2, "model": b3, "none": b4, "profile": b5}
        if all(bindings.values()):
            fps = [b[FP_AT] for b in bindings.values()]
            check(len(set(fps)) == len(fps), f"{label}/fingerprint: absent, ordinary, explicit-model, model and profile fingerprints are distinct")
            check(len({b[POL_AT] for b in bindings.values()}) == len(bindings), f"{label}/fingerprint: the five policies are distinct")
            # Toggle every field of each grant route and recompute.
            fingerprint_mismatches(job, b1, MAGIC_ORDINARY, token, source, pairs, base_cfg, "ordinary")
            fingerprint_mismatches(job, b2, MAGIC_ORDINARY, token, source, pairs, explicit_cfg, "ordinary explicit model")
            alt_cfg = {**explicit_cfg, "model": ALT_MODEL}
            check(model_commitment_of(alt_cfg, BASE_MODEL) != b3[FP_AT] and model_commitment_of(explicit_cfg, ALT_MODEL + "x") != b3[FP_AT]
                  and model_commitment_of(explicit_cfg, ALT_MODEL) == b3[FP_AT], f"{label}/fingerprint: model commitment follows both names")
            for f, changed in field_toggles(explicit_cfg).items():
                check(model_commitment_of(changed, ALT_MODEL) != b3[FP_AT], f"{label}/fingerprint: model manifest changes with {f}")
            changed_exe = exe_bytes + b"#"
            for what, fp in (("executable", profile_commitment_of(exe.with_name("claudx"), exe_bytes, wd, root)),
                             ("executable content", profile_commitment_of(exe, changed_exe, wd, root)),
                             ("workdir", profile_commitment_of(exe, exe_bytes, str(wd) + "x", root)),
                             ("private root", profile_commitment_of(exe, exe_bytes, wd, str(root) + "x"))):
                check(fp != b5[FP_AT] and catalog_policy(b5, MAGIC_PROFILE, token, source, pairs, fp) != b5[POL_AT],
                      f"{label}/fingerprint: toggling the profile {what} changes the commitment and the policy")
    finally:
        job.close()
    scenario_fingerprint_swap(run, label, binary, driver)


def scenario_fingerprint_swap(run, label, binary, driver):
    """A binding whose fingerprint and policy were both swapped consistently (checksums resealed) is refused on resume."""
    job = Job(run, label, binary, driver, "fpswap")
    try:
        job.cat_ok("init")
        source, token = setup(job)
        pairs = pairs_of()
        binding = cut_run(job, token, pairs, (DEP,), source, pairs)
        if binding is None:
            return
        cfg = grant_config(job)
        check(binding[FP_AT] == grant_fingerprint_of(cfg), f"{label}/fpswap: cut store fingerprint recomputes from the config")
        path = job.host() / "binding"
        for f, changed in field_toggles(cfg).items():
            fp = grant_fingerprint_of(changed)
            swapped = bytearray(binding)
            swapped[FP_AT] = fp
            swapped[POL_AT] = catalog_policy(binding, MAGIC_ORDINARY, token, source, pairs, fp)
            path.write_bytes(reseal(bytes(swapped), header=True))
            before = job.effects()
            refused(job, job.noko(job.resume_args(pairs, (DEP,))), "resume", f"{label}/fpswap: {f} swapped with fingerprint and policy", before)
            path.write_bytes(binding)
        check(path.read_bytes() == binding, f"{label}/fpswap: the original binding is restored")
        v1_ok(job, token, source, binding, "resume after the swaps")
    finally:
        job.close()


# ---------------------------------------------------------------------------
def bundle_cut(job, point, args):
    """Own and reap the paused test driver at its publication barrier."""
    sr, sw = os.pipe()
    cr, cw = os.pipe()
    safe = [fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in (*job.fds, sw, cr)]
    env = dict(job.env, NOKO_CATALOG_DURABILITY_TEST=point)
    for key, fd in zip(("CONFIG", "STORE", "PROJECT"), safe):
        env[f"NOKO_CATALOG_{key}_FD"] = str(fd)
    for fd in safe:
        os.set_inheritable(fd, True)

    def setup():
        os.dup2(safe[-2], 3)
        os.dup2(safe[-1], 4)

    try:
        with subprocess.Popen([job.driver, "workflow", "catalog", *args], env=env, cwd=job.dir / "cwd",
                              close_fds=False, preexec_fn=setup, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                os.write(cw, b"NOKODUR1")
                assert select.select([sr], [], [], 15)[0] and os.read(sr, 2) == b"D\n", point
            finally:
                if child.poll() is None:
                    child.kill()
                child.communicate(timeout=15)
            assert child.returncode == -signal.SIGKILL, (point, child.returncode)
    finally:
        for fd in (sr, sw, cr, cw, *safe):
            os.close(fd)


def scenario_bundle_cuts(run, label, binary, driver):
    points = ("apply-between-items-v1", "apply-after-receipt-v1",
              "apply-before-commit-v1", "apply-after-commit-v1")
    for point in points:
        job = Job(run, label, binary, driver, "bundle-cut")
        try:
            job.cat_ok("init")
            expected = {}
            for ident in ("first", "second"):
                tree = job.project / ident
                tree.mkdir(mode=0o700)
                root = plan_literal_only(ident)
                asset = b"\x00" + ident.encode() + b"\xff"
                (tree / "workflow.json").write_bytes(root)
                (tree / "asset").write_bytes(asset)
                body = b"noko-bundle-1" + struct.pack(">I", 2)
                for name, content in ((b"asset", asset), (b"workflow.json", root)):
                    body += struct.pack(">I", len(name)) + name + struct.pack(">BBI", 1, 0, len(content))
                    body += sha(content) + content
                expected[ident] = body
            request = job.key()
            args = ("import", "first", "first", "second", "second", "--request", request, "--reason", "cut")
            before = job.db()
            bundle_cut(job, point, args)
            job.cat_ok("list")  # The product reopens and completes any rollback.
            observed = job.db()
            if point == points[-1]:
                rows = dict(observed)
                check(len(rows["heads"]) == 2 and len(rows["history"]) == 2 and len(rows["receipts"]) == 1,
                      "commit before lost reply published both bundle heads and receipt")
            else:
                check(observed == before, f"{point} preserves exact old tree and receipts")
            receipt = job.cat_json(*args)
            final = job.db()
            check(job.cat_json(*args) == receipt and job.db() == final, f"{point} retry replays exact receipt")
            rows = dict(final)
            check(len(rows["content"]) == 2 and len(rows["receipts"]) == 1, f"{point} exactly one complete publication")
            for ident, sequence, frame in rows["content"]:
                check(sequence == 1 and frame[100 + len(ident):] == expected[ident], f"{point} exact bundle {ident}")
                shutil.rmtree(job.project / ident)
                shown = job.cat_json("show", ident)
                check(shown["revision"] == sha(expected[ident]).hex(), f"{point} reopen exposed the exact tree digest")
            check(not job.launches(), f"{point} no provider launch")
        finally:
            job.close()



def main(argv):
    if not __debug__:
        raise SystemExit("assertions are required")
    if len(argv) != 4 or not all(os.path.isabs(a) for a in argv[1:] if a) or not (argv[1] and argv[3]):
        raise SystemExit(USAGE)
    debug, speed, driver = (str(Path(a).resolve(strict=True)) if a else "" for a in argv[1:])
    if len({debug, speed, driver}) != 3:
        raise SystemExit("DEBUG, SPEED and DRIVER must be three different binaries")
    run = scratch_root()
    try:
        for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
            for name, fn in (("happy", scenario_happy), ("tamper", scenario_tamper), ("denials", scenario_denials),
                             ("misuse", scenario_misuse), ("blocked", scenario_blocked),
                             ("fingerprint", scenario_fingerprint), ("bundle cuts", scenario_bundle_cuts),
                             ("v2", lambda *a: scenario_cut_resume(*a, "v2")),
                             ("tombstone", lambda *a: scenario_cut_resume(*a, "tombstone")),
                             ("delete", lambda *a: scenario_cut_resume(*a, "delete"))):
                try:
                    fn(run, label, binary, driver)
                except Exception as exc:  # a crashed scenario is a failed gate, never a skip
                    check(False, f"{label}/{name} raised {type(exc).__name__}: {exc}")
                print(f"{label}/{name}: done (checked={checked} failures={len(failures)})", flush=True)
    finally:
        shutil.rmtree(run, ignore_errors=True)
    print("labelled gaps: GAP-HOOK GAP-COUNT GAP-RIGHTS GAP-LEGACY GAP-NATIVE GAP-ROUTE (see the module docstring)")
    print(f"catalog durable process check: scenarios={Job.count} checked={checked} failures={len(failures)}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
