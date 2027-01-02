#!/usr/bin/env python3
"""Real CLI fixtures for `noko events schedules`.

Usage: check.py DEBUG_NOKO SPEED_NOKO WORK_DIR (absolute paths).

WORK_DIR is a new directory inside the private Raven run directory. Every
fixture root, HOME, XDG and temporary path lives below it. Real time is never
overridden. Expected next times are computed here from the bracketing clock.
"""
import calendar
import fcntl
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import preview

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if len(sys.argv) != 4 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3]):
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO ABS_WORK_DIR")
DEBUG, SPEED = sys.argv[1:3]
WORK = Path(sys.argv[3])
failures = []
checked = 0
counter = [0]


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def mkdir(path, mode=0o700):
    path.mkdir(mode=mode)
    os.chmod(path, mode)
    return path


mkdir(WORK)
HOME = mkdir(WORK / "home")
TMP = mkdir(WORK / "tmp")
BASE_ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME), "XDG_DATA_HOME": str(HOME),
            "XDG_STATE_HOME": str(HOME), "XDG_CACHE_HOME": str(HOME), "TMPDIR": str(TMP), "TMP": str(TMP), "TEMP": str(TMP)}


def fixture(document, mode=0o600):
    counter[0] += 1
    root = mkdir(WORK / f"root-{counter[0]:03d}")
    if document is not None:
        data = document if isinstance(document, bytes) else json.dumps(document).encode()
        (root / "events.json").write_bytes(data)
        os.chmod(root / "events.json", mode)
    return root


def run(exe, root, *args):
    env = dict(BASE_ENV)
    if root is not None:
        env["NOKO_EVENTS_OFFLINE_ROOT"] = str(root)
    p = subprocess.run([exe, "events", *args], env=env, cwd=WORK, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    return p.returncode, p.stdout, p.stderr


def schedules(exe, root, *args):
    return run(exe, root, "schedules", *args)


def iso(second):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(second))


def row(id_, schedule, paused=False, policy="skip", next_time=None):
    text = json.dumps({"id": id_, "kind": "cron", "next_fire_time": next_time, "overlap_policy": policy,
                       "paused": paused, "schedule": schedule}, separators=(",", ":"), sort_keys=True, ensure_ascii=False)
    return text


MINUTE = "0 * * * * *"
YEARLY = "0 0 0 1 1 *"
MIXED = {
    "sources": [
        {"kind": "webhook", "id": "hook"},
        {"kind": "cron", "id": "zulu", "schedule": YEARLY, "paused": True, "overlapPolicy": "cancel-running"},
        {"kind": "file-change", "id": "watch", "path": "/nowhere"},
        {"kind": "cron", "id": "alpha \"é\"\t", "schedule": MINUTE},
    ],
    "rules": [{"id": "r", "source": "hook", "workflow": "none", "input_template": {"x": "{{event.id}}"}}],
}


def timed(exe, root, args, expected_of):
    """Run once between two clock readings. The output must match one of the
    seconds in the bracket."""
    before = int(time.time())
    code, out, err = schedules(exe, root, *args)
    after = int(time.time())
    allowed = {expected_of(second) for second in range(before, after + 1)}
    check(code == 0 and err == b"" and out in allowed, f"{args}: exit {code} stdout {out!r} stderr {err!r} allowed {allowed}")
    return out


def minute_after(second):
    return iso((second // 60 + 1) * 60)


def year_after(second):
    return iso(calendar.timegm((time.gmtime(second).tm_year + 1, 1, 1, 0, 0, 0)))


preview.ordering(check)
preview_traces = preview.formal(WORK.with_name(WORK.name + "-preview"), check)
for exe in check_modes.given((DEBUG, SPEED)):
    preview.regression(exe, fixture, schedules, check)
    preview.cli(exe, WORK, fixture, schedules, timed, row, minute_after, check)
    for trace, length in preview_traces:
        try:
            preview.replay(exe, trace, length, fixture, schedules, timed, row, minute_after, check)
        except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
            check(False, f"preview replay {trace}: {exc}")
    print(f"preview production replay: {len(preview_traces)} traces in {WORK.with_name(WORK.name + '-preview')}", flush=True)
    root = fixture(MIXED)
    original = (root / "events.json").read_bytes()
    zulu = row("zulu", YEARLY, True, "cancel-running")

    def alpha(second):
        return row("alpha \"é\"\t", MINUTE, next_time=minute_after(second))

    for flags in ([], ["--output", "text"], ["--output=table"]):
        timed(exe, root, ["list", *flags], lambda s: f"[{zulu},{alpha(s)}]\n".encode())
    timed(exe, root, ["list", "--output", "json"], lambda s: f'{{"schedules":[{zulu},{alpha(s)}]}}\n'.encode())
    timed(exe, root, ["--output", "jsonl", "list"], lambda s: f"{zulu}\n{alpha(s)}\n".encode())
    for mode in ("text", "table", "json", "jsonl"):
        timed(exe, root, ["inspect", "alpha \"é\"\t", "--output", mode], lambda s: f"{alpha(s)}\n".encode())
    # Ignored options neither filter, truncate nor open files.
    ignored = ["--scope", "user", "--status", "failed", "--limit", "1", "--event-file", "/none", "--file", "/none",
               "--mock-scenario", "/none", "--runtime-environment-channel", "none", "--dry-run", "--read-only"]
    timed(exe, root, ["list", *ignored], lambda s: f"[{zulu},{alpha(s)}]\n".encode())
    check((root / "events.json").read_bytes() == original, "reads changed the file")

    for missing in ("hook", "watch", "ZULU", "zulu ", "nope"):
        for op in ("inspect", "cancel"):
            code, out, err = schedules(exe, root, op, missing)
            check((code, out, err) == (1, b"", b"schedule not found\n"), f"{op} {missing!r}: {code} {out!r} {err!r}")
    check((root / "events.json").read_bytes() == original, "a refused lookup changed the file")

    usage = [
        ([], "unknown events operation"),
        (["drop"], "unknown events operation"),
        (["list", "extra"], "invalid event command arguments"),
        (["inspect"], "invalid event command arguments"),
        (["cancel"], "invalid event command arguments"),
        (["cancel", "a", "b"], "invalid event command arguments"),
        (["list", "--output", "yaml"], "invalid output format"),
        (["list", "--output"], "missing value for --output"),
        (["list", "--output="], "invalid option"),
        (["list", "-o"], "invalid option"),
        (["list", "--"], "invalid option"),
        (["list", "--event-root", "/x"], "unknown option --event-root"),
        (["list", "--store", "/x"], "unknown option --store"),
        (["list", "--output", "json", "--output", "json"], "duplicate option --output"),
        (["list", "--limit", "0"], "--limit must be between 1 and 1000"),
        (["list", "--limit", "1001"], "--limit must be between 1 and 1000"),
        (["list", "--scope", "x"], "invalid scope"),
        (["list", "--status", "x"], "invalid event status"),
    ]
    for args, message in usage:
        # No root is selected, so any file access would change the diagnostic.
        code, out, err = schedules(exe, None, *args)
        check((code, out, err) == (2, b"", (message + "\n").encode()), f"usage {args}: {code} {out!r} {err!r}")
    for args in (["--help"], ["bogus", "--help"], ["cancel", "--help"]):
        code, out, err = schedules(exe, None, *args)
        check(code == 0 and err == b"" and out.startswith(b"Usage: noko events schedules"), f"help {args}: {code} {err!r}")

    # Near misses of the dispatch keep the old host behaviour.
    for args in (["schedule", "list"], ["Schedules", "list"], ["--output", "json", "schedules", "list"]):
        code, out, err = run(exe, root, *args)
        check(code == 2 and b"usage" in err, f"near miss {args}: {code} {err!r}")
    code, out, err = run(exe, None, "--help")
    check(code == 0 and out.startswith(b"Usage: noko events <command>") and b"schedules" not in out, "events help changed")

    # Authority.
    code, out, err = schedules(exe, None, "list")
    check((code, out) == (1, b"") and err.startswith(b"cannot read event configuration"), f"unset root: {err!r}")
    link = WORK / f"alias-{counter[0]}"
    link.symlink_to(root)
    for bad in ("", "relative", str(root) + "/", str(root) + "/.", str(link), str(WORK / "absent")):
        code, out, err = schedules(exe, bad, "list")
        check((code, out) == (1, b"") and err.startswith(b"cannot read event configuration"), f"root {bad!r}: {err!r}")
    for document, mode in ((None, 0o600), (MIXED, 0o644)):
        other = fixture(document, mode)
        for op in (["list"], ["cancel", "zulu"]):
            code, out, err = schedules(exe, other, *op)
            check((code, out) == (1, b"") and err.startswith(b"cannot read event configuration"), f"{op} mode {mode:o}: {err!r}")
    shared = fixture(MIXED)
    os.chmod(shared, 0o755)
    code, out, err = schedules(exe, shared, "cancel", "zulu")
    check((code, out) == (1, b""), "a shared root was accepted")
    os.chmod(shared, 0o700)

    # Empty listing shapes.
    empty = fixture({"sources": [], "rules": []})
    for flags, want in (([], b"[]\n"), (["--output", "json"], b'{"schedules":[]}\n'), (["--output", "jsonl"], b"")):
        code, out, err = schedules(exe, empty, "list", *flags)
        check((code, out, err) == (0, want, b""), f"empty {flags}: {out!r} {err!r}")

    # Every supported kind, alias and typed field is admitted. A configured
    # read_only does not stop a cancel of the selected fixture.
    chat = {"base_url": "", "token_env": "UNREAD", "cursor_path": "/none"}
    kinds = [
        {"kind": "webhook", "id": "k1", "overlapPolicy": None},
        {"kind": "webhooky", "id": "k2", "fetchUuid": "Ab-1", "plugin": None, "hook": "relay", "env": ["A_1"],
         "network": None, "include_fetched": True},
        {"kind": "webhooky", "id": "k3", "fetch_uuid": "u"},
        dict(chat, kind="discord-gateway", id="k4", channel="c", ignore_bots=True, ignore_self=False,
             require_mention=True, bot_application_id=None),
        dict(chat, kind="slack-gateway", id="k5", channel="c"),
        dict(chat, kind="telegram-gateway", id="k6"),
        dict(chat, kind="matrix", id="k7"),
        {"kind": "s3-repository", "id": "k8"},
        {"kind": "sequential-list", "id": "k9"},
        {"kind": "discord", "id": "k10"},
        {"kind": "slack", "id": "k11"},
        {"kind": "telegram", "id": "k12"},
        {"kind": "file-change", "id": "k13", "path": "/none", "paused": True},
        {"kind": "cron", "id": "k14", "schedule": MINUTE, "overlap_policy": "queue"},
    ]
    references = "{{event.id}} {{ event.source_id }} {{event.occurred_at}} {{event.payload}} {{event.payload.a}} {{source.a}} {{binding.a}}"
    every = fixture({"sources": kinds, "rules": [{"id": "r", "source": "k1", "workflow": "w", "input_template": [references]}],
                     "env_names": ["_A1"], "event_root": None, "read_only": True})
    code, out, err = schedules(exe, every, "cancel", "k14")
    check((code, out, err) == (0, (row("k14", MINUTE, True, "queue") + "\n").encode(), b""), f"every kind: {code} {out!r} {err!r}")
    saved = json.loads((every / "events.json").read_bytes())
    check(saved["sources"] == kinds[:-1] + [dict(kinds[-1], paused=True)] and saved["read_only"] is True,
          "cancel changed more than the selected pause")

    # Bad documents fail whole, keep their bytes and never echo content.
    cron = {"kind": "cron", "id": "a", "schedule": MINUTE}
    bad = [
        (b"not json SENTINEL", b"invalid event configuration: "),
        (b'{"sources":[],"sources":[],"rules":[]}', b"invalid event configuration: duplicate key"),
        ({"sources": [cron]}, b"invalid event configuration: "),
        ({"sources": [dict(cron, secret="SENTINEL")], "rules": []}, b"invalid event configuration: unknown source field"),
        ({"sources": [cron, cron], "rules": []}, b"duplicate source id: a\n"),
        ({"sources": [cron, {"kind": "cron", "id": "b", "schedule": "SENTINEL"}], "rules": []}, b"invalid cron schedule\n"),
        ({"sources": [cron, {"kind": "custom", "id": "c"}], "rules": []}, b"unsupported source kind\n"),
        ({"sources": [cron], "rules": [{"id": "r", "source": "z", "workflow": "w", "input_template": 1}],
          "env_names": ["low"]}, b"unknown source: z; invalid environment name: low\n"),
        ({"sources": [cron, {"kind": "webhook", "id": "c", "overlapPolicy": "skip"}], "rules": []},
         b"overlapPolicy is only valid for cron sources\n"),
        ({"sources": [cron, {"kind": "webhooky", "id": "c", "fetch_uuid": "u", "plugin": "-SENTINEL"}], "rules": []},
         b"invalid webhooky source configuration\n"),
    ]
    for document, message in bad:
        broken = fixture(document)
        before = (broken / "events.json").read_bytes()
        for op in (["list"], ["inspect", "a"], ["cancel", "a"]):
            code, out, err = schedules(exe, broken, *op)
            check((code, out) == (1, b"") and err.startswith(message) and b"SENTINEL" not in err, f"{op} {document!r}: {err!r}")
        check((broken / "events.json").read_bytes() == before, f"a bad document changed: {document!r}")

    # The Rust timer regression with lossless preservation and reopen.
    text = (b'{"keep":12345678901234567890123456789,"event_root":"relative",\n "sources":[{"kind":"cron", "id":"timer",'
            b' "schedule":"0 * * * * *"}],\n "rules":[],"more":{"f":1.50e+400,"s":"\\u00e9"}}\n')
    timer = fixture(text)
    timed(exe, timer, ["list", "--output", "json"],
          lambda s: f'{{"schedules":[{row("timer", MINUTE, next_time=minute_after(s))}]}}\n'.encode())
    cancelled = (row("timer", MINUTE, True) + "\n").encode()
    want = text.replace(b'"0 * * * * *"}', b'"0 * * * * *","paused":true}')
    for attempt in ("first", "repeated"):
        code, out, err = schedules(exe, timer, "cancel", "timer", "--output", "json")
        check((code, out, err) == (0, cancelled, b""), f"{attempt} cancel: {code} {out!r} {err!r}")
        check((timer / "events.json").read_bytes() == want, f"{attempt} cancel bytes")
        check(sorted(p.name for p in timer.iterdir()) == ["events.json"], f"{attempt} cancel left files")
    code, out, err = schedules(exe, timer, "inspect", "timer")
    check(out == cancelled, "reopened pause")
    code, out, err = schedules(exe, timer, "cancel", "missing", "--output", "json")
    check(code == 1, "missing cancel")

    # A yearly schedule and a different id rule out constant answers.
    other = fixture({"sources": [{"kind": "cron", "id": "yearly-7", "schedule": YEARLY, "overlap_policy": "concurrent"}], "rules": []})
    timed(exe, other, ["inspect", "yearly-7"],
          lambda s: (row("yearly-7", YEARLY, policy="concurrent", next_time=year_after(s)) + "\n").encode())

    # Contention: a held lock refuses, two writers both land.
    two = fixture({"sources": [dict(cron, paused=False), {"kind": "cron", "id": "b", "schedule": YEARLY}], "rules": []})
    before = (two / "events.json").read_bytes()
    holder = os.open(two, os.O_RDONLY)
    fcntl.flock(holder, fcntl.LOCK_EX)
    code, out, err = schedules(exe, two, "cancel", "a")
    check((code, out, err) == (1, b"", b"event configuration is busy\n"), f"held lock: {code} {err!r}")
    check((two / "events.json").read_bytes() == before, "a busy cancel wrote")
    os.close(holder)
    env = dict(BASE_ENV, NOKO_EVENTS_OFFLINE_ROOT=str(two))
    writers = [subprocess.Popen([exe, "events", "schedules", "cancel", id_], env=env, cwd=WORK, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for id_ in ("a", "b")]
    check([w.wait(timeout=60) for w in writers] == [0, 0], "concurrent cancels failed")
    after = json.loads((two / "events.json").read_bytes())
    check([s.get("paused") for s in after["sources"]] == [True, True], "a concurrent cancel was lost")

    # A broken output pipe after the commit is reported as committed.
    pipe = fixture({"sources": [cron], "rules": []})
    read_end, write_end = os.pipe()
    os.close(read_end)
    p = subprocess.run([exe, "events", "schedules", "cancel", "a"], env=dict(BASE_ENV, NOKO_EVENTS_OFFLINE_ROOT=str(pipe)),
                       cwd=WORK, stdin=subprocess.DEVNULL, stdout=write_end, stderr=subprocess.PIPE, timeout=60)
    os.close(write_end)
    check(p.returncode == 1 and b"committed" in p.stderr, f"broken pipe: {p.returncode} {p.stderr!r}")
    check(json.loads((pipe / "events.json").read_bytes())["sources"][0]["paused"] is True, "committed pause is missing")
    check(p.stderr == b"schedule cancel committed but writing the result failed\n", "committed write diagnostic changed")
    check(schedules(exe, pipe, "inspect", "a") == (0, (row("a", MINUTE, True) + "\n").encode(), b""),
          "committed pause after broken pipe could not be reopened")

check(list(HOME.iterdir()) == [], "a command wrote below HOME")
print(f"event schedules CLI: {checked} checks, {len(failures)} failures")
sys.exit(1 if failures else 0)
