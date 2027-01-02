"""Gate for the Noko app shell (docs/migration/noko-app-shell.md, section 10).

usage: check.py model <confirm-replay> <feed-replay> <dir>
       check.py source
       check.py run <driver> <noko-app> <noko> <dir>
       check.py desktop-owner <driver> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is never started without an argument,
and the only agent is the offline fixture, so no login or network is used.
"""
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import time

sys.path.append(str(Path(__file__).resolve().parent))
import harness  # noqa: E402
from harness import PROCESS_LIMIT, ROOT, close_to, require, run_parts  # noqa: E402
from harness import exact as equal  # noqa: E402
from held import held_run, launches, strict_object, strict_value  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# The exit of a replay whose production code differs from a trace.
MISMATCH_EXIT = 3
BIGINT = re.compile(r"-?(0|[1-9][0-9]*)")
MISMATCH_LINE = re.compile(rb"mismatch step=(\d+) field=(\w+) trace=(.+)\n")
# The offline agent echoes this name. It names no real model and differs from
# what the fake says without a selection.
FIXTURE_MODEL = "noko-echo-model"
APP = ".noko/nokoapp"

MODELS = {
    "confirm": ("odin/appshell/decide/confirm.qnt",
                ["cancel_run", "double_click_run", "gone_run", "refused_run", "old_ticket_run", "rearm_run"]),
    "feed": ("odin/appmodel/feed.qnt",
             ["replace_pending_run", "full_run", "stop_with_work_run", "queued_stop_run", "late_post_run"]),
}

DAILY = {"format": "noko-plan-1", "id": "daily", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}], "steps": [{"id": "a", "nodeId": "seed"}],
         "transitions": []}
AGENT = {"format": "noko-plan-1", "id": "ask", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}, {"id": "ask", "kind": "agent"}],
         "steps": [{"id": "a", "nodeId": "seed"},
                   {"id": "q", "nodeId": "ask", "input": {"kind": "prefix", "value": "ASK:"}}],
         "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "q"}}]}


def require_mismatch(returncode, stdout, stderr, trace, step, field):
    """Only the expected semantic mismatch of the replay of `trace`, the exact
    argument the replay was given, counts as a caught defect. Such a replay says
    nothing on stdout."""
    found = MISMATCH_LINE.fullmatch(stderr)
    require(returncode == MISMATCH_EXIT and stdout == b"" and found is not None,
            f"{trace}: no mismatch, exit {returncode} stdout {stdout[-500:]!r} stderr {stderr!r}")
    got = (os.fsdecode(found[3]), int(found[1]), found[2].decode())
    equal(got, (str(trace), step, field), f"{trace} mismatch")


def mismatch_selftest():
    """The checker itself refuses every other way a replay can end."""
    trace = "/a b/double_click_run.itf.json"
    good = b"mismatch step=2 field=phase trace=/a b/double_click_run.itf.json\n"
    require_mismatch(MISMATCH_EXIT, b"", good, trace, 2, "phase")
    for what, code, stderr in (
            ("a clean run", 0, b""),
            ("a signal", -9, good),
            ("bad input", 1, b"replay x: cannot read the trace\n"),
            ("a wrong witness", MISMATCH_EXIT, good.replace(b"double_click_run", b"cancel_run")),
            ("the witness of another folder", MISMATCH_EXIT, good.replace(b"/a b/", b"/a c/")),
            ("only its name", MISMATCH_EXIT, good.replace(b"/a b/", b"")),
            ("a wrong step", MISMATCH_EXIT, good.replace(b"step=2", b"step=3")),
            ("a wrong field", MISMATCH_EXIT, good.replace(b"field=phase", b"field=sent"))):
        try:
            require_mismatch(code, b"", stderr, trace, 2, "phase")
        except AssertionError:
            continue
        raise AssertionError(what + " passed as a caught defect")
    for what, stdout in (("a clean summary beside it", b"replayed 1 traces, 2 steps\n"),
                         ("a stray byte beside it", b"\n")):
        try:
            require_mismatch(MISMATCH_EXIT, stdout, good, trace, 2, "phase")
        except AssertionError:
            continue
        raise AssertionError(what + " passed as a caught defect")


def require_clean_replay(result, inputs, steps):
    """The one clean end of a replay: exit 0, nothing on stderr and on stdout the
    one count of what it was given."""
    line = f"replayed {inputs} traces, {steps} steps\n".encode()
    require((result.returncode, result.stdout, result.stderr) == (0, line, b""),
            f"not a clean replay of {inputs} traces and {steps} steps: exit {result.returncode} "
            f"stdout {result.stdout[-500:]!r} stderr {result.stderr[-2000:]!r}")


def require_replayed(result, traces, ignored=None):
    """require_clean_replay of the traces as their files hold them: a step is
    every state after the first, and for ask.qnt none whose event is `ignored`."""
    steps = 0
    for trace in traces:
        states = strict_object(Path(trace).read_bytes())["states"]
        steps += sum(1 for state in states[1:] if ignored is None or state["ev"]["kind"] != ignored)
    require_clean_replay(result, len(traces), steps)


def replay(binary, traces, ignored=None):
    """Runs one replay over the traces and requires its clean end."""
    result = subprocess.run([str(Path(binary).resolve()), *map(str, traces)], capture_output=True,
                            timeout=PROCESS_LIMIT)
    require_replayed(result, traces, ignored)


# witness, step, state variable, value put there: each alone must be refused.
FEED_CORRUPTIONS = [
    ("replace_pending_run", 5, "previous", {"#bigint": "1"}),
    ("replace_pending_run", 1, "nextRevision", {"#bigint": "9"}),
    ("replace_pending_run", 1, "nextTicket", {"#bigint": "9"}),
    ("late_post_run", 2, "stopped", False),
]


def corrupted_feed(replay, traces, directory):
    directory.mkdir(mode=0o700)
    for index, (witness, step, variable, value) in enumerate(FEED_CORRUPTIONS):
        trace = json.loads((traces / f"{witness}.itf.json").read_text())
        require(trace["states"][step][variable] != value, f"{witness}: nothing to corrupt in {variable}")
        trace["states"][step][variable] = value
        folder = private(directory / str(index))
        copy = folder / f"{witness}.itf.json"
        copy.write_text(json.dumps(trace))
        r = subprocess.run([str(Path(replay).resolve()), str(copy)], capture_output=True, timeout=PROCESS_LIMIT)
        require_mismatch(r.returncode, r.stdout, r.stderr, str(copy), step, variable)


# More than the allocations of the replay's lists over the witness below.
MOST_ALLOCATIONS = 500


def scarce_feed(replay, traces):
    """A replay short of memory fails as such and reports no mismatch. Every
    allocation of the witness with two stopped deliveries is failed once."""
    trace = str(traces / "queued_stop_run.itf.json")
    states = strict_object(Path(trace).read_bytes())["states"]
    # The whole line of odin/appmodel/replay: before the first step, or at one.
    places = [trace] + [f"{trace} step {n} {state['lastAction']}" for n, state in enumerate(states)]
    refusals = [os.fsencode(f"replay {place}: out of memory\n") for place in places]
    for count in range(MOST_ALLOCATIONS):
        r = subprocess.run([str(Path(replay).resolve()), f"-fail-after={count}", trace], capture_output=True,
                           timeout=PROCESS_LIMIT)
        if r.returncode == 0:
            require(count > 0, "no allocation was failed")
            # feed.qnt queued_stop_run: post, post, stop, stop, deliver, deliver.
            require_clean_replay(r, 1, 6)
            return
        require(r.returncode == 1 and r.stdout == b"" and r.stderr in refusals,
                f"allocation {count}: exit {r.returncode} {r.stdout!r} {r.stderr!r}")
    raise AssertionError("the replay never had enough allocations")


def quint(directory, *args, check=True):
    return subprocess.run(["quint", *args], cwd=directory, timeout=PROCESS_LIMIT, check=check,
                          capture_output=not check)


# The random traces of each model, seeds 1 to SEEDS.
SEEDS = 20


def traces_of(name, directory):
    """Witness and random traces of one model."""
    source, witnesses = MODELS[name]
    source = ROOT / source
    directory.mkdir(mode=0o700)
    quint(directory, "test", str(source), "--match", "_run$", "--backend", "rust", "--seed=12345",
          "--out-itf", str(directory / "{test}.itf.json"))
    quint(directory, "run", str(source), "--invariant=safe", "--max-samples=2000", "--max-steps=30", "--seed=12345",
          "--backend", "rust", "--verbosity=1")
    for seed in range(SEEDS):
        quint(directory, "run", str(source), "--max-samples=1", "--max-steps=30", f"--seed={seed + 1}",
              "--backend", "rust", "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json"))
    # Exactly these files: a count alone would let another stand for a seed.
    wanted = sorted([f"{witness}.itf.json" for witness in witnesses]
                    + [f"seed-{seed}.itf.json" for seed in range(SEEDS)])
    equal(sorted(p.name for p in directory.glob("*.itf.json")), wanted, name + " traces")
    for file in wanted:
        found = (directory / file).lstat()
        require(stat.S_ISREG(found.st_mode) and found.st_size > 0, f"{name}: no trace in {file}")
    return [str(directory / file) for file in wanted]


def number(value):
    """An integer of an ITF trace: a JSON integer or {"#bigint": decimal}.
    Anything else, a boolean or a fraction too, is refused."""
    if type(value) is dict and value.keys() == {"#bigint"}:
        digits = value["#bigint"]
        require(type(digits) is str and BIGINT.fullmatch(digits) is not None, f"not an integer of a trace: {value!r}")
        return int(digits)
    require(type(value) is int, f"not an integer of a trace: {value!r}")
    return value


def sequence(value):
    """A list of an ITF trace; a text has a length too and is none."""
    require(type(value) is list, f"not a list of a trace: {value!r}")
    return value


def members(value):
    """The integers of a set of an ITF trace."""
    require(type(value) is dict and value.keys() == {"#set"}, f"not a set of a trace: {value!r}")
    return {number(item) for item in sequence(value["#set"])}


def violated(result, trace, model, shows):
    """The one accepted end of a run of a seeded model: exit 1, on both streams
    together only the verdict that says violation (stdout) and the error that
    says so (stderr), and a trace of this model whose states end in the defect.
    Lines are read without their colour codes; the report keeps the raw log."""
    raw = [(name, text.decode(errors="replace"))
           for name, text in (("stdout", result.stdout), ("stderr", result.stderr))]
    streams = [(name, harness.ANSI.sub("", text)) for name, text in raw]
    whole = "".join(text for _, text in streams)
    verdicts, errors = ([(name, line) for name, text in streams for line in text.splitlines()
                         if line.startswith(mark)] for mark in ("[", "error:"))
    require(result.returncode == 1 and len(verdicts) == 1 and verdicts[0][0] == "stdout"
            and verdicts[0][1].startswith("[violation] Found an issue ") and "No violation found" not in whole,
            f"{model.name}: not one violation: exit {result.returncode}: {''.join(text for _, text in raw)[-2000:]!r}")
    equal(errors, [("stderr", "error: Invariant violated")], model.name + " errors")
    # Not through a link: a link could name the trace of an earlier run.
    try:
        found = trace.lstat()
    except OSError:
        found = None
    require(found is not None and stat.S_ISREG(found.st_mode) and found.st_size > 0,
            f"{model.name}: no trace of the violation")
    try:
        data = strict_object(trace.read_bytes())
    except ValueError as error:
        raise AssertionError(f"{model.name}: the trace cannot be read: {error}") from error
    meta = data["#meta"]
    equal((meta["status"], Path(meta["source"]).resolve()), ("violation", model.resolve()), model.name + " trace")
    require(shows(data["states"]), f"{model.name}: the trace does not show the seeded defect")


def seeded(directory, model, shows, run=None):
    """Runs a seeded model and accepts only the violation that shows its defect.
    The seed and the bounds are those of every seeded model of the app."""
    trace = model.parent / f"{model.stem}-violation.itf.json"
    require(not os.path.lexists(trace), f"{model.name}: a trace of an earlier run exists")
    result = (run or quint)(directory, "run", str(model), "--invariant=safe", "--max-samples=20000", "--max-steps=30",
                            "--seed=12345", "--backend", "rust", "--verbosity=1", "--out-itf", str(trace), check=False)
    violated(result, trace, model, shows)


def sent_before_display(states):
    """confirm.qnt: a confirmation sent the cancel of a live run whose prompt was
    not drawn. Arming clears `shown` and only the draw of the armed run sets it
    and makes Ready, so an undrawn send has shown 0 and a new Sent record. The
    step before it left that run Armed and had sent nothing: after any send
    emit leaves Sent. confirm.qnt emit keeps the live runs of a
    confirmation and counts it and its send once, never more sends than
    confirmations. A ticket stays outstanding only while its send is Sent, so
    none is open on either side of this step: with one, safe was at its limit
    or past it before. Only posted issues a ticket and only outcome answers one,
    so this step keeps nextTicket and answered, and with none open every ticket
    below nextTicket is answered. Each took a send of its own."""
    before, last = states[-2] if len(states) > 1 else {}, states[-1]
    record, event = last["c"], last["ev"]
    run = number(record["runId"])
    if not (last["bad"] is True and last["sent"] is True and event["kind"] == "confirm"
            and event["live"] is True and record["phase"] == "Sent" and run in (1, 2)):
        return False
    if not before:
        return False
    armed = before["c"]
    live = members(last["live"])
    issued, answered = number(before["nextTicket"]), members(before["answered"])
    prior_sends, prior_confirms = number(before["sends"]), number(before["confirms"])
    return (run in live and live <= {1, 2} and live == members(before["live"])
            and number(record["ticket"]) == 0 and number(event["runId"]) == 0
            and number(event["ticket"]) == 0 and number(last["shown"]) == 0
            and armed["phase"] == "Armed" and number(armed["runId"]) == run and number(armed["ticket"]) == 0
            and number(before["shown"]) == 0 and before["bad"] is False and before.get("sent") is False
            and members(before["outstanding"]) == set() and members(last["outstanding"]) == set()
            and number(last["nextTicket"]) == issued and members(last["answered"]) == answered
            # Distinct integers, so their count and range say which they are.
            and 1 <= issued <= prior_sends + 1 and len(answered) == issued - 1
            and all(1 <= ticket < issued for ticket in answered)
            and 0 <= prior_sends <= prior_confirms and number(last["sends"]) == prior_sends + 1
            and number(last["confirms"]) == prior_confirms + 1)


def model(confirm_replay, feed_replay, directory):
    rule = 'if (x.phase == "Ready") {'
    faults = fault_controls.wanted("verify:app-shell", [("model rule", ROOT / MODELS["confirm"][0], rule)])
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    mismatch_selftest()
    for name, binary in (("confirm", confirm_replay), ("feed", feed_replay)):
        replay(binary, traces_of(name, directory / name))
    corrupted_feed(feed_replay, directory / "feed", directory / "corrupted")
    scarce_feed(feed_replay, directory / "feed")

    # A confirmation that also works before the prompt was drawn must be caught.
    if faults:
        text = (ROOT / MODELS["confirm"][0]).read_text()
        equal(text.count(rule), 1, "the rule to replace")
        mutant = directory / "confirm.qnt"
        mutant.write_text(text.replace(rule, 'if (x.phase == "Ready" or x.phase == "Armed") {'))
        seeded(directory, mutant, sent_before_display)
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
        return harness.read_objects(self.run(driver, mode, str(self.base)).stdout)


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
        harness.require_drawn(s, what, s["row_targets"], s["row_targets"])
        equal(s["bar_ink"], 0, what + " ink below the list")
    hundred, again = shots[2], shots[3]
    # Equal costs say nothing unless the two captures drew different inputs.
    equal((hundred.get("held_rows"), again.get("held_rows")), (100, 256), "the rows held at capture")
    equal((hundred["commands"], hundred["labels"]), (again["commands"], again["labels"]),
          "100 and 256 runs cost the same")


def require_native(records, stderr):
    equal(records, [{"failure": "None", "frames": 2, "ended": 2, "failed": 0, "shown": 0, "forbidden": 0}],
          f"the never-visible window, stderr {stderr[-2000:]!r}")


def native_diagnostics_selftest():
    failed = {"failure": "Bad_Config", "frames": 1, "ended": 1, "failed": 0, "shown": 0, "forbidden": 0}
    sentinel = b"synthetic native refusal diagnostic"
    try:
        require_native([failed], sentinel)
    except AssertionError as error:
        require(sentinel.decode() in str(error), f"native assertion omitted the diagnostic: {error}")
    else:
        raise AssertionError("native assertion accepted a refused run")
    require_native([dict(failed, failure="None", frames=2, ended=2)], b"")


def native(driver, directory):
    native_diagnostics_selftest()
    box = Box(directory, "native")
    result = box.run(driver, "native", str(box.base))
    require_native(harness.read_objects(result.stdout), result.stderr)


def shortcuts(driver, directory):
    command, shift = 1 << 20, 1 << 17

    def record(name, *, used=False, asked=0, delivered=False, active=0, refresh=False, quit=False):
        return dict(
            name=name, used=used, quit=quit, close=False, active=active, asks=int(asked != 0),
            changed_key=0, asked=asked, keys=[int(delivered), 0], hidden=[active, 0],
            refreshed=[int(refresh), 0], refresh=[refresh, refresh],
        )

    expected = [
        record("Q/x", asked=command, delivered=True),
        record("Q/r", used=True, asked=command, refresh=True),
        record("R/w", used=True, asked=command),
        record("A/shift-Q", used=True, asked=command | shift, quit=True),
        record("Q/repeat-r", used=True, asked=command, refresh=True),
        record("2/q", used=True, active=1),
        record("3/q", used=True, delivered=True),
        record("Q/up"),
        record("Q/flags"),
        record("Q/plain", used=True, delivered=True),
        record("Q/control", delivered=True),
        record("Q/option", used=True, delivered=True),
        record("R/missing", asked=command, delivered=True),
        record("W/missing", asked=command, delivered=True),
        record("Q/missing", asked=command, delivered=True),
        record("R/multiple", asked=command, delivered=True),
        record("W/multiple", asked=command, delivered=True),
        record("Q/multiple", asked=command, delivered=True),
    ]
    got = Box(directory, "shortcuts").driver(driver, "shortcuts")
    equal(len(got), len(expected), "registered shortcut record count")
    for observed, wanted in zip(got, expected):
        equal(observed, wanted, f"registered shortcut {wanted['name']}")


def status(driver, directory):
    [got] = Box(directory, "status").driver(driver, "status")
    equal(got, {"failure": "None", "begin": "Ok", "attach": "Ok", "updates": 2, "first": "Ok", "second": "Ok",
                "detach": "Ok"}, "the status item")


def listing(box, noko):
    out = box.run(noko, "session", "list", "--output", "json", "--limit", "64").stdout
    return strict_value(out, list)


def row(number, name, state):
    return {"sessionId": str(number), "workflowId": name, "status": state}


def require_cancelled_run(returncode, newest, number):
    """The noko that held run `number` ended as a cancelled run does
    (odin/runhost/report.odin) and the newest row says so."""
    equal(returncode, 130, "the exit of the held noko")
    equal(newest, row(number, "ask", "cancelled"), "the held run after the cancel")


def offline_agent(box):
    """The offline agent of tests/direct_run, the route that selects
    FIXTURE_MODEL, and the launch grant, as in tests/run_defaults/cli_check.py.
    The app folder of the box's home must exist."""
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
    return ["--authorize-launch", "--claude", str(claude), "--workdir", str(box.base / "work"),
            "--home", str(box.base / "agent-home")]


def require_selected(ledger):
    """Every launch the fake recorded was asked for FIXTURE_MODEL, once."""
    lines = launches(ledger)
    require(len(lines) > 0, "the fake was never launched")
    for line in lines:
        argv = strict_object(line)["argv"]
        require(argv.count("--model") == 1 and argv[argv.index("--model") + 1:][:1] == [FIXTURE_MODEL],
                "a launch did not select the fixture model")


def runs(driver, noko, directory):
    box = Box(directory, "runs")
    for document in (AGENT, DAILY):
        path = box.base / (document["id"] + ".json")
        path.write_text(json.dumps(document, separators=(",", ":")))
        path.chmod(0o600)
        box.run(noko, "workflow", "register", path.name)
    box.run(noko, "run", "daily")

    grant = offline_agent(box)
    (box.base / "record" / "mode").write_text("hold")
    ledger = box.base / "record" / "ledger"
    earlier = len(launches(ledger))

    with open(box.base / "held.log", "wb") as log:
        held = subprocess.Popen([str(noko), "run", "ask", *grant], env=box.env(), cwd=box.base,
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        with held_run(ledger, held, earlier) as run:
            deadline = time.monotonic() + 25  # the agent holds for 30 seconds
            while not (ledger.exists() and listing(box, noko)[0]["status"] == "running"):
                require(held.poll() is None and time.monotonic() < deadline, "the held run never showed running")
                time.sleep(0.05)
            run.ready = True
            finished = box.home / APP / "runs" / "1"
            # The one exception: the lock file at the root of the run folder.
            before = harness.content(finished, skip=("owner.lock",))
            require(len(before) > 0, "run 1 has no files")
            # The screen cancels the held run, which ends the noko that holds it.
            got = box.driver(driver, "runs")

    require_selected(ledger)
    require_cancelled_run(held.returncode, listing(box, noko)[0], 2)
    equal(len(got), 5, f"driver lines {got}")
    ended = {"run": 1, "workflow": "daily", "state": "completed"}
    equal(got[:2], [ended, {"run": 2, "workflow": "ask", "state": "running"}], "shown")
    require(any(harness.same(got[2], {"code": code}) for code in (0, 1)), f"cancel code: {got[2]}")  # Requested or Settled
    equal(got[3:], [ended, {"run": 2, "workflow": "ask", "state": "cancelled"}], "after the cancel")
    equal(listing(box, noko), [row(2, "ask", "cancelled"), row(1, "daily", "completed")], "noko session list")
    equal(harness.content(finished, skip=("owner.lock",)), before, "the files of the finished run")


# What the driver's records mode prints: quoted text in a synthetic row, then
# follow on a session with fake effects with one line not written whole. Only the
# lines before it are there, and no request that follows it is made.
def steps_expected():
    def row_line(number, workflow, state):
        return {"run": number, "workflow": workflow, "state": state}

    first = row_line(1, 'the "daily"\u2028plan', "completed")
    held, cancelled = row_line(2, "ask", "running"), row_line(2, "ask", "cancelled")
    code, cancel = {"code": 0}, ("cancel", 2)

    def ended(name, exit_code, *asked):
        return harness.trace(name, exit_code, asked, 10_000, False)

    return [ended("first row cut", 1),
            first, ended("second row unended", 1),
            first, held, ended("code unended", 1, cancel),
            first, held, code, first, ended("last row cut", 1, cancel),
            first, held, code, first, cancelled, ended("short writes", 0, cancel)]


def records(driver, directory):
    equal(Box(directory, "records").driver(driver, "records"), steps_expected(), "steps under refused output")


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
        "shortcuts": lambda: shortcuts(driver, directory),
        "status": lambda: status(driver, directory),
        "runs": lambda: runs(driver, noko, directory),
        "entry": lambda: entry(app, directory),
        "records": lambda: records(driver, directory),
        "session": lambda: harness.require_sessions(
            harness.require_contained(driver, "runs", directory), [(10_000, False)]),
    }
    run_parts("app shell", parts)


def main():
    mode, *args = sys.argv[1:]
    if mode == "desktop-owner":
        from desktop_owner import owner_journey

        driver, directory = (Path(value).resolve() for value in args)
        owner_journey(driver, directory)
        return
    {"model": model, "source": source, "run": run}[mode](*args)


if __name__ == "__main__":
    main()
