#!/usr/bin/env python3
"""Real `noko storage compact` processes over synthetic private databases.

usage: check.py WORK NOKO_CHECKED NOKO_SPEED NOKO_PAUSE

WORK must not exist. Every HOME, TMPDIR and working directory lives below it.
Sizes and page counts are compared with an independent SQLite reading. A
writer that must hold SQLite locks runs in its own process.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

BLOB_BYTES = 524288
SENTINELS = ["first sentinel", "second sentinel"]
PLAN_KEYS = ["path", "bytes", "reclaimable_bytes", "page_count", "freelist_count"]
APPLY_KEYS = ["path", "bytes_before", "bytes_after"]
DATABASE = ".noko/nokoapp/sessions/runtime-message-log.sqlite"
HOLDER = """
import sqlite3, sys
db = sqlite3.connect(sys.argv[1], isolation_level=None)
for statement in sys.argv[2:]:
    db.execute(statement).fetchall()
print("held", flush=True)
sys.stdin.read()
"""


def private_dir(path):
    missing = []
    while not path.exists():
        missing.append(path)
        path = path.parent
    for part in reversed(missing):
        part.mkdir(mode=0o700)
        part.chmod(0o700)


def put(path, data):
    private_dir(path.parent)
    path.write_bytes(data)
    path.chmod(0o600)


def make_store(path, page_size=4096, blob=BLOB_BYTES, journal="delete"):
    private_dir(path.parent)
    db = sqlite3.connect(path, isolation_level=None)
    db.execute(f"PRAGMA page_size={page_size}")
    db.execute(f"PRAGMA journal_mode={journal}")
    db.execute("CREATE TABLE kept(value TEXT)")
    db.executemany("INSERT INTO kept VALUES(?)", [(s,) for s in SENTINELS])
    db.execute("CREATE TABLE gone(value BLOB)")
    db.execute("INSERT INTO gone VALUES(zeroblob(?))", (blob,))
    db.execute("DELETE FROM gone")
    db.close()
    path.chmod(0o600)


def measure(path, scratch):
    """Independent counts, read from a copy so the store is never opened."""
    copy = scratch / "measure.copy"
    data = path.read_bytes()
    copy.write_bytes(data[:18] + b"\x01\x01" + data[20:])
    db = sqlite3.connect(copy)
    pages, free, size = (db.execute(f"PRAGMA {name}").fetchone()[0]
                         for name in ("page_count", "freelist_count", "page_size"))
    db.close()
    copy.unlink()
    return {"path": str(path), "bytes": len(data), "reclaimable_bytes": free * size,
            "page_count": pages, "freelist_count": free}


def sentinels(path):
    db = sqlite3.connect(path)
    assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], path
    values = [row[0] for row in db.execute("SELECT value FROM kept ORDER BY rowid")]
    db.close()
    assert values == SENTINELS, (path, values)


def snapshot(root):
    """Names, modes, sizes, mtimes, link targets and content hashes."""
    out = []
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            st = os.lstat(path)
            body = None
            if os.path.islink(path):
                body = os.readlink(path)
            elif os.path.isfile(path):
                body = hashlib.sha256(Path(path).read_bytes()).hexdigest()
            out.append((path, st.st_mode, st.st_size, st.st_mtime_ns, st.st_nlink, body))
    return sorted(out, key=lambda row: row[0])


def ordered(paths):
    return sorted(paths, key=lambda p: str(p).split("/"))


class Fixture:
    def __init__(self, work, binary):
        self.binary = binary
        self.work = work
        self.home = work / "home"
        self.scratch = work / "scratch"
        self.temp = work / "tmp"
        for d in (self.home, self.scratch, self.temp):
            private_dir(d)
        self.app = self.home / ".noko" / "nokoapp"
        self.tree = work

    def env(self, extra=None):
        env = {"HOME": str(self.home), "TMPDIR": str(self.temp), "PATH": "/nonexistent"}
        env.update(extra or {})
        return env

    def command(self, *args):
        return [str(self.binary), "storage", "compact", *args]

    def run(self, *args, env=None, unchanged=True):
        before = snapshot(self.tree)
        p = subprocess.run(self.command(*args), env=self.env(env), cwd=self.home, capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=60)
        if unchanged:
            assert snapshot(self.tree) == before, f"tree changed by {args}: {p.stderr}"
        return p

    def success(self, *args, **kw):
        p = self.run(*args, **kw)
        assert p.returncode == 0 and p.stderr == b"", (args, p.returncode, p.stderr)
        assert p.stdout.endswith(b"\n"), p.stdout
        return p

    def plan(self, *args, **kw):
        p = self.success(*args, **kw)
        assert p.stdout.count(b"\n") == 1, p.stdout
        value = json.loads(p.stdout)
        assert list(value) == ["applied", "stores"] and value["applied"] is False, value
        assert all(list(row) == PLAN_KEYS for row in value["stores"]), value
        return value["stores"]

    def apply(self, *args):
        p = self.success("--apply", *args, unchanged=False)
        value = json.loads(p.stdout)
        assert list(value) == ["applied", "stores"] and value["applied"] is True, value
        assert all(list(row) == APPLY_KEYS for row in value["stores"]), value
        return value["stores"]

    def refused(self, needle, *args, **kw):
        p = self.run(*args, **kw)
        assert p.returncode == 1 and p.stdout == b"", (args, p.returncode, p.stdout, p.stderr)
        assert p.stderr.startswith(b"noko: error: storage compact: ") and len(p.stderr) < 200, p.stderr
        assert needle.encode() in p.stderr, (needle, p.stderr)
        assert str(self.work).encode() not in p.stderr, p.stderr
        return p


def check_plan_and_apply(f):
    assert f.plan() == []
    assert f.apply() == []
    assert f.success("--output", "text").stdout == b"Compaction plan\n"

    memory = f.app / "memory" / "a.sqlite"
    kv = f.app / "kv" / "b.db"
    cache = f.app / "cache" / "nested" / "c.sqlite"
    database = f.home / DATABASE
    make_store(memory)
    make_store(kv, page_size=1024, blob=70000)
    make_store(cache, page_size=65536, journal="wal")
    make_store(database, page_size=512, blob=4096)
    zero = f.app / "memory" / "zero.db"
    db = sqlite3.connect(zero)
    db.execute("CREATE TABLE kept(value TEXT)")
    db.executemany("INSERT INTO kept VALUES(?)", [(s,) for s in SENTINELS])
    db.commit()
    db.close()
    zero.chmod(0o600)
    # Unrelated files and the database directory's neighbours are never read.
    put(f.app / "memory" / "notes.txt", b"not a database")
    put(f.app / "memory" / "upper.SQLITE", b"not selected")
    put(f.app / "memory" / ".db", b"no stem")
    put(database.parent / "neighbour.sqlite", b"never scanned")

    stores = ordered([memory, kv, cache, database, zero])
    expected = [measure(p, f.scratch) for p in stores]
    assert f.plan() == expected
    assert f.plan() == expected, "a repeated plan differs"
    assert f.plan("--allow-live-vacuum") == expected
    assert [r["reclaimable_bytes"] for r in expected if r["path"] == str(zero)] == [0]
    text = f.success("--output=text").stdout.decode()
    assert text == "Compaction plan\n" + "".join(
        f"{r['path']}: {r['bytes']} bytes, {r['reclaimable_bytes']} reclaimable\n" for r in expected), text

    applied = f.apply()
    assert [r["path"] for r in applied] == [r["path"] for r in expected]
    for before, after in zip(expected, applied):
        path = Path(after["path"])
        assert after["bytes_before"] == before["bytes"], after
        assert after["bytes_after"] == path.stat().st_size, after
        if before["reclaimable_bytes"]:
            assert after["bytes_after"] < after["bytes_before"], after
        sentinels(path)
    left = [p for p in f.app.rglob("*") if p.name.endswith(("-wal", "-shm", "-journal"))]
    assert not left, left
    assert not list(f.temp.iterdir()), "temporary files were left behind"

    text = f.success("--apply", "--output", "text", unchanged=False).stdout.decode()
    assert text.startswith("Compaction applied\n") and f"{memory}: " in text and " -> " in text, text


def check_roots(f):
    base = f.home / "roots"
    one = base / "outer" / "one.sqlite"
    two = base / "outer" / "inner" / 'quote"back\\slash é.db'
    make_store(one)
    make_store(two)
    expected = [measure(p, f.scratch) for p in ordered([one, two])]
    # Relative, attached, repeated and overlapping roots give each file once.
    assert f.plan("--memory-root", "missing", "--memory-root=roots/outer",
                  "--kv-root", str(base / "outer" / "inner"), "--cache-root", str(one)) == expected
    assert f.plan("--memory-root", "roots/absent/deeper", "--kv-root", str(base / "nothing")) == []

    broken = base / "lines" / "line\nbreak.db"
    make_store(broken)
    assert f.plan("--memory-root", str(broken.parent)) == [measure(broken, f.scratch)]
    f.refused("unsafe base path", "--memory-root", str(broken.parent), "--output", "text", "--apply")
    f.refused("unsafe base path", "--memory-root", "roots/outer/../outer")


def check_usage(f):
    for args in (["--apply=true"], ["--allow-live-vacuum=false"], ["extra"], ["--unknown"], ["--memory-root"],
                 ["--memory-root="], ["--kv-root", ""], ["--cache-root", "--apply"], ["--output", "yaml"],
                 ["--max-batch", "1"], ["--abandoned-after-hours", "1"], ["--results-max-age-days", "1"],
                 ["--messages-max-total-bytes", "1"], ["--help", "extra"]):
        p = f.run(*args)
        assert p.returncode == 2 and p.stdout == b"", (args, p.returncode, p.stdout)
        assert p.stderr.startswith(b"noko: error: usage: ") and len(p.stderr) < 200, p.stderr
    for flag in ("-h", "--help"):
        p = f.success(flag, "--apply", env={"HOME": "relative"})
        assert p.stdout.startswith(b"Usage: noko storage compact "), p.stdout
    f.refused("unsafe base path", env={"HOME": "relative"})
    # The object storage verbs keep their own grammar and help.
    for args, code in ((["storage", "--help"], 0), (["storage", "compactx"], 2), (["storage"], 2)):
        p = subprocess.run([str(f.binary), *args], env=f.env(), cwd=f.home, capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=60)
        assert p.returncode == code, (args, p.returncode, p.stderr)
        assert b"compact" not in p.stdout, p.stdout


def check_output_failure(f):
    for output in ("json", "text"):
        read_end, write_end = os.pipe()
        os.close(read_end)
        try:
            p = subprocess.run(f.command("--output", output), env=f.env(), cwd=f.home, stdin=subprocess.DEVNULL,
                               stdout=write_end, stderr=subprocess.PIPE, timeout=60)
        finally:
            os.close(write_end)
        assert p.returncode == 1 and b"writing the result failed" in p.stderr, (p.returncode, p.stderr)


def full_pipe():
    """A pipe that takes nothing more; both ends belong to the caller."""
    read_end, write_end = os.pipe()
    try:
        os.set_blocking(write_end, False)
        for chunk in (b"\0" * 4096, b"\0"):
            try:
                while True:
                    os.write(write_end, chunk)
            except BlockingIOError:
                pass
        os.set_blocking(write_end, True)
    except BaseException:
        try:
            os.close(read_end)
        finally:
            os.close(write_end)
        raise
    return read_end, write_end


def check_output_interrupted(f):
    """A signal while the finished report waits on a full stream: a bounded
    failure, the stream's flags as before and no child left."""
    for output in ("json", "text"):
        for sig in (signal.SIGINT, signal.SIGTERM):
            what = (output, signal.Signals(sig).name)
            read_end, write_end = full_pipe()
            p = None
            try:
                flags = fcntl.fcntl(write_end, fcntl.F_GETFL)
                p = subprocess.Popen(f.command("--output", output), env=f.env(), cwd=f.home,
                                     stdin=subprocess.DEVNULL, stdout=write_end, stderr=subprocess.PIPE)
                end = time.monotonic() + 30
                while not fcntl.fcntl(write_end, fcntl.F_GETFL) & os.O_NONBLOCK:
                    assert time.monotonic() < end and p.poll() is None, ("never delivering", what)
                    time.sleep(0.002)
                p.send_signal(sig)
                # Well inside the delivery's ten second bound, so the signal ended it.
                _, err = p.communicate(timeout=5)
                assert p.returncode == 1 and b"report" in err, (what, p.returncode, err)
                assert fcntl.fcntl(write_end, fcntl.F_GETFL) == flags, ("flags not restored", what)
            finally:
                try:
                    if p is not None:
                        if p.poll() is None:
                            p.kill()
                        p.wait(timeout=60)
                        p.stderr.close()
                finally:
                    try:
                        os.close(read_end)
                    finally:
                        os.close(write_end)


def check_config(f):
    config = f.home / ".config" / "noko" / "config.toml"
    put(config, b"[paths]\n")
    for args in ([], ["--apply"]):
        f.refused("runtime configuration cannot be bound", *args)
    assert f.plan(env={"XDG_CONFIG_HOME": str(f.work / "nothing")}) == []
    f.refused("runtime configuration", env={"XDG_CONFIG_HOME": "relative"})
    config.unlink()
    assert f.plan() == []
    os.symlink(f.work / "missing", config)
    f.refused("runtime configuration")
    config.unlink()


def hold(f, path, *statements):
    holder = subprocess.Popen([sys.executable, "-I", "-c", HOLDER, str(path), *statements],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=f.env())
    assert holder.stdout.readline() == b"held\n"
    return holder


def release(holder):
    holder.stdin.close()
    assert holder.wait(timeout=60) == 0


def check_busy(f):
    store = f.app / "memory" / "busy.sqlite"
    make_store(store)
    expected = [measure(store, f.scratch)]
    holder = hold(f, store, "BEGIN IMMEDIATE")
    try:
        assert f.plan() == expected
        f.refused("database is in use", "--apply")
        f.refused("database is in use", "--apply", "--allow-live-vacuum")
    finally:
        release(holder)
    applied = f.apply("--allow-live-vacuum")
    assert applied[0]["bytes_after"] < applied[0]["bytes_before"], applied
    sentinels(store)


def check_journals(f):
    store = f.app / "memory" / "live.sqlite"
    make_store(store, journal="wal")
    holder = hold(f, store, "INSERT INTO gone VALUES(x'00')")
    try:
        for args in ([], ["--apply"], ["--apply", "--allow-live-vacuum"]):
            f.refused("refused active journal state", *args)
    finally:
        release(holder)
    hot = f.app / "kv" / "hot.db"
    make_store(hot)
    put(Path(f"{hot}-journal"), b"synthetic hot journal")
    f.refused("refused active journal state", "--apply", "--allow-live-vacuum")
    Path(f"{hot}-journal").unlink()


def check_malformed(f):
    good = f.scratch / "good.sqlite"
    make_store(good)
    data = good.read_bytes()
    bad = f.app / "memory" / "bad.sqlite"
    cases = [(b"", "corrupt database"), (b"x" * 4096, "corrupt database"), (data[:len(data) // 2], "corrupt database"),
             (data[:18] + b"\x03\x03" + data[20:], "unsupported journal mode")]
    for body, needle in cases:
        put(bad, body)
        f.refused(needle)
        f.refused(needle, "--apply")
    bad.unlink()


def check_unsafe(f):
    outside = f.work / "outside"
    canary = outside / "canary.sqlite"
    make_store(canary)
    store = f.app / "memory"
    private_dir(store)
    os.symlink(canary, store / "file-link.sqlite")
    os.symlink(outside, store / "dir-link")
    os.symlink(outside, f.app / "kv")
    assert f.plan() == [] and f.apply() == []
    os.symlink(outside, f.home / "alias")
    f.refused("refused unsafe", "--cache-root", "alias/canary.sqlite", "--apply")

    target = store / "one.sqlite"
    make_store(target)
    os.link(target, f.work / "second-name")
    f.refused("refused unsafe", "--apply")
    (f.work / "second-name").unlink()
    target.chmod(0o644)
    f.refused("refused unsafe", "--apply")
    target.chmod(0o600)
    loose = store / "loose"
    loose.mkdir(mode=0o700)
    loose.chmod(0o755)
    f.refused("refused unsafe", "--apply")
    loose.rmdir()
    os.mkfifo(store / "pipe.db", 0o600)
    before = canary.read_bytes(), target.read_bytes()
    p = subprocess.run(f.command("--apply"), env=f.env(), cwd=f.home, capture_output=True,
                       stdin=subprocess.DEVNULL, timeout=60)
    assert p.returncode == 1 and b"refused unsafe" in p.stderr, p.stderr
    assert (canary.read_bytes(), target.read_bytes()) == before


def paused(f, change):
    """Run a test-only apply, change the tree between plan and use."""
    p = subprocess.Popen(f.command("--apply"), env=f.env(), cwd=f.home, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        assert p.stderr.readline() == b"paused\n"
        expected = change()
        out, err = p.communicate(b"x", timeout=60)
    finally:
        p.kill()
    return p.returncode, out, err, expected


def check_swap(f):
    store = f.app / "memory" / "a.sqlite"
    make_store(store)
    original = store.read_bytes()
    canary = f.work / "canary.sqlite"
    make_store(canary)
    moved = f.work / "original.sqlite"

    def swap():
        replacement = f.work / "replacement.sqlite"
        make_store(replacement, page_size=1024)
        body = replacement.read_bytes()
        store.rename(moved)
        replacement.rename(store)
        return body, canary.read_bytes()

    code, out, err, (body, outside) = paused(f, swap)
    assert code == 1 and out == b"" and b"vacuum: store changed, row 1, completed 0" in err, (code, out, err)
    assert store.read_bytes() == body and moved.read_bytes() == original and canary.read_bytes() == outside


def check_partial(f):
    first, second, third = (f.app / "memory" / f"{name}.sqlite" for name in "abc")
    for path in (first, second, third):
        make_store(path)
    size = first.stat().st_size

    def drift():
        db = sqlite3.connect(second)
        db.execute("INSERT INTO gone VALUES(x'00')")
        db.commit()
        db.close()
        return second.read_bytes(), third.read_bytes()

    code, out, err, (changed, untouched) = paused(f, drift)
    assert code == 1 and out == b"" and b"store changed, row 2, completed 1" in err, (code, out, err)
    assert first.stat().st_size < size
    sentinels(first)
    assert second.read_bytes() == changed and third.read_bytes() == untouched


def main():
    work = Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700)
    if len(sys.argv) != 5 or not (sys.argv[2] and sys.argv[4]):
        raise SystemExit("usage: check.py WORK CHECKED SPEED PAUSE (SPEED empty in the default run)")
    checked, speed, pause = (str(Path(a).resolve()) if a else "" for a in sys.argv[2:5])
    cases = [check_plan_and_apply, check_roots, check_usage, check_output_failure, check_output_interrupted,
             check_config,
             check_busy, check_journals, check_malformed, check_unsafe]
    for mode, binary in check_modes.given((("checked", checked), ("speed", speed))):
        for case in cases:
            case(Fixture(work / f"{mode}-{case.__name__}", binary))
        print(f"ok: storage compact CLI {mode}")
    for case in (check_swap, check_partial):
        case(Fixture(work / f"pause-{case.__name__}", pause))
    print("ok: storage compact drift between plan and use")


if __name__ == "__main__":
    main()
