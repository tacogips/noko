#!/usr/bin/env python3
"""Keyed staged-result acceptance of the durable window mode (docs/migration/noko-window-durable.md,
"Stage successful agent bytes by key and reference before append").

usage: python -B tests/durable_window/staged_check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO

Agent result blobs are authoritative host files named r-<sha256(canonical key, ref)> under
<store>/h-<run id as 16 lowercase hex>/. The name is derived here, independently of the
product, from odin/runhost/pure.odin result_hash_input (140 bytes, little endian):

    run_id u64 | definition 32 | policy 32 | ticket.run_id u64 | serial u32 | step u32 |
    wave u32 | item u32 | attempt u64 | ref.size u32 | ref.hash 32

Every success receipt of the CLI view carries key [serial, step, wave, item, attempt] and the
output ref. Step 0 is the source, 1 a worker, 2 the join, and key[3] is the zero based worker
index. Digest-only lookup is never used: a reply is counted as stored only when the file with
its derived name holds exactly its bytes. Equal replies must commit distinct names.

Evidence is read from private closed stores only (one per case) and written only by this
script's tamper steps, which are always restored. Nothing is gated by a sleep.

Not covered here
  * a join whose output is a pure recomputation has no blob: only its terminal size and hash are
    compared with the independently joined array (never claimed as raw byte verification)
  * crash cuts and restart staging, see fault_check.py
  * resume reads, only status is used for revalidation
"""
import hashlib
import os
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cli_common as cc  # noqa: E402
from cli_common import Case, check, expect, plan, array_bytes, view, cause, success_receipts, judge_success, tokens  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

cc.parse_binaries(sys.argv[1:], 2, "usage: staged_check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
BINS = check_modes.given({"debug": sys.argv[1], "speed": sys.argv[2]})
cc.work_root("durable-window-staged-")

STEP_SOURCE, STEP_WORKER, STEP_JOIN = 0, 1, 2
KEY_SERIAL, KEY_STEP, KEY_WAVE, KEY_ITEM, KEY_ATTEMPT = range(5)
NAME_PREFIX = "r-"
HOST_PREFIX = "h-"
HASH_INPUT_BYTES = 140
CONCURRENCY = 2   # the maximum valid value: docs/migration/noko-window-durable.md allows 1 or 2

# Several equal replies, escapes, a same-size distinct pair (items 10, 11) and multibyte text.
REPLIES = ["same", "same", "same", "日本語", 'say "hi"', "tab\there", "back\\slash", "new\nline",
           "emoji \U0001F600", "same", "é", "ab"]
ITEM_MISSING_DUP = 1      # equal to items 0, 2 and 9, which keep surviving equal blobs
ITEMS_SWAP_DIFFERENT = (3, 4)
ITEMS_SWAP_SAME_SIZE = (10, 11)
ITEM_STRAY = 5
ITEM_FLIP = 7


def make(label, mode):
    return Case(label, mode, BINS[mode])


# --- independent derivation of the host file names ----------------------------------

def hex_bytes(text):
    raw = bytes.fromhex(text)
    return raw


def derive_name(v, key, ref):
    ident_run = int(v["id"])
    key = [int(x) for x in key]
    pre = (struct.pack("<Q", ident_run) + hex_bytes(v["definition"]) + hex_bytes(v["policy"]) +
           struct.pack("<Q", ident_run) + struct.pack("<IIII", key[KEY_SERIAL], key[KEY_STEP], key[KEY_WAVE], key[KEY_ITEM]) +
           struct.pack("<Q", key[KEY_ATTEMPT]) + struct.pack("<I", int(ref["size"])) + hex_bytes(ref["hash"]))
    assert len(pre) == HASH_INPUT_BYTES, len(pre)
    return NAME_PREFIX + hashlib.sha256(pre).hexdigest()


def host_dir(case, v):
    return case.store / f"{HOST_PREFIX}{int(v['id']):016x}"


def receipts_at(v, step):
    rows = [r for r in success_receipts(v) if int(r["key"][KEY_STEP]) == step]
    return sorted(rows, key=lambda r: int(r["key"][KEY_ITEM]))


def stored_files(case):
    """Every regular file under the store that looks like a result blob, as {path: bytes}."""
    out = {}
    for dirpath, _, names in os.walk(case.store):
        for name in names:
            if name.startswith(NAME_PREFIX):
                p = Path(dirpath) / name
                if p.is_symlink() or not p.is_file():
                    out[p] = None
                else:
                    out[p] = p.read_bytes()
    return out


def check_keyed(case, v, label, texts, with_join_blob):
    """Each receipt's derived file exists with the exact reply bytes, names are distinct even for
    equal replies, and nothing else (stray, orphan, extra) is stored. Returns {item: path} and the
    join path, or None when the keyed evidence is incomplete."""
    mode = case.mode
    hdir = host_dir(case, v)
    workers = receipts_at(v, STEP_WORKER)
    items = [int(r["key"][KEY_ITEM]) for r in workers]
    check(items == list(range(len(texts))), f"[{mode}] {label}: worker receipts cover items 0..{len(texts) - 1} once: {items}")
    check(len(set(texts)) < len(texts), f"[{mode}] {label}: the fixture really holds equal replies")
    check(all(int(r["key"][KEY_STEP]) == STEP_WORKER for r in workers), f"[{mode}] {label}: worker key[1] is 1")
    if items != list(range(len(texts))):
        return None
    paths, names = {}, []
    for r in workers:
        k = int(r["key"][KEY_ITEM])
        want = texts[k].encode("utf-8")
        ref = r.get("output")
        ok_ref = bool(ref) and int(ref["size"]) == len(want) and ref["hash"] == hashlib.sha256(want).hexdigest()
        check(ok_ref, f"[{mode}] {label}: receipt of item {k} names size {len(want)} and the sha256 of its reply")
        if not ok_ref:
            return None
        name = derive_name(v, r["key"], ref)
        names.append(name)
        p = hdir / name
        paths[k] = p
        data = p.read_bytes() if p.is_file() and not p.is_symlink() else None
        check(data == want, f"[{mode}] {label}: file {name[:14]} of item {k} holds exactly its reply bytes")
    check(len(set(names)) == len(texts), f"[{mode}] {label}: {len(texts)} distinct committed names for {len(set(texts))} distinct replies")
    join_path = None
    joins = receipts_at(v, STEP_JOIN)
    check(len(joins) == 1, f"[{mode}] {label}: one join receipt with key[1] == 2, got {len(joins)}")
    if len(joins) == 1:
        jref = joins[0].get("output")
        jname = derive_name(v, joins[0]["key"], jref) if jref else None
        join_path = hdir / jname if jname else None
        if with_join_blob:
            want = array_bytes(texts)
            jdata = join_path.read_bytes() if join_path and join_path.is_file() and not join_path.is_symlink() else None
            check(jdata == want, f"[{mode}] {label}: agent join file holds exactly the joined array ({len(want)} bytes)")
            check(jref and cc.sink_ref_exact({"terminal": {"sink": jref}}, want), f"[{mode}] {label}: join receipt ref equals the joined array")
            names.append(jname)
        else:
            check(join_path is not None and not join_path.exists(), f"[{mode}] {label}: a pure join stores no blob")
            join_path = None
    sources = receipts_at(v, STEP_SOURCE)
    check(all(r.get("output") is None or not (hdir / derive_name(v, r["key"], r["output"])).exists() for r in sources),
          f"[{mode}] {label}: the literal source (key[1] == 0) stores no result blob")
    found = stored_files(case)
    want_paths = {hdir / n for n in names}
    check(set(found) == want_paths and all(d is not None for d in found.values()),
          f"[{mode}] {label}: stored result files are exactly the {len(names)} derived names, "
          f"extra {sorted(p.name[:14] for p in set(found) - want_paths)} missing {sorted(p.name[:14] for p in want_paths - set(found))}")
    return paths, join_path


# --- tampering ------------------------------------------------------------------------

class Altered:
    """Applies one change to files of a private closed store and always restores them."""

    def __init__(self, case, label):
        self.case, self.label = case, label
        self.saved = {}      # path -> (bytes, mode) of files that existed
        self.created = []

    def remember(self, path):
        if path not in self.saved:
            self.saved[path] = (path.read_bytes(), path.stat().st_mode & 0o7777)

    def write(self, path, data):
        if path.exists():
            self.remember(path)
            path.chmod(0o600)
            path.write_bytes(data)
        else:
            path.write_bytes(data)
            self.created.append(path)

    def remove(self, path):
        self.remember(path)
        path.unlink()

    def restore(self):
        for p in self.created:
            if p.exists():
                p.unlink()
        for p, (data, mode) in self.saved.items():
            if p.exists():
                p.chmod(0o600)
            p.write_bytes(data)
            p.chmod(mode)
        self.created.clear()


def status_fails_closed(case, v, label):
    code, out, err = case.noko(case.status_argv())
    # Exact failure contract (odin/runhost/window_session.odin, report.odin): exit FAIL_EXIT,
    # empty stdout (so no succeeded view), one "noko: workflow status: <reason>" stderr line.
    exact = (code == cc.FAIL_EXIT and out == b"" and cc.ERROR_LINE.fullmatch(err) is not None
             and err.startswith(b"noko: workflow status: "))
    check(exact, f"[{case.mode}] {label}: status fails closed with exit {cc.FAIL_EXIT}, empty stdout and one status error line, "
                 f"got exit {code} stdout {out[:40]!r} err {err[:80]!r}")


def status_ok(case, v, label):
    code, out, err = case.noko(case.status_argv())
    check((code, err) == (0, b"") and view(out) == v, f"[{case.mode}] {label}: status repeats the terminal view: {code} {err[:80]!r}")


def revalidate(case, v, paths, join_path, texts):
    mode = case.mode
    status_ok(case, v, "first status before any alteration")
    before = cc.tree_state(case.store)

    def attempt(label, mutate):
        a = Altered(case, label)
        mutate(a)
        status_fails_closed(case, v, f"second status after {label}")
        a.restore()
        check(cc.tree_state(case.store) == before, f"[{mode}] {label}: store restored exactly")
        status_ok(case, v, f"status after restoring {label}")

    # one of several equal replies is missing while equal blobs survive
    attempt("a missing duplicate", lambda a: a.remove(paths[ITEM_MISSING_DUP]))
    # two files with different replies swap contents (different and equal sizes)
    for x, y in (ITEMS_SWAP_DIFFERENT, ITEMS_SWAP_SAME_SIZE):
        bx, by = texts[x].encode(), texts[y].encode()
        if x == ITEMS_SWAP_SAME_SIZE[0]:
            check(len(bx) == len(by) and bx != by, f"[{mode}] swap pair {x},{y} is same-size and distinct")

        def swap(a, x=x, y=y, bx=bx, by=by):
            a.write(paths[x], by)
            a.write(paths[y], bx)
        attempt(f"a swap of items {x} and {y}", swap)
    # a stray file alone never counts: the real file is gone, its bytes live under other names
    stray_bytes = texts[ITEM_STRAY].encode()
    stray_names = [NAME_PREFIX + "0" * 64, NAME_PREFIX + hashlib.sha256(stray_bytes).hexdigest()]

    def stray(a):
        a.remove(paths[ITEM_STRAY])
        for n in stray_names:
            a.write(paths[ITEM_STRAY].parent / n, stray_bytes)
    attempt("a stray file in place of a result", stray)
    # one flipped byte of the same size
    flipped = bytearray(texts[ITEM_FLIP].encode())
    flipped[0] ^= 0x01
    attempt("a flipped byte", lambda a: a.write(paths[ITEM_FLIP], bytes(flipped)))
    # a truncated file and an empty file
    attempt("a truncated file", lambda a: a.write(paths[0], texts[0].encode()[:-1]))
    attempt("an empty file", lambda a: a.write(paths[0], b""))
    if join_path is not None:
        want = array_bytes(texts)
        attempt("a missing agent join blob", lambda a: a.remove(join_path))
        attempt("an altered agent join blob", lambda a: a.write(join_path, want[:-2] + b"x]"))


# --- cases -----------------------------------------------------------------------------

def run_agent(mode, label, join):
    c = make(label, mode)
    c.control(reply={k: t for k, t in enumerate(REPLIES)})
    c.write_plan(plan(tokens(len(REPLIES)), conc=CONCURRENCY, worker="agent", join=join))
    got = c.noko(c.run_argv())
    return c, got


def case_equal_replies_pure_join():
    for mode in BINS:
        c, got = run_agent(mode, "pure-join", "pass")
        v = judge_success(c, "pure join", got, REPLIES, CONCURRENCY)
        if v is None:
            continue
        # The pure join is recomputed: exact length and hash of the independently joined array.
        want = array_bytes(REPLIES)
        ref = cc.sink_ref(v)
        expect(mode, "pure join terminal length", int(ref["size"]) if ref else None, len(want))
        expect(mode, "pure join terminal hash", ref["hash"] if ref else None, hashlib.sha256(want).hexdigest())
        keyed = check_keyed(c, v, "pure join", REPLIES, with_join_blob=False)
        if keyed:
            revalidate(c, v, keyed[0], keyed[1], REPLIES)


def case_equal_replies_agent_join():
    for mode in BINS:
        c, got = run_agent(mode, "agent-join", "agent")
        v = judge_success(c, "agent join", got, REPLIES, CONCURRENCY, agent_join=True)
        if v is None:
            continue
        keyed = check_keyed(c, v, "agent join", REPLIES, with_join_blob=True)
        if keyed:
            revalidate(c, v, keyed[0], keyed[1], REPLIES)


def case_pass_workers_store_no_result():
    for mode in BINS:
        c = make("pass-live", mode)
        items = tokens(len(REPLIES))
        c.write_plan(plan(items, conc=CONCURRENCY, worker="pass", join="pass"))
        # A pure plan is run without a grant: a grant for a pure plan is denied (cli_check.py:181-183).
        v = judge_success(c, "live pass join", c.noko(c.run_argv(grant=False)), items, CONCURRENCY)
        if v is None:
            continue
        want = array_bytes(items)
        ref = cc.sink_ref(v)
        expect(mode, "live pass join terminal length", int(ref["size"]) if ref else None, len(want))
        expect(mode, "live pass join terminal hash", ref["hash"] if ref else None, hashlib.sha256(want).hexdigest())
        expect(mode, "no agent result file for pure workers and join", sorted(p.name for p in stored_files(c)), [])


cc.run_cases(globals())
