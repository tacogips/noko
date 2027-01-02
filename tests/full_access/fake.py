"""Offline recording peer for check.py. The executable's name selects a dialect.

It appends its argument vector and every stdin line to `<self>.obs` and reads its
scenario from `<self>.scenario`, both beside the executable, because protocol
routes hand it an empty working directory. It has no provider, credential or
network. Exit statuses above 89 mark a violated expectation.
"""
import json
import os
import sys
import time

SELF = os.path.abspath(sys.argv[0])
ARGS = sys.argv[1:]


def note(**record):
    with open(SELF + ".obs", "a", encoding="utf-8") as f:
        f.write(json.dumps(record) + "\n")


def send(obj):
    os.write(1, (json.dumps(obj, separators=(",", ":")) + "\n").encode())


def lines():
    for raw in sys.stdin:
        note(stdin=raw.rstrip("\n"))
        yield raw


def claude(read, scenario):
    next(read)
    mode = ARGS[ARGS.index("--permission-mode") + 1]
    send({"type": "system", "subtype": "init", "session_id": "sess-1", "model": "claude-test-1",
          "permissionMode": mode})
    if scenario == "stall":
        send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "A", "name": "Bash"}]}})
        time.sleep(40)
        return
    send({"type": "result", "subtype": "success", "is_error": False, "session_id": "sess-1", "result": "ok",
          "total_cost_usd": 0.5, "stop_reason": "end_turn",
          "usage": {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5,
                    "output_tokens": 2},
          "modelUsage": {"claude-test-1": {"contextWindow": 200000}}})


def codex(read):
    next(read)
    send({"id": 1, "result": {}})
    next(read)
    thread = json.loads(next(read))["params"]
    echo = {"read-only": "readOnly", "workspace-write": "workspaceWrite",
            "danger-full-access": "dangerFullAccess"}[thread["sandbox"]]
    send({"id": 2, "result": {"thread": {"id": "thr-1"}, "model": thread.get("model", ""),
                              "sandbox": {"type": echo}}})
    next(read)
    send({"id": 3, "result": {"turn": {"id": "turn-1"}}})
    scope = {"threadId": "thr-1", "turnId": "turn-1"}
    send({"method": "item/agentMessage/delta", "params": {**scope, "itemId": "m", "delta": "ok"}})
    send({"method": "turn/completed", "params": {"threadId": "thr-1",
                                                  "turn": {"id": "turn-1", "status": "completed"}}})
    for _ in read:
        pass


def pi(read):
    for raw in read:
        command = json.loads(raw)
        kind, ident = command.get("type"), command.get("id")

        def respond(data):
            send({"type": "response", "id": ident, "command": kind, "success": True, "data": data})

        if kind == "get_state":
            respond({})
        elif kind == "set_model":
            respond({"provider": "openrouter", "modelId": command.get("modelId")})
        elif kind == "prompt":
            respond({"disposition": "started"})
            send({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": "ok"}})
            send({"type": "agent_settled"})


def acp(read):
    ask = json.loads(next(read))
    version = ask["params"]["protocolVersion"]
    send({"jsonrpc": "2.0", "id": ask["id"],
          "result": {"protocolVersion": version, "agentCapabilities": {}}})
    ask = json.loads(next(read))
    send({"jsonrpc": "2.0", "id": ask["id"], "result": {"sessionId": "s1", "models": {
        "currentModelId": "other", "availableModels": [{"modelId": "other"}, {"modelId": "*"}]}}})
    ask = json.loads(next(read))
    if ask["method"] == "session/set_model":
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {}})
        ask = json.loads(next(read))
    send({"jsonrpc": "2.0", "id": 40, "method": "session/request_permission", "params": {
        "sessionId": "s1", "options": [{"optionId": "always", "kind": "allow_always"},
                                        {"optionId": "once", "kind": "allow_once"}]}})
    next(read)
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}}}})
    if version == 2:
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
            "sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"}}})
    else:
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {"stopReason": "end_turn"}})
    for _ in read:
        pass


def main():
    note(argv=ARGS)
    with open(SELF + ".scenario", encoding="utf-8") as f:
        scenario = f.read().strip()
    read = lines()
    name = os.path.basename(SELF)
    if name == "claude":
        claude(read, scenario)
    elif name == "codex":
        codex(read)
    elif name == "pi":
        pi(read)
    elif name == "acp":
        acp(read)
    else:
        sys.exit(96)


main()
