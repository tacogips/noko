"""Gate for the Timeline and Operations screens (docs/migration/noko-app-runs.md, section 12).

usage: check.py model <follow-replay> <dir>
       check.py source
       check.py run <driver> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, the only agent is the offline fixture, so no
login or network is used.
"""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Both files are called check.py, so the shell's one gets its own name.
shell = load("app_shell_check", ROOT / "tests/app_shell/check.py")
require, equal, close_to, private = shell.require, shell.equal, shell.close_to, shell.private

FOLLOW = "odin/appscreens/timeline/decide/follow.qnt"
WITNESSES = ["latest_wins_run", "failed_waits_run", "pause_run", "refused_run", "opening_run"]
# rule in follow.qnt -> what a broken version allows
MODEL_MUTANTS = [
    ("r and t == 0 and not(h)", "r and not(h)", "a second request"),
    ("r and t == 0", "t == 0", "a request before the source is open"),
]
FOLDERS = ["odin/appscreens/timeline", "odin/appscreens/operations"]


def model(replay, directory):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    shell.MODELS["follow"] = (FOLLOW, WITNESSES)
    traces = shell.traces_of("follow", directory / "follow")
    subprocess.run([str(Path(replay).resolve()), *traces], check=True, timeout=shell.PROCESS_LIMIT)

    text = (ROOT / FOLLOW).read_text()
    for index, (rule, broken_rule, what) in enumerate(MODEL_MUTANTS):
        equal(text.count(rule), 1, "the rule to replace: " + rule)
        folder = private(directory / f"mutant-{index}")
        mutant = folder / "follow.qnt"
        mutant.write_text(text.replace(rule, broken_rule))
        broken = shell.quint(folder, "run", str(mutant), "--invariant=safe", "--max-samples=20000",
                             "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1", check=False)
        require(broken.returncode != 0 and b"violation" in (broken.stdout + broken.stderr).lower(),
                what + " was not found")
    print("model: traces replayed and both broken rules violate safe", flush=True)


def source():
    """I1, I9 and the bindings rule over the new packages."""
    files = [p for folder in FOLDERS for p in sorted((ROOT / folder).rglob("*.odin"))]
    require(len(files) >= 14, f"only {len(files)} files found")
    forbidden = ["flock", "O_CREAT", ".CREAT", ".WRONLY", ".RDWR", "unlink", "rename", "mkdir",
                 "status_snapshot", "pinned_cancel", "vendor:"]
    views = ["posix", "core:time", "native_now_ms", "core:os"]
    for path in files:
        text = path.read_text()
        for word in forbidden + (views if path.name == "view.odin" else []):
            require(word not in text, f"{path.relative_to(ROOT)} contains {word!r}")
    print(f"source: {len(files)} files", flush=True)


def pixels(driver, directory):
    shots = shell.Box(directory, "pixels").driver(driver, "pixels")
    equal([(s["shot"], s["scale"]) for s in shots],
          [("steps", 1), ("steps", 2), ("events40", 1), ("events4095", 1)], "shots")
    # BGRA.
    emerald, track = [0x4a, 0xa3, 0x16, 0xff], [0xf6, 0xf1, 0xee, 0xff]
    for s in shots[:2]:
        what = f"steps at scale {s['scale']}"
        equal((s["width"], s["height"]), (1380 * s["scale"], 840 * s["scale"]), what + " size")
        close_to(s["row1"], emerald, what + " first bar")
        close_to(s["row2"], track, what + " track before the second bar")
        close_to(s["row1_far"], track, what + " track after the first bar")
        close_to(s["row2_far"], emerald, what + " second bar")
        # The list is 776 points high: 776 / 44 = 17.6, so 18 rows meet it.
        equal(s["run_rows"], 18, what + " run rows")
    small, large = shots[2], shots[3]
    # 740 / 24 = 30.8, so 31 rows meet the view.
    equal((small["event_rows"], large["event_rows"]), (31, 31), "event rows")
    equal((small["commands"], small["labels"]), (large["commands"], large["labels"]),
          "40 and 4095 events cost the same")


def without_progress(events):
    return [e for e in events if e != "progress||"]


def damaged(driver, directory, finished):
    """A copy with a changed result byte, and one with a changed journal byte."""
    def copy_of(name, pattern, offset):
        box = shell.Box(directory, name)
        shutil.copytree(finished / ".noko", box.home / ".noko")
        found = list((box.home / shell.APP / "runs" / "2").glob(pattern))
        equal(len(found), 1, f"{name}: {pattern}")
        data = bytearray(found[0].read_bytes())
        data[offset if offset >= 0 else len(data) // 2] ^= 1
        found[0].write_bytes(bytes(data))
        return box

    [got] = copy_of("damaged-result", "h-*/r-*", 0).driver(driver, "damaged")
    equal(got, {"code": 0, "data": True, "output": "Damaged", "lines": 0, "problem": ""}, "a changed result")
    [got] = copy_of("damaged-journal", "0000000000000002/journal", -1).driver(driver, "damaged")
    equal(got, {"code": 0, "data": False, "output": "", "lines": 0,
                "problem": "The journal of run 2 is damaged."}, "a changed journal")


def runs(driver, noko, directory):
    box = shell.Box(directory, "runs")
    for document in (shell.AGENT, shell.DAILY):
        path = box.base / (document["id"] + ".json")
        path.write_text(json.dumps(document, separators=(",", ":")))
        path.chmod(0o600)
        box.run(noko, "workflow", "register", path.name)
    box.run(noko, "run", "daily")

    # The offline agent and its launch grant, as in tests/run_defaults/cli_check.py.
    for name in ("record", "work", "agent-home"):
        private(box.base / name)
    claude = box.base / "claude"
    fixture = ROOT / "tests/direct_run/fake_claude.py"
    command = [sys.executable, "-IB", str(fixture), str(box.base / "record")]
    claude.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
    claude.chmod(0o700)
    models = box.home / shell.APP / "models.conf"
    models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={shell.FIXTURE_MODEL}\n")
    models.chmod(0o600)
    grant = ["--authorize-launch", "--claude", str(claude), "--workdir", str(box.base / "work"),
             "--home", str(box.base / "agent-home")]
    box.run(noko, "run", "ask", *grant)
    (box.base / "record" / "mode").write_text("hold")
    ledger = box.base / "record" / "ledger"

    with open(box.base / "held.log", "wb") as log:
        held = subprocess.Popen([str(noko), "run", "ask", *grant], env=box.env(), cwd=box.base,
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 25  # the agent holds for 30 seconds
            while not (ledger.exists() and len(ledger.read_text().splitlines()) >= 2
                       and shell.listing(box, noko)[0]["status"] == "running"):
                require(held.poll() is None and time.monotonic() < deadline, "the held run never showed running")
                time.sleep(0.05)
            folders = [box.home / shell.APP / "runs" / n for n in ("1", "2")]
            before = [shell.content(f) for f in folders]
            require(all(before), "a finished run has no files")
            got = box.driver(driver, "runs")
            equal(shell.listing(box, noko)[0], shell.row(3, "ask", "running"), "the held run while it is read")
            require(held.poll() is None, "the held run stopped")
            held.send_signal(signal.SIGINT)
            held.wait(shell.PROCESS_LIMIT)
        finally:
            if held.poll() is None:
                held.kill()
                held.wait()

    equal([shell.content(f) for f in folders], before, "the files of the finished runs")
    equal(len(got), 8, f"driver lines {got}")
    equal(got[0], {"first": 0}, "the first snapshot")
    for line in got[1:]:
        equal(line["code"], 0, f"outcome of {line}")
    step, ask = "reserve||", "dispatch||"
    done, last = "complete|success|", "complete|success|succeeded"

    one, one_a = got[1:3]
    equal((one["names"], one["phases"], one["open"]), (["a"], ["Done"], False), "run 1")
    equal(without_progress(one["events"]), [step, ask, last], "events of run 1")
    equal((one_a["output"], one_a["lines"]), ("Not_Stored", []), "output of a in run 1")

    two, two_a, two_q = got[3:6]
    equal((two["names"], two["phases"], two["open"]), (["a", "q"], ["Done", "Done"], False), "run 2")
    equal(without_progress(two["events"]), [step, ask, done, step, ask, last], "events of run 2")
    equal((two_a["output"], two_a["lines"]), ("Not_Stored", []), "output of a in run 2")
    equal((two_q["output"], two_q["lines"]), ("Shown", ["answer"]), "output of q in run 2")

    three, three_q = got[6:8]
    equal((three["names"], three["phases"], three["open"]), (["a", "q"], ["Done", "Running"], True), "run 3")
    equal(without_progress(three["events"]), [step, ask, done, step, ask], "events of run 3")
    equal((three_q["output"], three_q["lines"]), ("Pending", []), "output of q in run 3")

    damaged(driver, directory, box.home)


def service_log(driver, directory):
    box = shell.Box(directory, "log")
    folder = box.home
    for part in (".noko", "nokoapp", "logs"):
        folder = private(folder / part)
    log = folder / "supervisor.jsonl"
    log.write_text('{"detail":null,"event":"started","name":"feed"}\n'
                   '{"detail":"exit","event":"restarted","name":"feed"}\n'
                   'not a line of the log\n'
                   '{"detail":null,"event":"started","name":"watch"}\n')
    log.chmod(0o600)
    [got] = box.driver(driver, "log")
    equal(got, {"entries": ["watch|started|", "feed|restarted|exit", "feed|started|"], "skipped": 1,
                "absent": False}, "the log")
    [got] = shell.Box(directory, "no-log").driver(driver, "log")
    equal(got, {"entries": [], "skipped": 0, "absent": True}, "an absent log")


def run(driver, noko, directory):
    driver, noko = Path(driver).resolve(), Path(noko).resolve()
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    parts = {
        "pixels": lambda: pixels(driver, directory),
        "runs": lambda: runs(driver, noko, directory),
        "log": lambda: service_log(driver, directory),
    }
    with ThreadPoolExecutor(3) as pool:
        futures = {name: pool.submit(part) for name, part in parts.items()}
        failed = {name: f.exception() for name, f in futures.items() if f.exception() is not None}
    for name, error in failed.items():
        print(f"--- {name}: {type(error).__name__}: {error}", flush=True)
    require(not failed, f"failed parts: {sorted(failed)}")
    print(f"app runs: {', '.join(parts)} ok", flush=True)


def main():
    mode, *args = sys.argv[1:]
    {"model": model, "source": source, "run": run}[mode](*args)


if __name__ == "__main__":
    main()
