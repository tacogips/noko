"""Offline protocol fakes for the three launch profiles.

One file, installed three times under the names `claude`, `codex` and `agy`
(the role is the executable's base name). No network, no credential, no
terminal. Each launch appends one JSON line to RECORD/launches.log with the
role, argv, the complete environment, the working directory, the files that
already exist in HOME at start, and what the protocol delivered: the model
negotiated, the effort and the exact prompt text. Nothing is read from HOME.

Replies are `<role>:<model>:<n>` where n counts launches of the role, so the
next step's projected input proves which provider produced which text.

Gates (rendezvous through RECORD, never through HOME):
  RECORD/hold-ROLE      when present at start the fake writes RECORD/launch-ROLE
                        and waits for RECORD/release-ROLE before it replies
  RECORD/fail-ROLE-N    the Nth launch of ROLE replies with a non-success exit
  RECORD/failrel-ROLE-N the Nth launch of ROLE, once held and released, exits
                        non-success instead of replying

REPLACED at install: __RECORD__ is the absolute RECORD directory.
"""
import json
import os
import sys
import time

RECORD = "__RECORD__"
ROLE = os.path.basename(sys.argv[0])
WAIT_LIMIT = 40.0


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def append_record(entry):
    line = (json.dumps(entry, ensure_ascii=True) + "\n").encode()
    fd = os.open(os.path.join(RECORD, "launches.log"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        # One append holds the whole line. A launch without it reaches no gate
        # and never replies, and no suffix is written later.
        if os.write(fd, line) != len(line):
            raise OSError("short append to the launch record")
    finally:
        os.close(fd)


def launch_number():
    path = os.path.join(RECORD, f"count-{ROLE}")
    n = 0
    if os.path.exists(path):
        n = int(open(path).read() or "0")
    n += 1
    with open(path, "w") as handle:
        handle.write(str(n))
    return n


def gate(n):
    if os.path.exists(os.path.join(RECORD, f"fail-{ROLE}-{n}")):
        sys.exit(7)
    if not os.path.exists(os.path.join(RECORD, f"hold-{ROLE}")):
        return
    with open(os.path.join(RECORD, f"launch-{ROLE}"), "w") as handle:
        handle.write(str(os.getpid()))
    end = time.monotonic() + WAIT_LIMIT
    while time.monotonic() < end:
        if os.path.exists(os.path.join(RECORD, f"release-{ROLE}")):
            if os.path.exists(os.path.join(RECORD, f"failrel-{ROLE}-{n}")):
                sys.exit(7)
            return
        time.sleep(0.02)
    sys.exit(94)


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def base_record(n):
    home = os.environ.get("HOME", "")
    try:
        listing = sorted(os.listdir(home)) if home else None
    except OSError:
        listing = None
    return {
        "role": ROLE, "n": n, "pid": os.getpid(), "argv": sys.argv[1:], "env": dict(os.environ),
        "cwd": os.getcwd(), "home_listing": listing,
    }


def flag_values(argv, flag):
    """Every value given to flag, in any spelling."""
    values = [argv[i + 1] if i + 1 < len(argv) else None for i, a in enumerate(argv) if a == flag]
    return values + [a.split("=", 1)[1] for a in argv if a.startswith(flag + "=")]


def check_expected(argv):
    """Refuse to reply unless argv matches RECORD/expect-claude when present.

    The file maps a flag to its one value, or to null for a flag that must be
    absent.
    """
    path = os.path.join(RECORD, "expect-claude")
    if not os.path.exists(path):
        return
    with open(path) as handle:
        wanted = json.load(handle)
    for flag, value in wanted.items():
        if flag_values(argv, flag) != ([] if value is None else [value]):
            sys.exit(98)


# --- Claude Code: stream-json on stdin/stdout --------------------------------

USAGE = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}


def claude():
    raw = sys.stdin.buffer.read()
    prompt = None
    try:
        record = json.loads(raw.decode("utf-8").splitlines()[0])
        prompt = "".join(block["text"] for block in record["message"]["content"])
    except (ValueError, KeyError, IndexError, TypeError):
        pass
    argv = sys.argv[1:]
    model = argv[argv.index("--model") + 1] if "--model" in argv else None
    effort = argv[argv.index("--effort") + 1] if "--effort" in argv else None
    n = launch_number()
    rec = base_record(n)
    rec.update(model=model, effort=effort, prompt=prompt)
    append_record(rec)
    check_expected(argv)
    gate(n)
    text = f"claude:{model}:{n}"
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": USAGE}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": USAGE, "stop_reason": "end_turn",
          "modelUsage": {str(model): {"contextWindow": 200000}}})


# --- Codex: newline-delimited JSON-RPC app-server -----------------------------

def codex():
    def next_json():
        line = sys.stdin.readline()
        if not line:
            sys.exit(95)
        return json.loads(line)

    n = launch_number()
    rec = base_record(n)
    init = next_json()
    codex_home = os.environ.get("CODEX_HOME", "")
    emit({"id": init["id"], "result": {"codexHome": codex_home, "userAgent": "fixture"}})
    next_json()  # initialized
    thread = next_json()
    tparams = thread.get("params", {})
    emit({"id": thread["id"], "result": {"thread": {"id": "thr-1"},
                                         "sandbox": {"type": tparams.get("sandbox")}}})
    turn = next_json()
    params = turn.get("params", {})
    text_in = "".join(item.get("text", "") for item in params.get("input", []) if item.get("type") == "text")
    model = params.get("model") or tparams.get("model")
    rec.update(model=model, effort=params.get("effort"), prompt=text_in, sandbox=tparams.get("sandbox"),
               approval=tparams.get("approvalPolicy"))
    append_record(rec)
    gate(n)
    text = f"codex:{model}:{n}"
    tid = {"threadId": "thr-1", "turnId": "turn-1"}
    emit({"id": turn["id"], "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
    emit({"method": "turn/started", "params": {"threadId": "thr-1", "turn": {"id": "turn-1"}}})
    emit({"method": "item/agentMessage/delta", "params": {**tid, "itemId": "m1", "delta": text}})
    emit({"method": "thread/tokenUsage/updated", "params": {**tid, "tokenUsage": {
        "total": {"inputTokens": 7, "outputTokens": 3, "cachedInputTokens": 0, "totalTokens": 42,
                  "reasoningOutputTokens": 1}, "modelContextWindow": 200000}}})
    emit({"method": "item/completed", "params": {**tid, "item": {"type": "agentMessage", "id": "m1", "text": text}}})
    emit({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})
    time.sleep(WAIT_LIMIT)


# --- Antigravity: ACP v2 over `agy acp` ---------------------------------------

def agy():
    def next_json():
        line = sys.stdin.readline()
        if not line:
            sys.exit(95)
        return json.loads(line)

    n = launch_number()
    rec = base_record(n)
    init = next_json()
    version = 2 if init.get("params", {}).get("protocolVersion") == 2 else 1
    emit({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": version, "agentCapabilities": {}}})
    new = next_json()
    # The one model this fake offers besides another; RECORD/offer-agy names it.
    offer = os.path.join(RECORD, "offer-agy")
    wanted = "fake-agy-model"
    if os.path.exists(offer):
        with open(offer) as source:
            wanted = source.read()
    emit({"jsonrpc": "2.0", "id": new["id"], "result": {"sessionId": "s1", "models": {
        "currentModelId": "other-model", "availableModels": [{"modelId": "other-model"}, {"modelId": wanted}]}}})
    select = next_json()
    model = select.get("params", {}).get("modelId")
    emit({"jsonrpc": "2.0", "id": select["id"], "result": {}})
    prompt = next_json()
    blocks = prompt.get("params", {}).get("prompt", [])
    text_in = "".join(b.get("text", "") for b in blocks if isinstance(b, dict))
    rec.update(model=model, effort=None, prompt=text_in, raw_prompt=json.dumps(prompt), methods=["initialize", "session/new", select.get("method"),
                                                                    prompt.get("method")])
    append_record(rec)
    gate(n)
    text = f"agy:{model}:{n}"
    update = {"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}}
    emit(update)
    if version == 2:
        emit({"jsonrpc": "2.0", "id": prompt["id"], "result": {}})
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
            "sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"}}})
    else:
        emit({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}})
    time.sleep(1.0)


if __name__ == "__main__":
    {"claude": claude, "codex": codex, "agy": agy}.get(ROLE, lambda: sys.exit(97))()
