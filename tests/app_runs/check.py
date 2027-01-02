"""Gate for the Timeline and Operations screens (docs/migration/noko-app-runs.md, section 12).

usage: check.py model <follow-replay> <dir>
       check.py source
       check.py run <driver> <noko> <dir>
       check.py instance <driver> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, the only agent is the offline fixture, so no
login or network is used.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests/app_shell"))
from held import REAP_LIMIT, finished_launch, held_run  # noqa: E402
import harness  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The run and attempt of every line after the first one, in the order asked for.
ASKED = [(1, None), (1, 1), (2, None), (2, 1), (2, 2), (3, None), (3, 2)]


# Both files are called check.py, so the shell's one gets its own name.
shell = load("app_shell_check", ROOT / "tests/app_shell/check.py")
require, equal, close_to, private = shell.require, shell.equal, shell.close_to, shell.private
run_parts = shell.run_parts

FOLLOW = "odin/appscreens/timeline/decide/follow.qnt"
WITNESSES = ["latest_wins_run", "failed_waits_run", "pause_run", "refused_run", "opening_run"]


def ticket_of(entry, fields):
    """The ticket of a queue or answer entry of follow.qnt with exactly these
    fields and values of their domains, else None."""
    if type(entry) is not dict or entry.keys() != {"ticket", *fields}:
        return None
    if "key" in fields and shell.number(entry["key"]) not in (0, 1, 2):
        return None
    if "ok" in fields and type(entry["ok"]) is not bool:
        return None
    ticket = shell.number(entry["ticket"])
    return ticket if ticket > 0 else None


def requests(last):
    """The tickets of (the queue, the answers); None marks an entry that is none."""
    queue, answers = shell.sequence(last["queue"]), shell.sequence(last["answers"])
    return ([ticket_of(entry, ("key",)) for entry in queue],
            [ticket_of(entry, ("ok",)) for entry in answers])


def queued_keys(last):
    """The keys of a queue that requests() accepted whole."""
    return [shell.number(entry["key"]) for entry in shell.sequence(last["queue"])]


def posted(last, ticket):
    """follow.qnt post: the request just queued, of this ticket, is the one the
    screen now waits for, and it asks for what the screen wants. Both mutants
    keep the end of isDue: what is wanted is not known to be sent already."""
    key = queued_keys(last)[-1]
    known, sent = last["known"], shell.number(last["sent"])
    return (type(known) is bool and 0 <= sent <= 2 and not (known and key == sent)
            and last["held"] is False and shell.number(last["argument"]) == 0
            and shell.number(last["ticket"]) == ticket and shell.number(last["nextTicket"]) == ticket + 1
            and shell.number(last["asked"]) == key and shell.number(last["wanted"]) == key)


def nothing_delivered(last):
    """follow.qnt init: what only deliver changes."""
    return last["known"] is True and shell.number(last["sent"]) == 0


def followed(before, older, answers):
    """follow.qnt asked and target, of the state a post starts from while ticket
    `older` is open. asked is the key of that request, which is never 0 for
    ticket 1. While it is queued it is the head of the queue. work(true) sets
    target to it; with the request queued or failed, target is still what was
    sent. A later success can be a pause, key 0."""
    asked, target = shell.number(before["asked"]), shell.number(before["target"])
    if asked not in (0, 1, 2) or (older == 1 and asked == 0):
        return False
    if answers:
        return target == (asked if answers[-1]["ok"] is True else shell.number(before["sent"]))
    return queued_keys(before)[:1] == [asked] and target == shell.number(before["sent"])


def appended(before, last):
    """follow.qnt post as a step: `last` is `before` with one request appended,
    for what was wanted under the next ticket, which is consumed. The answers,
    the target, the opening of the source and the inputs of isDue are kept. The
    key asked before is replaced (followed). Integers are compared as read."""
    if not before:
        return False
    (queued, answered), (now, delivered) = requests(before), requests(last)
    if None in queued + answered + now + delivered:
        return False
    flags = ("ready", "opened", "held", "known")
    if any(type(state[name]) is not bool for state in (before, last) for name in flags):
        return False
    issued = shell.number(before["nextTicket"])
    return (list(zip(now, queued_keys(last)))
            == list(zip(queued, queued_keys(before))) + [(issued, shell.number(before["wanted"]))]
            and delivered == answered
            and [entry["ok"] for entry in last["answers"]] == [entry["ok"] for entry in before["answers"]]
            and all(before[name] is last[name] for name in flags)
            and all(shell.number(before[name]) == shell.number(last[name]) for name in ("target", "wanted", "sent"))
            and shell.number(last["nextTicket"]) == issued + 1)


def older_was_due(before, older):
    """follow.qnt isDue, of the post of the open ticket `older`. Only deliver
    changes known and sent, and `older` is not delivered, so `before` has what
    that post saw: it asked for a key not known to be sent. Before ticket 2 the
    one delivery was that of ticket 1, whose key is never 0: a success left known
    true with that key sent, a failure known false with nothing sent."""
    known, sent = before["known"], shell.number(before["sent"])
    if known is True and shell.number(before["asked"]) == sent:
        return False
    return older != 2 or known is (sent != 0)


def second_request(states):
    """follow.qnt: a post while a request is open, queued or already answered."""
    before, last = states[-2] if len(states) > 1 else {}, states[-1]
    queued, answered = requests(last)
    if (last["lastAction"] != "post" or not queued or len(queued + answered) != 2
            or None in queued + answered):
        return False
    # Tickets are issued in order: the open one, answered or at the head of the
    # queue, and then the one just queued.
    older = (answered or queued)[0]
    # While ticket 1 is open nothing was delivered: known is true and sent is 0,
    # so no post had key 0.
    return (appended(before, last) and shell.number(before["ticket"]) == older
            and followed(before, older, shell.sequence(before["answers"]))
            and older_was_due(before, older)
            and queued[-1] == older + 1 and (older > 1 or (nothing_delivered(last) and 0 not in queued_keys(last)))
            # The source was open: the other broken rule is the one that posts before.
            and last["ready"] is True and last["opened"] is True and posted(last, queued[-1]))


def posted_before_open(states):
    """follow.qnt: a post that queued a request before the source was open. It is
    the first violation, so it is ticket 1, and key 0 is not due before it. No
    ticket was open, nothing had been asked for, and with nothing sent nor
    worked the target was what was sent, 0."""
    before, last = states[-2] if len(states) > 1 else {}, states[-1]
    queued, answered = requests(last)
    return (appended(before, last) and shell.number(before["ticket"]) == 0 and shell.number(before["asked"]) == 0
            and last["lastAction"] == "post" and last["ready"] is False and last["opened"] is False
            and queued == [1] and answered == [] and nothing_delivered(last) and shell.number(last["target"]) == 0
            and queued_keys(last) != [0] and posted(last, 1))


# rule in follow.qnt -> what replaces it, what that allows, and the trace of it
MODEL_MUTANTS = [
    ("r and t == 0 and not(h)", "r and not(h)", "a second request", second_request),
    ("r and t == 0", "t == 0", "a request before the source is open", posted_before_open),
]
FOLDERS = ["odin/appscreens/timeline", "odin/appscreens/operations"]


def model(replay, directory):
    faults = fault_controls.wanted("verify:app-runs", [
        (f"model rule {index}", ROOT / FOLLOW, rule) for index, (rule, *_) in enumerate(MODEL_MUTANTS)
    ])
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    shell.MODELS["follow"] = (FOLLOW, WITNESSES)
    traces = shell.traces_of("follow", directory / "follow")
    shell.replay(replay, traces)

    text = (ROOT / FOLLOW).read_text()
    for index, (rule, broken_rule, what, shows) in enumerate(MODEL_MUTANTS) if faults else ():
        equal(text.count(rule), 1, "the rule to replace: " + rule)
        folder = private(directory / f"mutant-{index}")
        mutant = folder / "follow.qnt"
        mutant.write_text(text.replace(rule, broken_rule))
        shell.seeded(folder, mutant, shows)
    if faults:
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
    # Every capture, both event sizes among them: a row is a target with a label,
    # and an event line has a label of its own.
    for s in shots:
        what = f"{s['shot']} at scale {s['scale']}"
        equal((s["width"], s["height"]), (1380 * s["scale"], 840 * s["scale"]), what + " size")
        harness.require_drawn(s, what, s["run_rows"], max(s["run_rows"], s["event_rows"]))
    # BGRA.
    emerald, track = [0x4a, 0xa3, 0x16, 0xff], [0xf6, 0xf1, 0xee, 0xff]
    for s in shots[:2]:
        what = f"steps at scale {s['scale']}"
        close_to(s["row1"], emerald, what + " first bar")
        close_to(s["row2"], track, what + " track before the second bar")
        close_to(s["row1_far"], track, what + " track after the first bar")
        close_to(s["row2_far"], emerald, what + " second bar")
        # The list is 776 points high: 776 / 44 = 17.6, so 18 rows meet it.
        equal(s["run_rows"], 18, what + " run rows")
    small, large = shots[2], shots[3]
    # 740 / 24 = 30.8, so 31 rows meet the view.
    equal((small["event_rows"], large["event_rows"]), (31, 31), "event rows")
    # Equal costs say nothing unless the two captures drew different inputs.
    equal((small.get("held_events"), large.get("held_events")), (40, 4095), "the events held at capture")
    equal((small["commands"], small["labels"]), (large["commands"], large["labels"]),
          "40 and 4095 events cost the same")


def require_events(events, want, what):
    """The events are want, in this order, with any number of progress records
    while a dispatch is open and none elsewhere: runstate takes Progress only for
    a dispatched step (odin/runstate/transition.odin) and these workflows run one
    step at a time. An object iterates over its keys and is no ordered array."""
    require(isinstance(events, list), f"{what}: the events are no array: {type(events).__name__}")
    dispatched, rest = False, []
    for event in events:
        if event == "progress||":
            # Not require: its message would format every event for each record.
            if not dispatched:
                raise AssertionError(f"{what}: progress outside a dispatch: {events!r}")
            continue
        dispatched = event == "dispatch||"
        rest.append(event)
    equal(rest, want, what)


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


# What the driver's records mode prints: each builder's refused requests for
# memory, one per array and per joined text, then its whole record.
RECORDS = [
    {"builder": "events", "refused": 4},
    {"run": 7, "code": 0, "names": ["a", "q"], "phases": ["Done", "Running"], "events": ["reserve||", "dispatch||"],
     "open": True},
    {"builder": "log", "refused": 3},
    {"entries": ["watch|started|", "feed|restarted|exit"], "skipped": 1, "absent": False},
    {"builder": "empty log", "refused": 0},
    {"entries": [], "skipped": 0, "absent": True},
    {"builder": "problem", "refused": 1},
    {"problem": "The journal of run 2 is damaged."},
    {"builder": "serialization", "refused": 1},
]


# Then the live steps on a session with fake effects. A refused place writes no
# byte of its line and makes no request after the one it answered.
def steps_expected():
    def run(number, open_):
        phases = ["Done", "Running"]
        return {"run": number, "code": 0, "names": ["a", "q"], "phases": phases,
                "events": ["reserve||", "dispatch||"], "open": open_}

    def output(number, attempt):
        return {"run": number, "attempt": attempt, "code": 0, "output": "Shown", "lines": ["answer"]}

    def ended(name, code, *keys):
        return harness.trace(name, code, [("ask", key) for key in keys], 10_000, False)

    return [
        # The first run is asked for, and its output is not.
        ended("phases array", 1, 10), ended("events array", 1, 10), ended("second event text", 1, 10),
        ended("run line", 1, 10),
        run(1, False), output(1, 1), run(2, False), output(2, 1), output(2, 2), run(3, True), output(3, 2),
        ended("runs whole", 0, 10, 11, 20, 21, 22, 30, 32),
        ended("problem copy", 1), ended("problem line", 1),
        {"code": 0, "data": False, "output": "", "lines": 0, "problem": "The journal of run 2 is damaged."},
        ended("damaged whole", 0),
        ended("entries array", 1), ended("second entry text", 1), ended("log line", 1),
        {"entries": ["watch|started|", "feed|restarted|exit"], "skipped": 1, "absent": False},
        ended("log whole", 0),
        # A line that is not written whole stops the steps before the next request.
        ended("run cut", 1, 10), ended("run unended", 1, 10),
        run(1, False), ended("output unended", 1, 10, 11),
        ended("damaged cut", 1), ended("damaged unended", 1),
        ended("log cut", 1), ended("log unended", 1),
        {"entries": ["watch|started|", "feed|restarted|exit"], "skipped": 1, "absent": False},
        ended("short writes", 0),
    ]


def records(driver, directory):
    equal(shell.Box(directory, "records").driver(driver, "records"), RECORDS + steps_expected(),
          "records and steps under refused memory")


def require_asked(lines):
    """Each published line names the run, and an output the attempt, asked for."""
    equal([(line.get("run"), line.get("attempt")) for line in lines], ASKED, "the runs and attempts shown")


def runs(driver, noko, directory):
    box = shell.Box(directory, "runs")
    for document in (shell.AGENT, shell.DAILY):
        path = box.base / (document["id"] + ".json")
        path.write_text(json.dumps(document, separators=(",", ":")))
        path.chmod(0o600)
        box.run(noko, "workflow", "register", path.name)
    box.run(noko, "run", "daily")

    grant = shell.offline_agent(box)
    box.run(noko, "run", "ask", *grant)
    (box.base / "record" / "mode").write_text("hold")
    ledger = box.base / "record" / "ledger"
    # The one launch of the finished run of ask, which the cleanup leaves alone.
    earlier = finished_launch(ledger)

    with open(box.base / "held.log", "wb") as log:
        held = subprocess.Popen([str(noko), "run", "ask", *grant], env=box.env(), cwd=box.base,
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        with held_run(ledger, held, earlier) as run:
            deadline = time.monotonic() + 25  # the agent holds for 30 seconds
            while not (ledger.exists() and len(ledger.read_text().splitlines()) >= 2
                       and shell.listing(box, noko)[0]["status"] == "running"):
                require(held.poll() is None and time.monotonic() < deadline, "the held run never showed running")
                time.sleep(0.05)
            run.ready = True
            folders = [box.home / shell.APP / "runs" / n for n in ("1", "2")]
            before = [harness.content(f) for f in folders]
            require(all(before), "a finished run has no files")
            got = box.driver(driver, "runs")
            equal(shell.listing(box, noko)[0], shell.row(3, "ask", "running"), "the held run while it is read")
            require(held.poll() is None, "the held run stopped")
            held.send_signal(signal.SIGINT)
            held.wait(REAP_LIMIT)

    shell.require_selected(ledger)
    shell.require_cancelled_run(held.returncode, shell.listing(box, noko)[0], 3)
    equal([harness.content(f) for f in folders], before, "the files of the finished runs")
    equal(len(got), 8, f"driver lines {got}")
    equal(got[0], {"first": 0}, "the first snapshot")
    require_asked(got[1:])
    for line in got[1:]:
        equal(line["code"], 0, f"outcome of {line}")
    step, ask = "reserve||", "dispatch||"
    done, last = "complete|success|", "complete|success|succeeded"

    one, one_a = got[1:3]
    equal((one["names"], one["phases"], one["open"]), (["a"], ["Done"], False), "run 1")
    require_events(one["events"], [step, ask, last], "events of run 1")
    equal((one_a["output"], one_a["lines"]), ("Not_Stored", []), "output of a in run 1")

    two, two_a, two_q = got[3:6]
    equal((two["names"], two["phases"], two["open"]), (["a", "q"], ["Done", "Done"], False), "run 2")
    require_events(two["events"], [step, ask, done, step, ask, last], "events of run 2")
    equal((two_a["output"], two_a["lines"]), ("Not_Stored", []), "output of a in run 2")
    equal((two_q["output"], two_q["lines"]), ("Shown", ["answer"]), "output of q in run 2")

    three, three_q = got[6:8]
    equal((three["names"], three["phases"], three["open"]), (["a", "q"], ["Done", "Running"], True), "run 3")
    require_events(three["events"], [step, ask, done, step, ask], "events of run 3")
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



def instance(driver, noko, directory):
    """Read CLI-created runs through the live Timeline Source and offscreen shell."""
    driver, noko, directory = Path(driver).resolve(), Path(noko).resolve(), Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    box = shell.Box(directory, "instance-timeline")
    app = private(private(box.home / ".noko") / "nokoapp")
    store = private(app / "instances")
    definition = box.base / "observation-plan.json"

    def plan(step, kind):
        node = {"id": "n", "kind": kind}
        if kind == "literal":
            node["text"] = "local fixture"
        source = json.dumps({
            "format": "noko-local-v1", "id": "report", "entryStepId": step, "nodes": [node],
            "steps": [{"id": step, "nodeId": "n"}], "transitions": [],
        }).encode()
        definition.write_bytes(source)
        definition.chmod(0o600)
        return list(hashlib.sha256(source).digest())

    def instance_args(verb, *tail):
        return ["instance", verb, "--store", str(store), "--profile", "default",
                "--scope", "user", "--identity", "nightly", *tail]

    def instance_cli(verb, *tail, code=0):
        reply = box.run(noko, *instance_args(verb, *tail), code=code)
        require(not reply.stderr, f"{verb}: {reply.stderr!r}")
        return json.loads(reply.stdout)

    plan("default_step", "literal")
    box.run(noko, "workflow", "register", definition.name)
    box.run(noko, "run", "report")
    box.run(noko, "session", "show", "1")
    old_definition = plan("older_step", "literal")
    create = ("--workflow", "report", "--definition", str(definition), "--display-name", "Nightly")
    instance_cli("create", *create, "--if-revision", "0")
    birth = instance_cli("show")
    equal(old_definition, list(bytes.fromhex(birth["workflowRevision"])), "birth digest")
    revision = ("--if-revision", "1")
    reload = (*revision, "--definition", str(definition))
    instance_cli("reload", *reload)
    old_run = instance_cli("run", *revision, "--wait")
    new_definition = plan("newer_step", "fail")
    instance_cli("reload", *reload)
    new_run = instance_cli("run", *revision, "--wait", code=1)
    equal([(r["sessionId"], r["status"]) for r in instance_cli("executions")],
          [(new_run["sessionId"], "failed"), (old_run["sessionId"], "completed")], "reopened history")
    equal(int(old_run["sessionId"]), 1, "collides with the default run number")

    def ref(run, digest, step, cause):
        return {
            "session": int(run["sessionId"]), "revision": int(run["revision"]), "profile": "default",
            "scope": "user", "identity": "nightly", "birth": old_definition,
            "birth_instance": list(bytes.fromhex(birth["planInstance"])), "definition": digest,
            "plan_instance": list(bytes.fromhex(run["planInstance"])), "step": step, "cause": cause,
        }

    def probe(cases):
        manifest = box.base / "observation.json"
        manifest.write_text(json.dumps(cases))
        manifest.chmod(0o600)
        before = harness.content(app)
        equal(box.driver(driver, "instance"), [{"cases": len(cases)}], "Timeline observations")
        equal(harness.content(app), before, "Timeline keeps all store bytes and modes")

    old = ref(old_run, old_definition, "older_step", "Succeeded")
    new = ref(new_run, new_definition, "newer_step", "Failed")
    unavailable = "Instance session 1 cannot be read."
    probe([new, old, dict(new, stale=True), dict(old, profile="foreign"),
           {"session": 1, "step": "default_step", "cause": "Succeeded"},
           dict(old, scope="project", problem=unavailable),
           dict(old, revision=2, problem=unavailable),
           dict(old, root_mismatch=True, problem=unavailable),
           dict(old, definition=new_definition, problem=unavailable),
           old])

    receipt = store / "run-1" / "h-0000000000000001" / "receipt"
    original = receipt.read_bytes()
    damaged = bytearray(original)
    damaged[-1] ^= 1
    receipt.write_bytes(damaged)
    probe([new, dict(old, problem="The journal or receipt of instance session 1 is damaged.")])
    receipt.write_bytes(original)

    original_folder = store / "saved-session"
    session_folder = store / "run-1"
    session_folder.rename(original_folder)
    session_folder.symlink_to(original_folder, target_is_directory=True)
    probe([new, dict(old, problem=unavailable)])
    session_folder.unlink()
    original_folder.rename(session_folder)

    grant = shell.offline_agent(box)
    agent_bytes = json.dumps(dict(shell.AGENT, id="report")).encode()
    definition.write_bytes(agent_bytes)
    agent_definition = list(hashlib.sha256(agent_bytes).digest())
    instance_cli("reload", *reload)
    agent_run = instance_cli("run", *revision, "--wait", *grant)
    agent = dict(ref(agent_run, agent_definition, "q", "Succeeded"), output="Shown", lines=["answer"])

    ledger = box.base / "record" / "ledger"
    before = finished_launch(ledger)
    (ledger.parent / "mode").write_text("hold")
    held_id = str(int(agent_run["sessionId"]) + 1)
    args = instance_args("run", *revision, "--wait", *grant)
    with open(box.base / "held-instance.stdout", "w+b") as out, open(box.base / "held-instance.stderr", "w+b") as err:
        held = subprocess.Popen([str(noko), *args], env=box.env(), cwd=box.base,
                                stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        with held_run(ledger, held, before) as run:
            deadline = time.monotonic() + 20
            while not (ledger.exists() and len(ledger.read_bytes().splitlines()) > before):
                require(held.poll() is None and time.monotonic() < deadline, "instance agent did not start")
                time.sleep(0.05)
            run.ready = True
            stopped = instance_cli("cancel", *revision, "--session", held_id, "--reason", "observation fixture")
            equal(stopped["cancellationRequested"], True, "exact held instance stop")
            held.wait(REAP_LIMIT)
        out.seek(0)
        err.seek(0)
        equal((held.returncode, err.read()), (1, b""), "held instance exit")
        cancelled_run = json.load(out)

    equal((cancelled_run["sessionId"], cancelled_run["status"]), (held_id, "cancelled"), "held instance session")
    cancelled = ref(cancelled_run, agent_definition, "a", "Cancelled")
    probe([cancelled, agent, old])

    n = int(agent_run["sessionId"])
    outputs = list((store / f"run-{n}" / f"h-{n:016x}").glob("r-*"))
    equal(len(outputs), 1, "stored instance agent output")
    output = bytearray(outputs[0].read_bytes())
    output[0] ^= 1
    outputs[0].write_bytes(output)
    probe([dict(agent, output="Damaged", lines=[]), cancelled])

    instance_cli("remove", *revision)
    probe([dict(old, problem=unavailable), {"session": 1, "step": "default_step", "cause": "Succeeded"}])


def run(driver, noko, directory):
    driver, noko = Path(driver).resolve(), Path(noko).resolve()
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    parts = {
        "pixels": lambda: pixels(driver, directory),
        "runs": lambda: runs(driver, noko, directory),
        "instance": lambda: instance(driver, noko, directory),
        "log": lambda: service_log(driver, directory),
        "session": lambda: harness.require_sessions(
            harness.require_contained(driver, "runs", directory), [(10_000, False)]),
        "records": lambda: records(driver, directory),
    }
    run_parts("app runs", parts)


def main():
    mode, *args = sys.argv[1:]
    {"model": model, "source": source, "run": run, "instance": instance}[mode](*args)


if __name__ == "__main__":
    main()
