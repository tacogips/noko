#!/usr/bin/env python3
"""Process fixtures for `noko events list` and `noko events replies`.

Usage: check.py SCRATCH DEBUG SPEED CONSUMER_DEBUG CONSUMER_SPEED

SCRATCH is an existing private run directory. Every base, HOME, XDG directory
and database is synthetic and created below it. Standard library only.
"""
import copy
import fcntl
import json
import os
from pathlib import Path
import secrets
import shutil
import sqlite3
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes

os.umask(0o077)
SCRATCH = Path(sys.argv[1]).resolve()
if len(sys.argv) != 6:
    raise SystemExit(__doc__)
# An empty position is a mode that was not built; Path("") would be the working directory.
BINARIES = [Path(a).resolve() for a in check_modes.given(tuple(sys.argv[2:4]))]
CONSUMERS = [Path(a).resolve() for a in check_modes.given(tuple(sys.argv[4:6]))]
if len(BINARIES) != len(CONSUMERS):
    raise SystemExit("the executables and consumers were built in different modes")
SECRET = "SECRET-SENTINEL"
HELP_START = b"Usage: noko events {list|replies} [options]\n"
INVALID = "the receipt log contains an invalid record"
FAILURES = []
COUNT = [0]

HOME = SCRATCH / "home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME / "config"),
       "XDG_DATA_HOME": str(HOME / "data"), "XDG_STATE_HOME": str(HOME / "state"), "TMPDIR": str(SCRATCH)}


def check(condition, what):
    COUNT[0] += 1
    if not condition:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)


def noko(binary, *args):
    return subprocess.run([str(binary), "events", *map(str, args)], stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=60, env=ENV, cwd=SCRATCH)


def expect(label, args, code, out=b"", err=""):
    """Run both modes and compare exit, stdout and stderr exactly."""
    for binary in BINARIES:
        p = noko(binary, *args)
        want = (err + "\n").encode() if err else b""
        ok = p.returncode == code and p.stdout == out and p.stderr == want
        check(ok, f"{binary.name} {label}: {p.returncode} {p.stdout[:400]!r} {p.stderr[:400]!r}")


def base(name):
    path = SCRATCH / name
    path.mkdir(mode=0o700)
    return path


def inventory(path):
    rows = []
    for item in [path, *sorted(path.rglob("*"))]:
        s = item.lstat()
        content = item.read_bytes() if item.is_file() and not item.is_symlink() and s.st_size < 1 << 22 else b""
        rows.append((str(item), s.st_mode, s.st_ino, s.st_size, s.st_nlink, s.st_mtime_ns, s.st_ctime_ns, content))
    return rows


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def receipt(rid, kind="failed", detail="test", payload=None, occurred=0, event="event"):
    outcome = {"kind": kind, ("session_id" if kind == "dispatched" else "reason"): detail}
    return {"receipt_id": rid, "event_id": event, "rule_id": "rule", "outcome": outcome,
            "envelope": {"source_id": "source", "event_id": event, "occurred_at": occurred,
                         "payload": {} if payload is None else payload}}


def write_log(root, data):
    (root / "events").mkdir(mode=0o700, exist_ok=True)
    path = root / "events" / "receipts.jsonl"
    if isinstance(data, list):
        data = "".join(compact(r) + "\n" for r in data).encode()
    path.write_bytes(data)
    path.chmod(0o600)
    return path


def forms(rows, name):
    array = "[" + ",".join(rows) + "]"
    return {
        None: (array + "\n").encode(),
        "text": (array + "\n").encode(),
        "table": (array + "\n").encode(),
        "json": ('{"' + name + '":' + array + "}\n").encode(),
        "jsonl": "".join(r + "\n" for r in rows).encode(),
    }


def expect_forms(label, verb, root, rows, *extra):
    name = "events" if verb == "list" else "replies"
    for output, out in forms(rows, name).items():
        flag = [] if output is None else ["--output", output]
        expect(f"{label} {output}", [verb, "--local-root", root, *extra, *flag], 0, out)


def usage():
    missing = SCRATCH / "never-created"
    cases = [
        (["--bogus", "x"], "unknown option --bogus"),
        (["--event-root", "x"], "unknown option --event-root"),
        (["--session-store", "x"], "unknown option --session-store"),
        (["--limit", "1", "--limit", "2"], "duplicate option --limit"),
        (["--limit", "1", "--limit", "0"], "--limit must be between 1 and 1000"),
        (["--local-root", "/a", "--local-root", "/b"], "duplicate option --local-root"),
        (["extra"], "invalid event command arguments"),
        (["--status", "Failed"], "invalid event status"),
        (["--status", "replies"], "invalid event status"),
        (["--status", "list"], "invalid event status"),
        (["--scope", "none"], "invalid scope"),
        (["--output", "yaml"], "invalid output format"),
        (["--limit"], "option requires a value"),
        (["--limit="], "invalid option"),
        (["-x"], "invalid option"),
        (["--limit", "-1"], "option value looks like an option"),
    ]
    cases += [([f"--limit={v}"], "--limit must be between 1 and 1000")
              for v in ("0", "1001", "-1", "abc", "1.5", "99999999999999999999")]
    for verb in ("list", "replies"):
        for args, message in cases:
            expect(f"usage {verb} {args}", [verb, *args], 2, err=message)
        expect(f"{verb} no root", [verb], 2, err="--local-root is required")
        expect(f"{verb} relative root", [verb, "--local-root", "relative"], 2, err="invalid --local-root")
        for binary in BINARIES:
            for args in (["--help"], ["--help", "--local-root", missing], ["extra", "--help"]):
                p = noko(binary, verb, *args)
                check(p.returncode == 0 and p.stdout.startswith(HELP_START) and p.stderr == b"", f"{verb} help {args}: {p}")
    for binary in BINARIES:
        p = noko(binary, "--help")
        check(p.returncode == 0 and not p.stdout.startswith(HELP_START), f"native help changed: {p}")
        # Only the exact third word selects the historical reads.
        p = noko(binary, "--limit", "1", "list")
        check(p.returncode == 2 and b"noko: error: usage" in p.stderr, f"native routing: {p}")
        # An option value named like a historical read stays with the native verb.
        for word in ("list", "replies"):
            p = noko(binary, "ack", "--bogus", word)
            check(p.returncode == 2 and p.stdout == b"" and b"noko: error: usage" in p.stderr,
                  f"native routing with value {word}: {p}")
    check(not missing.exists(), "usage created a base")


def events():
    root = base("absent")
    before = inventory(root)
    expect_forms("no events directory", "list", root, [])
    check(inventory(root) == before, "a missing log was created")
    write_log(root, b"")
    expect_forms("empty log", "list", root, [])
    write_log(root, b"\n\n")
    expect_forms("zero-length segments", "list", root, [])

    root = base("parity")
    rows = [receipt("one", "skipped"), receipt("two"), receipt("three")]
    write_log(root, rows)
    before = inventory(root)
    text = [compact(r) for r in rows]
    expect_forms("failed 1", "list", root, [text[2]], "--status", "failed", "--limit", "1")
    expect_forms("failed 2", "list", root, [text[2], text[1]], "--status=failed", "--limit=2")
    expect_forms("all", "list", root, text[::-1], "--scope", "user", "--dry-run", "--read-only", "--file", "unused")
    expect_forms("none match", "list", root, [], "--status", "dispatched")
    check(inventory(root) == before, "list changed its input")

    root = base("values")
    payload = {"z": [{"b": 1, "a": None}, []], "A": "é€\U0001F600 \"\\\n\t\b\f\r\x01\x7f", "é": True, "a": {}}
    rows = [receipt("dup", "dispatched", "session", payload, -(1 << 63), "x"),
            receipt("dup", "skipped", "r", None, (1 << 63) - 1, "y"),
            receipt("dup", "failed", "r", [1, 2], 5, "z")]
    rows[1]["envelope"]["payload"] = None
    data = "".join(json.dumps(r) + "\r\n\n" for r in rows).rstrip("\r\n").encode()
    write_log(root, data)
    expect_forms("values", "list", root, [compact(r) for r in rows[::-1]])

    template = compact(receipt("f", payload="@"))
    numbers = ('[1.0,1e30,-0.0,-0,0.1,1e-7,1.5E2,0.00001,0.000001,1e15,1e16,-2.5,18446744073709551615,'
               '-9223372036854775808,18446744073709551616]')
    printed = ('[1.0,1e30,-0.0,-0.0,0.1,1e-7,150.0,0.00001,1e-6,1000000000000000.0,1e16,-2.5,18446744073709551615,'
               '-9223372036854775808,1.8446744073709552e19]')
    line = template.replace('"@"', numbers)[:-1] + ',"extra":{"ignored":1}}'
    line = line.replace('"payload":', '"payload":{"k":1,"k":2},"ignored":0,"unused":', 1)
    write_log(root, (template.replace('"@"', numbers) + "\n").encode())
    expect_forms("numbers", "list", root, [template.replace('"@"', printed)])
    write_log(root, (line + "\n").encode())
    expect_forms("ignored and repeated", "list", root, [template.replace('"@"', '{"k":2}')])

    root = base("many")
    rows = [receipt(f"r{i}") for i in range(1105)]
    write_log(root, rows)
    newest = [compact(r) for r in rows[::-1]]
    expect_forms("default", "list", root, newest[:100])
    expect_forms("maximum", "list", root, newest[:1000], "--limit", "1000")
    expect_forms("minimum", "list", root, newest[:1], "--limit", "1")


def corruption():
    root = base("corrupt")
    good = compact(receipt("g", detail=SECRET))
    plain = compact(receipt("g", "skipped", SECRET))
    bad = [
        good[:-1],
        good + "x",
        good + good,
        "   ",
        "[]",
        good.replace('"kind":"failed"', '"kind":"Failed"'),
        good.replace('"kind":"failed"', '"kind":"other"'),
        good.replace('"kind":"failed"', '"kind":"failed","kind":"failed"'),
        good.replace('"kind":"failed"', '"kind":"dispatched"'),
        good.replace('"receipt_id":"g"', '"receipt_id":"g","receipt_id":"g"'),
        good.replace('"receipt_id":"g"', '"receipt_id":1'),
        good.replace(',"rule_id":"rule"', ""),
        good.replace(',"source_id":"source"', ""),
        good.replace('"payload":{},', ""),
        good.replace('"occurred_at":0', '"occurred_at":0.0'),
        good.replace('"occurred_at":0', '"occurred_at":-0'),
        good.replace('"occurred_at":0', '"occurred_at":9223372036854775808'),
        good.replace('"payload":{}', '"payload":"\\ud800"'),
        good.replace('"payload":{}', '"payload":NaN'),
        good.replace('"payload":{}', '"payload":1e999'),
        good.replace('"payload":{}', '"payload":01'),
        good.replace('"payload":{}', '"payload":' + "[" * 200 + "]" * 200),
    ]
    check(good not in bad, "a corruption case left its record unchanged")
    encoded = [b.encode() for b in bad] + [good.encode().replace(b'"g"', b'"\xff"')]
    for index, record in enumerate(encoded):
        # Late, filtered out and already evicted records are all validated.
        layouts = ((plain.encode(), record), (record, plain.encode(), plain.encode()))
        for position, lines in enumerate(layouts):
            write_log(root, b"\n".join(lines) + b"\n")
            expect(f"bad record {index}/{position}", ["list", "--local-root", root, "--limit", "1", "--status", "skipped"],
                   1, err=INVALID)
    write_log(root, (plain + "\n").encode())
    expect_forms("restored", "list", root, [plain], "--limit", "1", "--status", "skipped")


def size_cap():
    root = base("cap")
    line = compact(receipt("big", payload="@"))
    block = 1 << 20
    line = line.replace("@", "a" * (block - len(line)))  # one byte of "@" plus LF
    check(len(line) + 1 == block, "cap fixture arithmetic")
    path = write_log(root, (line + "\n").encode() * 64)
    check(path.stat().st_size == 64 * block, "cap fixture size")
    expect("exact cap", ["list", "--local-root", root, "--limit", "1", "--output", "jsonl"], 0, (line + "\n").encode())
    with path.open("ab") as f:
        f.write(b"\n")
    expect("over cap", ["list", "--local-root", root, "--limit", "1"], 1, err="historical data exceeds the read limit")
    path.unlink()


def receipt_read_reopen():
    for index, binary in enumerate(BINARIES):
        job = base(f"reopen-{index}")
        home = job / "emit-home"
        root = home / ".noko" / "nokoapp"
        events_dir = root / "events"
        events_dir.mkdir(mode=0o700, parents=True)
        project, store = job / "project", job / "store"
        config = project / ".noko"
        config.mkdir(mode=0o700, parents=True)
        empty_home, empty_cwd, tmp, sibling = (job / name for name in ("read-home", "cwd", "tmp", "sibling"))
        for path in (store, empty_home, empty_cwd, tmp, sibling):
            path.mkdir(mode=0o700)
        read_env = {"PATH": "/usr/bin:/bin", "HOME": str(empty_home),
                    **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(tmp))}
        emit_env = dict(read_env, HOME=str(home), NOKO_CATALOG_CONFIG=str(config),
                        NOKO_CATALOG_STORE=str(store), NOKO_CATALOG_PROJECT=str(project))

        def command(args, cwd, env):
            return subprocess.run([binary, *args], cwd=cwd, env=env, capture_output=True,
                                  stdin=subprocess.DEVNULL, timeout=120)

        rules = events_dir / "events.json"
        rules.write_text(compact({
            "sources": [{"kind": "webhook", "id": "hook"}],
            "rules": [{"id": "r1", "source": "hook", "workflow": "local-demo", "input_template": {}}]}))
        (project / "local-demo.json").write_text(compact({
            "format": "noko-local-v1", "id": "local-demo", "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": "hi"}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
        event = job / "event.json"
        event.write_text(compact({"eventId": "e1", "n": 1}))
        for args in (("workflow", "catalog", "init"),
                     ("workflow", "catalog", "import", "local-demo", "local-demo.json",
                      "--request", secrets.token_hex(16), "--reason", "fixture")):
            done = command(args, project, emit_env)
            assert done.returncode == 0, (args[:3], done.stderr)
        done = command(("events", "emit", "hook", "--event-file", event), project, emit_env)
        assert done.returncode == 0 and done.stderr == b"", done
        emitted, = json.loads(done.stdout)
        check(emitted.pop("duplicate") is False, "emit did not commit a fresh receipt")
        log = events_dir / "receipts.jsonl"
        line, = log.read_bytes().splitlines(keepends=True)
        stored = json.loads(line)
        check(stored == emitted, "emit and committed row differ")
        check(stored["outcome"]["kind"] == "dispatched" and stored["agent_access"] == "none",
              "fixture did not dispatch the local literal workflow")
        rid = stored["receipt_id"]
        session = stored["outcome"]["session_id"]
        check(bool(session), "committed receipt lacks a session ID")
        newcomers = [receipt(f"new-{i}", "dispatched", f"session-{i}", event=f"other-{i}",
                             occurred=stored["envelope"]["occurred_at"] + i + 1)
                     for i in range(1001)]
        with log.open("ab") as f:
            f.write("".join(compact(row) + "\n" for row in newcomers).encode())
        rules.write_text("{ malformed config " + SECRET)
        (config / "poison.json").write_text("{ malformed catalog " + SECRET)

        def snapshot():
            return [inventory(path) for path in (home, empty_home, root, project, store, sibling, empty_cwd, tmp)]

        def sessions_and_runs():
            return sorted(str(path) for path in job.rglob("*")
                          if {"sessions", "runs"}.intersection(path.relative_to(job).parts))

        def dispatched():
            return sum(json.loads(raw)["outcome"]["kind"] == "dispatched" for raw in log.read_bytes().splitlines())

        def read(label, args, code=0, out=b"", err=b"", stable_log=True):
            before = snapshot()
            sessions = sessions_and_runs()
            raw = log.read_bytes()
            count = dispatched() if stable_log else None
            p = command(("events", "list", *args), empty_cwd, read_env)
            check((p.returncode, p.stdout, p.stderr) == (code, out, err),
                  f"{binary.name} {label}: {p.returncode} {p.stdout[:240]!r} {p.stderr[:240]!r}")
            check(before == snapshot(), f"{label} changed the private fixture")
            check(sessions == sessions_and_runs() and not (root / "sessions").exists(), f"{label} created a session/run")
            check(raw == log.read_bytes(), f"{label} changed committed bytes")
            if stable_log:
                check(dispatched() == count and json.loads(raw.splitlines()[0])["outcome"]["session_id"] == session,
                      f"{label} changed dispatch count or session ID")

        normal = ["--local-root", root]
        read("ordinary limit excludes the original receipt", [*normal, "--output", "json", "--limit", "1000"],
             out=forms([compact(row) for row in newcomers[:0:-1]], "events")["json"])
        for format_name, out in forms([compact(dict(stored, replayed=False))], "events").items():
            flags = [] if format_name is None else [f"--output={format_name}"]
            read(f"reopen separate {format_name}", [*normal, "--receipt-id", rid, *flags], out=out)
            read(f"reopen attached {format_name}",
                 [f"--local-root={root}", f"--receipt-id={rid}", "--read-only", *flags], out=out)
        read("stable miss", [*normal, "--receipt-id", "absent", "--output", "json"], 1, err=b"receipt not found\n")
        read("sibling miss", ["--local-root", sibling, "--receipt-id", rid], 1, err=b"receipt not found\n")
        sibling_row = receipt(rid, detail="sibling")
        write_log(sibling, [sibling_row])
        read("sibling hit", ["--local-root", sibling, "--receipt-id", rid, "--output", "jsonl"],
             out=(compact(dict(sibling_row, replayed=False)) + "\n").encode())
        with log.open("ab") as f:
            f.write(b'{"receipt_id":"late-' + SECRET.encode())
        for wanted in (rid, "absent"):
            read("late corruption defeats hit or miss", [*normal, "--receipt-id", wanted, "--output", "json"], 1,
                 err=(INVALID + "\n").encode(), stable_log=False)


def exact_receipts():
    root = base("exact")
    inaccessible = SCRATCH / "never-created"
    args = ["list", "--local-root", inaccessible, "--receipt-id", "r"]
    for flags in (["--limit", "1"], ["--status", "failed"], ["--scope", "user"], ["--file", "f"],
                  ["--event-file", "e"], ["--mock-scenario", "m"], ["--runtime-environment-channel", "c"],
                  ["--dry-run"], ["--read-only", "--read-only"], ["positional"]):
        expect(f"mixed exact selector {flags}", [*args, *flags], 2, err="invalid event command arguments")
    for flags, message in ((["--receipt-id", "x"], "duplicate option --receipt-id"),
                           (["--local-root", inaccessible], "duplicate option --local-root"),
                           (["--output", "json", "--output=jsonl"], "duplicate option --output"),
                           (["--read-only=true"], "unknown option --read-only"),
                           (["--event-id", "x"], "unknown option --event-id"),
                           (["--output"], "option requires a value")):
        expect(f"exact usage {flags}", [*args, *flags], 2, err=message)
    for flags, message in ((["--receipt-id"], "option requires a value"),
                           (["--receipt-id", "--read-only"], "option value looks like an option"),
                           (["--receipt-id", "-"], "option value looks like an option"),
                           (["--receipt-id="], "invalid receipt id"),
                           (["--receipt-id", ""], "invalid receipt id"),
                           (["--receipt-id", os.fsdecode(b"\xff")], "invalid receipt id")):
        expect(f"invalid id {flags}", [*args[:3], *flags], 2, err=message)
    expect("exact requires root", ["list", "--receipt-id", "r"], 2, err="--local-root is required")
    expect("replies rejects exact selector", ["replies", *args[1:]], 2, err="unknown option --receipt-id")
    expect("missing exact base", args, 1, err="historical data was not found")
    check(not inaccessible.exists(), "exact grammar created storage")
    for binary in BINARIES:
        check(b"--receipt-id ID" in noko(binary, "list", "--help").stdout, "list help omits exact form")
        check(b"--receipt-id" not in noko(binary, "replies", "--help").stdout, "replies help changed")

    def exact(wanted, code, err="", row=None):
        before = inventory(root)
        out = b"" if row is None else (compact(dict(row, replayed=False)) + "\n").encode()
        expect(f"exact {wanted!r}", ["list", "--local-root", root, f"--receipt-id={wanted}", "--output=jsonl"],
               code, out, err)
        check(inventory(root) == before, f"exact read changed its input for {wanted!r}")

    rid = '-É😀"'
    for make in (lambda: None, lambda: (root / "events").mkdir(mode=0o700), lambda: write_log(root, b"")):
        make()
        for wanted in (rid, "missing"):
            exact(wanted, 1, "receipt not found")

    original = dict(receipt(rid, "dispatched", "original", {"original": True}, 30), agent_access="workspace-write")
    corrected = dict(receipt(rid, "failed", "correction", None, -1), agent_access="read-only")
    corrected["envelope"]["payload"] = None
    other = [receipt(rid.lower()), receipt(rid[:-1]), receipt(rid + "suffix")]
    other += [receipt(f"unrelated-{i}") for i in range(1001)]
    # Nonmatching rows do not enter identity checks, even with repeated IDs.
    other.extend([receipt("duplicate", event="a"), receipt("duplicate", event="b")])
    originals = "".join(json.dumps(row, ensure_ascii=True) + "\n" for row in [*other, original])
    log = write_log(root, originals.encode())
    exact(rid, 0, row=original)
    log = write_log(root, (originals + compact(other[0]) + "\n" +
                           json.dumps(dict(corrected, replayed=True, extra=SECRET))).encode())
    exact(rid, 0, row=corrected)
    without_access = copy.deepcopy(corrected)
    del without_access["agent_access"]
    write_log(root, [original, other[0], without_access])
    exact(rid, 0, row=without_access)

    for field in ("source_id", "event_id", "rule_id", "envelope_event"):
        different = copy.deepcopy(corrected)
        if field in ("source_id", "event_id", "envelope_event"):
            different["envelope"]["source_id" if field == "source_id" else "event_id"] = "conflict"
        if field in ("event_id", "rule_id"):
            different[field] = "conflict"
        write_log(root, [original, other[0], different])
        exact(rid, 1, "conflicting receipt identities")
        exact("missing", 1, "receipt not found")

    bad_access = [json.dumps(dict(other[0], agent_access=value)) for value in (None, 1, "invalid-" + SECRET)]
    bad_access.append(compact(other[0])[:-1] + ',"agent_access":"none","agent_\\u0061ccess":"read-only"}')
    for bad in (*bad_access, '{"late":"' + SECRET):
        write_log(root, (compact(original) + "\n" + bad).encode())
        for wanted in (rid, "missing"):
            exact(wanted, 1, INVALID)

    write_log(root, [original])
    with log.open("rb") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        for wanted in (rid, "missing"):
            exact(wanted, 1, "the historical data is locked")
    spare = root / "kept"
    log.rename(spare)
    log.symlink_to(spare)
    for wanted in (rid, "missing"):
        exact(wanted, 1, "historical storage is not private, is linked or is not a regular file")
    log.unlink()

    # Match and miss scan the same capped input. Nonmatches stay out of the
    # render window, even when most of the input is consumed by their payloads.
    first = (compact(original) + "\n").encode()
    filler = (compact(receipt("filler", payload="@")) + "\n").encode()
    remaining = (64 << 20) - len(first)
    size = 1 << 20
    with log.open("wb") as f:
        f.write(first)
        for _ in range(remaining // size):
            f.write(filler.replace(b"@", b"x" * (size - len(filler) + 1)))
        f.write(filler.replace(b"@", b"x" * (remaining % size - len(filler) + 1)))
    check(log.stat().st_size == 64 << 20, "exact cap fixture size")
    exact(rid, 0, row=original)
    exact("missing", 1, "receipt not found")
    with log.open("ab") as f:
        f.write(b"\n")
    for wanted in (rid, "missing"):
        exact(wanted, 1, "historical data exceeds the read limit")
    log.unlink()


def unsafe():
    root = base("unsafe")
    path = write_log(root, [receipt("u")])
    good = [compact(receipt("u"))]
    args = ["list", "--local-root", root]
    refused = "historical storage is not private, is linked or is not a regular file"
    kept = root / "kept"
    path.rename(kept)
    for label, make in (("symlink", lambda: path.symlink_to(kept)), ("fifo", lambda: os.mkfifo(path, 0o600)),
                        ("directory", lambda: path.mkdir(mode=0o700)), ("hard link", lambda: os.link(kept, path))):
        make()
        expect(label, args, 1, err=refused)
        path.rmdir() if path.is_dir() and not path.is_symlink() else path.unlink()
    kept.rename(path)
    for target, mode, restore in ((path, 0o644, 0o600), (root, 0o755, 0o700), (root / "events", 0o750, 0o700)):
        target.chmod(mode)
        expect(f"mode {oct(mode)}", args, 1, err=refused)
        target.chmod(restore)
    link = SCRATCH / "unsafe-link"
    link.symlink_to(root)
    expect("linked base", ["list", "--local-root", link], 1, err=refused)
    link.unlink()
    moved = root / "moved"
    (root / "events").rename(moved)
    (root / "events").symlink_to(moved)
    expect("linked directory", args, 1, err=refused)
    (root / "events").unlink()
    moved.rename(root / "events")
    expect("missing base", ["list", "--local-root", SCRATCH / "no-base"], 1, err="historical data was not found")
    with path.open("rb") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        expect("locked log", args, 1, err="the historical data is locked")
    expect_forms("restored after refusals", "list", root, good)
    for binary in BINARIES:
        read_end, write_end = os.pipe()
        os.close(read_end)
        p = subprocess.run([str(binary), "events", *map(str, args)], stdin=subprocess.DEVNULL, stdout=write_end,
                           stderr=subprocess.PIPE, timeout=60, env=ENV)
        os.close(write_end)
        check(p.returncode == 1 and p.stderr == b"writing the result failed\n", f"broken sink: {p}")


BASE_SCHEMA = """CREATE TABLE workflow_inbound_receipt_state (
 origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL,
 session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER,
 PRIMARY KEY (origin, workflow, receipt))"""
MIGRATION = ("ALTER TABLE workflow_inbound_receipt_state ADD COLUMN outcome TEXT NOT NULL DEFAULT 'uncertain'",
             "ALTER TABLE workflow_inbound_receipt_state ADD COLUMN terminal_at INTEGER")


def database(root, rows=(), mode="delete", statements=(BASE_SCHEMA, *MIGRATION)):
    """rows: (origin, receipt, session, created, delivered, outcome, terminal)"""
    (root / "sessions").mkdir(mode=0o700, exist_ok=True)
    path = root / "sessions" / "runtime-message-log.sqlite"
    path.unlink(missing_ok=True)
    db = sqlite3.connect(path, isolation_level=None)
    db.execute(f"PRAGMA journal_mode={mode}")
    for statement in statements:
        db.execute(statement)
    for origin, rid, session, created, delivered, outcome, terminal in rows:
        db.execute("INSERT INTO workflow_inbound_receipt_state (origin,workflow,receipt,session_id,created_at,"
                   "delivered_at,outcome,terminal_at) VALUES (?,?,?,?,?,?,?,?)",
                   (origin, SECRET + "-workflow", rid, session, created, delivered, outcome, terminal))
    db.close()
    path.chmod(0o600)
    return path


def reply(rid, state, created, session="session", delivered=None, terminal=None):
    return compact({"receipt": rid, "session_id": session, "state": state, "created_at": created,
                    "delivered_at": delivered, "terminal_at": terminal})


def row(origin, rid, created, outcome="pending", session="session", delivered=None, terminal=None):
    return (origin, rid, session, created, delivered, outcome, terminal)


def replies():
    for mode in ("delete", "wal"):
        root = base(f"replies-{mode}")
        path = database(root, [row("o", "one", 10), row("o", "two", 10), row("o", "three", 10)], mode)
        check(path.read_bytes()[18:20] == (b"\x02\x02" if mode == "wal" else b"\x01\x01"), f"{mode} header")
        before = inventory(root)
        expect_forms(f"ties {mode}", "replies", root, [reply("three", "claimed", 10), reply("two", "claimed", 10)],
                     "--limit", "2", "--status", "failed")
        check(inventory(root) == before, f"replies changed a {mode} database or added a sidecar")

        rows = [
            row(SECRET + "-a", "newest", 50, "uncertain", None),
            row(SECRET + "-a", "same", 40, "delivered", "s", 0, 0),
            row(SECRET + "-b", "same", 40, "rejected", "", None, -1),
            row("o", "none", 30, "no_effect"),
            row("o", "other", 20, "anything else é\""),
            row("o", "claimed", -(1 << 63), "pending", "s", (1 << 63) - 1),
        ]
        database(root, rows, mode)
        expect_forms(f"mapping {mode}", "replies", root, [
            reply("newest", "dispatch_started", 50, None),
            reply("same", "rejected", 40, "", None, -1),
            reply("same", "delivered", 40, "s", 0, 0),
            reply("none", "rejected", 30),
            reply("other", "dispatch_started", 20),
            reply("claimed", "claimed", -(1 << 63), "s", (1 << 63) - 1),
        ])
        database(root, [], mode)
        expect_forms(f"empty {mode}", "replies", root, [])
        database(root, [row("o", f"r{i}", i) for i in range(1105)], mode)
        newest = [reply(f"r{i}", "claimed", i) for i in range(1104, -1, -1)]
        expect_forms(f"default {mode}", "replies", root, newest[:100])
        expect_forms(f"minimum {mode}", "replies", root, newest[:1], "--limit", "1")
        expect_forms(f"maximum {mode}", "replies", root, newest[:1000], "--limit", "1000")


def reply_refusals():
    root = base("refusals")
    args = ["replies", "--local-root", root]
    expect("no sessions directory", args, 1, err="historical data was not found")
    (root / "sessions").mkdir(mode=0o700)
    expect("no database", args, 1, err="historical data was not found")
    path = root / "sessions" / "runtime-message-log.sqlite"
    check(not path.exists(), "a read created the database")

    def refused(label, message):
        before = inventory(root)
        expect(label, args, 1, err=message)
        check(inventory(root) == before, f"{label} changed its input")

    schema = "the database schema is missing or unsupported"
    database(root, statements=["CREATE TABLE unrelated (x TEXT)"])
    refused("no table", schema)
    database(root, statements=[BASE_SCHEMA])
    refused("before the outcome migration", schema)
    database(root, statements=[
        "CREATE TABLE source (receipt, session_id, outcome, created_at, delivered_at, terminal_at)",
        "CREATE VIEW workflow_inbound_receipt_state AS SELECT * FROM source"])
    refused("view", schema)
    database(root, statements=[BASE_SCHEMA.replace("origin, workflow, receipt))", "origin, workflow, receipt)) WITHOUT ROWID"),
                               *MIGRATION])
    refused("without rowid", schema)

    value = "a database row has an invalid value"
    # A text time sorts first under DESC. Every other case, including the real
    # time, fails after the good row has been read.
    for label, column, literal in (("text time", "created_at", "'x'"), ("real time", "created_at", "1.5"),
                                   ("blob receipt", "receipt", "x'00'"),
                                   ("integer session", "session_id", "x'01'"), ("real delivered", "delivered_at", "1.5"),
                                   ("blob outcome", "outcome", "x'00'"), ("text terminal", "terminal_at", "'x'"),
                                   ("bad text", "receipt", "CAST(x'ff' AS TEXT)")):
        database(root, [row(SECRET, "good", 9000000000), row(SECRET, "bad", 1)])
        db = sqlite3.connect(path, isolation_level=None)
        db.execute(f"UPDATE workflow_inbound_receipt_state SET {column}={literal} WHERE receipt='bad'")
        db.close()
        refused(label, value)

    path.write_bytes(b"not a database " * 100)
    refused("garbage", "the database is corrupt")
    path.write_bytes(b"")
    refused("zero bytes", "the database is corrupt")

    database(root, [row("o", "one", 1)])
    # No inventory while the lock is held. Closing any descriptor of the file in
    # this process would drop the holder's record locks.
    before = inventory(root)
    holder = sqlite3.connect(path, isolation_level=None)
    holder.execute("BEGIN EXCLUSIVE")
    expect("locked", args, 1, err="the historical data is locked")
    holder.close()
    check(inventory(root) == before, "locked changed its input")

    journal = "the database journal state cannot be read without writing"
    database(root, [row("o", "one", 1)], "wal")
    holder = sqlite3.connect(path, isolation_level=None)
    holder.execute("UPDATE workflow_inbound_receipt_state SET created_at=2")
    check(Path(f"{path}-wal").stat().st_size > 0, "live WAL fixture")
    before = inventory(root)
    expect("live WAL", args, 1, err=journal)
    check(inventory(root) == before, "a live WAL was touched")
    check(holder.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0, "fixture WAL checkpoint")
    holder.close()
    check(not Path(f"{path}-wal").exists() and path.read_bytes()[18:20] == b"\x02\x02",
          "closed checkpointed database must retain its WAL header")
    before = inventory(root)
    expect_forms("after WAL checkpoint", "replies", root, [reply("one", "claimed", 2)])
    check(inventory(root) == before, "reading a closed WAL database changed its inventory")

    # A writer that dies inside a spilled transaction leaves a hot journal.
    database(root, [row("o", "one", 1)])
    subprocess.run([sys.executable, "-I", "-c", (
        "import os,sqlite3,sys\n"
        "db=sqlite3.connect(sys.argv[1],isolation_level=None)\n"
        "db.execute('PRAGMA cache_size=1')\n"
        "db.execute('BEGIN IMMEDIATE')\n"
        "for i in range(500):\n"
        " db.execute('INSERT INTO workflow_inbound_receipt_state (origin,workflow,receipt,created_at) "
        "VALUES (?,?,?,?)',('o','w',str(i)+'x'*900,i))\n"
        "os._exit(0)\n"), str(path)], check=True, timeout=60, env=ENV)
    check(Path(f"{path}-journal").exists(), "hot journal fixture")
    refused("hot journal", journal)
    # A writable reopen must roll back the spill before a read can proceed.
    # Deleting the journal here would bypass the production recovery cut.
    recovery = sqlite3.connect(path, isolation_level=None)
    try:
        check(recovery.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",), "rollback mode")
        check(recovery.execute("SELECT receipt FROM workflow_inbound_receipt_state").fetchall() == [("one",)],
              "writable reopen did not roll back the spilled rows")
    finally:
        recovery.close()
    check(not Path(f"{path}-journal").exists(), "recovered rollback journal remains")
    expect_forms("after hot rollback recovery", "replies", root, [reply("one", "claimed", 1)])

    database(root, [row("o", "one", 1)])
    for suffix in ("-journal", "-shm", "-wal"):
        os.mkfifo(f"{path}{suffix}", 0o600)
        expect(f"fifo {suffix}", args, 1, err=journal if suffix == "-wal" else
               "historical storage is not private, is linked or is not a regular file")
        os.unlink(f"{path}{suffix}")
    kept = root / "kept"
    path.rename(kept)
    path.symlink_to(kept)
    expect("linked database", args, 1, err="historical storage is not private, is linked or is not a regular file")
    path.unlink()
    kept.rename(path)
    expect_forms("restored", "replies", root, [reply("one", "claimed", 1)])


def consumer():
    root = base("consumer")
    write_log(root, [receipt("c")])
    database(root, [row("o", "one", 1)])
    want = (compact(receipt("c")) + "\n" + reply("one", "claimed", 1) + "\n").encode() * 2
    for binary in CONSUMERS:
        p = subprocess.run([str(binary), str(root)], stdin=subprocess.DEVNULL, capture_output=True, timeout=60, env=ENV)
        check(p.returncode == 0 and p.stdout == want, f"{binary.name}: {p}")


def main():
    for group in (usage, events, corruption, size_cap, receipt_read_reopen, exact_receipts, unsafe, replies, reply_refusals, consumer):
        print(f"run  {group.__name__}", flush=True)
        group()
    check(sorted(p.name for p in HOME.iterdir()) == [], "a read wrote below HOME")
    shutil.rmtree(SCRATCH / "many")
    if FAILURES:
        print(f"\n{len(FAILURES)} of {COUNT[0]} checks failed", flush=True)
        return 1
    print(f"event reply read fixtures ok: {COUNT[0]} checks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
