"""Loopback GraphQL journeys against the real `workflow serve` mounts."""
import json
import os
import subprocess
import sys

import durable
from cli_cases import digests, logical_rows, topology
from durable import require, sha
from harness import ROOT, snapshot
from loopback import clean_exit, data_reply, exchange, refusal, streams, transport_refusals
from store_cases import seeded
from contract import REFUSED

CONTROL_USAGE = ("usage: noko workflow serve --control ID --store ROOT --once --allow cancel|resume|continue "
                 "--if-revision R [--question-id Q] [GRANT]\n")


def refused(journey, name, result, state=None):
    state = state or {}
    journey.act(name, dict(code=REFUSED, **clean_exit(), **{key: True for key in state}),
                dict(**refusal(result), **state))


def serve_graphql(journey):
    fixture, summary = digests()
    plan = journey.fixture("plan.json", fixture)
    tail = ["workflow", "serve", "--once", plan]
    query = ("{ metadata { nodeCount stepCount dependencyCount diagnosticCount entryStep "
             "revision instance maxIssues } }")
    result = exchange(journey, tail, query)
    journey.act("metadata query",
                dict(code=200, reply={"data": {"metadata": {**summary, **topology()}}}, **clean_exit()),
                data_reply(result))
    refused(journey, "reject unknown field", exchange(journey, tail, "{ metadata { nope } }"))
    transport_refusals(journey, tail, query)


def session_status(journey, run):
    code, out, err = journey.cli(["session", "status", run.rid, "--store", run.store, "--output", "json"])
    require(code == 0 and err == "", f"session status failed: {code} {err!r}")
    return json.loads(out)["session"]


def unchanged_check(run):
    """Returns a factory whose result reports whether the store stayed identical."""
    def begin():
        before = snapshot(run.store)
        return lambda: {"storeUnchanged": snapshot(run.store) == before}
    return begin


def graphql_session_status(journey):
    run = seeded(journey)
    revision, _ = durable.seal_of(run.journal.read_bytes())
    tail = ["workflow", "serve", "--runtime", run.rid, "--store", run.store, "--once"]
    query = "{ sessionStatus { sessionId revision terminal { cause } } }"
    begin = unchanged_check(run)
    cli = session_status(journey, run)
    want = {"sessionId": run.rid, "revision": str(revision), "terminal": {"cause": "succeeded"}}
    done = begin()
    result = exchange(journey, tail, query)
    state = done()
    journey.act("session status query",
                dict(code=200, reply={"data": {"sessionStatus": want}}, cli=want, **clean_exit(), storeUnchanged=True),
                dict(**data_reply(result), **state,
                     cli={"sessionId": cli["sessionId"], "revision": cli["revision"],
                          "terminal": {"cause": cli["terminal"]["cause"]}}))
    for name, document in (("reject mutation", "mutation { sessionStatus { sessionId } }"),
                           ("reject multiple aliases", "{ a: sessionStatus { sessionId } b: sessionStatus { sessionId } }")):
        done = begin()
        result = exchange(journey, tail, document)
        refused(journey, name, result, done())
    transport_refusals(journey, tail, query, after=begin)

    saved = run.receipt.read_bytes()

    def resolver(name):
        done = begin()
        result = exchange(journey, tail, query)
        document = result["json"]
        codes = [error.get("extensions", {}).get("code") for error in document.get("errors", [])]
        journey.act(name, dict(code=200, data=None, errors=["RESOLVER"], **clean_exit(), storeUnchanged=True),
                    dict(code=result["status"], data=document.get("data", "absent"), errors=codes,
                         **streams(result), **done()))

    run.receipt.unlink()
    resolver("missing receipt")
    run.receipt.write_bytes(saved[:-1] + bytes([saved[-1] ^ 1]))
    resolver("damaged receipt")


class Parked:
    """A run parked at a durable question, launched only through the offline fixture."""

    def __init__(self, journey):
        self.journey = journey
        self.store = journey.private_dir("store")
        self.home = journey.private_dir("agent-home")
        workdir = journey.private_dir("agent-work")
        claude = journey.work / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o700)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        fanout = {"items": ["left", "right"], "concurrency": 1,
                  "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}
        workflow = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
                    "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                              {"id": "cp", "kind": "pass"}],
                    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"},
                              {"id": "end", "nodeId": "cp"}],
                    "transitions": [{"fromStepId": "start", "target": {
                        "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fanout}}]}
        plan = journey.fixture("question.json", json.dumps(workflow).encode())
        self.rid = "7"
        self.host = self.store / "h-0000000000000007"
        self.journal = self.store / "0000000000000007" / "journal"
        self.grant = (claude, workdir, self.home, "")
        self.launch = ["workflow", "run", "--store", self.store, "--run-id", self.rid, "--authorize-launch",
                       "--claude", claude, "--workdir", workdir, "--home", self.home, plan]

    def prompts(self):
        log = self.home / "launches.log"
        return [json.loads(line)["prompt"] for line in log.read_text().splitlines()]

    def question(self):
        code, out, _ = self.journey.cli(["workflow", "status", "--store", self.store, "--run-id", self.rid])
        require(code == 0, "workflow status of the parked run")
        return json.loads(out).get("pending_question")


def graphql_session_stop(journey):
    run = Parked(journey)
    code, out, err = journey.cli(run.launch)
    pending = json.loads(out).get("pending_question") or {}
    binding = (run.host / "binding").read_bytes()
    durable.check_binding(binding, run.journal.read_bytes(), durable.LEGACY_MAGIC)
    require(not (run.host / "instance").exists(), "a question run has no instance pin")
    boot, start = durable.boot_and_start(binding)
    granted = durable.base_policy(durable.grant_fingerprint(run.grant), boot, start).hex()
    require(durable.base_policy(durable.grant_fingerprint(), boot, start).hex() != granted, "grant changes policy")
    status = session_status(journey, run)
    launch_log = (run.home / "launches.log").read_bytes()
    journey.act("park question run",
                dict(code=0, parked=True, prompts=["left"], policy=granted, terminal=None),
                dict(code=code, parked=bool(pending.get("id")), prompts=run.prompts(), policy=status["policy"],
                     terminal=status["terminal"]))
    question = run.question()
    require(question and question.get("id") == pending["id"], "pending question")
    revision = status["revision"]
    stale = str(int(revision) + 1)

    def serve(allow, launch_revision):
        return ["workflow", "serve", "--control", run.rid, "--store", run.store, "--once", "--allow", allow,
                "--if-revision", launch_revision]

    def mutation(field, value):
        return f'mutation {{ {field}(ifRevision: "{value}") }}'

    def begin():
        before = snapshot(run.store)

        def done():
            unchanged = snapshot(run.store) == before
            return {"storeUnchanged": unchanged, "launchesUnchanged": (run.home / "launches.log").read_bytes() == launch_log,
                    "stillPending": run.question() == question}
        return done

    done = begin()
    child = subprocess.Popen([str(journey.binary), *map(str, serve("status", revision))], cwd=journey.work,
                             env=journey.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        # Stdin stays open and empty, so exit proves that no token was read.
        child.wait(timeout=20)
        out, err = child.stdout.read(), child.stderr.read()
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=15)
        for stream in (child.stdin, child.stdout, child.stderr):
            stream.close()
    journey.act("reject usage before token",
                dict(code=2, stdout="", stderr=CONTROL_USAGE, storeUnchanged=True, launchesUnchanged=True,
                     stillPending=True),
                dict(code=child.returncode, stdout=out.decode(), stderr=err.decode(), **done()))
    for name, allow, launch_revision, document in (
            ("reject stale launch revision", "cancel", stale, mutation("workflowCancel", stale)),
            ("reject stale request revision", "cancel", revision, mutation("workflowCancel", stale)),
            ("reject unmounted resume", "cancel", revision, mutation("workflowResume", revision))):
        done = begin()
        result = exchange(journey, serve(allow, launch_revision), document)
        refused(journey, name, result, done())
    cancel = mutation("workflowCancel", revision)
    transport_refusals(journey, serve("cancel", revision), cancel, after=begin)

    result = exchange(journey, serve("cancel", revision), cancel)
    status = session_status(journey, run)
    confirmed = status["revision"]
    journey.act("cancel parked run",
                dict(code=200, reply={"data": {"workflowCancel": confirmed}}, advanced=True, cause="cancelled",
                     launchesUnchanged=True, **clean_exit()),
                dict(**data_reply(result), advanced=int(confirmed) > int(revision),
                     cause=(status["terminal"] or {}).get("cause"),
                     launchesUnchanged=(run.home / "launches.log").read_bytes() == launch_log))
    before = snapshot(run.store)
    result = exchange(journey, serve("cancel", revision), cancel)
    refused(journey, "reject stale replay", result,
            {"storeUnchanged": snapshot(run.store) == before,
             "launchesUnchanged": (run.home / "launches.log").read_bytes() == launch_log})


def workflow_list(journey):
    directories = [journey.private_dir(name) for name in ("config", "catalog", "project")]
    config, store, project = directories
    source = json.dumps({"format": "noko-local-v1", "id": "demo", "entryStepId": "s",
                         "nodes": [{"id": "n", "kind": "literal", "text": "a"}],
                         "steps": [{"id": "s", "nodeId": "n"}], "transitions": []},
                        separators=(",", ":")).encode()
    (project / "first.json").write_bytes(source)
    fds = []
    try:
        for directory in directories:
            fds.append(os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW))
        env = dict(journey.env, NOKO_CATALOG_CONFIG_FD=str(fds[0]), NOKO_CATALOG_STORE_FD=str(fds[1]),
                   NOKO_CATALOG_PROJECT_FD=str(fds[2]))
        options = dict(env=env, pass_fds=tuple(fds))

        def cli(*args):
            code, out, err = journey.cli(["workflow", "catalog", *args], **options)
            require(code == 0, f"catalog {args[0]} exit {code} {err!r}")
            return out

        cli("init")
        request = sha(b"synthetic-native-journey").hex()[:32]
        receipt = json.loads(cli("import", "demo", "first.json", "--request", request, "--reason", "synthetic seed"))
        code, out, err = journey.cli(["workflow", "catalog", "list"], **options)
        entry = {"id": "demo", "sequence": "1", "commit": receipt["commit"], "kind": 0}
        want = {"entries": [entry], "next": None}
        journey.act("seed catalog", dict(code=0, listed=want, snapshots=1, first=True, stderr=""),
                    dict(code=code, listed=json.loads(out), stderr=err, snapshots=len(receipt["snapshots"]),
                         first=receipt["snapshots"][0].endswith("/demo/1")))
        rows = logical_rows(journey, store, "seeded")

        def begin():
            return lambda: {"catalogUnchanged": logical_rows(journey, store, f"after{len(journey.actions)}") == rows}

        tail = ["workflow", "serve", "--catalog", "--once", "--read"]
        query = "{ catalogList(limit: 25) { bytes } }"
        result = exchange(journey, tail, query, **options)
        nested = json.loads(result["json"]["data"]["catalogList"]["bytes"])
        journey.act("list catalog", dict(code=200, fields=["data"], nested=want, cli=want, **clean_exit()),
                    dict(code=result["status"], fields=sorted(result["json"]), nested=nested,
                         cli=json.loads(cli("list")), **streams(result)))
        transport_refusals(journey, tail, query, after=begin, **options)
        result = exchange(journey, tail, '{ catalogExport(id: "demo") { bytes } }', **options)
        refused(journey, "deny source export", result, begin()())
    finally:
        for fd in fds:
            os.close(fd)
