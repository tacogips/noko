"""Real `noko topic` child processes against one composed noko binary.

usage: cli_check.py NOKO DRIVER SCRATCH MODE

NOKO is a debug or -o:speed build. DRIVER is tests/topiccli/driver built in the
same mode. SCRATCH is an empty private directory. MODE is none or speed. Every
store and fake home lives under SCRATCH. No network, no provider, no user data.
Two independent private stores are exercised with the same topic IDs.
"""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

NOKO = DRIVER = SCRATCH = ENV = MODE = None
COUNTER = 0

USAGE = b"noko: error: invalid topic arguments, see noko topic --help\n"
WRONG_BOT = b"noko: error: topic store belongs to another main bot\n"
MISSING = b"noko: error: topic or topic policy not found\n"
DUPLICATE = b"noko: error: topic id or title already exists\n"
STALE = b"noko: error: topic revision is stale\n"
STALE_ORDER = b"noko: error: topic order version is stale\n"
NOOP = b"noko: error: the edit would change nothing\n"
ILLEGAL = b"noko: error: the topic lifecycle does not allow this edit\n"
NOT_DUE = b"noko: error: snooze deadline has not been reached\n"
BAD_DEADLINE = b"noko: error: snooze deadline is outside 1 to 86400 seconds\n"
CLOCK_REGRESSED = b"noko: error: trusted time is before the last timed edit\n"
CURSOR_FUTURE = b"noko: error: cursor is ahead of the topic history\n"
CURSOR_EXPIRED = b"noko: error: cursor history has expired\n"
BUSY = b"noko: error: topic store is locked\n"
UNSAFE = b"noko: error: topic store directory or files are not private\n"
CORRUPT = b"noko: error: topic store data is invalid\n"
OPEN = b"noko: error: topic store directory could not be opened\n"
CLOCK = b"noko: error: trusted system time is unavailable or out of range\n"
INVALID = b"noko: error: topic request is invalid\n"
NOT_ACTIVE = "Not_Active"


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def store(name):
    path = SCRATCH / f"{name}-{len(list(SCRATCH.iterdir()))}"
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return str(path)


def snap(path):
    return {p.name: (p.read_bytes(), p.stat().st_mode) for p in sorted(Path(path).iterdir())}


def noko(*args, stdin=None, env=None):
    result = subprocess.run([str(NOKO), "topic", *map(str, args)], input=stdin, capture_output=True,
                            timeout=60, env=env or ENV, cwd=SCRATCH)
    return result.returncode, result.stdout, result.stderr


def drv(clock, *args):
    """One command under the driver's fixed clock. Returns code, out, err, summary."""
    result = subprocess.run([str(DRIVER), "cli", str(clock), *map(str, args)], capture_output=True,
                            timeout=60, env=ENV, cwd=SCRATCH)
    lines = result.stderr.splitlines(keepends=True)
    summary = lines[-1].decode()
    check(summary.startswith("driver: "), f"driver summary missing: {result.stderr!r}")
    fields = dict(part.split("=") for part in summary[len("driver: "):].split())
    return result.returncode, result.stdout, b"".join(lines[:-1]), {k: int(v) for k, v in fields.items()}


def consent(action, expected, operation=None):
    return ["--profile", "local", "--target", "local", "--operation", operation or f"noko.topic.{action}",
            "--write", "--expected", str(expected)]


def write(action, s, topic, expected, *extra, bot=42):
    return [action, "--store", s, "--bot", str(bot), "--topic", topic, *map(str, extra), *consent(action, expected)]


def ok_json(args):
    code, out, err = noko(*args)
    check(code == 0 and err == b"", f"{args} exit {code} stderr {err!r}")
    return json.loads(out)


def fails(args, code, err, clock=None):
    if clock is None:
        got, out, e = noko(*args)
    else:
        got, out, e, _ = drv(clock, *args)
    check(got == code and out == b"" and e == err, f"{args} gave {got} {out!r} {e!r} want {code} {err!r}")


def view(s, topic, bot=42):
    return ok_json(["show", "--store", s, "--bot", str(bot), "--topic", topic, "--output", "json"])


def listing(s, bot=42):
    return ok_json(["list", "--store", s, "--bot", str(bot), "--output", "json"])["topics"]


def activity(s, topic, after, limit, bot=42, cursor_bot=None, cursor_topic=None):
    cursor = f"{cursor_bot or bot}/{cursor_topic or topic}/{after}"
    return noko("activity", "--store", s, "--bot", bot, "--topic", topic, "--cursor", cursor, "--limit", limit, "--output", "json")


def events(s, topic, bot=42):
    """Walk every page of one topic with disconnects between pages."""
    after, seen = 0, []
    while True:
        code, out, err = activity(s, topic, after, 2, bot)
        check(code == 0 and err == b"", f"activity {code} {err!r}")
        page = json.loads(out)
        seen += page["events"]
        check(page["cursor"] == f"{bot}/{topic}/{page['events'][-1]['sequence'] if page['events'] else after}", f"cursor {page}")
        if not page["events"]:
            return seen
        after = page["events"][-1]["sequence"]


def retry_busy(call, tries=200):
    """Rerun one noko call with the original inputs while the store is locked."""
    for _ in range(tries):
        result = call()
        if not (result[0] == 1 and result[2] == BUSY):
            return result
        time.sleep(0.01)
    raise AssertionError("store stayed busy")


DEFAULT_SETTINGS = {"delegatable_tags": [], "allow_delegate_nodes": None, "preferred_workflows": []}
REPOSITORY = b"noko: error: --sync-mode requires a repository topic, repository topics are not supported\n"
MAX_ENTRIES, MAX_ENTRY = 8, 64


def view_line(bot, topic, title, life, pinned, index, revision, deadline=0):
    return {"bot": bot, "id": topic, "title": title, "lifecycle": life, "pinned": pinned, "index": index,
            "revision": revision, "deadline": deadline, **DEFAULT_SETTINGS}


def settings_of(shown):
    return {name: shown[name] for name in DEFAULT_SETTINGS}


def repeat(flag, values):
    return [part for value in values for part in (flag, value)]


def settings_cases(s):
    """Create, replace, reset and refusals of the delegation settings across processes."""
    full = [*repeat("--allow-delegate-tag", ["Rust", "ops"]), *repeat("--allow-node", ["node-b", "node-a"]),
            *repeat("--preferred-workflow", ["wf/2", "wf:1"])]
    named = {"delegatable_tags": ["Rust", "ops"], "allow_delegate_nodes": ["node-b", "node-a"],
             "preferred_workflows": ["wf/2", "wf:1"]}
    made = ok_json(write("create", s, "topic:set", 0, "--title", "Set", "--order", 0, *full))
    check(settings_of(made["topic"]) == named and made["topic"]["revision"] == 1, made)
    check(settings_of(view(s, "topic:set")) == named, "create settings lost on reopen")
    check(settings_of(listing(s)[0]) == named, "list omits settings")
    # Partial omission replaces all three lists together.
    partial = ok_json(write("set-policy", s, "topic:set", 1, "--allow-delegate-tag", "go"))["topic"]
    check(settings_of(partial) == {**DEFAULT_SETTINGS, "delegatable_tags": ["go"]} and partial["revision"] == 2, partial)
    local = ok_json(write("set-policy", s, "topic:set", 2, "--local-only"))["topic"]
    check(local["allow_delegate_nodes"] == [] and local["delegatable_tags"] == [], local)
    code, out, err = noko("show", "--store", s, "--bot", 42, "--topic", "topic:set")
    check(code == 0 and b"\tallow_delegate_nodes=[]\t" in out, out)
    reset = ok_json(write("set-policy", s, "topic:set", 3))["topic"]
    check(settings_of(reset) == DEFAULT_SETTINGS and reset["revision"] == 4, reset)
    code, out, err = noko("show", "--store", s, "--bot", 42, "--topic", "topic:set")
    check(code == 0 and b"\tallow_delegate_nodes=null\t" in out, out)
    check([e["kind"] for e in events(s, "topic:set")] == ["created", "policy_set", "policy_set", "policy_set"], "activity")
    # No-op, stale and missing replacements keep every byte.
    before = snap(s)
    fails(write("set-policy", s, "topic:set", 4), 1, NOOP)
    fails(write("set-policy", s, "topic:set", 1, "--local-only"), 1, STALE)
    fails(write("set-policy", s, "topic:ghost", 1, "--local-only"), 1, MISSING)
    fails(write("set-policy", s, "topic:set", 4, "--local-only", bot=43), 1, WRONG_BOT)
    # Modes, malformed and duplicate options are refused before storage.
    for mode in ("bundle", "presynced"):
        args = write("set-policy", s, "topic:set", 4, "--sync-mode", mode)
        fails(args, 2, REPOSITORY)
        got = drv(1000, *args)
        check(got[0] == 2 and got[2] == REPOSITORY and got[3]["calls"] == 0, got)
        fails(write("create", s, "topic:repo", 0, "--title", "Repo", "--order", 1, "--sync-mode", mode), 2, REPOSITORY)
    bad = [["--sync-mode", "remote-ref"], ["--sync-mode", "x"], ["--repo", "x"], ["--project", "x"], ["--sync", "x"],
           ["--title", "x"], ["--order", "1"], ["--local-only", "--allow-node", "n"], ["--allow-node", "n", "--local-only"],
           ["--local-only", "--local-only"], ["--allow-node"], ["--allow-node", "--local-only"], ["--allow-node", "-n"],
           ["--allow-delegate-tag", "x" * (MAX_ENTRY + 1)], repeat("--allow-node", ["n", "n"]),
           repeat("--preferred-workflow", [str(i) for i in range(MAX_ENTRIES + 1)])]
    for extra in bad:
        args = write("set-policy", s, "topic:set", 4, *extra)
        got = drv(1000, *args)
        check(got[0] == 2 and got[1] == b"" and got[2] == USAGE and got[3]["calls"] == 0, f"{extra}: {got}")
    wrong = write("set-policy", s, "topic:set", 4)[:-len(consent("set-policy", 4))] + consent("set-policy", 4, "noko.topic.create")
    fails(wrong, 2, USAGE)
    check(snap(s) == before, "a refusal changed the store")
    # Create refuses the same conflicts before storage.
    for extra in (["--local-only", "--allow-node", "n"], ["--sync-mode", "remote-ref"]):
        args = write("create", s, "topic:bad", 0, "--title", "Bad", "--order", 1, *extra)
        got = drv(1000, *args)
        check(got[0] == 2 and got[2] == USAGE and got[3]["calls"] == 0, f"{extra}: {got}")
    check(snap(s) == before, "a refused create changed the store")
    # The exact limits are accepted.
    most = [str(i) * MAX_ENTRY for i in range(MAX_ENTRIES)]
    top = ok_json(write("set-policy", s, "topic:set", 4, *repeat("--allow-delegate-tag", most)))["topic"]
    check(top["delegatable_tags"] == most, top)
    # Paused topics accept a replacement. Settled and archived topics refuse it, stale keys first.
    ok_json(write("pause", s, "topic:set", 5))
    paused = ok_json(write("set-policy", s, "topic:set", 6, "--local-only"))["topic"]
    check(paused["lifecycle"] == "paused", paused)
    ok_json(write("archive", s, "topic:set", 7))
    before = snap(s)
    fails(write("set-policy", s, "topic:set", 7), 1, STALE)
    fails(write("set-policy", s, "topic:set", 8), 1, ILLEGAL)
    check(snap(s) == before and view(s, "topic:set")["lifecycle"] == "archived", "an archive was resurrected")


def replacement_races(_unused):
    """Same-revision replacements and archive against replacement have one winner."""
    for round_ in range(8):
        d = store("replace")
        ok_json(write("create", d, "topic:r", 0, "--title", "R", "--order", 0))
        second = write("archive", d, "topic:r", 1) if round_ % 2 else write("set-policy", d, "topic:r", 1, "--allow-node", "b")
        calls = [write("set-policy", d, "topic:r", 1, "--allow-node", "a"), second]
        procs = [subprocess.Popen([str(NOKO), "topic", *a], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV) for a in calls]
        done = [(p.communicate(timeout=60), p.returncode) for p in procs]
        wins = []
        for call, ((out, err), code) in zip(calls, done):
            if code != 0 and err == BUSY:
                code, out, err = retry_busy(lambda: noko(*call))
            if code == 0:
                wins.append(call)
            else:
                check(err == STALE, f"loser {err!r}")
        shown = view(d, "topic:r")
        check(len(wins) == 1 and shown["revision"] == 2, f"round {round_}: {len(wins)} winners {shown}")
        if wins[0][0] == "archive":
            check(shown["lifecycle"] == "archived" and shown["allow_delegate_nodes"] is None, shown)
        else:
            check(shown["lifecycle"] == "active" and shown["allow_delegate_nodes"] == [wins[0][wins[0].index("--allow-node") + 1]], shown)


def settings_admission():
    """Both orders of a replacement against admission, contention and a real race."""
    def driver(verb, d, revision):
        out = subprocess.run([str(DRIVER), verb, d, "42", "topic:adm", str(revision), "5"], capture_output=True,
                             text=True, timeout=60, env=ENV).stdout
        return dict(part.split("=") for part in out.split())

    def fresh(name):
        d = store(name)
        ok_json(write("create", d, "topic:adm", 0, "--title", "Adm", "--order", 0))
        return d

    d = fresh("settings-first")
    ok_json(write("set-policy", d, "topic:adm", 1, "--local-only"))
    check(driver("admit", d, 1)["reason"] == "Stale", "admission at the replaced revision")
    check(driver("receipt", d, 1)["state"] == "Absent", "a refused admission left a receipt")

    d = fresh("settings-second")
    check(driver("admit", d, 1) == {"reason": "None", "fresh": "true"}, "admission first")
    ok_json(write("set-policy", d, "topic:adm", 1, "--local-only"))
    ok_json(write("set-policy", d, "topic:adm", 2))
    check(driver("receipt", d, 1)["state"] == "Revoked", "reset revived a receipt")
    check(driver("admit", d, 1)["reason"] == "Stale", "reset revived a revision")
    check([e["kind"] for e in events(d, "topic:adm")] == ["created", "admitted", "policy_set", "policy_set"], "one receipt")

    # A shared holder, as in a guarded commit, and an exclusive holder both block a replacement.
    import fcntl
    d = fresh("settings-busy")
    for held in (fcntl.LOCK_SH, fcntl.LOCK_EX):
        before = snap(d)
        handle = os.open(d, os.O_RDONLY)
        fcntl.flock(handle, held)
        try:
            fails(write("set-policy", d, "topic:adm", 1, "--local-only"), 1, BUSY)
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)
            os.close(handle)
        check(snap(d) == before, "a busy replacement changed the store")
    check(ok_json(write("set-policy", d, "topic:adm", 1, "--local-only"))["topic"]["revision"] == 2, "retry")

    for round_ in range(8):
        d = fresh("settings-race")
        call = write("set-policy", d, "topic:adm", 1, "--local-only")
        edit = subprocess.Popen([str(NOKO), "topic", *call], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV)
        admit = subprocess.Popen([str(DRIVER), "admit", d, "42", "topic:adm", "1", "5"], stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True, env=ENV)
        _, err = edit.communicate(timeout=60)
        out, _ = admit.communicate(timeout=60)
        if edit.returncode != 0:
            check(err == BUSY, f"replacement failed for another reason {err!r}")
            code, _, err = retry_busy(lambda: noko(*call))
            check(code == 0, f"replacement retry {err!r}")
        fields = dict(part.split("=") for part in out.split())
        if fields["reason"] == "Busy":
            fields = admit_retry(d)
        state = driver("receipt", d, 1)["state"]
        want = "Revoked" if fields["reason"] == "None" else "Absent"
        check(fields["reason"] in ("None", "Stale") and state == want, f"round {round_}: {fields} {state}")
        check(view(d, "topic:adm")["allow_delegate_nodes"] == [], "the replacement was lost")


def legacy_image():
    """A version 1 image written field by field, independent of the encoder."""
    def number(value, size=8):
        return value.to_bytes(size, "little")

    def text(value, size=1):
        return number(len(value), size) + value

    payload = (number(42) + number(1) + number(1, 1) + number(1, 4)
               + text(b"topic:old") + text(b"Old", 4) + number(0, 1) + number(0, 1) + number(1) + number(0) + number(0)
               + number(0, 1) + number(3) + number(2, 1)
               + number(1) + number(0, 1) + number(1) + number(0)
               + number(2) + number(10, 1) + number(1) + number(41)
               + number(41) + text(b"topic:old") + number(1))
    digest = 0xcbf29ce484222325
    for byte in payload:
        digest = ((digest ^ byte) * 0x100000001b3) % (1 << 64)
    return b"NKTP0001" + number(1, 4) + number(len(payload), 4) + number(digest) + payload


def legacy_cases(s):
    image = Path(s) / "topics.img"
    old = legacy_image()
    image.write_bytes(old)
    os.chmod(image, 0o600)
    check(view(s, "topic:old") == view_line(42, "topic:old", "Old", "active", False, 0, 1), "legacy view")
    check([e["kind"] for e in events(s, "topic:old")] == ["created", "admitted"], "legacy history")
    fails(write("set-policy", s, "topic:old", 1), 1, NOOP)
    fails(write("set-policy", s, "topic:old", 2, "--local-only"), 1, STALE)
    check(image.read_bytes() == old, "a read or refusal rewrote the legacy image")
    moved = ok_json(write("set-policy", s, "topic:old", 1, "--local-only"))["topic"]
    check(image.read_bytes()[8:12] == (2).to_bytes(4, "little"), "not migrated")
    for _ in range(2):
        check(view(s, "topic:old") == moved and moved["allow_delegate_nodes"] == [], "migration lost state")
    out = subprocess.run([str(DRIVER), "receipt", s, "42", "topic:old", "1", "41"], capture_output=True, text=True, env=ENV).stdout
    check("state=Revoked" in out, out)


def help_and_usage(s):
    code, out, err = noko("--help")
    check(code == 0 and err == b"" and b"noko topic list" in out and b"WRITE" in out, "root help")
    for action in ("list", "show", "create", "rename", "reorder", "pin", "unpin", "pause", "snooze", "resume",
                   "settle", "archive", "set-policy", "activity"):
        code, out, err = noko(action, "--help")
        check(code == 0 and err == b"" and out.startswith(f"Usage: noko topic {action} ".encode()), f"{action} help")
    for args in ([], ["bogus"], ["List"], ["list"], ["list", "--help", "x"], ["--help", "list"],
                 ["list", "--store", s, "--bot", "42", "--bot", "42"], ["list", "--store", s, "--bot", "0"],
                 ["list", "--store", s, "--bot", "042"], ["list", "--store", s, "--bot", "42", "--topic", "topic:a"]):
        fails(args, 2, USAGE)
    # Options of the historical command that have no current meaning are refused before any IO.
    missing = str(SCRATCH / "never-created")
    for extra in (["--repo", "x"], ["--project", "x"], ["--local-only"], ["--allow-node", "x"], ["--remote-ref", "x"],
                  ["--sync", "x"], ["--set-policy", "x"], ["--now", "5"], ["--clock", "5"]):
        fails(write("pause", missing, "topic:a", 1) + extra, 2, USAGE)
    check(not Path(missing).exists(), "usage created a store")
    # Bare, malformed and wrongly typed topic names.
    for name in ("Invalid", "-bad", "invalid_name", "topic:", "topic:UP", "general", "topic:a_b"):
        fails(["show", "--store", s, "--bot", "42", "--topic", name], 2, USAGE)


def consent_cases(s):
    before = snap(s)
    base = write("pause", s, "topic:general", 1)
    # Each consent part removed or changed is refused before any storage access.
    variants = []
    for i, token in enumerate(base):
        if token == "--write":
            variants.append(base[:i] + base[i + 1:])
        elif token in ("--profile", "--target", "--operation", "--expected"):
            variants.append(base[:i] + base[i + 2:])
            variants.append(base[:i + 1] + ["remote" if token != "--expected" else "x"] + base[i + 2:])
    head = base[:-len(consent("pause", 1))]
    variants.append(base[:-1] + ["01"])
    variants.append(head + consent("pause", 1, "noko.topic.resume"))
    variants.append(head + consent("pause", 1, "noko.topic.pause "))
    variants.append(head + consent("pause", 1, "noko.topic.PAUSE"))
    for args in variants:
        fails(args, 2, USAGE)
        code, out, err, summary = drv(1000, *args)
        check(code == 2 and out == b"" and err == USAGE and summary["calls"] == 0, f"{args} reached storage {summary}")
        check(summary["leaks"] == 0 and summary["bad"] == 0 and summary["fds"] == 0, f"{args} {summary}")
    # A read never carries consent, and create observes revision zero only.
    fails(["show", "--store", s, "--bot", "42", "--topic", "topic:general", "--write"], 2, USAGE)
    fails(write("create", s, "topic:zzz", 1, "--title", "x", "--order", 5), 2, USAGE)
    check(snap(s) == before, "a denial changed the directory")


def lifecycle_and_order(a, b):
    """Two independent stores with the same topic IDs."""
    check(listing(a) == [] and listing(b, bot=7) == [], "empty stores list nothing")
    for s, bot in ((a, 42), (b, 7)):
        fails(["show", "--store", s, "--bot", str(bot), "--topic", "topic:general"], 1, MISSING)
        code, out, err = noko("list", "--store", s, "--bot", bot)
        check((code, out, err) == (0, b"", b""), "text list of an empty store")
        check(snap(s) == {}, "an empty read created files")
    # Explicit creation, same IDs, different sentinel titles.
    first = ok_json(write("create", a, "topic:general", 0, "--title", "Alpha store", "--order", 0))
    check(first == {"topic": view_line(42, "topic:general", "Alpha store", "active", False, 0, 1), "order": 1}, first)
    second = ok_json(write("create", b, "topic:general", 0, "--title", "Beta store", "--order", 0, bot=7))
    check(second["topic"]["title"] == "Beta store" and second["topic"]["bot"] == 7, second)
    ok_json(write("create", a, "topic:ops", 0, "--title", '運用 "ops"\n\\', "--order", 1))
    ok_json(write("create", b, "topic:ops", 0, "--title", "Ops B", "--order", 1, bot=7))
    tops = listing(a)
    check([t["id"] for t in tops] == ["topic:general", "topic:ops"] and tops[1]["title"] == '運用 "ops"\n\\', tops)
    check([t["title"] for t in listing(b, bot=7)] == ["Beta store", "Ops B"], "stores stayed independent")
    code, out, err = noko("list", "--store", a, "--bot", 42)
    check(code == 0 and err == b"" and out.count(b"\n") == 2 and b"\\n\\\\" in out and b"title=\xe9\x81\x8b\xe7\x94\xa8" in out, out)
    # Refusals: second bot, duplicates, missing policy.
    before = snap(a)
    fails(write("create", a, "topic:other", 0, "--title", "Other", "--order", 2, bot=43), 1, WRONG_BOT)
    fails(write("create", a, "topic:general", 0, "--title", "Other", "--order", 2), 1, DUPLICATE)
    fails(write("create", a, "topic:other", 0, "--title", "Alpha store", "--order", 2), 1, DUPLICATE)
    fails(write("create", a, "topic:other", 0, "--title", "Other", "--order", 1), 1, STALE_ORDER + b"noko: current order version 2\n")
    fails(["list", "--store", a, "--bot", "43"], 1, WRONG_BOT)
    fails(write("pause", a, "topic:ghost", 1), 1, MISSING)
    fails(write("rename", a, "topic:general", 1, "--title", "x", bot=43), 1, WRONG_BOT)
    check(snap(a) == before, "a refusal changed the store")
    # Rename keeps the ID, stale and no-op are refused.
    fails(write("rename", a, "topic:general", 5, "--title", "Renamed"), 1, STALE)
    renamed = ok_json(write("rename", a, "topic:general", 1, "--title", "日本語 Renamed"))
    check(renamed["topic"]["title"] == "日本語 Renamed" and renamed["topic"]["revision"] == 2 and renamed["topic"]["id"] == "topic:general", renamed)
    fails(write("rename", a, "topic:general", 2, "--title", "日本語 Renamed"), 1, NOOP)
    fails(write("rename", a, "topic:general", 2, "--title", "x" * 257), 2, USAGE)
    check(ok_json(write("rename", a, "topic:general", 2, "--title", "x" * 256))["topic"]["title"] == "x" * 256, "256 bytes")
    ok_json(write("rename", a, "topic:general", 3, "--title", "日本語 Renamed"))
    # Order: pin, reorder, unpin with explicit order versions.
    pinned = ok_json(write("pin", a, "topic:ops", 1, "--order", 2))
    check(pinned["order"] == 3 and pinned["topic"]["pinned"] and pinned["topic"]["index"] == 0, pinned)
    check([t["id"] for t in listing(a)] == ["topic:ops", "topic:general"], "pinned first")
    fails(write("reorder", a, "topic:general", 4, "--order", 2, "--index", 0), 1, STALE_ORDER + b"noko: current order version 3\n")
    fails(write("reorder", a, "topic:general", 4, "--order", 3, "--index", 1), 1, INVALID)
    fails(write("reorder", a, "topic:general", 4, "--order", 3, "--index", 0), 1, NOOP)
    unpinned = ok_json(write("unpin", a, "topic:ops", 2, "--order", 3))
    check(unpinned["order"] == 4 and [t["id"] for t in listing(a)] == ["topic:general", "topic:ops"], unpinned)
    moved = ok_json(write("reorder", a, "topic:ops", 3, "--order", 4, "--index", 0))
    check(moved["order"] == 5 and [t["id"] for t in listing(a)] == ["topic:ops", "topic:general"], moved)
    # Lifecycle: pause, resume, settle, archive.
    check(ok_json(write("pause", a, "topic:ops", 4))["topic"]["lifecycle"] == "paused", "pause")
    fails(write("pause", a, "topic:ops", 5), 1, ILLEGAL)
    fails(write("rename", a, "topic:ops", 4, "--title", "Stale"), 1, STALE)
    check(ok_json(write("rename", a, "topic:ops", 5, "--title", "Paused rename"))["topic"]["lifecycle"] == "paused", "paused rename")
    check(ok_json(write("resume", a, "topic:ops", 6))["topic"]["lifecycle"] == "active", "resume")
    fails(write("resume", a, "topic:ops", 7), 1, ILLEGAL)
    check(ok_json(write("settle", a, "topic:ops", 7))["topic"]["lifecycle"] == "settled", "settle")
    fails(write("pause", a, "topic:ops", 8), 1, ILLEGAL)
    fails(write("rename", a, "topic:ops", 8, "--title", "No"), 1, ILLEGAL)
    check(ok_json(write("archive", a, "topic:ops", 8))["topic"]["lifecycle"] == "archived", "archive")
    fails(write("archive", a, "topic:ops", 9), 1, ILLEGAL)
    check(ok_json(write("archive", a, "topic:general", 4))["topic"]["lifecycle"] == "archived", "archive the rest")
    fails(write("create", a, "topic:late", 0, "--title", "Late", "--order", 5, bot=43), 1, WRONG_BOT)
    check(len(listing(a)) == 2 and all(t["lifecycle"] == "archived" for t in listing(a)), "archives stay listed")
    # The other store never moved.
    check([t["revision"] for t in listing(b, bot=7)] == [1, 1], "the second store changed")


def snooze_and_time(s):
    ok_json(write("create", s, "topic:nap", 0, "--title", "Nap", "--order", 0))
    now = int(time.time())
    # Public commands use trusted system time. A deadline outside 1..86400 seconds is refused.
    for until in (now - 10, now, now + 90000):
        fails(write("snooze", s, "topic:nap", 1, "--until", until), 1, BAD_DEADLINE)
    fails(write("snooze", s, "topic:nap", 1, "--until", "9223372036854775808"), 2, USAGE)
    for flag in ("--now", "--clock", "--tick"):
        fails(write("snooze", s, "topic:nap", 1, "--until", now + 100, flag, "5"), 2, USAGE)
    env = dict(ENV, NOKO_NOW="1", TOPIC_NOW="1", NOKO_CLOCK="1")
    code, out, err = noko(*write("snooze", s, "topic:nap", 1, "--until", now - 5), env=env)
    check(code == 1 and err == BAD_DEADLINE, "an environment hook changed the clock")
    snoozed = ok_json(write("snooze", s, "topic:nap", 1, "--until", now + 3600))
    check(snoozed["topic"]["lifecycle"] == "snoozed" and snoozed["topic"]["deadline"] == now + 3600, snoozed)
    fails(write("resume", s, "topic:nap", 2), 1, NOT_DUE)
    fails(write("pause", s, "topic:nap", 2), 1, ILLEGAL)
    check(view(s, "topic:nap")["lifecycle"] == "snoozed", "time alone or a refusal changed the snooze")
    ok_json(write("rename", s, "topic:nap", 2, "--title", "Still snoozed"))
    ok_json(write("settle", s, "topic:nap", 3))


def synthetic_clock(s):
    """Exact deadlines and clock regression through the test driver's injected clock."""
    code, out, err, summary = drv(1000, *write("create", s, "topic:tick", 0, "--title", "Tick", "--order", 0))
    check(code == 0 and summary["calls"] == 1, "create under the driver")
    # Snooze at 1000 until 2000, then probe the deadline.
    code, out, err, _ = drv(1000, *write("snooze", s, "topic:tick", 1, "--until", 2000))
    check(code == 0 and json.loads(out)["topic"]["deadline"] == 2000, out)
    for clock, want in ((1999, NOT_DUE), (0, CLOCK_REGRESSED), (999, CLOCK_REGRESSED)):
        before = snap(s)
        got = drv(clock, *write("resume", s, "topic:tick", 2))
        check(got[0] == 1 and got[1] == b"" and got[2] == want, f"resume at {clock}: {got}")
        check(snap(s) == before, f"resume at {clock} changed the store")
    code, out, err, _ = drv(2000, *write("resume", s, "topic:tick", 2))
    check(code == 0 and json.loads(out)["topic"]["lifecycle"] == "active", f"resume at the exact deadline {out!r} {err!r}")
    # The last timed edit was at 2000. Earlier clocks regress, equal and later do not.
    got = drv(1999, *write("snooze", s, "topic:tick", 3, "--until", 2500))
    check(got[0] == 1 and got[2] == CLOCK_REGRESSED, f"regressed snooze {got}")
    for until in (2000, 2000 + 86401):
        got = drv(2000, *write("snooze", s, "topic:tick", 3, "--until", until))
        check(got[0] == 1 and got[2] == BAD_DEADLINE, f"bad deadline {until} {got}")
    got = drv(2000, *write("snooze", s, "topic:tick", 3, "--until", 2000 + 86400))
    check(got[0] == 0, "the full 86400 seconds are allowed")
    got = drv(2000 + 86400 + 5, *write("resume", s, "topic:tick", 4))
    check(got[0] == 0, "late resume")
    # Clock failure and out-of-range ticks fail closed before storage.
    before = snap(s)
    for clock in ("fail", "huge"):
        got = drv(clock, *write("snooze", s, "topic:tick", 5, "--until", 100))
        check(got[0] == 1 and got[1] == b"" and got[2] == CLOCK and got[3]["calls"] == 0, f"clock {clock}: {got}")
        got = drv(clock, *write("resume", s, "topic:tick", 5))
        check(got[0] == 1 and got[2] == CLOCK and got[3]["calls"] == 0, f"clock {clock}: {got}")
    # Untimed commands never sample the clock.
    got = drv("fail", *write("pause", s, "topic:tick", 5))
    check(got[0] == 0, "pause does not need time")
    check(snap(s) != before, "pause changed nothing")


def activity_cases(s):
    ok_json(write("create", s, "topic:a", 0, "--title", "A", "--order", 0))
    ok_json(write("create", s, "topic:b", 0, "--title", "B", "--order", 1))
    revision = {"topic:a": 1, "topic:b": 1}

    def edit(topic, title):
        r = ok_json(write("rename", s, topic, revision[topic], "--title", title))
        revision[topic] = r["topic"]["revision"]

    # Interleave edits of both topics. Each timeline stays separate.
    for i in range(3):
        edit("topic:a", f"A{i}")
        edit("topic:b", f"B{i}")
    a_events = events(s, "topic:a")
    b_events = events(s, "topic:b")
    check([e["kind"] for e in a_events] == ["created", "renamed", "renamed", "renamed"], a_events)
    check([e["sequence"] for e in a_events] == [1, 2, 3, 4] and [e["revision"] for e in a_events] == [1, 2, 3, 4], a_events)
    check(len(b_events) == 4 and [e["kind"] for e in b_events] == ["created", "renamed", "renamed", "renamed"], b_events)
    # Identical pages replay byte for byte, an empty page keeps its cursor.
    first = activity(s, "topic:a", 0, 2)
    check(first == activity(s, "topic:a", 0, 2), "replayed page differs")
    code, out, err = activity(s, "topic:a", 4, 5)
    check(code == 0 and json.loads(out) == {"topic": "topic:a", "events": [], "cursor": "42/topic:a/4"}, out)
    code, out, err = noko("activity", "--store", s, "--bot", 42, "--topic", "topic:a", "--cursor", "42/topic:a/3", "--limit", 32)
    check(code == 0 and out.decode().splitlines() == ["renamed\t4\t4\t0", "cursor 42/topic:a/4"], out)
    # Future, crossed and malformed cursors.
    fails(["activity", "--store", s, "--bot", "42", "--topic", "topic:a", "--cursor", "42/topic:a/5", "--limit", "2"], 1, CURSOR_FUTURE)
    for cursor in ("43/topic:a/0", "42/topic:b/0", "0/topic:a/0", "42/topic:a", "42/topic:a/x", "42/topic:a/0/0"):
        before = snap(s)
        args = ["activity", "--store", s, "--bot", "42", "--topic", "topic:a", "--cursor", cursor, "--limit", "2"]
        got = drv(1, *args)
        check(got[0] == 2 and got[2] == USAGE and got[3]["calls"] == 0, f"cursor {cursor}: {got}")
        check(snap(s) == before, "a crossed cursor touched the store")
    fails(["activity", "--store", s, "--bot", "43", "--topic", "topic:a", "--cursor", "43/topic:a/0", "--limit", "2"], 1, WRONG_BOT)
    fails(["activity", "--store", s, "--bot", "42", "--topic", "topic:ghost", "--cursor", "42/topic:ghost/0", "--limit", "2"], 1, MISSING)
    for limit in ("0", "33"):
        fails(["activity", "--store", s, "--bot", "42", "--topic", "topic:a", "--cursor", "42/topic:a/0", "--limit", limit], 2, USAGE)
    # More than 32 events expire old cursors. Restart at oldest minus one, never a silent gap.
    for i in range(40):
        edit("topic:a", f"Long {i}")
    code, out, err = activity(s, "topic:a", 0, 4)
    match = re.fullmatch(rb"noko: error: cursor history has expired\nnoko: restart after (\d+)\n", err)
    check(code == 1 and out == b"" and match is not None, f"expired cursor {code} {out!r} {err!r}")
    restart = int(match.group(1))
    check(restart == 44 - 32, f"restart value {restart}")
    seen, after = [], restart
    while True:
        code, out, err = activity(s, "topic:a", after, 32)
        check(code == 0, f"restart read {err!r}")
        page = json.loads(out)
        if not page["events"]:
            break
        seen += [e["sequence"] for e in page["events"]]
        after = page["events"][-1]["sequence"]
    check(seen == list(range(restart + 1, 44 + 1)) and len(seen) == 32, f"retained window {seen}")
    check(events(s, "topic:b") == b_events, "the other topic moved")
    check(view(s, "topic:a")["revision"] == 44, "current view after history rollover")


def admission_and_races(s, full_cap):
    ok_json(write("create", s, "topic:adm", 0, "--title", "Adm", "--order", 0))

    def admit(rev, req, topic="topic:adm", bot=42):
        out = subprocess.run([str(DRIVER), "admit", s, str(bot), topic, str(rev), str(req)], capture_output=True, text=True,
                             timeout=60, env=ENV).stdout
        return dict(part.split("=") for part in out.split())

    def receipt(rev, req, topic="topic:adm", bot=42):
        out = subprocess.run([str(DRIVER), "receipt", s, str(bot), topic, str(rev), str(req)], capture_output=True, text=True,
                             timeout=60, env=ENV).stdout
        return dict(part.split("=") for part in out.split())

    check(admit(1, 100) == {"reason": "None", "fresh": "true"}, "fresh receipt")
    check(admit(1, 100) == {"reason": "None", "fresh": "false"}, "exact retry")
    check(view(s, "topic:adm")["revision"] == 1, "admission changed the revision")
    kinds = [e["kind"] for e in events(s, "topic:adm")]
    check(kinds == ["created", "admitted"], kinds)
    check(receipt(1, 100)["state"] == "Current", "receipt current")
    check(admit(1, 101)["fresh"] == "true", "a second request id on the same binding")
    # Stale and inactive denials precede request conflicts.
    ok_json(write("pause", s, "topic:adm", 1))
    check(receipt(1, 100)["state"] == "Revoked", "pause revokes the receipt")
    check(admit(1, 100)["reason"] == "Stale", "stale key")
    check(admit(2, 100)["reason"] == NOT_ACTIVE, "inactive topic")
    check(admit(2, 999)["reason"] == NOT_ACTIVE, "inactive precedes conflicts")
    ok_json(write("resume", s, "topic:adm", 2))
    check(receipt(1, 100)["state"] == "Revoked", "a receipt stays revoked after resume")
    check(admit(1, 100)["reason"] == "Stale", "a stale receipt is no permission")
    check(admit(3, 100)["reason"] == "Conflict", "request id bound to another revision")
    check(receipt(3, 100)["state"] == "Conflict", "receipt conflict")
    check(admit(3, 0)["reason"] == "Invalid", "zero request")
    check(admit(3, 7, bot=43)["reason"] == "Wrong_Bot", "foreign bot")
    check(admit(3, 7, topic="topic:ghost")["reason"] == "Missing", "missing policy")
    # Two stores never share receipts.
    other = store("adm-other")
    ok_json(write("create", other, "topic:adm", 0, "--title", "Adm other", "--order", 0, bot=9))
    check(subprocess.run([str(DRIVER), "receipt", other, "9", "topic:adm", "1", "101"], capture_output=True, text=True,
                         env=ENV).stdout.split()[0] == "state=Absent", "receipts are per store")

    # Pause first leaves no receipt, admit first leaves one revoked receipt.
    for first in ("pause", "admit"):
        d = store("order-" + first)
        ok_json(write("create", d, "topic:adm", 0, "--title", "Adm", "--order", 0))
        if first == "pause":
            ok_json(write("pause", d, "topic:adm", 1))
            out = subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout
            check("reason=Stale" in out, out)
            check("state=Absent" in subprocess.run([str(DRIVER), "receipt", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout, "no receipt")
        else:
            out = subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout
            check("fresh=true" in out, out)
            ok_json(write("pause", d, "topic:adm", 1))
            ok_json(write("resume", d, "topic:adm", 2))
            check("state=Revoked" in subprocess.run([str(DRIVER), "receipt", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout, "revoked")
    # A real race of the CLI pause against admission: both serial orders are acceptable, nothing else.
    outcomes = set()
    for round_ in range(10):
        d = store("race")
        ok_json(write("create", d, "topic:adm", 0, "--title", "Adm", "--order", 0))
        pause = subprocess.Popen([str(NOKO), "topic", *write("pause", d, "topic:adm", 1)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV)
        admit_p = subprocess.Popen([str(DRIVER), "admit", d, "42", "topic:adm", "1", "5"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
        pout, perr = pause.communicate(timeout=60)
        aout, _ = admit_p.communicate(timeout=60)
        if pause.returncode != 0:
            check(perr == BUSY, f"pause failed for another reason {perr!r}")
            code, pout, perr = retry_busy(lambda: noko(*write("pause", d, "topic:adm", 1)))
            check(code == 0, f"pause retry {perr!r}")
        fields = dict(part.split("=") for part in aout.split())
        if fields["reason"] == "Busy":
            fields = admit_retry(d)
        state = subprocess.run([str(DRIVER), "receipt", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout
        if fields["reason"] == "None":
            check("state=Revoked" in state, f"admit then pause {aout} {state}")
            outcomes.add("admit-first")
        else:
            check(fields["reason"] == "Stale" and "state=Absent" in state, f"pause then admit {aout} {state}")
            outcomes.add("pause-first")
        check(view(d, "topic:adm")["lifecycle"] == "paused", "the pause was lost")
    # Receipt cap: 1024 fresh requests, an exact retry at capacity, then a full table.
    d = store("cap")
    ok_json(write("create", d, "topic:adm", 0, "--title", "Adm", "--order", 0))
    limit = 1024 if full_cap else 16
    if full_cap:
        for request in range(1, 1025):
            out = subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", str(request)], capture_output=True, text=True, env=ENV).stdout
            check("reason=None fresh=true" in out, f"request {request}: {out}")
        check("reason=Admission_Full" in subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", "1025"], capture_output=True, text=True, env=ENV).stdout, "table full")
        check("reason=None fresh=false" in subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", "7"], capture_output=True, text=True, env=ENV).stdout, "exact retry at capacity")
        check(view(d, "topic:adm")["revision"] == 1, "receipts changed the revision")
    else:
        for request in range(1, limit + 1):
            out = subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", str(request)], capture_output=True, text=True, env=ENV).stdout
            check("reason=None fresh=true" in out, f"request {request}: {out}")


def admit_retry(d):
    for _ in range(200):
        out = subprocess.run([str(DRIVER), "admit", d, "42", "topic:adm", "1", "5"], capture_output=True, text=True, env=ENV).stdout
        fields = dict(part.split("=") for part in out.split())
        if fields["reason"] != "Busy":
            return fields
        time.sleep(0.01)
    raise AssertionError("admit stayed busy")


def competing_edits(_unused):
    """Two processes edit the order with the same order version: one winner, no lost update."""
    for round_ in range(6):
        d = store("compete")
        ok_json(write("create", d, "topic:c1", 0, "--title", "C1", "--order", 0))
        ok_json(write("create", d, "topic:c2", 0, "--title", "C2", "--order", 1))
        calls = [write("pin", d, "topic:c1", 1, "--order", 2), write("pin", d, "topic:c2", 1, "--order", 2)]
        procs = [subprocess.Popen([str(NOKO), "topic", *a], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV) for a in calls]
        done = [(p.communicate(timeout=60), p.returncode) for p in procs]
        wins, losses = [], []
        for call, ((out, err), code) in zip(calls, done):
            if code == 0:
                wins.append(call)
                continue
            if err == BUSY:
                # Recheck a Busy loser with its original inputs.
                code, out, err = noko(*call)
                if code == 0:
                    wins.append(call)
                    continue
            losses.append((call, err))
        check(len(wins) == 1 and len(losses) == 1, f"round {round_}: wins {len(wins)} losses {len(losses)}")
        call, err = losses[0]
        check(err == STALE_ORDER + b"noko: current order version 3\n", f"loser {err!r}")
        pinned = [t["id"] for t in listing(d) if t["pinned"]]
        check(len(pinned) == 1 and pinned[0] == wins[0][6], f"lost update {pinned}")
        check(len([e for e in events(d, pinned[0]) if e["kind"] == "pinned"]) == 1, "one pin event")
        # Order recovery: reopen, use the reported order version and the unchanged revision.
        loser_topic = call[6]
        recovered = ok_json(write("pin", d, loser_topic, 1, "--order", 3))
        check(recovered["order"] == 4 and all(t["pinned"] for t in listing(d)), recovered)


def private_failures(s):
    ok_json(write("create", s, "topic:u", 0, "--title", "U", "--order", 0))
    image = Path(s) / "topics.img"
    good = image.read_bytes()
    # Reads and denials leave the directory untouched.
    before = snap(s)
    view(s, "topic:u")
    listing(s)
    fails(write("pause", s, "topic:u", 9), 1, STALE)
    check(snap(s) == before, "reads or denials changed the directory")
    for name, data, err in (("flip", good[:-1] + bytes([good[-1] ^ 255]), CORRUPT), ("truncated", good[: len(good) // 2], CORRUPT),
                            ("empty", b"", CORRUPT)):
        d = store("corrupt-" + name)
        (Path(d) / "topics.img").write_bytes(data)
        os.chmod(Path(d) / "topics.img", 0o600)
        before = snap(d)
        for args in (["list", "--store", d, "--bot", "42"], ["show", "--store", d, "--bot", "42", "--topic", "topic:u"],
                     write("pause", d, "topic:u", 1)):
            fails(args, 1, err)
        check(snap(d) == before, f"{name} was repaired")
    d = store("wide-image")
    (Path(d) / "topics.img").write_bytes(good)
    os.chmod(Path(d) / "topics.img", 0o644)
    fails(["list", "--store", d, "--bot", "42"], 1, UNSAFE)
    fails(write("pause", d, "topic:u", 1), 1, UNSAFE)
    d = store("open-dir")
    os.chmod(d, 0o755)
    fails(["list", "--store", d, "--bot", "42"], 1, UNSAFE)
    os.chmod(d, 0o700)
    link = SCRATCH / "link-to-store"
    os.symlink(s, link)
    fails(["list", "--store", str(link), "--bot", "42"], 1, OPEN)
    fails(["list", "--store", str(SCRATCH / "absent"), "--bot", "42"], 1, OPEN)
    check(not (SCRATCH / "absent").exists(), "a missing store was created")
    d = store("image-link")
    os.symlink(image, Path(d) / "topics.img")
    fails(["list", "--store", d, "--bot", "42"], 1, UNSAFE)
    d = store("stage-link")
    os.symlink("elsewhere", Path(d) / "topics.stage")
    fails(write("create", d, "topic:u", 0, "--title", "U", "--order", 0), 1, UNSAFE)
    # Busy: a held lock denies both reads and writes without touching the store.
    import fcntl
    d = store("busy")
    ok_json(write("create", d, "topic:u", 0, "--title", "U", "--order", 0))
    before = snap(d)
    handle = os.open(d, os.O_RDONLY)
    fcntl.flock(handle, fcntl.LOCK_EX)
    try:
        fails(["list", "--store", d, "--bot", "42"], 1, BUSY)
        fails(write("pause", d, "topic:u", 1), 1, BUSY)
    finally:
        fcntl.flock(handle, fcntl.LOCK_UN)
        os.close(handle)
    check(snap(d) == before, "busy changed the store")
    ok_json(write("pause", d, "topic:u", 1))
    # Closed output: the failed write is reported and the committed edit stays visible on reopen.
    d = store("closed-out")
    ok_json(write("create", d, "topic:u", 0, "--title", "U", "--order", 0))
    read_end, write_end = os.pipe()
    os.close(read_end)
    result = subprocess.run([str(NOKO), "topic", *write("pause", d, "topic:u", 1)], stdout=write_end, stderr=subprocess.PIPE, env=ENV)
    os.close(write_end)
    check(result.returncode == 1 and b"writing the result failed" in result.stderr, f"closed output {result.returncode} {result.stderr!r}")
    check(view(d, "topic:u")["lifecycle"] == "paused", "the hidden edit must be inspectable after reopen")
    # Nothing reads stdin and no stream leaks inputs.
    d = store("leaks")
    sentinel = "SENTINEL-TITLE-9f3"
    ok_json(write("create", d, "topic:u", 0, "--title", sentinel, "--order", 0))
    for args in (write("rename", d, "topic:u", 7, "--title", sentinel + "x"), write("create", d, "topic:u", 0, "--title", sentinel, "--order", 1),
                 ["show", "--store", d, "--bot", "43", "--topic", "topic:u"], write("pause", str(SCRATCH / "none" / sentinel), "topic:u", 1),
                 write("pause", d, "topic:u", 1, "--title", sentinel)):
        code, out, err = noko(*args, stdin=sentinel.encode())
        check(code != 0 and out == b"" and sentinel.encode() not in err and d.encode() not in err and len(err) < 256, f"{args} leaked {err!r}")
    code, out, err = noko("list", "--store", d, "--bot", 42, stdin=b"")
    check(code == 0, "stdin must not matter")


def sweeps(s):
    """Allocation failure sweeps: every failing allocation is a clean denial, nothing leaks, nothing commits early."""
    ok_json(write("create", s, "topic:m", 0, "--title", "M", "--order", 0))
    ok_json(write("create", s, "topic:n", 0, "--title", "N", "--order", 1))
    cases = [(["list", "--store", s, "--bot", "42"], False),
             (["show", "--store", s, "--bot", "42", "--topic", "topic:m"], False),
             (["activity", "--store", s, "--bot", "42", "--topic", "topic:m", "--cursor", "42/topic:m/0", "--limit", "5"], False),
             (write("pause", s, "topic:m", 1), True),
             (write("rename", s, "topic:n", 1, "--title", "N2"), True),
             (write("set-policy", s, "topic:n", 2, "--allow-node", "node-a", "--preferred-workflow", "wf"), True)]
    for args, writes in cases:
        before = len(events(s, "topic:m")) + len(events(s, "topic:n"))
        result = subprocess.run([str(DRIVER), "sweep", "1000", *map(str, args)], capture_output=True, text=True, timeout=300, env=ENV, cwd=SCRATCH)
        check(result.returncode == 0, f"sweep {args[0]} {result.returncode} {result.stderr}")
        rows = [dict(part.split("=") for part in line.split()[1:]) for line in result.stdout.splitlines() if line.startswith("sweep ")]
        check(len(rows) >= 2, f"sweep {args[0]} never failed an allocation")
        for row in rows:
            check(row["leaks"] == "0" and row["bad"] == "0" and row["fds"] == "0", f"sweep {args[0]} {row}")
        check(all(r["code"] == "1" for r in rows[:-1]) and rows[-1]["code"] == "0", f"sweep {args[0]} {rows}")
        after = len(events(s, "topic:m")) + len(events(s, "topic:n"))
        check(after == before + (1 if writes else 0), f"sweep {args[0]} changed {before} to {after}")
    # Success and failure paths of the plain command report no leaks or descriptors.
    for args in (["list", "--store", s, "--bot", "42"], ["show", "--store", s, "--bot", "42", "--topic", "topic:ghost"],
                 write("pause", s, "topic:ghost", 1), ["list", "--store", s, "--bot", "42", "--output", "yaml"],
                 ["list", "--store", str(SCRATCH / "absent"), "--bot", "42"]):
        code, out, err, summary = drv(1000, *args)
        check(summary["leaks"] == 0 and summary["bad"] == 0 and summary["fds"] == 0, f"{args} {summary}")


def run_all():
    a, b = store("a"), store("b")
    help_and_usage(a)
    consent_cases(a)
    lifecycle_and_order(a, b)
    snooze_and_time(store("snooze"))
    synthetic_clock(store("clock"))
    activity_cases(store("activity"))
    settings_cases(store("settings"))
    replacement_races(None)
    settings_admission()
    legacy_cases(store("legacy"))
    competing_edits(store("compete"))
    admission_and_races(store("admission"), full_cap=(MODE == check_modes.last()))
    private_failures(store("private"))
    sweeps(store("sweep"))


def main():
    global NOKO, DRIVER, SCRATCH, ENV, MODE
    NOKO, DRIVER, SCRATCH, MODE = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
    home = SCRATCH / "home"
    home.mkdir(mode=0o700)
    ENV = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(SCRATCH), "TMP": str(SCRATCH), "TEMP": str(SCRATCH)}
    signal.signal(signal.SIGALRM, lambda *_: sys.exit("topic CLI checks timed out"))
    signal.alarm(3000)
    run_all()
    print("topic CLI checks ok", MODE)


if __name__ == "__main__":
    main()
