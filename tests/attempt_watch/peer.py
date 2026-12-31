"""Offline app-server peer. Record protocol milestones without prompt text."""

import hashlib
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
    mode = case["mode"]
    stopped = Path("stopped")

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
    if mode == "missing-start":
        send({"id": turn["id"], "error": {"code": -32000, "message": "fixture rejection"}})
        sys.stdin.read()
        return
    text = turn["params"]["input"][0]["text"]
    item = text.strip().split()[0]
    digest = hashlib.sha256(text.encode()).hexdigest()
    (peer / "input-sha256").write_text(digest)
    mark(f"item-{item}" if item.isdecimal() else "ordinary")
    replacing = mode in ("handover", "rerun", "failed-successor") or (mode == "replace-item" and item == "8")
    successor = replacing and stopped.exists()
    if successor:
        old_pid, old_home, old_digest = stopped.read_text().split()
        assert str(os.getpid()) != old_pid
        assert Path(os.environ["HOME"]).name != old_home
        assert not (Path.cwd() / "private" / old_home).exists()
        try:
            os.kill(int(old_pid), 0)
        except ProcessLookupError:
            pass
        else:
            raise RuntimeError("successor started before the old peer was reaped")
        if mode != "handover":
            assert digest == old_digest
        mark("fresh-successor")
    result(turn, {"turn": {"id": turn_id, "status": "inProgress"}})
    mark("started")

    def done(status, terminal_thread=thread_id, terminal_turn=turn_id):
        send({"method": "turn/completed", "params": {
            "threadId": terminal_thread, "turn": {"id": terminal_turn, "status": status}}})
        mark("terminal")

    def delta(value):
        send({"method": "item/agentMessage/delta", "params": {
            **scope, "itemId": "answer", "delta": value}})

    def interrupt_turn():
        interrupt = receive("turn/interrupt")
        assert interrupt["id"] == 4 and interrupt["params"] == scope
        mark("interrupted")
        if mode == "error-ack-only":
            send({"id": interrupt["id"], "error": {"code": -32000, "message": "fixture error"}})
            return
        if mode == "handover":
            stopped.write_text(f"{peer.name} {Path(os.environ['HOME']).name} {digest}")
            frames = (
                {"method": "turn/completed", "params": {"threadId": thread_id,
                 "turn": {"id": turn_id, "status": "interrupted"}}},
                {"id": interrupt["id"], "result": {}},
            )
            print("\n".join(json.dumps(frame, separators=(",", ":")) for frame in frames), flush=True)
            mark("terminal")
            return
        result(interrupt, {})
        if mode == "ack-only":
            return
        if mode == "foreign-terminal":
            done("interrupted", terminal_turn=turn_id + "-foreign")
            return
        if mode == "tool-drain":
            send({"method": "item/commandExecution/outputDelta", "params": {
                **scope, "itemId": "tool", "delta": "fixture output"}})
        if mode in ("tool-started-drain", "tool-completed-drain"):
            method = "item/started" if mode == "tool-started-drain" else "item/completed"
            send({"method": method, "params": {
                **scope, "item": {"id": "tool", "type": "commandExecution", "status": "completed"}}})
        if mode == "home-removal-fault":
            deep = Path(os.environ["HOME"]).joinpath(*(["depth"] * 18))
            deep.mkdir(parents=True)
        if mode == "home-swapped":
            home = Path(os.environ["HOME"])
            home.rename(home.with_name(home.name + "-moved"))
            home.touch()
        if mode == "completed-under-cancel":
            delta("late result")
            done("completed")
            return
        if replacing:
            stopped.write_text(f"{peer.name} {Path(os.environ['HOME']).name} {digest}")
        done("interrupted")

    if mode == "handover" and successor:
        assert text.startswith("begin")
        assert "Noko handover v1" in text and "Workspace summary unavailable." in text
        assert case["prompt"] not in text and str(Path.cwd()) not in text
        mark("handover")
        delta("finished")
        done("completed")
    elif mode == "failed-successor" and successor:
        done("failed")
    elif mode in ("nudge", "handover", "wrong-steer", "wrong-steer-answered"):
        steer = receive("turn/steer")
        assert steer["id"] == 5
        assert steer["params"] == {
            "threadId": thread_id, "expectedTurnId": turn_id,
            "input": [{"type": "text", "text": case["prompt"]}],
        }
        mark("steered")
        if mode == "wrong-steer-answered":
            delta("x" * 256)
            deadline = time.monotonic() + 6
            while not Path("release-steer").exists():
                if time.monotonic() >= deadline:
                    raise RuntimeError("output did not reach selected progress")
                time.sleep(0.01)
        wrong = mode in ("wrong-steer", "wrong-steer-answered")
        result(steer, {"turnId": turn_id + "-foreign" if wrong else turn_id})
        if mode == "handover":
            interrupt_turn()
        elif wrong:
            # An uncertain steering reply can abort the pump immediately.
            # Offer a matching terminal as well. It cannot authenticate the write.
            done("interrupted")
        else:
            delta("finished")
            done("completed")
    elif (replacing and not successor) or (mode == "cancel-refill" and item in ("0", "2")) or mode in (
        "cancel", "ack-only", "error-ack-only", "foreign-terminal", "tool-drain", "tool-started-drain",
        "tool-completed-drain", "home-removal-fault", "home-swapped", "completed-under-cancel",
    ):
        if mode == "rerun":
            delta("superseded answer " * 16)
            send({"method": "thread/tokenUsage/updated", "params": {
                **scope, "tokenUsage": {"total": {"inputTokens": 42}}}})
        interrupt_turn()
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
