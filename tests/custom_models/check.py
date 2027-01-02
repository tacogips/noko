#!/usr/bin/env python3
"""Custom model names through the real CLI (design section 9, T3 to T11).

    check.py WORK DEBUG_NOKO SPEED_NOKO
    check.py --only ID WORK NOKO

Every run has a synthetic private HOME and recording fakes. No provider is
called. Every name is invented here and every expected byte is a literal or
comes from Python's own percent encoding.

Cursor's effort_form has no observable effect: the route refuses every effort,
and without one the driver sends the plain name for every form. The mise task
checks that source line. Nothing here claims a behaviour test of it.
"""

from __future__ import annotations

import concurrent.futures
import importlib.util
import json
import os
import pathlib
import signal
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]

spec = importlib.util.spec_from_file_location("discovery", ROOT / "tests/model_discovery/check.py")
md = importlib.util.module_from_spec(spec)
spec.loader.exec_module(md)

ALL = "v/" + "".join(chr(c) for c in range(0x21, 0x7F))
ARN = "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.x-v1:0[1m]"
MIX = "a/b@2025[1m]"
MAX = "v/" + "m" * 254
OVER = MAX + "m"
NAMES = (("ALL", ALL), ("ARN", ARN), ("MIX", MIX), ("MAX", MAX))

OPEN_RULE = "1 to 256 visible ASCII bytes without spaces, not starting with '-'"
RULES = {"pi-rpc": OPEN_RULE + ", as PROVIDER/MODEL", "gemini": OPEN_RULE + ", and not . or .."}
# workflow run --profile ID -> the route it names in a refusal
PROFILES = {"claude": "claude-code", "codex": "codex", "agy": "antigravity", **{r: r for r in md.PROTOCOLS}}

failures: list[str] = []


def fail(test, route, what):
    failures.append(test)
    print(f"FAIL: {test} {route}: {what}", flush=True)


def expect(condition, test, route, what):
    if not condition:
        fail(test, route, what)


def refusal(route):
    return f"noko: error: model: {route}: the model must be {RULES.get(route, OPEN_RULE)}\n".encode()


def delivered(route, name):
    """What the fake has to see. Gemini carries the name in its request path."""
    return urllib.parse.quote(name, safe="") if route == "gemini" else name


def launch(test, launcher, binary, explicit, name, label):
    route = launcher.route
    if route == "antigravity":
        md.NAMES["antigravity"] = name  # the fake agy offers only this
    try:
        got, done = launcher.launch(binary, explicit)
    except SystemExit as stop:
        fail(test, route, f"{label}: {stop}")
        return
    expect(got == delivered(route, name), test, route,
           f"{label}: delivered {got!r}; exit {done.returncode} {done.stderr[-300:]!r}")


def pooled(jobs):
    """One worker per route. Each job runs its launches in order."""
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for done in [pool.submit(job) for job in jobs]:
            done.result()


def launchers(work, routes=md.ROUTES):
    # Built on the main thread: the home counter is not locked.
    return [md.Route(work, route) for route in routes]


def typed_and_default(test, launcher, binary, name, label):
    launcher.home.write(b"corrupt\n")  # a typed model needs no usable file
    launch(test, launcher, binary, name, name, f"{label} typed")
    launcher.home.write(md.render(1, {launcher.route: {"user": name}}))
    launch(test, launcher, binary, None, name, f"{label} user default")


def t3(binary, work):
    def job(launcher):
        return lambda: [typed_and_default("T3", launcher, binary, name, label) for label, name in NAMES]
    pooled([job(launcher) for launcher in launchers(work)])


def t4(binary, work):
    for launcher, word in zip(launchers(work, ("opencode-acp", "muse-acp")), ("opencode", "muse")):
        typed_and_default("T4", launcher, binary, word, word)


def t5(binary, work):
    def job(launcher):
        def run_one():
            entry = {"source": "test-loopback", "fetched": 1, "default": MIX, "models": [MIX]}
            launcher.home.write(md.render(1, {launcher.route: entry}))
            launch("T5", launcher, binary, None, MIX, "fetched default")
        return run_one
    pooled([job(launcher) for launcher in launchers(work, md.FETCHABLE)])


def fake_provider(path, record):
    text = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(record))
    return md.script(path, f"#!{sys.executable}\n{text}")


def t6(binary, work):
    for profile, route in PROFILES.items():
        home = md.Home(work)
        base = home.path
        wd, record = md.private_dir(base / "wd"), md.private_dir(base / "record")
        wf = base / "wf.json"
        wf.write_text(json.dumps(md.agent_workflow("a")))
        if route in md.PROTOCOLS:
            child = (ROOT / "tests/protocol_routes/child.py").read_text()
            exe = md.script(base / "peer", f"#!{sys.executable} -I\n{child}")
            options = "models" if route in ("cursor-acp", "kiro-acp") else ""
            pathlib.Path(f"{exe}.scenario").write_text(f"ok {options}".strip() + "\n")
            private = md.private_dir(base / "scratch")
        else:
            exe = fake_provider(base / {"claude": "claude", "codex": "codex", "agy": "agy"}[profile], record)
            # The Codex private root has to lie inside the working directory.
            private = md.private_dir((wd if profile == "codex" else base) / "root")
            (record / "offer-agy").write_text(MIX)
        done = md.run(binary, home, "workflow", "run", "--store", str(md.private_dir(base / "store")), "--run-id", "1",
                      "--authorize-launch", "--workdir", str(wd), "--default-profile", profile,
                      "--profile", profile, str(exe), str(private), "--grant-model", MIX, str(wf))
        got = None
        if route in md.PROTOCOLS:
            observed = pathlib.Path(f"{exe}.obs")
            if observed.exists():
                try:
                    got = md.peer_model(route, observed)
                except SystemExit as stop:
                    got = str(stop)
        else:
            log = record / "launches.log"
            if log.exists():
                got = json.loads(log.read_text().splitlines()[0])["model"]
        expect(got == MIX, "T6", route, f"delivered {got!r}; exit {done.returncode} {done.stderr[-300:]!r}")


def t7(binary, work):
    bad = (("space", "a/b c"), ("DEL", "a/\x7f"), ("non-ASCII", "a/é"), ("TAB", "a/b\t"), ("OVER", OVER))

    def job(launcher):
        def run_one():
            route = launcher.route
            launcher.home.write(b"corrupt\n")  # reading it would report something else
            for label, name in bad:
                if route == "antigravity":
                    md.NAMES["antigravity"] = name
                try:
                    got, done = launcher.launch(binary, name)
                except SystemExit as stop:
                    fail("T7", route, f"{label}: {stop}")
                    continue
                expect(got is None and done.returncode == 2 and done.stderr == refusal(route) and done.stdout == b"",
                       "T7", route, f"{label}: {got!r} {done.returncode} {done.stderr[-300:]!r}")
                store = launcher.base / "store"
                expect(not store.exists() or not list(store.iterdir()), "T7", route, f"{label}: a run was stored")
        return run_one
    pooled([job(launcher) for launcher in launchers(work)])


def t8(binary, work):
    for launcher, name in zip(launchers(work, ("pi-rpc", "gemini")), ("noslash", "..")):
        got, done = launcher.launch(binary, name)
        expect(got is None and done.returncode == 2 and done.stderr == refusal(launcher.route) and done.stdout == b"",
               "T8", launcher.route, f"{name}: {got!r} {done.returncode} {done.stderr!r}")

    home = md.Home(work)
    base = home.path
    record, wd, root, store = (md.private_dir(base / n) for n in ("record", "wd", "root", "store"))
    exe = fake_provider(base / "claude", record)
    attached = md.run(binary, home, "ai", "run", "--authorize-launch", "--claude", str(exe), "--workdir", str(wd),
                      "--home", str(root), "--model=-x", "--", "hello")
    resume = md.run(binary, home, "workflow", "resume", "--store", str(store), "--run-id", "1", "--authorize-launch",
                    "--workdir", str(wd), "--default-profile", "claude", "--profile", "claude", str(exe), str(root),
                    "--grant-model", "q r")
    for label, value, done in (("--model=-x", b"-x", attached), ("workflow resume", b"q r", resume)):
        expect(done.returncode == 2 and done.stderr == refusal("claude-code") and value not in done.stdout + done.stderr,
               "T8", "claude-code", f"{label}: {done.returncode} {done.stderr!r}")
    expect(not (record / "launches.log").exists() and not list(store.iterdir()), "T8", "claude-code", "an effect")


def t9(binary, work):
    """A sealed run with a 256-byte name; the other name differs in byte 256."""
    old, new = "v/" + "m" * 253 + "x", "v/" + "m" * 253 + "y"
    home = md.Home(work)
    base = home.path
    record, store, wd, root = (md.private_dir(base / n) for n in ("record", "store", "wd", "root"))
    exe = fake_provider(base / "claude", record)
    wf = base / "wf.json"
    wf.write_text(json.dumps(md.agent_workflow("a", "b")))
    (record / "hold-claude").write_text("")
    ident = ["--store", str(store), "--run-id", "1"]
    grant = ["--authorize-launch", "--workdir", str(wd), "--default-profile", "claude",
             "--profile", "claude", str(exe), str(root)]
    first = subprocess.Popen([binary, "workflow", "run", *ident, *grant, "--grant-model", old, str(wf)], env=home.env(),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        deadline = time.monotonic() + 30
        while not (record / "launch-claude").exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        if not (record / "launch-claude").exists():
            fail("T9", "claude-code", f"no launch {first.poll()}")
            return
        time.sleep(0.05)
        child = int((record / "launch-claude").read_text())
    finally:
        first.send_signal(signal.SIGKILL)
        first.communicate(timeout=30)
    os.kill(child, signal.SIGKILL)
    launches = (record / "launches.log").read_text().splitlines()
    expect(len(launches) == 1 and json.loads(launches[0])["model"] == old, "T9", "claude-code", f"launches {launches}")

    other = md.run(binary, home, "workflow", "resume", *ident, *grant, "--grant-model", new)
    expect(other.returncode == 1 and other.stderr == b"noko: workflow resume: denied\n", "T9", "claude-code",
           f"another name: {other.returncode} {other.stderr!r}")

    def inspect(label):
        done = md.run(binary, home, "workflow", "model", "inspect", *ident)
        expect(done.returncode == 0 and old.encode() in done.stdout and new.encode() not in done.stdout,
               "T9", "claude-code", f"inspect {label}: {done.stdout[-400:]!r} {done.stderr!r}")

    inspect("before resume")
    resumed = md.run(binary, home, "workflow", "resume", *ident, *grant)
    expect(b"denied" not in resumed.stderr and b'"ambiguous"' in resumed.stdout, "T9", "claude-code",
           f"resume: {resumed.returncode} {resumed.stdout[-300:]!r} {resumed.stderr!r}")
    expect((record / "launches.log").read_text().splitlines() == launches, "T9", "claude-code", "launched again")
    inspect("after resume")


def t10(binary, work):
    home = md.Home(work)
    done = md.run(binary, home, "model", "default", "set", "--route", "claude-code", MAX)
    expect(done.returncode == 0, "T10", "claude-code", f"set: {done.returncode} {done.stderr!r}")
    listed = md.run(binary, home, "model", "list", "--output", "json")
    rows = [(m["backend"], m["id"]) for m in json.loads(listed.stdout or b'{"models":[]}')["models"]]
    expect(rows == [("claude-code", MAX)], "T10", "claude-code", f"list: {rows} {listed.stderr!r}")
    state = home.state()
    done = md.run(binary, home, "model", "default", "set", "--route", "claude-code", OVER)
    lines = done.stderr.splitlines(keepends=True)
    expect(done.returncode == 1 and done.stdout == b"" and len(lines) == 2 and lines[0].endswith(b": bad_model\n")
           and lines[1] == refusal("claude-code"), "T10", "claude-code", f"over: {done.returncode} {done.stderr!r}")
    expect(home.state() == state, "T10", "claude-code", "the file changed")


def t11(binary, work):
    home = md.Home(work)
    root = md.private_dir(home.path / "cfg").resolve()
    loc = ["--profile-dir", str(root), "--profile", "dev"]
    done = md.run(binary, home, "config", "init", *loc)
    expect(done.returncode == 0, "T11", "provider", f"init: {done.stderr!r}")
    name, longer = "m" * 255 + "x", "m" * 256 + "x"
    done = md.run(binary, home, "provider", "add", "--id", "fixture", "--driver", "codex", "--custom-model", name,
                  "--expected-revision", "0", *loc)
    expect(done.returncode == 0 and len(name) == 256, "T11", "provider", f"add: {done.returncode} {done.stderr!r}")
    listed = md.run(binary, home, "provider", "list", "--output", "json", *loc)
    found = [m["id"] for p in json.loads(listed.stdout or b'{"providers":[]}')["providers"] if p["id"] == "fixture"
             for m in p["custom_models"]]
    expect(found == [name], "T11", "provider", f"read back: {found}")
    database = (root / "dev" / "providers.db").read_bytes()
    done = md.run(binary, home, "provider", "add", "--id", "second", "--driver", "codex", "--custom-model", longer,
                  "--expected-revision", "1", *loc)
    expect(done.returncode != 0 and len(longer) == 257, "T11", "provider", f"257 bytes: {done.returncode}")
    expect((root / "dev" / "providers.db").read_bytes() == database, "T11", "provider", "the database changed")


TESTS = {"T3": t3, "T4": t4, "T5": t5, "T6": t6, "T7": t7, "T8": t8, "T9": t9, "T10": t10, "T11": t11}


def main(argv):
    only = None
    if argv[:1] == ["--only"] and len(argv) > 1:
        only, argv = argv[1], argv[2:]
    if len(argv) != (2 if only else 3) or (only and only not in TESTS):
        print(__doc__, file=sys.stderr)
        return 2
    assert len(ALL) == 96 and len(MAX) == 256 and len(OVER) == 257
    work = pathlib.Path(argv[0]).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=False)
    for label, path in check_modes.given(list(zip(("first", "second"), argv[1:]))):
        binary = str(pathlib.Path(path).resolve())
        out = md.private_dir(work / label)
        for test, case in TESTS.items():
            if only in (None, test):
                before, started = len(failures), time.monotonic()
                case(binary, out)
                if len(failures) == before:
                    print(f"ok: {test} {label} ({time.monotonic() - started:.0f}s)", flush=True)
    if failures:
        print(f"custom_models check: {len(failures)} failures")
        return 1
    print("custom_models check: passed. No live provider was called.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
