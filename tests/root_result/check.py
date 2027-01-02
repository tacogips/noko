"""Real CLI checks of `noko session result ID --store ROOT`.

Usage: python check.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_SCRATCH_DIR

Seeds private synthetic stores with the production writer and the offline
Claude fixture, then runs fresh processes of the given binary. Expected bytes
come from the workflow text written in prepare.py. Captured data is never
printed. Standard library only.
"""
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_SCRATCH_DIR")
BIN = sys.argv[1]
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/root_result"))
import prepare  # noqa: E402

ENV = {"PATH": "/usr/bin:/bin"}
USAGE = b"noko session: error: usage\n"
UNAVAILABLE = b"noko session: error: result unavailable\n"
WRITE_FAILED = b"noko session: error: write failed\n"
FAILS = []
CHECKED = 0


def check(cond, what):
    global CHECKED
    CHECKED += 1
    if not cond:
        FAILS.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, stdout=subprocess.PIPE):
    return subprocess.run([BIN, *map(str, args)], stdout=stdout, stderr=subprocess.PIPE, env=ENV, timeout=60)


def image(root):
    """Names, identities, modes, owners, links, sizes, times and content hashes."""
    rows = []
    for p in [root, *sorted(root.rglob("*"))]:
        info = p.lstat()
        digest = hashlib.sha256(p.read_bytes()).hexdigest() if stat.S_ISREG(info.st_mode) else ""
        rows.append((str(p.relative_to(root)), info.st_ino, info.st_mode, info.st_uid, info.st_nlink,
                     info.st_size, info.st_mtime_ns, digest))
    return rows


def denied(args, code, message, what):
    r = run(args)
    check(r.returncode == code and r.stdout == b"" and r.stderr == message, f"{what}: exit {r.returncode}")


fx = prepare.Fixture(BIN, sys.argv[2])
fx.build()
S = fx.stores
IDS = fx.ids


def result(name):
    return run(["session", "result", IDS[name], "--store", S[name]])


# Exact bytes for every kind, twice (reopen), against the independent oracle and the status sink.
for name in ("literal", "pass", "agent", "join", "agents"):
    before = image(S[name])
    want = fx.expected[name]
    status = subprocess.run([BIN, "workflow", "status", "--store", str(S[name]), "--run-id", str(IDS[name])],
                            capture_output=True, text=True, env=ENV, timeout=60)
    sink = json.loads(status.stdout)["terminal"]["sink"]
    check(sink["hash"] == hashlib.sha256(want).hexdigest() and int(sink["size"]) == len(want), f"{name}: declared sink matches the oracle")
    for attempt in range(2):
        r = result(name)
        check(r.returncode == 0 and r.stdout == want and r.stderr == b"", f"{name}: exact bytes, attempt {attempt}")
    check(image(S[name]) == before, f"{name}: stable tree before and after")
check(len(fx.expected["join"]) > 4096, "join result is larger than one text item")
check(b"\xe2\x98\x83" in fx.expected["literal"] and not fx.expected["literal"].endswith(b"\n"), "multi-byte text without an appended newline")

# Editing the original workflow file changes nothing.
fx.flows["literal"].write_text("{}")
r = result("literal")
check(r.returncode == 0 and r.stdout == fx.expected["literal"], "original file edits are ignored")

# Status and the default surface are unchanged.
r = run(["session", "status", IDS["literal"], "--store", S["literal"]])
check(r.returncode == 0 and r.stdout.startswith(b"sessionId: 11\nrevision: ") and b"\nterminal: {" in r.stdout, "session status text")
r = run(["session", "status", IDS["literal"], "--store", S["literal"], "--output", "json"])
check(r.returncode == 0 and json.loads(r.stdout)["session"]["sessionId"] == "11", "session status json")

# Usage errors do no IO and print only the fixed line.
store = str(S["literal"])
for args in (["result"], ["result", "11"], ["result", "11", "--store"], ["result", "011", "--store", store],
             ["result", "0", "--store", store], ["result", "11", "--store", store, "extra"],
             ["result", "11", "--store", store, "--output", "json"], ["result", "11", "--store", "relative"],
             ["result", "11", "--output", "json", "--store", store], ["result", "x", "--store", store]):
    denied(["session", *args], 2, USAGE, f"usage {args}")

# Unavailable results.
denied(["session", "result", 999, "--store", store], 1, UNAVAILABLE, "missing session")
denied(["session", "result", IDS["failed"], "--store", S["failed"]], 1, UNAVAILABLE, "failed session")
denied(["session", "result", IDS["pass"], "--store", store], 1, UNAVAILABLE, "wrong id for the store")
denied(["session", "result", 11, "--store", fx.out / "missing"], 1, UNAVAILABLE, "missing store")

# Write failure after a verified result: a closed reader, no partial claim of success.
reader, writer = os.pipe()
os.close(reader)
r = run(["session", "result", IDS["join"], "--store", S["join"]], stdout=writer)
os.close(writer)
check(r.returncode == 1 and r.stderr == WRITE_FAILED, "closed output pipe is a write failure")


def copy_store(name, tag):
    dst = fx.out / "mutated" / tag
    dst.parent.mkdir(exist_ok=True)
    shutil.copytree(S[name], dst, symlinks=True)
    return dst, dst / f"h-{IDS[name]:016x}", dst / f"{IDS[name]:016x}"


def expect_denied(name, tag, mutate):
    dst, host, run_dir = copy_store(name, tag)
    check(run(["session", "result", IDS[name], "--store", dst]).stdout == fx.expected[name], f"{tag}: copy is valid before mutation")
    mutate(dst, host, run_dir)
    r = run(["session", "result", IDS[name], "--store", dst])
    check(r.returncode == 1 and r.stdout == b"" and r.stderr == UNAVAILABLE, f"{tag}: refused with no output, exit {r.returncode}")


def flip(path, offset=None):
    data = bytearray(path.read_bytes())
    data[len(data) // 2 if offset is None else offset] ^= 0x01
    path.write_bytes(bytes(data))
    path.chmod(0o600)


def truncate(path, cut):
    data = path.read_bytes()
    path.write_bytes(data[:-cut])
    path.chmod(0o600)


def unlink(path):
    path.unlink()


def replace_with_link(path):
    target = path.parent / "elsewhere"
    target.write_bytes(path.read_bytes())
    path.unlink()
    path.symlink_to(target)


def blob(host):
    return next(host.glob("r-*"))


for tag, mutate in (
    ("journal_flip", lambda d, h, j: flip(j / "journal")),
    ("journal_truncated", lambda d, h, j: truncate(j / "journal", 80)),
    ("journal_extended", lambda d, h, j: (j / "journal").open("ab").write(b"\0" * 8)),
    ("journal_deleted", lambda d, h, j: unlink(j / "journal")),
    ("receipt_flip", lambda d, h, j: flip(h / "receipt")),
    ("receipt_deleted", lambda d, h, j: unlink(h / "receipt")),
    ("receipt_truncated", lambda d, h, j: truncate(h / "receipt", 1)),
    ("binding_flip", lambda d, h, j: flip(h / "binding", 20)),
    ("source_flip", lambda d, h, j: flip(h / "source")),
    ("source_deleted", lambda d, h, j: unlink(h / "source")),
    ("source_extended", lambda d, h, j: (h / "source").open("ab").write(b" ")),
    ("source_link", lambda d, h, j: replace_with_link(h / "source")),
    ("receipt_mode", lambda d, h, j: (h / "receipt").chmod(0o644)),
):
    expect_denied("literal", tag, mutate)

for tag, mutate in (
    ("blob_flip", lambda d, h, j: flip(blob(h))),
    ("blob_truncated", lambda d, h, j: truncate(blob(h), 1)),
    ("blob_extended", lambda d, h, j: blob(h).open("ab").write(b"x")),
    ("blob_deleted", lambda d, h, j: unlink(blob(h))),
    ("blob_link", lambda d, h, j: replace_with_link(blob(h))),
    ("blob_substituted", lambda d, h, j: blob(h).write_bytes(b"other \xe2\x98\x83")),
):
    expect_denied("agent", tag, mutate)

# A valid unrelated blob beside the real one never authorizes anything.
dst, host, _ = copy_store("agent", "unrelated_blob")
extra = host / ("r-" + "0" * 64)
extra.write_bytes(b"unrelated")
extra.chmod(0o600)
r = run(["session", "result", IDS["agent"], "--store", dst])
check(r.returncode == 0 and r.stdout == fx.expected["agent"], "an unrelated blob changes nothing")

# A foreign host directory under another run id is refused.
foreign = fx.out / "foreign"
foreign.mkdir(mode=0o700)
shutil.copytree(S["literal"] / f"h-{IDS['literal']:016x}", foreign / f"h-{12:016x}", symlinks=True)
shutil.copytree(S["literal"] / f"{IDS['literal']:016x}", foreign / f"{12:016x}", symlinks=True)
denied(["session", "result", 12, "--store", foreign], 1, UNAVAILABLE, "foreign binding")

# Static read-only audit of the export call path, with a negative control.
FORBIDDEN = ("fsync", "F_FULLFSYNC", ".CREAT", ".WRONLY", ".RDWR", ".TRUNC", ".APPEND", "unlinkat", "renameat",
             "posix.rename", "posix.unlink", "flock", "write_immutable", "sync_selected", "acquire", "mkdirat",
             "ftruncate", "posix.write", "fork", "execve", "system(", "launch")


def audit(text):
    return [token for token in FORBIDDEN if token in text]


for rel in ("odin/runhost/root_result_darwin.odin", "odin/runstore/committed_replay_darwin.odin",
            "odin/rootresult/rootresult.odin"):
    text = (ROOT / rel).read_text()
    check(audit(text) == [], f"read-only audit of {rel}: {audit(text)}")
    check(audit(text + "\nposix.fsync(fd)\n") == ["fsync"], f"audit control catches a sync in {rel}")

print(f"checked={CHECKED} failures={len(FAILS)}")
sys.exit(1 if FAILS else 0)
