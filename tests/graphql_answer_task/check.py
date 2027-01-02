#!/usr/bin/env python3
"""Gate for the public answerTask mutation.

    .raven/raven builds run -- python -B tests/graphql_answer_task/check.py

Package boundaries, the Lean proof with a negative control, the Quint model,
witness replay through the production decisions with a revision mutant, the
external registration consumer, host tests and real debug and speed noko
processes over private stores and ephemeral loopback sockets. Every stage runs
in the foreground and keeps a complete log. The agent is the offline fixture.
"""
import http.client
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import owned  # noqa: E402
import native_tests  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The store fixtures of the packet acceptance and its independent journal decoder.
packets = load("task_packets", ROOT / "tests/task_handover_packets/check.py")
journal = load("answer_journal", ROOT / "tests/answer_cross/journal.py")

MODEL = ROOT / "odin/taskhandover/answer_task.qnt"
PROOF = ROOT / "odin/taskhandover/proofs/Answer.lean"
CONSUMER = ROOT / "tests/graphql_answer_task/consumer"
REPLAY = ROOT / "tests/graphql_answer_task/replay"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FIELDS = ["opName", "identity", "supplied", "equalPrincipal", "idsValid", "taskEqual", "questionEqual", "shapeOk",
          "found", "current", "terminal", "presence", "generationSame", "runSame", "questionSame", "revisionSame",
          "ownerFree", "pinSame", "value", "ownerLost", "journalMatches", "code", "pending", "answerCount",
          "continuationCount"]
WITNESSES = ["trueOnceTest", "falseOnceTest", "cliFirstTest", "ownerBusyTest", "driftTest", "lostBeforeCommitTest",
             "lostAfterCommitTest", "staleRevisionTest", "replacedAttemptTest", "scopeTest", "missingTest",
             "evidenceTest"]
MUTANT = "answer_revision"
HOST_TESTS = ["answer_task_parse_accepts_only_the_ordered_grant", "answer_task_refusals_perform_no_store_call",
              "answer_task_delivers_each_boolean_once",
              "answer_task_stale_state_and_uncertain_effects_never_report_success",
              "answer_task_allocation_failure_never_publishes_a_partial_success"]
ACTOR = "operator-1"
DOCUMENT = ("mutation($input: AnswerTaskInput!) { answerTask(input: $input) "
            "{ taskId taskState decisionKind requestId errors { code message } } }")
SUCCESS = {"taskState": "scheduled", "decisionKind": "answer", "requestId": None, "errors": []}
# The whole answerTask of the HTTP side that lost the race for the pause.
CONFLICT = {"taskId": None, "taskState": None, "decisionKind": None, "requestId": None,
            "errors": [{"code": "conflict", "message": "handover state conflicts with the request"}]}
# The deadline of an announcement and of the exit of a host or command.
ANNOUNCE_SECONDS = 20.0
EXIT_SECONDS = 60.0
# The refusal of a continuation that lost the race for the pause.
CLI_LOSER = re.compile(rb"noko: workflow continue: (stale_question|busy[a-z_]*)\n")

check, need = packets.check, packets.need


def must(label, args, logs, expect=0, **kw):
    log = logs / f"{label}.log"
    r = subprocess.run([str(a) for a in args], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       stdin=subprocess.DEVNULL, timeout=1800, **kw)
    log.write_bytes(r.stdout)
    print(f"{label}: exit {r.returncode} log {log}", flush=True)
    if (expect == 0) != (r.returncode == 0):
        sys.exit(f"FAIL {label}: exit {r.returncode}, log {log}\n{r.stdout.decode('utf-8', 'replace')[-4000:]}")
    return r.stdout.decode("utf-8", "replace")


def text(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, dict):
        return value["#bigint"]
    return str(value)


ANSWER_GUARD = " && v.needsAnswer && v.revisionSame"


def model_and_replay(work, logs):
    faults = fault_controls.wanted("verify:graphql-answer-task", [
        ("Lean revision", PROOF, ANSWER_GUARD),
        *fault_controls.defines("TASKHANDOVER_MUTANT", (MUTANT,), "odin/taskhandover"),
    ])

    source = PROOF.read_text()
    if re.search(r"\b(sorry|axiom)\b", source):
        sys.exit("FAIL the proof uses sorry or axiom")
    must("lean", [".raven/raven", "lean", "prove", PROOF], logs)
    if faults:
        broken = work / "Broken.lean"
        broken.write_text(source.replace(ANSWER_GUARD, " && v.needsAnswer"))
        if broken.read_text() == source:
            sys.exit("FAIL the proof control changed nothing")
        must("lean-control", [".raven/raven", "lean", "prove", broken], logs, expect=1)

    must("quint-check", [".raven/raven", "quint", "check", MODEL], logs)
    must("quint-invariant", ["quint", "run", MODEL, "--invariant=inv", "--max-samples=2000", "--max-steps=12",
                             "--seed=12345", "--backend", "rust", "--verbosity=1"], logs)
    traces = work / "traces"
    traces.mkdir()
    must("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match", "Test$", "--seed=12345",
                             "--out-itf", f"{traces}/{{test}}.itf.json"], logs)
    steps = {}
    for name in WITNESSES:
        found = sorted(traces.glob(f"{name}*.itf.json"))
        if len(found) != 1:
            sys.exit(f"FAIL expected one witness for {name}, found {len(found)}")
        states = json.loads(found[0].read_text())["states"]
        steps[name] = [",".join(text(s["last"][f]) for f in FIELDS) for s in states]
        if len(steps[name]) < 2:
            sys.exit(f"FAIL witness {name} records no step")

    def replay(mutant=""):
        binary = work / f"replay-{mutant or 'baseline'}"
        define = [f"-define:TASKHANDOVER_MUTANT={mutant}"] if mutant else []
        must(f"replay-build-{mutant or 'baseline'}",
             ["odin", "build", REPLAY, "-vet", "-vet-packages:main,taskhandover", *check_modes.plain(), *define,
              f"-out:{binary}"], logs)
        return {name: subprocess.run([str(binary), *witness], capture_output=True, timeout=60).returncode
                for name, witness in steps.items()}

    codes = replay()
    if any(codes.values()):
        sys.exit(f"FAIL baseline replay: {codes}")
    if faults:
        codes = replay(MUTANT)
        if codes["staleRevisionTest"] != 1 or any(code not in (0, 1) for code in codes.values()):
            sys.exit(f"FAIL the revision mutant did not diverge on its stale witness: {codes}")


class Grant:
    """One sealed pause and the launch operands that answer it."""

    def __init__(self, w, task, rid, generation=1, **park):
        self.w, self.task, self.rid, self.generation = w, task, rid, generation
        self.q, _, self.handover = w.sealed(task, rid, generation - 1, **park)

    def tail(self, **change):
        v = dict(task=self.task, generation=self.generation, run=self.rid, question=self.q["id"],
                 revision=self.q["revision"], launch=self.w.grant())
        v.update(change)
        return ["--profile", "answer", "--task", v["task"], "--generation", v["generation"], "--principal", ACTOR,
                "--run-id", v["run"], "--question-id", v["question"], "--if-revision", v["revision"],
                "--allow", "answer", "--once", *v["launch"]]

    def variables(self, chosen, **change):
        value = {"taskId": self.task, "questionId": self.q["id"], "answer": {"answer": chosen}}
        value.update(change)
        return {"input": value}


class Serve:
    """One announced server that receives its one request. It is owned from its
    launch: leaving the context, or close(), collects it once."""

    def __init__(self, w, tail, binary=None, topic="topic:demo", env=None):
        self.p = subprocess.Popen([str(binary or w.binary), "task", "serve", *map(str, w.scope(topic)),
                                   *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=env or packets.ENV, cwd=w.base)
        self.ended = None
        announced = owned.announce(self.p, (packets.TOKEN + "\n").encode(), seconds=ANNOUNCE_SECONDS)
        self.port = announced.port
        need(self.port is not None, f"server announces: {announced.line!r} {announced.failure}")
        self.authority = f"127.0.0.1:{self.port}"

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.abandon()

    def abandon(self):
        """Ends and collects a host that was not collected. Safe to repeat."""
        if self.ended is None:
            [self.ended] = owned.reap([self.p], grace=0.0)

    def post(self, document, variables=None, bearer=packets.TOKEN):
        """Returns the status and body, or (0, {}) when the reply was lost. The
        host is drained meanwhile and collected."""
        request = {"query": document} if variables is None else {"query": document, "variables": variables}

        def talk():
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=EXIT_SECONDS)
            try:
                conn.request("POST", "/graphql", json.dumps(request),
                             {"Host": self.authority, "Authorization": f"Bearer {bearer}",
                              "Content-Type": "application/json"})
                response = conn.getresponse()
                body = response.read().decode()
                return response.status, json.loads(body) if body.startswith("{") else {}
            except (OSError, http.client.HTTPException):
                return 0, {}
            finally:
                conn.close()

        try:
            reply, self.ended = owned.drained(self.p, talk, EXIT_SECONDS)
        finally:
            # A talk that raised was collected by the drain already.
            self.ended = self.ended or owned.collected(self.p)
        return reply

    def close(self):
        """Drains and collects the host, once. Returns what it left."""
        if self.ended is None:
            self.ended = owned.settle(self.p, EXIT_SECONDS)
        return self.ended


def serve(w, tail, document, variables=None, **kw):
    """One request to a fresh host, and its reply only if the host then ended
    by itself, in time, with status 0."""
    bearer = kw.pop("bearer", packets.TOKEN)
    with Serve(w, tail, **kw) as server:
        reply = server.post(document, variables, bearer)
        ended = server.close()
    if not exited(ended, 0):
        raise owned.RaceFailed("the host did not end cleanly: " + owned.evidence("host", ended))
    return reply


def exited(ended, code):
    """Whether a child ended by itself, in time, with this status."""
    return not ended.timed_out and not ended.errors and ended.code == code


def status_view(w, rid):
    """The terminal view of a succeeded run as `workflow status` reads it from
    the store, or None. Exit status 0 alone also covers a pending run."""
    try:
        r = w.run("workflow", "status", "--store", w.store, "--run-id", rid)
        view = json.loads(r.stdout)
        succeeded = view["id"] == str(rid) and view["terminal"]["cause"] == "succeeded"
    except (subprocess.TimeoutExpired, ValueError, KeyError, TypeError):
        return None
    return view if r.returncode == 0 and succeeded else None


def race_verdict(status, body, host, command, w, rid, task):
    """True if the HTTP answer won, False if the CLI continuation won and None
    if this was not exactly one win and one documented refusal. host and command
    are what the two processes left. A CLI continuation wins only if what it
    printed is the whole view of run rid in the store of w."""
    value = (body.get("data") or {}).get("answerTask")
    served = status == 200 and set(body) == {"data"} and set(body["data"] or ()) == {"answerTask"}
    if not exited(host, 0) or host.out or host.err or not served or not isinstance(value, dict):
        return None
    if value == dict(SUCCESS, taskId=task):
        lost = exited(command, 1) and command.out == b"" and CLI_LOSER.fullmatch(command.err) is not None
        return True if lost else None
    if not exited(command, 0) or command.err or value != CONFLICT:
        return None
    try:
        printed = json.loads(command.out)
    except ValueError:
        return None
    view = status_view(w, rid)
    return False if view is not None and printed == view else None


def answer(grant, value, **change):
    status, body = serve(grant.w, grant.tail(**change), DOCUMENT, grant.variables(value))
    return status, (body.get("data") or {}).get("answerTask")


def refused(reply, code):
    status, value = reply
    return (status == 200 and value is not None and packets.error_code(value) == code and value["taskId"] is None
            and value["taskState"] is None and value["decisionKind"] is None and value["requestId"] is None)


def prompts(w):
    log = w.home / "launches.log"
    return [json.loads(x)["prompt"] for x in log.read_text().splitlines() if x.strip()] if log.exists() else []


def records(w, before):
    """Decoded records of the one journal that changed since before."""
    changed = [k for k, v in w.journals().items() if before.get(k) != v]
    need(len(changed) == 1, f"exactly one journal changes: {changed}")
    return journal.decode((w.store / changed[0]).read_bytes())


def one_answer(rows, value):
    parks = [r for r in rows if r["op"] == "park"]
    given = [r for r in rows if r["op"].startswith("answer_")]
    return (len(parks) == 1 and len(given) == 1 and given[0]["op"] == f"answer_{text(value)}"
            and given[0]["key"] == parks[0]["key"] and not given[0]["issued"])


def delivery_cases(binary, base):
    for value in (True, False):
        w = packets.World(binary, base / f"deliver-{text(value)}")
        g = Grant(w, "t-a", 1)
        code, packet = w.lookup("t-a")
        need(code == 0 and packet["handover"], f"sealed packet: {packet}")
        before = w.journals()
        reply = answer(g, value)
        check(reply == (200, dict(SUCCESS, taskId="t-a")), f"answer {value}: {reply}")
        rows = records(w, before)
        check(one_answer(rows, value) and rows[-1]["cause"] == journal.CAUSE_SUCCEEDED,
              f"one durable answer and a finished run for {value}: {[r['op'] for r in rows]}")
        check(sorted(prompts(w)) == sorted([text(value), "right"]), f"one offline delivery: {prompts(w)}")
        park = next(r["key"] for r in rows if r["op"] == "park")
        claims = [r for r in rows if r["op"] == "dispatch" and r["key"] == park]
        check(len(claims) == 1 and all(r["op"] != "recover" for r in rows),
              f"one dispatch of the answered key and no second reservation: {[r['op'] for r in rows]}")
        joined = json.dumps([f"{text(value)}-out", "right-out"], separators=(",", ":"))
        check(rows[-1]["sink"] == journal.ref_of(joined), f"ordered joined result for {value}: {rows[-1]['sink']}")
        code, after = w.lookup("t-a")
        check(code == 0 and after == packet, f"the sealed packet is unchanged: {after}")
        settled = w.journals()
        for retry in (value, not value):
            check(refused(answer(g, retry), "conflict"), f"retry {retry} after {value} conflicts")
        check(w.journals() == settled and len(prompts(w)) == 2, "retries change nothing")


def refusal_cases(binary, base):
    w = packets.World(binary, base / "refusals")
    g = Grant(w, "t-a", 1)
    presence = Grant(w, "t-b", 2, decl="screen", prompt="Confirm screen access?")
    before = w.journals()
    status, body = serve(w, g.tail(), "mutation { answerTask(input: {taskId: \"t-a\", questionId: \"%s\", "
                         "answer: {answer: true}, principal: \"other\"}) { errors { code } } }" % g.q["id"])
    check(status == 200 and body == {"data": {"answerTask": {"errors": [{"code": "unauthorized"}]}}},
          f"spoofed principal: {status} {body}")
    for name, value, code in (("empty object", g.variables(True, answer={}), "invalid_input"),
                              ("string", g.variables(True, answer={"answer": "true"}), "invalid_input"),
                              ("extra member", g.variables(True, answer={"answer": True, "x": 1}), "invalid_input"),
                              ("foreign task", g.variables(True, taskId="t-z"), "unauthorized")):
        status, body = serve(w, g.tail(), DOCUMENT, value)
        check(refused((status, (body.get("data") or {}).get("answerTask")), code), f"{name}: {status} {body}")
    status, body = serve(w, g.tail(), DOCUMENT, g.variables(True), bearer="cd" * 32)
    check(status == 401 and "data" not in body, f"wrong bearer: {status} {body}")
    status, body = serve(w, g.tail(), DOCUMENT, g.variables(True), topic="topic:other")
    check(refused((status, (body.get("data") or {}).get("answerTask")), "not_found"), f"topic isolation: {body}")
    check(refused(answer(g, True, generation=2), "conflict"), "stale generation")
    check(refused(answer(g, True, revision=str(int(g.q["revision"]) + 1)), "conflict"), "stale revision")
    other_home = w.base / "other-home"
    other_home.mkdir(mode=0o700)
    foreign = w.grant()
    foreign[-1] = other_home
    check(refused(answer(g, True, launch=foreign), "conflict"), "foreign launch grant")
    check(refused(answer(presence, True), "conflict"), "presence packet")
    for tail in (g.tail()[:-len(w.grant()) - 1], g.tail()[:-len(w.grant())]):
        r = w.run("task", "serve", *w.scope(), *tail)
        check(r.returncode == 2 and r.stdout == "", f"usage refusal: {r.returncode} {r.stdout!r}")
    check(w.journals() == before and w.launches() == 0, "refusals change no journal and launch nothing")

    w.cancel(1)
    check(refused(answer(g, True), "conflict"), "cancelled run")
    successor = w.park(3)
    code, value = w.bind("t-a", 3, successor, 1)
    need(code == 0, f"successor bind: {value}")
    check(refused(answer(g, True), "conflict"), "replaced attempt")

    w2 = packets.World(binary, base / "corrupt")
    g2 = Grant(w2, "t-a", 1)
    before = w2.journals()
    packets.sql(w2.store, "UPDATE attempts SET digest=? WHERE handover_id=?", ("0" * 64, g2.handover))
    check(refused(answer(g2, True), "internal"), "corrupt packet fails closed")
    check(w2.journals() == before, "a corrupt packet changes no journal")


def tail_cases(binary, driver, base):
    """An answer past the confirmed receipt is never reported or repeated."""
    w = packets.World(binary, base / "tail", driver)
    g = Grant(w, "t-a", 1)
    receipt = w.store / f"h-{g.rid:016x}" / "receipt"
    unconfirmed = receipt.read_bytes()
    w.answer_then_crash(g.rid, g.q, "true")
    confirmed = receipt.read_bytes()
    with packets.tampered(receipt):
        receipt.write_bytes(unconfirmed)
        journals = w.journals()
        for value in (True, False):
            check(refused(answer(g, value), "internal"), f"unconfirmed tail fails closed for {value}")
        check(w.journals() == journals and receipt.read_bytes() == unconfirmed and w.launches() == 0,
              "the tail is neither repaired nor dispatched")
    need(receipt.read_bytes() == confirmed, "receipt restored")
    check(refused(answer(g, True), "conflict"), "the confirmed answer is consumed")


def owner_cases(binary, base):
    w = packets.World(binary, base / "owner")
    waiting = Grant(w, "t-a", 1)
    held = Grant(w, "t-b", 2)
    w.script(true={"prompt": "true", "action": "gate", "key": "G", "text": "true-out"})
    owner = subprocess.Popen([str(binary), *map(str, w.answer_args(2, held.q, "true"))], stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=packets.ENV, cwd=w.base)
    packets.behind_gate(owner, w.home,
                        lambda: check(refused(answer(waiting, False), "conflict"), "a busy owner is a conflict"))
    check(exited(owned.collected(owner), 0), f"the gated run completes: {owner.returncode}")
    reply = answer(waiting, False)
    check(reply == (200, dict(SUCCESS, taskId="t-a")), f"the released owner admits the pause: {reply}")


def crash_cases(binary, driver, base):
    w = packets.World(binary, base / "crash")
    g = Grant(w, "t-a", 1)
    before = w.journals()
    with Serve(w, g.tail(), binary=driver, env=dict(packets.ENV, RH_CRASH_POINT="after_answer")) as server:
        status, body = server.post(DOCUMENT, g.variables(True))
        ended = server.close()
    check(status == 0 and body == {} and exited(ended, 42),
          f"cut after the confirmed answer: {status} {body} {ended.code}")
    check(one_answer(records(w, before), True) and w.launches() == 0, "the answer is durable before any dispatch")
    listed = w.awaiting()[1]
    check([r["needsAnswer"] for r in listed.get("tasks", [])] == [False], f"needsAnswer clears: {listed}")
    for retry in (True, False):
        check(refused(answer(g, retry), "conflict"), f"retry {retry} after a lost reply conflicts")
    r = w.run("workflow", "resume", "--store", w.store, "--run-id", 1, *w.grant())
    check(r.returncode == 0, f"normal resume recovers: {r.returncode} {r.stderr!r}")
    check(sorted(prompts(w)) == ["right", "true"], f"one delivery after recovery: {prompts(w)}")


def contend(server, spawn, document, variables):
    """Posts to the live host while a second command runs against the same pause.
    Both are collected on every path. Returns (status, body, host, command)."""
    command = None
    try:
        command = spawn()
        status, body = server.post(document, variables)
        host = server.close()
        ended = owned.settle(command, EXIT_SECONDS)
    except BaseException:
        server.abandon()
        if command is not None:
            owned.reap([command], grace=0.0)
        raise
    return status, body, host, ended


def race_cases(binary, base):
    w = packets.World(binary, base / "race")
    g = Grant(w, "t-a", 1)
    before = w.journals()

    def cli():
        return subprocess.Popen([str(binary), *map(str, w.answer_args(1, g.q, "false"))], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=packets.ENV, cwd=w.base)

    with Serve(w, g.tail()) as server:
        status, body, host, command = contend(server, cli, DOCUMENT, g.variables(True))
    won = race_verdict(status, body, host, command, w, g.rid, "t-a")
    check(won is not None, f"exactly one channel wins: {status} {body} {host} {command}")
    if won is not None:
        check(one_answer(records(w, before), won), "the race commits one answer of the winner")


def main():
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    work = run_dir(ROOT) / "graphql-answer-task"
    work.mkdir()
    logs = work / "logs"
    logs.mkdir()
    must("deps-pure", ["python", "-B", DEPS, "odin/taskhandover", "--forbid", "odin/runhost", "--forbid", "odin/cmd",
                       "--forbid", "vendor"], logs)
    must("deps-registration", ["python", "-B", DEPS, "odin/answergraphql", "--require", "vendor/odin-graphql",
                               "--forbid", "odin/runhost", "--forbid", "odin/cmd", "--forbid", "odin/runtimesession",
                               "--forbid", "odin/flowapi"], logs)
    must("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/answergraphql", "--require",
                       "odin/taskhandover", "--require", "odin/runhost"], logs)
    model_and_replay(work, logs)

    binaries = native_tests.Binaries(work, lambda label, argv: must(label, argv, logs))
    builds = []
    for mode in check_modes.select(("none", "speed")):
        must(f"consumer-{mode}", ["odin", "run", CONSUMER, "-vet", "-vet-packages:main,answergraphql", f"-o:{mode}",
                                  f"-out:{work}/consumer-{mode}"], logs)
        binaries.select(f"host-tests-{mode}", "odin/cmd/noko",
                        ["-vet", "-vet-packages:main", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         "-define:ODIN_TEST_THREADS=1"], [f"main.{n}" for n in HOST_TESTS])
        binary, driver = work / f"noko-{mode}", work / f"noko-driver-{mode}"
        flags = ["-vet", "-vet-packages:main,taskhandover,answergraphql", f"-o:{mode}"]
        must(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", *flags, f"-out:{binary}"], logs)
        must(f"build-driver-{mode}", ["odin", "build", "odin/cmd/noko", *flags, "-define:RUNHOST_DRIVER=true",
                                      f"-out:{driver}"], logs)
        builds.append((binary.resolve(strict=True), driver.resolve(strict=True)))

    for binary, driver in builds:
        base = Path(tempfile.mkdtemp(prefix="answer-task-", dir=work)).resolve()
        delivery_cases(binary, base)
        refusal_cases(binary, base)
        tail_cases(binary, driver, base)
        owner_cases(binary, base)
        crash_cases(binary, driver, base)
        race_cases(binary, base)
    if packets.FAILURES:
        sys.exit(f"answerTask gate: {len(packets.FAILURES)} failures")
    print("answerTask gate ok")


if __name__ == "__main__":
    try:
        main()
    except native_tests.Rejected as error:
        sys.exit(f"FAIL {error}")
