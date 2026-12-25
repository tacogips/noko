"""Gate for the Noko app shell (docs/migration/noko-app-shell.md, section 10).

usage: check.py model <confirm-replay> <feed-replay> <dir>
       check.py source
       check.py run <driver> <noko-app> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is never started without an argument,
and the only agent is the offline fixture, so no login or network is used.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PROCESS_LIMIT = 1800
# The offline agent echoes this name. It is test data, never a product default.
FIXTURE_MODEL = "claude-sonnet-5-6"
APP = ".noko/nokoapp"

MODELS = {
    "confirm": ("odin/appshell/decide/confirm.qnt",
                ["cancel_run", "double_click_run", "gone_run", "refused_run", "old_ticket_run", "rearm_run"]),
    "feed": ("odin/appmodel/feed.qnt", ["replace_pending_run", "full_run", "stop_with_work_run"]),
}

DAILY = {"format": "noko-plan-1", "id": "daily", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}], "steps": [{"id": "a", "nodeId": "seed"}],
         "transitions": []}
AGENT = {"format": "noko-plan-1", "id": "ask", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}, {"id": "ask", "kind": "agent"}],
         "steps": [{"id": "a", "nodeId": "seed"},
                   {"id": "q", "nodeId": "ask", "input": {"kind": "prefix", "value": "ASK:"}}],
         "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "q"}}]}


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def quint(directory, *args, check=True):
    return subprocess.run(["quint", *args], cwd=directory, timeout=PROCESS_LIMIT, check=check,
                          capture_output=not check)


def traces_of(name, directory):
    """Witness and random traces of one model."""
    source, witnesses = MODELS[name]
    source = ROOT / source
    directory.mkdir(mode=0o700)
    quint(directory, "test", str(source), "--match", "_run$", "--backend", "rust", "--seed=12345",
          "--out-itf", str(directory / "{test}.itf.json"))
    quint(directory, "run", str(source), "--invariant=safe", "--max-samples=2000", "--max-steps=30", "--seed=12345",
          "--backend", "rust", "--verbosity=1")
    for seed in range(20):
        quint(directory, "run", str(source), "--max-samples=1", "--max-steps=30", f"--seed={seed + 1}",
              "--backend", "rust", "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json"))
    for witness in witnesses:
        require((directory / f"{witness}.itf.json").stat().st_size > 0, "missing witness " + witness)
    traces = sorted(str(p) for p in directory.glob("*.itf.json"))
    equal(len(traces), len(witnesses) + 20, name + " traces")
    return traces


def model(confirm_replay, feed_replay, directory):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    for name, replay in (("confirm", confirm_replay), ("feed", feed_replay)):
        traces = traces_of(name, directory / name)
        subprocess.run([str(Path(replay).resolve()), *traces], check=True, timeout=PROCESS_LIMIT)

    # A confirmation that also works before the prompt was drawn must be caught.
    text = (ROOT / MODELS["confirm"][0]).read_text()
    rule = 'if (x.phase == "Ready") {'
    equal(text.count(rule), 1, "the rule to replace")
    mutant = directory / "confirm.qnt"
    mutant.write_text(text.replace(rule, 'if (x.phase == "Ready" or x.phase == "Armed") {'))
    broken = quint(directory, "run", str(mutant), "--invariant=safe", "--max-samples=20000", "--max-steps=30",
                   "--seed=12345", "--backend", "rust", "--verbosity=1", check=False)
    require(broken.returncode != 0 and b"violation" in (broken.stdout + broken.stderr).lower(),
            "a confirmation of an undrawn prompt was not found")
    print("model: traces replayed and the undrawn confirmation violates safe", flush=True)


def source():
    """I9 and the bindings rule over the app's Odin files."""
    folders = sorted((ROOT / "odin").glob("app*")) + [ROOT / "odin/cmd/noko-app"]
    files = [p for folder in folders for p in sorted(folder.rglob("*")) if p.is_file()]
    require(len(files) > 20, f"only {len(files)} files found")
    forbidden = ["vendor:darwin", "core:sys/darwin", "objc_", "vendor/emaki/vendor/gekko",
                 "claude-", "gpt-", "gemini", "sonnet", "opus", "haiku"]
    desktop = ["run_resident(", "begin_accessory", "status_item.attach("]
    seen = set()
    for path in files:
        text = path.read_text()
        for word in forbidden:
            require(word not in text, f"{path.relative_to(ROOT)} contains {word!r}")
        for word in desktop:
            if word in text:
                require(path.name == "desk_darwin.odin", f"{path.relative_to(ROOT)} contains {word!r}")
                seen.add(word)
    equal(sorted(seen), sorted(desktop), "the production desktop binding")
    print(f"source: {len(files)} files", flush=True)


def private(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


class Box:
    """One part with a private HOME below its own folder."""

    def __init__(self, directory, name):
        self.base = private(directory / name)
        self.home = private(self.base / "home")

    def env(self):
        return {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.base)}

    def run(self, binary, *args, code=0):
        r = subprocess.run([str(binary), *args], env=self.env(), cwd=self.base, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=PROCESS_LIMIT)
        require(code is None or r.returncode == code,
                f"{Path(binary).name} {args}: exit {r.returncode}: {(r.stdout + r.stderr)[-2000:]!r}")
        return r

    def driver(self, driver, mode):
        out = self.run(driver, mode, str(self.base)).stdout
        return [json.loads(line) for line in out.decode().splitlines()]


def close_to(got, want, what):
    require(len(got) == len(want) and all(abs(a - b) <= 1 for a, b in zip(got, want)),
            f"{what}: got {got}, want {want}")


def pixels(driver, directory):
    shots = Box(directory, "pixels").driver(driver, "pixels")
    equal([(s["shot"], s["scale"]) for s in shots],
          [("light", 1), ("light", 2), ("hundred", 1), ("again", 1), ("scrolled", 1), ("scrolled", 2), ("dark", 1)],
          "shots")
    for s in shots:
        what = f"{s['shot']} at scale {s['scale']}"
        equal((s["width"], s["height"]), (1380 * s["scale"], 840 * s["scale"]), what + " size")
        # BGRA.
        if s["shot"] == "dark":
            close_to(s["canvas"], [0x14, 0x0f, 0x0c, 0xff], what + " canvas")
        else:
            close_to(s["sidebar"], [0xff, 0xff, 0xff, 0xff], what + " sidebar")
            close_to(s["canvas"], [0xf9, 0xf6, 0xf4, 0xff], what + " canvas")
        # The list is 720 points high: 720 / 44 = 16.4, so 17 rows meet it.
        equal(s["row_targets"], 17, what + " row targets")
        equal(s["bar_ink"], 0, what + " ink below the list")
    hundred, again = shots[2], shots[3]
    equal((hundred["commands"], hundred["labels"]), (again["commands"], again["labels"]),
          "100 and 256 runs cost the same")


def native(driver, directory):
    [got] = Box(directory, "native").driver(driver, "native")
    equal(got, {"failure": "None", "frames": 2, "ended": 2, "failed": 0, "shown": 0, "forbidden": 0},
          "the never-visible window")


def status(driver, directory):
    [got] = Box(directory, "status").driver(driver, "status")
    equal(got, {"failure": "None", "begin": "Ok", "attach": "Ok", "updates": 2, "first": "Ok", "second": "Ok",
                "detach": "Ok"}, "the status item")


def content(root):
    """path -> (type, mode, bytes) below root, without owner.lock."""
    out = {}
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            if name == "owner.lock":
                continue
            path = Path(directory) / name
            st = path.lstat()
            data = path.read_bytes() if stat.S_ISREG(st.st_mode) else None
            out[str(path.relative_to(root))] = (stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode), data)
    return out


def listing(box, noko):
    out = box.run(noko, "session", "list", "--output", "json", "--limit", "64").stdout
    return json.loads(out)


def row(number, name, state):
    return {"sessionId": str(number), "workflowId": name, "status": state}


def runs(driver, noko, directory):
    box = Box(directory, "runs")
    for document in (AGENT, DAILY):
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
    models = box.home / APP / "models.conf"
    models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={FIXTURE_MODEL}\n")
    models.chmod(0o600)
    (box.base / "record" / "mode").write_text("hold")
    grant = ["--authorize-launch", "--claude", str(claude), "--workdir", str(box.base / "work"),
             "--home", str(box.base / "agent-home")]
    ledger = box.base / "record" / "ledger"

    with open(box.base / "held.log", "wb") as log:
        held = subprocess.Popen([str(noko), "run", "ask", *grant], env=box.env(), cwd=box.base,
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 25  # the agent holds for 30 seconds
            while not (ledger.exists() and listing(box, noko)[0]["status"] == "running"):
                require(held.poll() is None and time.monotonic() < deadline, "the held run never showed running")
                time.sleep(0.05)
            finished = box.home / APP / "runs" / "1"
            before = content(finished)
            require(len(before) > 0, "run 1 has no files")
            got = box.driver(driver, "runs")
            held.wait(PROCESS_LIMIT)
        finally:
            if held.poll() is None:
                held.kill()
                held.wait()

    equal(len(got), 5, f"driver lines {got}")
    ended = {"run": 1, "workflow": "daily", "state": "completed"}
    equal(got[:2], [ended, {"run": 2, "workflow": "ask", "state": "running"}], "shown")
    require(got[2] in ({"code": 0}, {"code": 1}), f"cancel code: {got[2]}")  # Requested or Settled
    equal(got[3:], [ended, {"run": 2, "workflow": "ask", "state": "cancelled"}], "after the cancel")
    equal(listing(box, noko), [row(2, "ask", "cancelled"), row(1, "daily", "completed")], "noko session list")
    equal(content(finished), before, "the files of the finished run")


def entry(app, directory):
    box = Box(directory, "entry")
    r = box.run(app, "--help")
    equal((r.stdout, r.stderr), (b"usage: noko-app [--help]\n", b""), "--help")
    r = box.run(app, "x", code=2)
    equal((r.stdout, r.stderr), (b"", b"usage: noko-app [--help]\n"), "an unknown argument")
    equal(list(box.home.iterdir()), [], "HOME after the refused starts")


def run(driver, app, noko, directory):
    driver, app, noko = (Path(p).resolve() for p in (driver, app, noko))
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    parts = {
        "pixels": lambda: pixels(driver, directory),
        "native": lambda: native(driver, directory),
        "status": lambda: status(driver, directory),
        "runs": lambda: runs(driver, noko, directory),
        "entry": lambda: entry(app, directory),
    }
    with ThreadPoolExecutor(3) as pool:
        futures = {name: pool.submit(part) for name, part in parts.items()}
        failed = {name: f.exception() for name, f in futures.items() if f.exception() is not None}
    for name, error in failed.items():
        print(f"--- {name}: {type(error).__name__}: {error}", flush=True)
    require(not failed, f"failed parts: {sorted(failed)}")
    print(f"app shell: {', '.join(parts)} ok", flush=True)


def main():
    mode, *args = sys.argv[1:]
    {"model": model, "source": source, "run": run}[mode](*args)


if __name__ == "__main__":
    main()
