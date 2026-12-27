"""Durable waits against the checked CLI, with a local stream responder."""

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import signal
import sys
import uuid


PROMPT = "Publish result?"
PLAN = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
              {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"},
              {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {
        "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
        "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                       "question": {"item": 1, "prompt": PROMPT, "response": "boolean"}},
    }}],
}


def one_object(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("duplicate field")
    return value


def request_text(payload):
    record = json.loads(payload, object_pairs_hook=one_object)
    message = record["message"]
    if record["type"] != "user" or message["role"] != "user":
        raise ValueError("not a user message")
    return "".join(block["text"] for block in message["content"] if block["type"] == "text")


def respond():
    signal.alarm(10)
    home = Path.home()
    model = json.loads((home / "responder.json").read_bytes())["model"]
    payload = sys.stdin.buffer.read(65537)
    prompt = None
    if len(payload) <= 65536:
        try:
            prompt = request_text(payload)
        except (KeyError, ValueError, TypeError):
            pass
    # Record unexpected launches too, without storing their contents.
    with (home / "launches").open("a") as ledger:
        print(json.dumps({"pid": os.getpid(), "effect": prompt if prompt in ("left", "true") else "unexpected"}),
              file=ledger)
        ledger.flush()
        os.fsync(ledger.fileno())
    if prompt not in ("left", "true"):
        return 93

    session = {"session_id": "operation-check"}
    init = {"type": "system", "subtype": "init", "model": model, **session}
    if "--permission-mode" in sys.argv:
        init["permissionMode"] = sys.argv[sys.argv.index("--permission-mode") + 1]
    reply = prompt + "-out"
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 2}
    for frame in (
        init,
        {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                          "delta": {"type": "text_delta", "text": reply}}, **session},
        {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": reply}],
                                         "usage": usage}, **session},
        {"type": "result", "subtype": "success", "is_error": False, "result": reply, "stop_reason": "end_turn",
         "total_cost_usd": 0, "usage": usage, "modelUsage": {model: {"contextWindow": 200000}}, **session},
    ):
        print(json.dumps(frame), flush=True)
    return 0


class Wait:
    def __init__(self, fixture):
        self.fixture = fixture
        self.run_id = 7
        self.store = fixture.directory("store")
        self.plan = fixture.root / "plan.json"
        self.plan.write_text(json.dumps(PLAN))
        responder = fixture.root / "responder"
        interpreter = Path(sys.executable).resolve(strict=True)
        script = fixture.root / "responder.py"
        script.write_bytes(Path(__file__).read_bytes())
        # Darwin's shebang parser cannot quote whitespace in the pinned interpreter path.
        command = shlex.join([str(interpreter), "-IB", str(script)])
        responder.write_text(f'#!/bin/sh\nexec {command} "$@"\n')
        responder.chmod(0o700)
        (fixture.home / "responder.json").write_text(json.dumps({"model": uuid.uuid4().hex}))
        self.ledger = fixture.home / "launches"
        self.grant = ("--authorize-launch", "--claude", responder, "--workdir", fixture.cwd, "--home", fixture.home)
        self.journal = self.store / f"{self.run_id:016x}" / "journal"

    def command(self, verb, *tail, exit_code=0):
        return self.fixture.cli("workflow", verb, "--store", self.store, "--run-id", self.run_id,
                                *tail, exit_code=exit_code)

    def view(self, verb, *tail, exit_code=0):
        result = self.command(verb, *tail, exit_code=exit_code)
        self.fixture.require(result.stderr == b"", "unexpected workflow diagnostics")
        view = self.fixture.document(result.stdout)
        self.fixture.require(view.get("id") == str(self.run_id), "workflow view identifies the run")
        self.fixture.require(re.fullmatch(r"[1-9][0-9]*", view.get("revision", "")), "durable revision missing")
        return view

    def launches(self):
        if not self.ledger.exists():
            return []
        lines = self.fixture.read(self.ledger, 4096).splitlines()
        launches = [self.fixture.document(line) for line in lines]
        for entry in launches:
            pid = entry["pid"]
            self.fixture.require(type(pid) is int and pid > 1, "responder process identity invalid")
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            self.fixture.contain(False, "synthetic responder survived its checked parent")
        self.fixture.capture(event="responder.reaped", processes=[entry["pid"] for entry in launches])
        return [entry["effect"] for entry in launches]

    def park(self):
        view = self.view("run", *self.grant, self.plan)
        question = view.get("pending_question") or {}
        self.fixture.require(
            view.get("terminal") is None
            and re.fullmatch(r"[0-9a-f]{224}", question.get("id", ""))
            and re.fullmatch(r"[1-9][0-9]*", question.get("revision", ""))
            and question.get("prompt") == PROMPT and question.get("response") == "boolean"
            and self.launches() == ["left"], "run did not park after one left launch with the expected question")
        journal = self.fixture.read(self.journal)
        self.fixture.require(journal, "parked journal is empty")
        return view, journal

    def same_park(self, verb, view, journal):
        reopened = self.view(verb)
        self.fixture.require(reopened.get("pending_question") == view["pending_question"]
                             and reopened.get("terminal") is None
                             and reopened["revision"] == view["revision"], "parked view changed after reopen")
        self.unchanged(journal, ["left"])

    def answer_args(self, view, offset=0):
        question = view["pending_question"]
        return ("--question-id", question["id"], "--if-revision", int(question["revision"]) + offset,
                "--answer", "true", *self.grant)

    def stale(self, args, journal, launches):
        result = self.command("continue", *args, exit_code=1)
        self.fixture.require(result.stdout == b"" and result.stderr == b"noko: workflow continue: stale_question\n",
                             "expected stale_question refusal on stderr")
        self.unchanged(journal, launches)

    def unchanged(self, journal, launches):
        self.fixture.require(self.fixture.read(self.journal) == journal and self.launches() == launches,
                             "read or refusal changed the journal or launch ledger")

    def terminal(self, view, cause, after):
        self.fixture.require((view.get("terminal") or {}).get("cause") == cause
                             and "pending_question" not in view and int(view["revision"]) > int(after),
                             f"expected {cause} with no question at a later durable revision")


def resume_and_continue(fixture):
    run = Wait(fixture)
    parked, journal = run.park()
    run.same_park("status", parked, journal)
    run.same_park("resume", parked, journal)
    wrong = list(run.answer_args(parked))
    wrong[1] = ("0" if wrong[1][0] != "0" else "1") + wrong[1][1:]
    run.stale(wrong, journal, ["left"])
    run.stale(run.answer_args(parked, offset=1), journal, ["left"])
    answer = run.answer_args(parked)
    finished = run.view("continue", *answer)
    run.terminal(finished, "succeeded", parked["revision"])
    output = b'["left-out","true-out"]'
    fixture.require(finished["terminal"].get("sink") == {
        "size": str(len(output)), "hash": hashlib.sha256(output).hexdigest(),
    }, "resume sink reference differs")
    result = fixture.cli("session", "result", run.run_id, "--store", run.store)
    fixture.require(result.stdout == output and result.stderr == b"", "resume sink bytes differ")
    committed = fixture.read(run.journal)
    fixture.require(committed != journal, "answer did not change the durable journal")
    reopened = run.view("status")
    run.terminal(reopened, "succeeded", parked["revision"])
    fixture.require(reopened["revision"] == finished["revision"], "succeeded revision changed on reopen")
    fixture.control(lambda launches: fixture.require(launches == ["left", "true"], "resume.effects"),
                    run.launches(), ["left", "left"], "resume.effects")
    run.unchanged(committed, ["left", "true"])
    run.stale(answer, committed, ["left", "true"])
    fixture.capture(event="resume.durable", id=run.run_id, question=parked["pending_question"],
                    parked=parked["revision"], finished=finished["revision"], effects=run.launches(),
                    before_sha256=hashlib.sha256(journal).hexdigest(), after_sha256=hashlib.sha256(committed).hexdigest())


def cancel_and_reopen(fixture):
    run = Wait(fixture)
    parked, journal = run.park()
    cancelled = run.view("cancel")
    run.terminal(cancelled, "cancelled", parked["revision"])
    committed = fixture.read(run.journal)
    fixture.require(committed != journal, "cancel did not change the durable journal")
    for verb, code in (("status", 0), ("resume", 130)):
        reopened = run.view(verb, exit_code=code)
        run.terminal(reopened, "cancelled", parked["revision"])
        fixture.require(reopened["revision"] == cancelled["revision"], "cancelled revision changed on reopen")
        run.unchanged(committed, ["left"])
    run.stale(run.answer_args(parked), committed, ["left"])
    fixture.capture(event="cancel.durable", id=run.run_id, question=parked["pending_question"],
                    parked=parked["revision"], cancelled=cancelled["revision"], effects=run.launches(),
                    before_sha256=hashlib.sha256(journal).hexdigest(), after_sha256=hashlib.sha256(committed).hexdigest())


if __name__ == "__main__":
    try:
        sys.exit(respond())
    except (KeyError, ValueError, TypeError, OSError, IndexError):
        sys.exit(93)
