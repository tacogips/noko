#!/usr/bin/env python3
"""Black-box gate for `noko session events ID --store ROOT [--after N] [--limit N]`.

    .raven/raven builds run -- python -B tests/session_events/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a debug and a speed
build). Real durable runs use synthetic local nodes only: no provider, no
network, no user state. The expected rows are decoded here from the pinned
on-disk layout (144-byte header, 1088-byte frames with the body at frame
offset 14, 80-byte seal), independently of the Odin source. Scratch lives under
RAVEN_RUN_DIR and nothing outside it is written.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

HEADER, FRAME, SEAL = 144, 1088, 80
MAX_REVISION = 4096
CANARY = "CANARY-PROMPT-SENTINEL-77c1"
OPS = ["reserve", "dispatch", "progress", "complete", "stop", "poll", "recover"]
OUTCOMES = [None, "success", "failed", "internal", "out_of_memory", "cancelled", "timeout", "lost"]
CAUSES = [None, "succeeded", "failed", "step_limit", "timeout", "cancelled", "stalled", "ambiguous",
          "exhausted", "internal", "out_of_memory"]
WORKFLOW = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": CANARY}, {"id": "copy", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "copy"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["left", "right", "third"], "concurrency": 2}}}],
}

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="session-events.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, timeout=60):
    p = subprocess.run([str(binary), *map(str, args)], capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_mode & 0o7777, st.st_mtime_ns)
            else:
                seen[rel] = ("file", st.st_mode & 0o7777, st.st_ino, st.st_mtime_ns,
                             hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def le(data):
    return int.from_bytes(data, "little")


def decode_journal(path):
    """Expected rows, decoded independently from the pinned layout."""
    raw = Path(path).read_bytes()
    assert (len(raw) - HEADER - SEAL) % FRAME == 0
    frames = (len(raw) - HEADER - SEAL) // FRAME
    rows = []
    for i in range(frames):
        body = raw[HEADER + i * FRAME + 14: HEADER + i * FRAME + 1056]
        revision = le(body[80:88])
        op = body[96]
        keyed = op in (1, 2, 3)
        rows.append({
            "revision": str(revision), "kind": OPS[op],
            "serial": str(le(body[177:181])) if keyed else None,
            "attempt": str(le(body[193:201])) if keyed else None,
            "outcome": OUTCOMES[body[201]] if body[201] else None,
            "cause": CAUSES[body[597 + 80]] if body[597 + 80] else None,
        })
    return rows, frames + 1


def expected_page(rows, head, run_id, after, limit):
    base = max(1, after)
    chosen = rows[base - 1: base - 1 + limit]
    last = int(chosen[-1]["revision"]) if chosen else after
    return {"sessionId": str(run_id), "headRevision": str(head), "nextAfter": str(last),
            "hasMore": base + len(chosen) < head, "events": chosen}


def new_store(binary, name, run_id):
    suite = RUN / f"suite-{Path(binary).parent.name}"
    suite.mkdir(mode=0o700, exist_ok=True)
    store = suite / name
    store.mkdir(mode=0o700)
    wf = suite / f"{name}.json"
    wf.write_text(json.dumps(WORKFLOW))
    code, _, err = cli(binary, ["workflow", "run", "--store", store, "--run-id", run_id, wf])
    check(code == 0 and err == "", f"{name}: durable run exit {code} {err!r}")
    return store


def journal_of(store, run_id):
    return Path(store) / f"{run_id:016x}" / "journal"


def events(binary, store, run_id, *tail):
    return cli(binary, ["session", "events", run_id, "--store", store, *tail])


def writable(path):
    os.chmod(path, 0o600)
    return path


def clone(store, name):
    dst = Path(store).parent / name
    shutil.copytree(store, dst, symlinks=True)
    return dst


def decode_ok_receipt(path):
    data = Path(path).read_bytes()
    return len(data) == 765 and hashlib.sha256(data[:733]).digest() == data[733:]


def mutate(path, offset, xor=0xFF):
    writable(path)
    with open(path, "r+b") as f:
        f.seek(offset)
        b = f.read(1)
        f.seek(offset)
        f.write(bytes([b[0] ^ xor]))


def fresh_equal(binary, store, run_id, label):
    """Failure leaves stdout empty and exits 1 with the fixed diagnostic."""
    code, out, err = events(binary, store, run_id)
    check(code == 1 and out == "" and err == "noko session: error: confirmed events unavailable\n", f"{label}: exit {code} out {out!r} err {err!r}")


def run_binary(binary):
    tag = Path(binary).parent.name
    rid = 7
    store = new_store(binary, "a", rid)
    rows, head = decode_journal(journal_of(store, rid))
    check(head >= 6, f"{tag}: journal head {head} is too short for paging")
    before = tree(store)

    # Default page and explicit pages in several limits and offsets.
    for after, limit in [(0, 32), (0, 1), (1, 1), (2, 2), (head - 1, 1), (head, 1), (head, 64), (0, 64), (3, 5)]:
        tail = ["--after", after, "--limit", limit]
        code, out, err = events(binary, store, rid, *tail)
        want = expected_page(rows, head, rid, after, limit)
        check(code == 0 and err == "" and out.endswith("\n") and json.loads(out) == want, f"{tag}: page after {after} limit {limit}")
        check(out == json.dumps(want, separators=(",", ":")) + "\n", f"{tag}: compact output after {after} limit {limit}")
    code, out, err = events(binary, store, rid)
    check(code == 0 and json.loads(out) == expected_page(rows, head, rid, 0, 32), f"{tag}: defaults")
    check(list(json.loads(out).keys()) == ["sessionId", "headRevision", "nextAfter", "hasMore", "events"], f"{tag}: key order")

    # Successive limit-one pages walk the committed order without gaps.
    seen, cursor = [], 0
    for _ in range(head + 2):
        code, out, _ = events(binary, store, rid, "--after", cursor, "--limit", 1)
        page = json.loads(out)
        seen += page["events"]
        if not page["hasMore"]:
            break
        cursor = int(page["nextAfter"])
    check(seen == rows, f"{tag}: limit-one pages equal the committed order")
    check(json.loads(events(binary, store, rid, "--after", head)[1])["events"] == [], f"{tag}: final page empty")

    # Argument boundaries. All exit 2 with empty stdout before any read.
    store_s = str(store)
    for args in [
        [], ["events"], ["events", str(rid)], ["events", "0", "--store", store_s], ["events", "07", "--store", store_s],
        ["events", "+7", "--store", store_s], ["events", str(rid), "--store", "relative"],
        ["events", str(rid), "--store", store_s, "--after"], ["events", str(rid), "--store", store_s, "--limit", "0"],
        ["events", str(rid), "--store", store_s, "--limit", "65"], ["events", str(rid), "--store", store_s, "--after", "4097"],
        ["events", str(rid), "--store", store_s, "--after", "-1"], ["events", str(rid), "--store", store_s, "--after", "01"],
        ["events", str(rid), "--store", store_s, "--after", "18446744073709551616"],
        ["events", str(rid), "--store", store_s, "--limit", "18446744073709551615"],
        ["events", str(rid), "--store", store_s, "--after", "1", "--after", "2"],
        ["events", str(rid), "--store", store_s, "--limit", "1", "--limit", "2"],
        ["events", str(rid), "--store", store_s, "--bogus", "1"],
        ["events", str(rid), "--store", store_s, "--after", "1", "--limit", "1", "extra"],
        ["events", "18446744073709551616", "--store", store_s],
    ]:
        code, out, err = cli(binary, ["session", *args])
        check(code == 2 and out == "" and err == "noko session: error: usage\n", f"{tag}: argv {args[1:]} exit {code} {err!r}")
    # Valid bounds that read as unavailable, not as usage errors.
    for args in [["--after", str(MAX_REVISION)], ["--after", str(head + 1)], ["--limit", "64"]]:
        code, out, err = events(binary, store, rid, *args)
        ok = code == 0 if "--limit" in args else code == 1 and out == ""
        check(ok, f"{tag}: bound {args} exit {code}")
    code, out, _ = events(binary, store, 18446744073709551615)
    check(code == 1 and out == "", f"{tag}: maximum id is unavailable, not usage")

    # Redaction.
    code, out, _ = events(binary, store, rid, "--limit", 64)
    check(CANARY not in out and str(store) not in out and "journal" not in out, f"{tag}: redacted output")

    # Status is unchanged next to events.
    code, out, err = cli(binary, ["session", "status", rid, "--store", store, "--output", "json"])
    check(code == 0 and json.loads(out)["session"]["revision"] == str(head), f"{tag}: status unchanged")

    # Store immutability across every read above.
    check(tree(store) == before, f"{tag}: store is byte, inode, mode and mtime identical after reads")

    # Missing store, run and lock never create anything.
    ghost = RUN / f"ghost-{tag}"
    code, out, _ = events(binary, ghost, rid)
    check(code == 1 and out == "" and not ghost.exists(), f"{tag}: missing root")
    code, out, _ = events(binary, store, 99)
    check(code == 1 and out == "" and tree(store) == before, f"{tag}: missing run")

    # Corruption anywhere in the selected journal rejects even an empty request.
    j = lambda s: journal_of(s, rid)  # noqa: E731
    size = j(store).stat().st_size
    cases = {
        "damaged-last-frame": lambda s: mutate(j(s), HEADER + (head - 2) * FRAME + 40),
        "damaged-first-frame": lambda s: mutate(j(s), HEADER + 40),
        "damaged-seal": lambda s: mutate(j(s), size - 10),
        "damaged-header": lambda s: mutate(j(s), 20),
        "truncated": lambda s: os.truncate(writable(j(s)), size - FRAME),
        "junk-appended": lambda s: open(writable(j(s)), "ab").write(b"x"),
        "empty": lambda s: os.truncate(writable(j(s)), 0),
        "journal-removed": lambda s: os.unlink(j(s)),
        "receipt-checksum": lambda s: mutate(Path(s) / f"h-{rid:016x}" / "receipt", (Path(s) / f"h-{rid:016x}" / "receipt").stat().st_size - 1),
        "receipt-chain": lambda s: mutate(Path(s) / f"h-{rid:016x}" / "receipt", 40),
        "receipt-removed": lambda s: os.unlink(Path(s) / f"h-{rid:016x}" / "receipt"),
        "binding-damaged": lambda s: mutate(Path(s) / f"h-{rid:016x}" / "binding", 30),
    }
    for name, edit in cases.items():
        copy = clone(store, f"bad-{name}")
        edit(copy)
        for tail in ([], ["--after", str(head)], ["--limit", "1"]):
            code, out, err = events(binary, copy, rid, *tail)
            check(code == 1 and out == "" and "CANARY" not in err, f"{tag}: {name} {tail} exit {code} out {out!r}")

    # Receipts with a recomputed valid checksum still need the journal to agree.
    # Offsets: revision 240, chain 248, terminal revision 360, terminal cause 368.
    receipt_of = lambda s: Path(s) / f"h-{rid:016x}" / "receipt"  # noqa: E731
    good = receipt_of(store).read_bytes()
    check(len(good) == 765 and hashlib.sha256(good[:733]).digest() == good[733:], f"{tag}: receipt layout")
    terminal_rev = le(good[360:368])
    check(le(good[240:248]) == head and terminal_rev == head, f"{tag}: receipt carries the head revision")

    def restamp(edit):
        def run(s):
            data = bytearray(good)
            edit(data)
            data[733:] = hashlib.sha256(bytes(data[:733])).digest()
            Path(writable(receipt_of(s))).write_bytes(bytes(data))
        return run

    def with_revision(delta):
        def edit(d):
            d[240:248] = (head + delta).to_bytes(8, "little")
            d[360:368] = (head + delta).to_bytes(8, "little")
        return edit

    def flip(offset):
        def edit(d):
            d[offset] ^= 0x01
        return edit

    restamped = {
        "valid-receipt-older-than-journal": restamp(with_revision(-1)),
        "valid-receipt-newer-than-sealed-journal": restamp(with_revision(1)),
        "valid-receipt-other-chain": restamp(flip(248)),
        "valid-receipt-other-terminal-cause": restamp(flip(368)),
    }
    for name, edit in restamped.items():
        copy = clone(store, f"restamp-{name}")
        edit(copy)
        check(decode_ok_receipt(receipt_of(copy)), f"{tag}: {name} is a checksum-valid receipt")
        for tail in ([], ["--limit", "1"], ["--after", str(head)]):
            code, out, err = events(binary, copy, rid, *tail)
            check(code == 1 and out == "" and err == "noko session: error: confirmed events unavailable\n",
                  f"{tag}: {name} {tail} exit {code} out {out!r} err {err!r}")

    # A held writer lock on the root never changes a read or the store.
    held = clone(store, "held")
    fd = os.open(held / "owner.lock", os.O_RDWR | os.O_CREAT, 0o600)
    held_before = tree(held)
    if fd is not None:
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            for after, limit in [(0, 32), (2, 2), (head, 1)]:
                code, out, err = events(binary, held, rid, "--after", after, "--limit", limit)
                check(code == 0 and err == "" and json.loads(out) == expected_page(rows, head, rid, after, limit),
                      f"{tag}: read under a held writer lock after {after} limit {limit}")
        finally:
            os.close(fd)
        check(tree(held) == held_before, f"{tag}: a read under a held writer lock leaves the store identical")

    # Journal content swapped for same-size bytes from another run never matches.
    other_b = new_store(binary, "c", 9)
    swap_j = clone(store, "swap-journal")
    shutil.copyfile(journal_of(other_b, 9), writable(j(swap_j)))
    fresh_equal(binary, swap_j, rid, f"{tag}: journal of another run")
    swap_b = clone(store, "swap-binding")
    shutil.copyfile(Path(other_b) / f"h-{9:016x}" / "binding", writable(Path(swap_b) / f"h-{rid:016x}" / "binding"))
    fresh_equal(binary, swap_b, rid, f"{tag}: binding of another run")

    # A receipt from another run never selects this journal.
    other = new_store(binary, "b", 8)
    swapped = clone(store, "swap")
    src = Path(other) / f"h-{8:016x}" / "receipt"
    dst = writable(Path(swapped) / f"h-{rid:016x}" / "receipt")
    shutil.copyfile(src, dst)
    fresh_equal(binary, swapped, rid, f"{tag}: foreign receipt")
    # An intact second run is still readable and distinct.
    rows8, head8 = decode_journal(journal_of(other, 8))
    code, out, _ = events(binary, other, 8, "--limit", 64)
    check(code == 0 and json.loads(out) == expected_page(rows8, head8, 8, 0, 64), f"{tag}: second run page")

    # The typed public API from an outside package over the same real stores.
    consumer = os.environ.get("NOKO_EVENTS_CONSUMER", "")
    check(os.access(consumer, os.X_OK), f"{tag}: the external consumer binary is required")
    if os.access(consumer, os.X_OK):
        pre = tree(store)
        p = subprocess.run([consumer, "--real-store", str(store), str(rid), str(head), "ok"], capture_output=True, env=ENV, cwd=RUN, timeout=60)
        check(p.returncode == 0 and p.stderr == b"", f"{tag}: consumer on a committed store exit {p.returncode} {p.stderr!r}")
        wants = [(0, 32), (0, 1), (1, 1), (2, 2), (head - 1, 1), (head, 1), (head, 64), (0, 64), (3, 5)]
        want = "".join(json.dumps(expected_page(rows, head, rid, a, n), separators=(",", ":")) + "\n" for a, n in wants)
        check(p.stdout.decode() == want, f"{tag}: consumer pages equal the committed order")
        check(tree(store) == pre, f"{tag}: the consumer leaves the store identical")
        for name in ("damaged-last-frame", "damaged-seal", "truncated"):
            p = subprocess.run([consumer, "--real-store", str(Path(store).parent / f"bad-{name}"), str(rid), str(head), "bad"],
                               capture_output=True, env=ENV, cwd=RUN, timeout=60)
            check(p.returncode == 0 and p.stdout == b"" and p.stderr == b"", f"{tag}: consumer late corruption {name} exit {p.returncode} {p.stderr!r}")

    # A symlinked journal is never followed.
    linked = clone(store, "link")
    target = RUN / f"target-{tag}"
    shutil.copyfile(j(linked), target)
    os.unlink(j(linked))
    os.symlink(target, j(linked))
    fresh_equal(binary, linked, rid, f"{tag}: symlinked journal")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    for b in binaries:
        if not os.access(b, os.X_OK):
            sys.exit(f"missing binary {b}")
        run_binary(b)
    shutil.rmtree(RUN, ignore_errors=True)
    print(f"session-events: {CHECKED[0]} checks, {len(FAILURES)} failures")
    sys.exit(1 if FAILURES else 0)


main()
