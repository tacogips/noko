"""Offline app-server peer. Record protocol milestones without prompt text."""

import json
import os
import sys
import time
from pathlib import Path


def receive(method):
    message = json.loads(sys.stdin.readline())
    if message.get("method") != method:
        raise RuntimeError("unexpected method")
    return message


def send(message):
    print(json.dumps(message, separators=(",", ":")), flush=True)


def result(request, value):
    send({"id": request["id"], "result": value})


def main():
    case = json.loads(Path("test.conf").read_text())
    assert sys.argv[1:] == ["app-server"]
    assert Path(os.environ["HOME"]).parent == Path.cwd() / "private"
    assert os.environ["HOME"] == os.environ["CODEX_HOME"]
    peer = Path("peers") / str(os.getpid())
    peer.mkdir()

    def mark(name):
        (peer / name).touch(exist_ok=False)

    # The negotiation and turn identity originate in this peer. Each
    # process gets distinct IDs and checks the complete steer envelope.
    thread_id, turn_id = f"thread-{peer.name}", f"turn-{peer.name}"
    scope = {"threadId": thread_id, "turnId": turn_id}
    init = receive("initialize")
    result(init, {"codexHome": os.environ["CODEX_HOME"]})
    receive("initialized")
    thread = receive("thread/start")
    assert thread["params"]["model"] == case["model"]
    assert thread["params"]["ephemeral"]
    assert thread["params"]["sandbox"] == "read-only"
    assert thread["params"]["approvalPolicy"] == "never"
    result(thread, {"thread": {"id": thread_id}, "sandbox": "read-only",
                    "approvalPolicy": "never"})
    turn = receive("turn/start")
    assert turn["params"]["threadId"] == thread_id
    text = turn["params"]["input"][0]["text"]
    item = text.strip().split()[0]
    mark(f"item-{item}" if item.isdecimal() else "ordinary")
    result(turn, {"turn": {"id": turn_id, "status": "inProgress"}})
    mark("started")

    def done(status):
        send({"method": "turn/completed", "params": {
            "threadId": thread_id, "turn": {"id": turn_id, "status": status}}})
        mark("terminal")

    def delta(value):
        send({"method": "item/agentMessage/delta", "params": {
            **scope, "itemId": "answer", "delta": value}})

    if case["mode"] == "handover" and Path("stopped").exists():
        assert text.startswith("begin")
        assert "Noko handover v1" in text and "Workspace summary unavailable." in text
        assert case["prompt"] not in text and str(Path.cwd()) not in text
        mark("handover")
        delta("finished")
        done("completed")
    elif case["mode"] in ("nudge", "handover"):
        steer = receive("turn/steer")
        assert steer["id"] == 5
        assert steer["params"] == {
            "threadId": thread_id, "expectedTurnId": turn_id,
            "input": [{"type": "text", "text": case["prompt"]}],
        }
        mark("steered")
        result(steer, {"turnId": turn_id})
        if case["mode"] == "handover":
            interrupt = receive("turn/interrupt")
            assert interrupt["id"] == 4 and interrupt["params"] == scope
            result(interrupt, {})
            Path("stopped").touch(exist_ok=False)
            done("interrupted")
        else:
            delta("finished")
            done("completed")
    elif case["mode"] == "cancel" or (
        (case["mode"] == "rerun" or case["mode"] == "replace-item" and item == "8")
        and not Path("stopped").exists()
    ):
        interrupt = receive("turn/interrupt")
        assert interrupt["id"] == 4 and interrupt["params"] == scope
        mark("interrupted")
        result(interrupt, {})
        if case["mode"] in ("rerun", "replace-item"):
            Path("stopped").touch(exist_ok=False)
        done("interrupted")
    else:
        if item == "0" and case["wait_for_item"]:
            # The first child cannot finish until its sibling slot refills
            # and reaches a later index. A serial runner deadlocks here.
            until = time.monotonic() + 6
            while not any(Path("peers").glob(f"*/item-{case['wait_for_item']}")):
                if time.monotonic() >= until:
                    raise RuntimeError("window did not refill beside a live sibling")
                time.sleep(0.01)
        delta(item if item.isdecimal() else "finished")
        done("completed")
    sys.stdin.read()


if __name__ == "__main__":
    main()
