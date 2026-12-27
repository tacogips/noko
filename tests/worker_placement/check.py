#!/usr/bin/env python3
"""Real process acceptance for bounded offline worker placement.

usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO

Design: docs/migration/noko-worker-placement.md. Runs the actual debug and
-o:speed noko executables through `noko worker`. Workers are real child
processes of the same executable. There is no network, provider, credential
or user data. Every batch lives in a private directory under the run scratch.

Checks per executable
  admission   no --allow-native, a bare `__child`, an unknown option and a
              non-fresh root are rejected with exit 2 and a stable reason
  classify    eight document headers give ordered receipts in input order,
              at most two children at once, empty child environment, only
              descriptors 0 to 5, the fixed limits, and charges equal to
              the number of accepted attempts
  inspect     fresh processes leave the complete batch tree unchanged and
              distinguish missing, corrupt and unsupported-version stores
  cancel      a durable request on a finished batch is recorded and repeats
  recovery    a controller and its children are killed during a run, then
              `resume` converges with one receipt per job and no refund
  link        the binary embeds Hako's pinned SQLite

A failed check is printed and the script exits 1. A pass claims only what is
listed here.
"""
import base64
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ARGS = sys.argv[1:]
if len(ARGS) != 2 or not any(ARGS) or not all(os.path.isabs(a) for a in ARGS if a):
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
BINS = check_modes.given({"debug": ARGS[0], "speed": ARGS[1]})
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from odin_paths import build_dir  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="worker-placement-", dir=build_dir(ROOT))))
HOME = WORK / "home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME)}
FORMATS = {"Unknown", "Csv", "Text", "Markdown", "Rtf", "Pdf", "Epub"}

failures = []
checked = 0
live = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL {what}", flush=True)


def headers():
    """Eight items whose names put the input order beyond doubt."""
    samples = [
        ("a-pdf", b"%PDF-1.7\n1 0 obj\n<< >>\nendobj\n"),
        ("b-rtf", b"{\\rtf1\\ansi hello}"),
        ("c-text", b"plain words in a plain file\n"),
        ("d-pdf", b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"),
        ("e-rtf", b"{\\rtf1\\ansi\\deff0 {\\fonttbl}}"),
        ("f-text", b"another line of text\nand a second line\n"),
        ("g-csv", b"id,name\n1,ada\n2,bob\n"),
        ("h-md", b"# Title\n\nSome *markdown* body.\n"),
    ]
    return samples


def stdin_for(samples):
    return json.dumps([{"name": n, "head": base64.b64encode(h).decode()} for n, h in samples]).encode()


def run(exe, args, data=b"", timeout=120):
    proc = subprocess.run([exe, "worker", *args], input=data, capture_output=True, env=ENV, cwd=WORK, timeout=timeout)
    return proc.returncode, proc.stdout, proc.stderr


def unique_json_object(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate JSON field")
    return fields


def parse(out):
    lines = out.decode("utf-8", "replace").splitlines()
    if len(lines) != 1:
        return None
    try:
        return json.loads(lines[0], object_pairs_hook=unique_json_object)
    except ValueError:
        return None


def private_root(name):
    path = WORK / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def tree_digest(root):
    h = hashlib.sha256()
    for path in sorted(Path(root).rglob("*")):
        h.update(str(path.relative_to(root)).encode())
        if path.is_file():
            h.update(path.read_bytes())
    return h.hexdigest()


def expect_reject(exe, label, args, reason, data=b"", *, op=None):
    code, out, err = run(exe, args, data)
    doc = parse(out)
    if op is None:
        check(code == 2 and isinstance(doc, dict) and doc.get("outcome") == "rejected" and doc.get("reason") == reason,
              f"{label}: exit {code} {out[:200]!r} wanted rejected {reason}")
    else:
        expected = {"v": 1, "op": op, "outcome": "rejected", "reason": reason}
        actual_reason = doc.get("reason") if isinstance(doc, dict) else None
        check(code == 2 and doc == expected and type(doc["v"]) is int,
              f"{label}: exit {code}, reason {actual_reason!r}, expected exact {reason!r} rejection")
    check(err == b"", f"{label}: standard error must stay empty")
    return doc


def stage_admission(mode, exe):
    root = private_root(f"{mode}-admit")
    samples = headers()
    expect_reject(exe, f"{mode} no native grant", ["classify", "--root", str(root)], "missing-native-authorization", stdin_for(samples))
    check(not any(root.iterdir()), f"{mode} a denied admission must leave the root empty")
    expect_reject(exe, f"{mode} repeated root", ["classify", "--root", str(root), "--root", str(root), "--allow-native"], "usage")
    expect_reject(exe, f"{mode} unknown option", ["classify", "--root", str(root), "--allow-native", "--fast"], "usage")
    expect_reject(exe, f"{mode} relative root", ["classify", "--root", "relative", "--allow-native"], "root-not-private", stdin_for(samples))
    expect_reject(exe, f"{mode} bad json", ["classify", "--root", str(root), "--allow-native"], "input is not one closed JSON array", b"not json")
    expect_reject(exe, f"{mode} unknown command", ["frobnicate"], "usage")
    open_root = private_root(f"{mode}-open")
    wide = WORK / f"{mode}-wide"
    wide.mkdir(mode=0o755)
    os.chmod(wide, 0o755)
    expect_reject(exe, f"{mode} root not private", ["classify", "--root", str(wide), "--allow-native"], "root-not-private", stdin_for(samples))
    (open_root / "stray").write_bytes(b"x")
    expect_reject(exe, f"{mode} root not fresh", ["classify", "--root", str(open_root), "--allow-native"], "root-not-fresh", stdin_for(samples))
    # The private entry never runs outside a controller.
    proc = subprocess.run([exe, "worker", "__child"], input=b"", capture_output=True, env=ENV, cwd=WORK, timeout=60)
    check(proc.returncode != 0, f"{mode} a bare __child must fail")
    check(b"__child" not in subprocess.run([exe, "worker", "--help"], capture_output=True, env=ENV, timeout=60).stdout,
          f"{mode} help must not list the private entry")


def stage_classify(mode, exe):
    root = private_root(f"{mode}-batch")
    samples = headers()
    code, out, err = run(exe, ["classify", "--root", str(root), "--allow-native"], stdin_for(samples))
    doc = parse(out)
    check(code == 0 and doc is not None, f"{mode} classify exit {code}: {out[:300]!r} {err[:200]!r}")
    if doc is None:
        return None
    check(doc["v"] == 1 and doc["op"] == "classify" and doc["outcome"] == "complete", f"{mode} classify outcome {doc.get('outcome')}")
    jobs = doc["jobs"]
    if doc.get("outcome") != "complete" or not all("format" in j for j in jobs):
        print(f"{mode} batch did not complete: reason {doc.get('reason')!r} {json.dumps(doc)[:1500]}", flush=True)
        return None
    check([j["name"] for j in jobs] == [n for n, _ in samples], f"{mode} jobs are not in input order")
    check(all(j["state"] == "done" and j["format"] in FORMATS and len(j["sha256"]) == 64 for j in jobs), f"{mode} every job needs a done receipt")
    wanted = {"a-pdf": "Pdf", "d-pdf": "Pdf", "b-rtf": "Rtf", "e-rtf": "Rtf"}
    check(all(j["format"] == wanted[j["name"]] for j in jobs if j["name"] in wanted), f"{mode} detected formats differ from the headers")
    check(all(j["attempts"] >= 1 and j["charged"] >= 1 and j["charged"] <= j["attempts"] for j in jobs), f"{mode} charges outside attempts")
    check(doc["charges"] == sum(j["charged"] for j in jobs) and doc["launches"] == sum(j["attempts"] for j in jobs), f"{mode} totals differ from the jobs")
    check(doc["pending"] == {"stop": 0, "ack": 0}, f"{mode} deliveries still pending {doc['pending']}")
    check(1 <= doc["peak_children"] <= 2, f"{mode} peak children {doc['peak_children']}")
    check(doc["peak_children"] == 2, f"{mode} two children were never live together")
    kids = doc["children"]
    check(len(kids) >= len(samples), f"{mode} evidence for {len(kids)} children")
    check(len({k["pid"] for k in kids}) == len(kids), f"{mode} child pids are not distinct")
    check(all(k["pid"] > 1 for k in kids), f"{mode} child pids")
    parents = {k["ppid"] for k in kids}
    check(len(parents) == 1 and not parents & {k["pid"] for k in kids} and 1 not in parents,
          f"{mode} every child must report the one controller as parent {parents}")
    check(all(k["env"] == 0 for k in kids), f"{mode} a child saw an environment")
    check(all(set(k["fds"]) == {0, 1, 2, 3, 4, 5} for k in kids), f"{mode} child descriptors {[k['fds'] for k in kids][:2]}")
    check(all((k["cpu"], k["nofile"], k["fsize"], k["core"]) == (10, 32, 65536, 0) for k in kids), f"{mode} child limits")
    text = out.decode()
    check(str(root) not in text and "%PDF" not in text and "rtf1" not in text, f"{mode} report leaks a path or an input")
    return root, doc


def tree_snapshot(root):
    """Capture identities and contents without following links."""
    entries = {}

    def visit(path):
        info = path.lstat()
        digest = None
        if stat.S_ISREG(info.st_mode):
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
        elif not stat.S_ISDIR(info.st_mode):
            raise ValueError(f"{root.name}: unexpected file type at {path.relative_to(root)}")
        entries[path.relative_to(root).as_posix()] = (
            info.st_mode, info.st_size, digest, (info.st_dev, info.st_ino),
        )
        if stat.S_ISDIR(info.st_mode):
            for child in sorted(path.iterdir()):
                visit(child)

    visit(root)
    return dict(sorted(entries.items()))


def require_fixture(condition, root, what):
    if not condition:
        raise ValueError(f"{root.name} inspect fixture: {what}")


def require_closed_store(root):
    for suffix in ("-journal", "-wal", "-shm"):
        require_fixture(not os.path.lexists(root / f"state.db{suffix}"), root, f"state.db{suffix} present")


def connect_db(root, mode):
    return closing(sqlite3.connect(f"{(root / 'state.db').as_uri()}?mode={mode}", uri=True))


def read_batch(root):
    require_closed_store(root)
    with connect_db(root, "ro") as db:
        ok = db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        require_fixture(ok, root, "SQLite integrity_check did not return ok")
        schema = db.execute("SELECT * FROM sqlite_schema ORDER BY type, name").fetchall()
        batch = db.execute("SELECT * FROM batch ORDER BY id").fetchall()
        kinds = db.execute("SELECT id, typeof(version) FROM batch ORDER BY id").fetchall()
        require_fixture(kinds == [(1, "integer")], root, "expected one batch with id 1 and an integer version")
        tables = {
            "batch": batch,
            "job": db.execute("SELECT * FROM job ORDER BY idx").fetchall(),
            "slot": db.execute("SELECT * FROM slot ORDER BY slot").fetchall(),
            "outbox": db.execute("SELECT * FROM outbox ORDER BY idx, attempt, gen, kind").fetchall(),
        }
    require_closed_store(root)
    return schema, tables


def non_database_entries(snapshot):
    entries = snapshot.copy()
    entries.pop("state.db", None)
    # Unlinking a directory entry can change the root directory's size.
    mode, _, digest, identity = entries["."]
    entries["."] = (mode, None, digest, identity)
    return entries


def inspect_fixtures(mode, root, source):
    schema, tables = read_batch(root)
    require_fixture(tree_snapshot(root) == source, root, "independent SQLite read changed the source")
    missing, broken, unsupported = copies = [
        WORK / f"{mode}-{case}" for case in ("missing-db", "broken", "unsupported")
    ]
    copied = {}
    identities = {entry[-1] for entry in source.values()}
    source_contents = {name: entry[:-1] for name, entry in source.items()}
    for copy in copies:
        shutil.copytree(root, copy, symlinks=True)
        snapshot = tree_snapshot(copy)
        require_fixture(stat.S_IMODE(snapshot["."][0]) == 0o700, copy, "root mode must be 0700")
        require_fixture(stat.S_IMODE(snapshot["state.db"][0]) == 0o600, copy, "state.db mode must be 0600")
        require_fixture({name: entry[:-1] for name, entry in snapshot.items()} == source_contents,
                        copy, "copy differs from source")
        copy_ids = {entry[-1] for entry in snapshot.values()}
        require_fixture(identities.isdisjoint(copy_ids), copy, "copy shares a filesystem identity")
        identities.update(copy_ids)
        copied[copy] = snapshot

    (missing / "state.db").unlink()
    require_fixture(not os.path.lexists(missing / "state.db"), missing, "state.db still exists")

    header = b"this is not a database at all"
    with (broken / "state.db").open("r+b") as stream:
        stream.seek(0)
        stream.write(header)
    original = (root / "state.db").read_bytes()
    require_fixture((broken / "state.db").read_bytes() == header + original[len(header):],
                    broken, "expected only the header overwrite")
    with connect_db(broken, "ro") as db:
        try:
            db.execute("SELECT * FROM batch").fetchall()
        except sqlite3.DatabaseError as error:
            require_fixture(error.sqlite_errorcode == sqlite3.SQLITE_NOTADB, broken,
                            f"expected SQLITE_NOTADB, got {error.sqlite_errorname}")
        else:
            require_fixture(False, broken, "SQLite read accepted the damaged header")

    batch = tables["batch"][0]
    version = 2 if batch[1] == 1 else 1
    with connect_db(unsupported, "rw") as db:
        updated = db.execute("UPDATE batch SET version = ? WHERE id = 1", (version,))
        require_fixture(updated.rowcount == 1, unsupported, "version update must affect exactly one row")
        db.commit()
    new_schema, new_tables = read_batch(unsupported)
    expected = dict(tables, batch=[(batch[0], version, *batch[2:])])
    require_fixture(new_schema == schema and new_tables == expected, unsupported,
                    "SQLite schema or rows differ beyond batch.version")

    for copy, reason in zip(copies, ("missing", "corrupt", "unsupported-version")):
        require_closed_store(copy)
        snapshot = tree_snapshot(copy)
        require_fixture(non_database_entries(snapshot) == non_database_entries(copied[copy]),
                        copy, "non-database entries changed")
        yield copy, reason, snapshot


@contextmanager
def unchanged_tree(root, baseline, label):
    check(tree_snapshot(root) == baseline, f"{label}: tree differs before inspection")
    try:
        yield
    finally:
        check(tree_snapshot(root) == baseline, f"{label}: tree differs after inspection")


def stage_inspect(mode, exe, root, first):
    source = tree_snapshot(root)
    digest = tree_digest(root)
    for attempt in (1, 2):
        label = f"{mode} inspect complete pass {attempt}"
        with unchanged_tree(root, source, label):
            code, out, _ = run(exe, ["inspect", "--root", str(root)])
        check(tree_digest(root) == digest, f"{label}: batch root digest changed")
        doc = parse(out)
        check(code == 0 and isinstance(doc, dict) and doc.get("op") == "inspect" and doc.get("outcome") == "complete",
              f"{label}: exit {code} {out[:200]!r}")
        if isinstance(doc, dict):
            check(doc.get("jobs") == first["jobs"], f"{label}: jobs differ from the run report")
            check(doc.get("batch") == first["batch"] and doc.get("pending") == {"stop": 0, "ack": 0},
                  f"{label}: batch or pending differs")
            for field in ("charges", "launches", "revision", "epoch"):
                check(doc.get(field) == first[field], f"{label}: {field} differs from the run report")
            check(doc.get("children") == [] and doc.get("peak_children") == 0, f"{label}: unexpected children")

    empty = private_root(f"{mode}-missing")
    fixtures = [(empty, "missing", tree_snapshot(empty)), *inspect_fixtures(mode, root, source)]
    for copy, reason, baseline in fixtures:
        for attempt in (1, 2):
            label = f"{mode} inspect {copy.name.removeprefix(mode + '-')} pass {attempt}"
            with unchanged_tree(copy, baseline, label):
                expect_reject(exe, label, ["inspect", "--root", str(copy)], reason, op="inspect")
    check(tree_snapshot(root) == source and tree_digest(root) == digest,
          f"{mode} inspect fixtures changed the original batch root")


def stage_cancel(mode, exe, root):
    code, out, _ = run(exe, ["cancel", "--root", str(root)])
    doc = parse(out)
    check(code == 0 and doc is not None and doc["cancel_requested"] is True, f"{mode} cancel {code} {out[:200]!r}")
    code, out, _ = run(exe, ["cancel", "--root", str(root)])
    again = parse(out)
    check(code == 0 and again is not None and again["jobs"] == doc["jobs"], f"{mode} a repeated cancel changed the jobs")
    check(all(j["state"] == "done" for j in doc["jobs"]), f"{mode} cancel must not undo a published receipt")
    expect_reject(exe, f"{mode} cancel without store", ["cancel", "--root", str(private_root(f"{mode}-cancel-none"))], "store-unavailable")


def stage_recovery(mode, exe):
    root = private_root(f"{mode}-recover")
    samples = headers()
    proc = subprocess.Popen([exe, "worker", "classify", "--root", str(root), "--allow-native"], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=WORK, start_new_session=True)
    live.append(proc)
    proc.stdin.write(stdin_for(samples))
    proc.stdin.close()
    # Loss is injected at a confirmed committed point. The read-only inspect command
    # must report a durable launch before the kill. An empty or half created store
    # never counts, so the kill cannot land at the creation of the file.
    committed = None
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline and proc.poll() is None:
        code, out, _ = run(exe, ["inspect", "--root", str(root)])
        seen = parse(out)
        if code == 0 and seen is not None and seen.get("launches", 0) >= 1:
            committed = seen
            break
        time.sleep(0.005)
    check(committed is not None, f"{mode} no durable launch was observed before the kill")
    # The controller and its children share one session. Kill all of them at once.
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin refuses killpg once the leader has exited and only a reaped
        # zombie group remains. Any other cause leaves the leader running, which
        # the bounded wait below turns into a failure.
        if proc.poll() is None:
            proc.kill()
    proc.wait(timeout=30)
    proc.stdout.read()
    proc.stderr.read()
    live.remove(proc)
    if committed is None:
        return
    code, out, _ = run(exe, ["inspect", "--root", str(root)])
    killed = parse(out)
    check(code == 0 and killed is not None and killed["launches"] >= committed["launches"], f"{mode} the committed state is not readable after the kill {out[:200]!r}")
    check(killed is not None and killed["outcome"] != "complete", f"{mode} the batch finished before the kill took effect")
    code, out, err = run(exe, ["resume", "--root", str(root), "--allow-native"])
    doc = parse(out)
    check(code == 0 and doc is not None and doc["outcome"] == "complete", f"{mode} resume {code} {out[:300]!r} {err[:200]!r}")
    if doc is None:
        return
    jobs = doc.get("jobs")
    if jobs is None:
        check(False, f"{mode} resume report has no jobs {json.dumps(doc)[:300]}")
        return
    check([j["name"] for j in jobs] == [n for n, _ in samples] and all(j["state"] == "done" for j in jobs), f"{mode} resume left unfinished jobs")
    check(doc["charges"] == sum(j["charged"] for j in jobs), f"{mode} charges differ after recovery")
    check(doc["epoch"] >= 1 and doc["pending"] == {"stop": 0, "ack": 0}, f"{mode} recovery epoch or pending")
    again = run(exe, ["resume", "--root", str(root), "--allow-native"])
    check(again[0] == 0 and parse(again[1]) is not None and parse(again[1])["jobs"] == jobs, f"{mode} a second resume changed the receipts")
    code, out, _ = run(exe, ["inspect", "--root", str(root)])
    check(code == 0 and parse(out) is not None and parse(out)["jobs"] == jobs, f"{mode} inspect differs after recovery")


def stage_link(mode, exe):
    import check_link
    try:
        check_link.check(exe, ROOT)
    except AssertionError as e:
        check(False, f"{mode} link: {e}")


def main():
    try:
        for mode, exe in BINS.items():
            print(f"== {mode} {exe}", flush=True)
            check(os.access(exe, os.X_OK), f"{mode} executable missing")
            stage_admission(mode, exe)
            done = stage_classify(mode, exe)
            if done is not None:
                root, doc = done
                stage_inspect(mode, exe, root, doc)
                stage_cancel(mode, exe, root)
            stage_recovery(mode, exe)
            stage_link(mode, exe)
            import lease
            lease.run(exe, WORK)
    finally:
        for proc in live:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        shutil.rmtree(WORK, ignore_errors=True)
    if failures:
        print(f"{len(failures)} of {checked} worker placement checks failed", file=sys.stderr)
        return 1
    print(f"worker placement: {checked} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
