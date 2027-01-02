"""Private synthetic peer for the five local protocol routes.

It speaks only the line framed Pi RPC and ACP wire shapes Miko drives, and has no
provider, credential, network or user data. Its scenario is the first word of
`<self>.scenario` and it appends what it observed to `<self>.obs` as JSON lines.
Both files sit beside this file, never in the working directory or scratch root,
because those must stay empty. Exit status 90 to 99 marks a violated expectation.
"""
import hashlib
import json
import os
import signal
import sys
import time

SELF = os.path.abspath(sys.argv[0])
OBS = SELF + ".obs"
SPEC = open(SELF + ".scenario", encoding="utf-8").read().split()
SCENARIO = SPEC[0] if SPEC else "ok"
OPTIONS = set(SPEC[1:])  # e.g. "models" lets opencode and muse advertise models


def note(**record):
    with open(OBS, "a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False, sort_keys=True) + "\n")


def reply_text(prompt):
    data = prompt.encode("utf-8")
    return "R:" + hashlib.sha256(data).hexdigest()[:16] + ":" + str(len(data))


def send(text, delay=0.0):
    data = text.encode("utf-8")
    if SCENARIO == "frag":
        # Fragments inside multibyte characters, with pauses between writes.
        for i in range(0, len(data), 5):
            os.write(1, data[i : i + 5])
            time.sleep(0.002)
        return
    os.write(1, data)
    if delay:
        time.sleep(delay)


def line(obj):
    send(json.dumps(obj, ensure_ascii=False) + "\n")


def read_lines():
    buf = b""
    while True:
        chunk = os.read(0, 65536)
        if not chunk:
            if buf:
                yield buf.decode("utf-8", "replace")
            return
        buf += chunk
        while b"\n" in buf:
            one, buf = buf.split(b"\n", 1)
            yield one.decode("utf-8")


def hold():
    if SCENARIO == "stubborn":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    note(kind="hold", pid=os.getpid())
    time.sleep(60)
    os._exit(99)


def start_record(argv, expected_env):
    # The interpreter itself may add these two on macOS; nothing else is tolerated.
    env = sorted(k for k in os.environ if k not in ("LC_CTYPE", "__CF_USER_TEXT_ENCODING"))
    note(kind="start", argv=argv, cwd=os.getcwd(), env=env, pid=os.getpid(),
         home=os.environ.get("HOME", ""), tmp=os.environ.get("TMP", ""), tmpdir=os.environ.get("TMPDIR", ""))
    if env != sorted(expected_env):
        os._exit(96)
    for key in ("HOME", "TMP", "TMPDIR"):
        if not os.path.isabs(os.environ.get(key, "")):
            os._exit(96)
    if os.listdir(os.getcwd()):
        os._exit(98)  # the working directory must have been handed over empty


# --- Pi RPC ------------------------------------------------------------------

PI_FIXED = ["--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates",
            "--no-themes", "--no-context-files", "--no-mcp", "--no-approve", "--no-tools"]
PI_FIXED_TOOLS = PI_FIXED[:-1] + ["--tools", "bash,edit,find,grep,ls,read,write"]


def respond(ident, command, data, success=True):
    line({"type": "response", "id": ident, "command": command, "success": success, "data": data})


def delta(text):
    return {"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": text}}


def pi_main(args):
    # `ai run` stays locked; a workflow node defaults to the full tool list.
    # Exactly these two forms are accepted; each check.py asserts which one.
    fixed = PI_FIXED_TOOLS if "--tools" in args else PI_FIXED
    if args[: len(fixed)] != fixed or len(args) != len(fixed) + 4:
        os._exit(97)
    if args[len(fixed) : len(fixed) + 3] != ["--provider", "openrouter", "--model"]:
        os._exit(97)
    model = args[-1]
    start_record(args, ["HOME", "TMP", "TEMP", "TMPDIR"])
    if SCENARIO == "stubborn_start":
        hold()
    for text in read_lines():
        cmd = json.loads(text)
        kind, ident = cmd.get("type"), cmd.get("id")
        if kind == "get_state":
            note(kind="cmd", name="get_state")
            respond(ident, "get_state", {}, SCENARIO != "state_fail")
        elif kind == "set_model":
            note(kind="cmd", name="set_model", model=cmd.get("modelId"), provider=cmd.get("provider"), launch_model=model)
            if SCENARIO == "model_reject":
                respond(ident, "set_model", {}, False)
                continue
            shown = "other/model" if SCENARIO == "model_conflict" else cmd.get("modelId")
            respond(ident, "set_model", {"provider": "openrouter", "modelId": shown})
        elif kind == "prompt":
            prompt = cmd.get("message", "")
            note(kind="cmd", name="prompt", sha=hashlib.sha256(prompt.encode()).hexdigest(), size=len(prompt.encode()))
            pi_prompt(ident, prompt)
        elif kind == "abort":
            note(kind="cmd", name="abort")
            time.sleep(0.05)
        elif kind == "extension_ui_response":
            note(kind="cmd", name="dialog_response", cancelled=cmd.get("cancelled"))
    note(kind="eof")
    if SCENARIO == "late":
        line({"type": "agent_start"})
    if SCENARIO == "exit_nonzero":
        os._exit(3)


def pi_prompt(ident, prompt):
    sc = SCENARIO
    if sc == "prompt_failed":
        return respond(ident, "prompt", {}, False)
    if sc == "handled":
        return respond(ident, "prompt", {"disposition": "handled"})
    if sc == "malformed":
        return send("{bad\n")
    respond(ident, "prompt", {"disposition": "started"})
    if sc in ("hold", "stubborn"):
        line(delta("partial"))
        return hold()
    if sc == "eof":
        line(delta("partial"))
        os._exit(0)
    if sc == "denied":
        line({"type": "extension_ui_request", "id": "dialog-1", "method": "confirm"})
        time.sleep(0.3)
        return
    if sc == "tool":
        return line({"type": "tool_execution_start"})
    if sc == "empty":
        return line({"type": "agent_settled"})
    text = reply_text(prompt)
    half = len(text) // 2
    line(delta(text[:half]))
    if sc == "usage":
        line(delta(text[half:]))
        line({"type": "message_end", "message": {"role": "assistant", "stopReason": "stop",
                                                  "usage": {"input": 7, "output": 3, "totalTokens": 42}}})
    elif sc == "usage_bad":
        line(delta(text[half:]))
        line({"type": "message_end", "message": {"role": "assistant", "usage": {"input": -1}}})
    else:
        line(delta(text[half:]))
    line({"type": "agent_settled"})


# --- ACP ----------------------------------------------------------------------

def chunk(text):
    return {"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": "s1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}}


def usage_update():
    return {"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": "s1", "update": {"sessionUpdate": "usage_update", "used": 42, "size": 100,
                                       "inputTokens": 7, "outputTokens": 3}}}


PROMPT_ID = 0


def finish(version, stop):
    if version == 2:
        line({"jsonrpc": "2.0", "id": PROMPT_ID, "result": {}})
        line({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "s1", "update": {"sessionUpdate": "state_update", "state": "idle", "stopReason": stop}}})
    else:
        line({"jsonrpc": "2.0", "id": PROMPT_ID, "result": {"stopReason": stop}})


def acp_main(args, profile_env):
    global PROMPT_ID
    if args[:1] != ["acp"]:
        os._exit(97)
    if args == ["acp", "--model", args[-1]] and len(args) == 3:
        model_arg = args[-1]
    elif args == ["acp"]:
        model_arg = None
    else:
        os._exit(97)
    start_record(args, profile_env)
    if SCENARIO == "stubborn_start":
        hold()
    lines = read_lines()
    init = json.loads(next(lines))
    note(kind="cmd", name="initialize", version=init["params"]["protocolVersion"])
    if init.get("method") != "initialize":
        os._exit(95)
    version = 1 if SCENARIO == "v1" else init["params"]["protocolVersion"]
    line({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": version, "agentCapabilities": {}}})
    new = json.loads(next(lines))
    if new.get("method") != "session/new":
        os._exit(95)
    note(kind="cmd", name="session/new", cwd=new["params"]["cwd"], mcp=new["params"]["mcpServers"])
    result = {"sessionId": "s1"}
    advertise = SCENARIO != "no_models" and "models" in OPTIONS
    if advertise:
        result["models"] = {"currentModelId": "other-model",
                            "availableModels": [{"modelId": "other-model"}, {"modelId": "*"}]}
    line({"jsonrpc": "2.0", "id": new["id"], "result": result})
    request = json.loads(next(lines, "null") or "null")
    if request is None:
        note(kind="eof")
        return
    if request.get("method") == "session/set_model":
        note(kind="cmd", name="session/set_model", model=request["params"]["modelId"], session=request["params"]["sessionId"])
        if SCENARIO == "model_reject":
            line({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32000, "message": "secret refused"}})
            return
        line({"jsonrpc": "2.0", "id": request["id"], "result": {}})
        request = json.loads(next(lines, "null") or "null")
    if request is None:
        note(kind="eof")
        return
    if request.get("method") != "session/prompt":
        os._exit(95)
    PROMPT_ID = request["id"]
    blocks = request["params"]["prompt"]
    prompt = blocks[0]["text"]
    note(kind="cmd", name="session/prompt", blocks=len(blocks), sha=hashlib.sha256(prompt.encode()).hexdigest(),
         size=len(prompt.encode()), model_arg=model_arg)
    acp_prompt(version, prompt, lines)
    note(kind="eof")
    if SCENARIO == "exit_nonzero":
        os._exit(3)


def acp_prompt(version, prompt, lines):
    sc = SCENARIO
    if sc == "malformed":
        return send("{bad\n")
    text = reply_text(prompt)
    half = len(text) // 2
    if sc in ("hold", "stubborn"):
        line(chunk("partial"))
        return hold()
    if sc == "eof":
        line(chunk("partial"))
        os._exit(0)
    if sc == "denied":
        line({"jsonrpc": "2.0", "id": 40, "method": "session/request_permission",
              "params": {"sessionId": "s1", "options": []}})
        for text_line in lines:
            note(kind="cmd", name="permission_reply", text=text_line[:200])
            break
        return
    if sc == "empty":
        return finish(version, "end_turn")
    if sc == "usage":
        line(usage_update())
    line(chunk(text[:half]))
    line(chunk(text[half:]))
    if sc == "usage_bad":
        line({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
            "sessionUpdate": "usage_update", "used": -1, "size": 100}}})
    stop = "max_tokens" if sc == "truncated" else "end_turn"
    finish(version, stop)
    if sc == "late":
        line(chunk("late"))


def main():
    args = sys.argv[1:]
    if args[:1] == ["--mode"]:
        return pi_main(args)
    models = os.environ.get("OPENCODE_CONFIG_CONTENT")
    env = ["HOME", "TMP", "TMPDIR"]
    if models is not None:
        env.append("OPENCODE_CONFIG_CONTENT")
        note(kind="opencode_config", config=models)
    return acp_main(args, env)


main()
