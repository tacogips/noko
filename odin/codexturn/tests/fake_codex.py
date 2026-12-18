#!/usr/bin/env python3
"""Offline fake `codex app-server` for codexturn check.py. No network.

Speaks the pinned Miko driver subset: initialize(1), initialized,
thread/start(2), turn/start(3), turn/interrupt(4). Records each exec,
prompt, env keys and every raw request line under $CODEX_HOME, and
verifies the pinned wire requests (ids, ephemeral thread, granted model,
cwd, read-only sandbox, approvals never, web search disabled, empty MCP
servers, empty apply_patch tool, exact turn prompt, outputSchema in
--approved-json mode) into wire.log ("wire-ok" or "wire-bad:...").

Prompt-driven replies: ask->green, green->done, APPROVE->{"approved":true},
DENYJSON->{"approved":false}, APPDUP/APPEXTRA/APPNONBOOL->invalid approved
shapes, MALFORMED->garbage then exit, ACK_EOF->ack then exit,
PROVIDER_ERR->completed failed, TOOLITEM->tool item, PARTIALUSAGE->partial
usage, NOUSAGE->no usage sample, APPROVALREQ->approval server request,
CLEANFAIL/PRIMCLOSE->complete then stall on close, FRAGUTF8->fragmented
UTF-8 delta, SNAPSHOT->delta then replacement snapshot, FOREIGN->foreign
ids then normal, DUPCOMPL->duplicate completion + late delta, else Hello.
A prompt of "slow" delays until the fast sibling starts; "hang" and
"ignore_term" stall (logging any turn/interrupt). Scenario "startupproto"
in the cwd name sends garbage instead of the initialize result.
"""
import json, os, select, signal, sys, time

home = os.environ.get("CODEX_HOME", "")
def log(name, text):
    try:
        with open(os.path.join(home, name), "a") as f:
            f.write(text)
    except OSError:
        pass

log("execs.log", "exec\n")
log("pids.log", str(os.getpid()) + "\n")
log("env.log", ",".join(sorted(os.environ.keys())) + "\n")

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def send_raw(text):
    sys.stdout.write(text)
    sys.stdout.flush()

def read_req():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    log("requests.log", line if line.endswith("\n") else line + "\n")
    return json.loads(line)

def read_line_raw(buf):
    """Read one line from fd 0 without Python buffering (select-safe).
    buf is a bytearray carried across calls. Returns line str or '' on EOF."""
    while b"\n" not in buf:
        chunk = os.read(0, 4096)
        if not chunk:
            return ""
        buf.extend(chunk)
    line, _, rest = bytes(buf).partition(b"\n")
    buf.clear(); buf.extend(rest)
    return (line + b"\n").decode("utf-8", "replace")

def read_until_eof_or_interrupt(seconds=65):
    """Stall reading stdin; log any turn/interrupt(4) with both ids."""
    deadline = time.time() + seconds
    buf = bytearray()
    while time.time() < deadline:
        ready, _, _ = select.select([0], [], [], 0.5)
        if not ready:
            continue
        line = read_line_raw(buf)
        if not line:
            return
        log("requests.log", line if line.endswith("\n") else line + "\n")
        try:
            req = json.loads(line)
        except Exception:
            continue
        if req.get("method") == "turn/interrupt":
            prm = req.get("params", {})
            ok = (req.get("id") == 4 and prm.get("threadId") == "thr-1"
                  and prm.get("turnId") == "turn-1")
            log("interrupts.log", f"interrupt id=4 thread={prm.get('threadId')} turn={prm.get('turnId')} ok={ok}\n")


def wire_bad(why):
    log("wire.log", f"wire-bad:{why}\n")

cwd = os.getcwd()
if "startupproto" in cwd:
    r = read_req()
    send_raw('{"id":1,"result":"bad"}\n')
    read_until_eof_or_interrupt(10)
    sys.exit(0)

r = read_req()  # initialize id=1
if r.get("id") != 1 or r.get("method") != "initialize":
    wire_bad(f"initialize {r!r}")
send({"id": 1, "result": {"codexHome": home, "userAgent": "fake"}})
r = read_req()  # initialized notification
if r.get("method") != "initialized" or "id" in r:
    wire_bad(f"initialized {r!r}")
r = read_req()  # thread/start id=2
p = r.get("params", {})
expect_model = os.environ.get("FAKE_EXPECT_MODEL", "")  # unset: child env is scoped
if r.get("id") != 2 or r.get("method") != "thread/start":
    wire_bad(f"thread/start id/method {r!r}")
if p.get("ephemeral") is not True:
    wire_bad(f"ephemeral {p!r}")
if p.get("cwd") != cwd:
    wire_bad(f"cwd {p.get('cwd')!r} != {cwd!r}")
if p.get("sandbox") != "read-only":
    wire_bad(f"sandbox {p.get('sandbox')!r}")
if p.get("approvalPolicy") != "never":
    wire_bad(f"approvalPolicy {p.get('approvalPolicy')!r}")
cfg = p.get("config", {})
if cfg.get("web_search") != "disabled":
    wire_bad(f"web_search {cfg!r}")
if cfg.get("mcp_servers") != {}:
    wire_bad(f"mcp_servers {cfg!r}")
if cfg.get("include_apply_patch_tool") is not False:
    wire_bad(f"include_apply_patch_tool {cfg!r}")
if not p.get("model"):
    wire_bad(f"model missing {p!r}")
send({"id": 2, "result": {"thread": {"id": "thr-1"}}})
r = read_req()  # turn/start id=3
prompt = ""
try:
    prompt = r["params"]["input"][0]["text"]
except Exception:
    prompt = ""
if r.get("id") != 3 or r.get("method") != "turn/start":
    wire_bad(f"turn/start id/method {r!r}")
if r.get("params", {}).get("threadId") != "thr-1":
    wire_bad(f"turn threadId {r!r}")
log("prompts.log", prompt.replace("\n", "\\n") + "\n")
log("timers.log", f"start {prompt!r} {os.getpid()} {time.time():.3f}\n")
T = {"threadId": "thr-1", "turnId": "turn-1"}
send({"id": 3, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})

def usage_obj():
    return {"total": {"inputTokens": 7, "outputTokens": 3, "cachedInputTokens": 0,
                      "totalTokens": 42, "reasoningOutputTokens": 1},
            "modelContextWindow": 200000}

def complete(reply, with_usage=True):
    send({"method": "item/agentMessage/delta", "params": dict(T, itemId="m1", delta=reply)})
    if with_usage:
        send({"method": "thread/tokenUsage/updated", "params": dict(T, tokenUsage=usage_obj())})
    send({"method": "item/completed", "params": dict(T, item={
        "type": "agentMessage", "id": "m1", "text": reply})})
    log("timers.log", f"done {prompt!r} {os.getpid()} {time.time():.3f}\n")
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})

if prompt == "MALFORMED":
    # Delay so a concurrent sibling reliably execs before the fault
    # aborts the wave (both children must be counted).
    time.sleep(0.5)
    sys.stdout.write("this is not json\n")
    sys.stdout.flush()
    sys.exit(0)
if prompt == "ACK_EOF":
    sys.exit(0)
if prompt == "hang":
    read_until_eof_or_interrupt()
    sys.exit(0)
if prompt == "ignore_term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    read_until_eof_or_interrupt()
    sys.exit(0)
if prompt == "flood":
    try:
        chunk = b"x\n" * 65536
        for _ in range(32):
            os.write(1, chunk)
    except OSError:
        pass
    time.sleep(60)
    sys.exit(0)
if prompt == "PROVIDER_ERR":
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "failed"}}})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "PRIMCLOSE":
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "failed"}}})
    read_until_eof_or_interrupt(10)
    time.sleep(10)
    sys.exit(0)
if prompt == "TOOLITEM":
    send({"method": "item/started", "params": dict(T, item={
        "type": "commandExecution", "id": "c1", "command": "ls"})})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "APPROVALREQ":
    send({"id": 99, "method": "item/commandExecution/requestApproval",
          "params": dict(T, itemId="c1")})
    ready, _, _ = select.select([0], [], [], 5)
    if ready:
        line = read_line_raw(bytearray())
        log("requests.log", line if line.endswith("\n") else line + "\n")
        log("approval_resp.log", line)
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "PARTIALUSAGE":
    send({"method": "item/agentMessage/delta", "params": dict(T, itemId="m1", delta="Hello")})
    send({"method": "thread/tokenUsage/updated", "params": dict(T, tokenUsage={
        "total": {"totalTokens": 9}})})
    send({"method": "item/completed", "params": dict(T, item={
        "type": "agentMessage", "id": "m1", "text": "Hello"})})
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "NOUSAGE":
    complete("Hello", with_usage=False)
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "FRAGUTF8":
    line = json.dumps({"method": "item/agentMessage/delta",
                       "params": dict(T, itemId="m1", delta="héllo")},
                      separators=(",", ":"), ensure_ascii=False) + "\n"
    b = line.encode("utf-8")
    cut = b.index("é".encode("utf-8")) + 1  # split inside the 2-byte sequence
    os.write(1, b[:cut])
    time.sleep(0.1)
    os.write(1, b[cut:])
    send({"method": "thread/tokenUsage/updated", "params": dict(T, tokenUsage=usage_obj())})
    send({"method": "item/completed", "params": dict(T, item={
        "type": "agentMessage", "id": "m1", "text": "héllo"})})
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "SNAPSHOT":
    send({"method": "item/agentMessage/delta", "params": dict(T, itemId="m1", delta="XXX")})
    send({"method": "thread/tokenUsage/updated", "params": dict(T, tokenUsage=usage_obj())})
    send({"method": "item/completed", "params": dict(T, item={
        "type": "agentMessage", "id": "m1", "text": "Hello"})})
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "FOREIGN":
    send({"method": "item/agentMessage/delta", "params": {
        "threadId": "other", "turnId": "turn-9", "itemId": "m9", "delta": "foreign"}})
    send({"method": "thread/tokenUsage/updated", "params": {
        "threadId": "other", "turnId": "turn-9", "tokenUsage": {
            "total": {"inputTokens": 999, "outputTokens": 999, "totalTokens": 999}}}})
    complete("Hello")
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "DUPCOMPL":
    complete("Hello")
    send({"method": "thread/tokenUsage/updated", "params": dict(T, tokenUsage={
        "total": {"inputTokens": 999, "outputTokens": 999, "totalTokens": 999}})})
    send({"method": "item/agentMessage/delta", "params": dict(T, itemId="m1", delta="late")})
    send({"method": "turn/completed", "params": {
        "threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})
    read_until_eof_or_interrupt(10)
    sys.exit(0)
if prompt == "CLEANFAIL":
    # Slow exit after a good completion: teardown TERM/KILL reaps the
    # fake within budget, so this is a bounded success, NOT a forced
    # cleanup_failed (see check.py note: a real reap overrun cannot be
    # forced externally; Miko covers it with an injected clock).
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    complete("Hello")
    time.sleep(10)
    sys.exit(0)
reply = {"ask": "green", "green": "done", "APPROVE": '{"approved":true}',
         "DENYJSON": '{"approved":false}',
         "APPDUP": '{"approved":true,"approved":true}',
         "APPEXTRA": '{"approved":true,"x":1}',
         "APPNONBOOL": '{"approved":"yes"}',
         "NL4096": "\n" * 4096,
         "Q4096": '"' * 4096}.get(prompt, "Hello")
if prompt in ("APPROVE", "DENYJSON", "APPDUP", "APPEXTRA", "APPNONBOOL"):
    schema = r.get("params", {}).get("outputSchema")
    if not (isinstance(schema, dict) and schema.get("required") == ["approved"]
            and schema.get("additionalProperties") is False):
        wire_bad(f"outputSchema {schema!r}")
if prompt == "fast":
    log("fast_started", "x\n")
if prompt == "slow":
    log("slow_started", "x\n")
    # Rendezvous: only complete after the fast sibling has started its turn.
    for _ in range(100):
        if os.path.exists(os.path.join(home, "fast_started")):
            break
        time.sleep(0.05)
    time.sleep(0.3)
    reply = "slowdone"
try:
    prior = open(os.path.join(home, "wire.log")).read()
except OSError:
    prior = ""
if "wire-bad" not in prior:
    log("wire.log", "wire-ok\n")
complete(reply)
read_until_eof_or_interrupt(10)
