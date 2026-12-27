"""Acceptance of `noko hook` over real executables.

Usage: check.py NOKO [NOKO...]. RAVEN_RUN_DIR names private scratch. Every root,
home and input is synthetic and below it. Children get a fresh environment.
Standard library only.
"""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

SENTINEL = "SENTINELq7"
CAP_INPUT = 1024 * 1024
CAP_JOURNAL = 16 * 1024 * 1024
VENDORS = ["claude", "codex", "cursor"]
EVENTS = """SessionStart PreToolUse PostToolUse BeforeTool AfterTool UserPromptSubmit
BeforeAgent AfterAgent BeforeModel BeforeToolSelection AfterModel Notification
Stop PostToolUseFailure PermissionRequest PermissionDenied SubagentStart
SubagentStop InstructionsLoaded TaskCreated TaskCompleted ConfigChange
CwdChanged FileChanged StopFailure Elicitation ElicitationResult WorktreeCreate
WorktreeRemove PreCompress PreCompact PostCompact SessionEnd TeammateIdle""".split()
CONTEXT = {
    "NOKO_WORKFLOW_ID": SENTINEL + "-w",
    "NOKO_WORKFLOW_EXECUTION_ID": SENTINEL + "-e",
    "NOKO_NODE_ID": SENTINEL + "-n",
    "NOKO_NODE_EXEC_ID": SENTINEL + "-x",
}


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def leaks(data):
    return SENTINEL.encode() in data


def kebab(name):
    return "".join(("-" if c.isupper() and i else "") + c.lower() for i, c in enumerate(name))


def payload(event="SessionStart", **extra):
    body = {"session_id": SENTINEL + "-s", "hook_event_name": event, "cwd": SENTINEL + "-cwd"}
    body.update(extra)
    return json.dumps(body).encode()


def result(vendor, status, event="SessionStart", session="[REDACTED]", target="stdin"):
    records = [f"vendor={vendor}", f"event={event}", f"agentSessionId={session}"] if status == "ok" else []
    value = {"command": vendor, "records": records, "scope": "hook", "status": status, "target": target}
    return (json.dumps(value, separators=(",", ":")) + "\n").encode()


def line(vendor, event="SessionStart", manager=False, backend=False, metadata=False):
    mark = "[REDACTED]"
    value = {
        "context": {
            "agent_backend": mark if backend else None, "manager_session_id": mark if manager else None,
            "node_execution_id": mark, "node_id": mark, "workflow_execution_id": mark, "workflow_id": mark,
        },
        "event": event,
        "payload": None if metadata else {"hook_event_name": event, "session_id": mark},
        "session_id": mark, "vendor": vendor,
    }
    return (json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n").encode()


class Case:
    def __init__(self, noko, scratch):
        self.noko = noko
        self.base = Path(tempfile.mkdtemp(prefix="case.", dir=scratch))
        self.count = 0

    def root(self):
        self.count += 1
        path = self.base / f"root{self.count}"
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def env(self, root=None, context=True, **extra):
        env = {"HOME": str(self.base / "home"), "XDG_CONFIG_HOME": str(self.base / "xdg"),
               "TMPDIR": str(self.base), "PATH": "/usr/bin:/bin"}
        if context:
            env.update(CONTEXT)
        if root is not None:
            env["NOKO_HOOK_APP_ROOT"] = str(root)
        env.update(extra)
        return env

    def run(self, args, env, data=b""):
        """data None keeps stdin open and unwritten for the whole run."""
        process = subprocess.Popen([self.noko, "hook", *args], env=env, cwd=self.base,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if data is None:
                process.wait(timeout=60)
                out, err = process.stdout.read(), process.stderr.read()
            else:
                out, err = process.communicate(data, timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            for stream in (process.stdin, process.stdout, process.stderr):
                try:
                    stream.close()
                except BrokenPipeError:
                    pass
        require(not leaks(out + err), f"sentinel escaped from {args}: {out!r} {err!r}")
        require(len(out) <= 1024 and len(err) <= 128, f"unbounded output from {args}")
        return process.returncode, out, err

    def expect(self, args, env, data, out=b"", code=0, err=b""):
        got = self.run(args, env, data)
        require(got == (code, out, err), f"hook {args} gave {got}, want {(code, out, err)}")

    def refuse(self, args, env, data, name, code=1):
        self.expect(args, env, data, code=code, err=f"hook error: {name}\n".encode())


def journal(root):
    path = root / "hooks" / "captures.jsonl"
    data = path.read_bytes() if path.exists() else b""
    require(not leaks(data), "sentinel reached the journal")
    return data


def untouched(root):
    require(os.listdir(root) == [], f"{root} was written: {os.listdir(root)}")


def modes(root):
    require(os.stat(root / "hooks").st_mode & 0o7777 == 0o700, "hooks mode")
    require(os.stat(root / "hooks" / "captures.jsonl").st_mode & 0o7777 == 0o600, "journal mode")


def sources(case):
    root = case.root()
    want = b""
    for vendor, event in zip(VENDORS, ["SessionStart", "PreToolUse", "Stop"]):
        case.expect([vendor], case.env(root), payload(kebab(event)), result(vendor, "ok", event))
        want += line(vendor, event)
        named = case.base / f"{SENTINEL}-{vendor}.json"
        named.write_bytes(payload(event))
        case.expect([vendor, str(named)], case.env(root), None,
                    result(vendor, "ok", event, target="[REDACTED]"))
        want += line(vendor, event)
    require(journal(root) == want, "journal bytes after the three catalog commands")
    modes(root)
    case.expect(["claude-code"], case.env(root), payload(), result("claude", "ok"))
    case.expect(["gemini"], case.env(root), payload("pre-tool-use"), result("gemini", "ok", "PreToolUse"))
    want += line("claude") + line("gemini", "PreToolUse")
    for index, event in enumerate(EVENTS):
        vendor = VENDORS[index % 3]
        case.expect([vendor], case.env(root), payload(kebab(event)), result(vendor, "ok", event))
        want += line(vendor, event)
    for unknown in ["new-event", SENTINEL]:
        case.expect(["cursor"], case.env(root), payload(unknown), result("cursor", "ok", "[REDACTED]"))
        want += line("cursor", "[REDACTED]")
    require(journal(root) == want, "journal bytes over all events")


def arguments(case):
    root = case.root()
    missing = b"hook error: expected hook vendor claude, codex, cursor or gemini\n"
    unknown = b"hook error: unknown hook vendor\n"
    invalid = b"hook error: invalid hook arguments\n"
    cases = [([], missing), (["--dry-run"], missing), (["--dry-run", "codex"], missing), (["-x"], missing),
             ([SENTINEL], unknown), (["Claude"], unknown), ([""], unknown),
             (["unknown", "--dry-run"], unknown)]
    for tail in [["--"], ["--", "a"], ["-x"], ["--dry-run="], ["--dry-run=" + SENTINEL], ["--other"],
                 ["--dry-run", "--dry-run"], [SENTINEL, SENTINEL], [SENTINEL, "--dry-run"],
                 ["--dry-run", SENTINEL]]:
        cases.append((["codex", *tail], invalid))
    for args, message in cases:
        case.expect(args, case.env(root), None, code=2, err=message)
    untouched(root)


def previews(case):
    root = case.root()
    for vendor in [*VENDORS, "gemini"]:
        case.expect([vendor, "--dry-run"], case.env(root, NOKO_HOOK_RECORDING="off"), None,
                    result(vendor, "skipped", target="dry-run"))
        preview = result(vendor, "ok", session="dry-run", target="dry-run")
        case.expect([vendor, "--dry-run"], case.env(root), None, preview)
        case.expect([vendor, "--dry-run"], case.env(root, NOKO_HOOK_RECORDING="required"), None, preview)
        case.expect([vendor, "--dry-run"], case.env(root, context=False), None,
                    result(vendor, "skipped", target="dry-run"))
        case.refuse([vendor, "--dry-run"], case.env(root, context=False, NOKO_HOOK_STRICT="yes"), None,
                    "MissingContext")
    untouched(root)


def controls(case):
    bad = payload(model=None)
    for recording in ["", "auto", "required", "off"]:
        for strict in ["", "1"]:
            root = case.root()
            settings = {"NOKO_HOOK_RECORDING": recording, "NOKO_HOOK_STRICT": strict}
            required = strict == "1" or recording == "required"
            rows = [
                ("InvalidPayload", case.env(root, **settings), bad),
                ("MissingContext", case.env(root, context=False, **settings), payload()),
                ("Sink", case.env(**settings), payload()),
            ]
            for name, env, data in rows:
                if recording == "off" or not required:
                    case.expect(["codex"], env, data, result("codex", "skipped"))
                else:
                    case.refuse(["codex"], env, data, name)
            untouched(root)
    root = case.root()
    for name in ["NOKO_HOOK_RECORDING", "NOKO_HOOK_CAPTURE_RAW"]:
        env = case.env(root, NOKO_HOOK_RECORDING="off")
        env[name] = SENTINEL
        case.refuse(["codex"], env, payload(), "InvalidControls")
    untouched(root)
    for name in ["NOKO_HOOK_RECORDING", "NOKO_HOOK_CAPTURE_RAW"]:
        for recording, strict in [("", ""), ("", "1"), ("required", "")]:
            env = case.env(root, NOKO_HOOK_RECORDING=recording, NOKO_HOOK_STRICT=strict)
            env[name] = SENTINEL
            case.refuse(["codex"], env, payload(), "InvalidControls")
    untouched(root)
    legacy = {"RIELA_HOOK_RECORDING": "off", "RIELA_HOOK_CAPTURE_RAW": "bogus", "RIELA_HOOK_STRICT": "1",
              "NOKO_HOOK_RECORDING": "", "NOKO_HOOK_CAPTURE_RAW": "", "NOKO_HOOK_STRICT": ""}
    case.expect(["codex"], case.env(root, **legacy), payload(), result("codex", "ok"))
    fallback = {"NOKO_WORKFLOW_ID": "w", "NOKO_WORKFLOW_EXECUTION_ID": "e", "NOKO_MANAGER_STEP_ID": "s",
                "NOKO_MANAGER_NODE_EXEC_ID": "m", "NOKO_MANAGER_SESSION_ID": SENTINEL, "NOKO_AGENT_BACKEND": SENTINEL}
    case.expect(["codex"], case.env(root, context=False, **fallback), payload(), result("codex", "ok"))
    require(journal(root) == line("codex") + line("codex", manager=True, backend=True), "fallback lines")


def inputs(case):
    root = case.root()
    env = case.env(root, NOKO_HOOK_RECORDING="off", NOKO_HOOK_STRICT="1")
    skipped = result("claude", "skipped")
    base = payload()
    for data in [b"", b"{", base + b"x", base[:-1] + b',"skip":[tru]}', base[:-1] + b',"x":"\xff"}',
                 b"\xef\xbb\xbf" + base]:
        case.refuse(["claude"], env, data, "InvalidJson")
    for size in [CAP_INPUT - 1, CAP_INPUT]:
        case.expect(["claude"], env, base + b" " * (size - len(base)), skipped)
    case.refuse(["claude"], env, base + b" " * (CAP_INPUT + 1 - len(base)), "TooLarge")

    def nested(arrays):
        return base[:-1] + b',"deep":' + b"[" * arrays + b"]" * arrays + b"}"

    for arrays in [20, 21, 22, 126]:
        case.expect(["claude"], env, nested(arrays), skipped)
    case.refuse(["claude"], env, nested(127), "InvalidJson")

    sized = case.base / "sized.json"
    sized.write_bytes(base + b" " * (CAP_INPUT - len(base)))
    case.expect(["claude", str(sized)], env, None, result("claude", "skipped", target="[REDACTED]"))
    sized.write_bytes(base + b" " * (CAP_INPUT + 1 - len(base)))
    case.refuse(["claude", str(sized)], env, None, "TooLarge")
    sized.write_bytes(base + b"x")
    case.refuse(["claude", str(sized)], env, None, "InvalidJson")

    good = case.base / "good.json"
    good.write_bytes(base)
    link = case.base / "link.json"
    link.symlink_to(good)
    fifo = case.base / "fifo.json"
    os.mkfifo(fifo, 0o600)
    closed = case.base / "closed.json"
    closed.write_bytes(base)
    os.chmod(closed, 0)
    paths = [case.base / (SENTINEL + "-absent"), case.base, link, fifo, "-", ""]
    if os.geteuid() != 0:
        paths.append(closed)
    for path in paths:
        case.refuse(["claude", str(path)], env, None, "Input")
    untouched(root)


def short_reads(case):
    """The payload arrives in pieces, so one read is not expected to return all of it."""
    root = case.root()
    data = payload()
    step = len(data) // 4 + 1
    process = subprocess.Popen([case.noko, "hook", "codex"], env=case.env(root), cwd=case.base, bufsize=0,
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for start in range(0, len(data), step):
            process.stdin.write(data[start:start + step])
            time.sleep(0.1)
        out, err = process.communicate(timeout=60)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    got = (process.returncode, out, err)
    require(got == (0, result("codex", "ok"), b""), f"short reads gave {got}")
    require(journal(root) == line("codex"), "short read journal")


def privacy(case):
    deep = [{SENTINEL: [SENTINEL, {"token": SENTINEL, "secret": SENTINEL}]}]
    data = payload(SENTINEL, transcript_path=SENTINEL, model=SENTINEL, tool_input=deep,
                   tool_response={"stdout": SENTINEL}, prompt=SENTINEL, output=SENTINEL, **{SENTINEL: deep})
    require(SENTINEL.encode() in data, "the detector fixture holds the sentinel")
    for mode in ["redacted", "full", "metadata-only"]:
        root = case.root()
        env = case.env(root, NOKO_HOOK_CAPTURE_RAW=mode, SENTINEL_SECRET_TOKEN=SENTINEL)
        case.expect(["claude"], env, data, result("claude", "ok", "[REDACTED]"))
        require(journal(root) == line("claude", "[REDACTED]", metadata=mode == "metadata-only"),
                "privacy line " + mode)

    # Negative control: the journal detector rejects a contaminated line.
    root = case.root()
    (root / "hooks").mkdir()
    (root / "hooks" / "captures.jsonl").write_bytes(data)
    try:
        journal(root)
    except AssertionError:
        return
    raise AssertionError("the detector accepted a contaminated journal")


def unsafe(case):
    outside = case.root()
    canary = outside / "canary"
    canary.write_bytes(b"")
    os.chmod(canary, 0o600)

    def refused(root):
        case.refuse(["codex"], case.env(root, NOKO_HOOK_STRICT="1"), payload(), "Sink")
        case.expect(["codex"], case.env(root), payload(), result("codex", "skipped"))
        require(canary.read_bytes() == b"" and os.listdir(outside) == ["canary"], "outside changed")

    refused(None)
    refused("relative")
    refused(case.base / "absent")
    require(not (case.base / "absent").exists() and not (case.base / "home").exists(), "a root was created")

    real = case.root()
    link = case.base / "root-link"
    link.symlink_to(real)
    refused(link)
    refused(f"{real}/.")
    untouched(real)

    for mode in [0o755, 0o750, 0o500]:
        root = case.root()
        os.chmod(root, mode)
        refused(root)
        os.chmod(root, 0o700)
        untouched(root)

    root = case.root()
    (root / "hooks").symlink_to(outside)
    refused(root)

    root = case.root()
    (root / "hooks").mkdir()
    os.chmod(root / "hooks", 0o755)
    refused(root)
    require(os.listdir(root / "hooks") == [], "unsafe hooks directory was written")

    def prepared():
        root = case.root()
        case.expect(["codex"], case.env(root), payload(), result("codex", "ok"))
        return root, root / "hooks" / "captures.jsonl"

    for mode in [0o644, 0o400]:
        root, path = prepared()
        os.chmod(path, mode)
        refused(root)
        require(os.stat(path).st_mode & 0o7777 == mode, "mode was repaired")
        os.chmod(path, 0o600)
        require(journal(root) == line("codex"), "odd mode journal changed")

    root, path = prepared()
    path.unlink()
    path.symlink_to(canary)
    refused(root)

    root, path = prepared()
    os.link(path, root / "second")
    refused(root)
    require(path.read_bytes() == line("codex"), "hard linked journal changed")

    root, path = prepared()
    path.unlink()
    os.mkfifo(path, 0o600)
    refused(root)

    root, path = prepared()
    with path.open("ab") as handle:
        handle.write(b"{")
    refused(root)
    require(path.read_bytes() == line("codex") + b"{", "torn journal changed")
    os.truncate(path, len(line("codex")))
    case.expect(["codex"], case.env(root), payload(), result("codex", "ok"))
    require(journal(root) == line("codex") * 2, "restored journal")

    root, path = prepared()
    size = len(line("codex"))

    def resize(total):
        os.truncate(path, total - 1)
        with path.open("ab") as handle:
            handle.write(b"\n")

    resize(CAP_JOURNAL - size + 1)
    refused(root)
    require(os.path.getsize(path) == CAP_JOURNAL - size + 1, "full journal changed")
    resize(CAP_JOURNAL - size)
    case.expect(["codex"], case.env(root), payload(), result("codex", "ok"))
    require(os.path.getsize(path) == CAP_JOURNAL, "exact capacity")


def locking(case):
    root = case.root()
    case.expect(["codex"], case.env(root), payload(), result("codex", "ok"))
    path = root / "hooks" / "captures.jsonl"
    with path.open("rb") as holder:
        fcntl.flock(holder, fcntl.LOCK_EX)
        case.refuse(["codex"], case.env(root, NOKO_HOOK_RECORDING="required"), payload(), "Sink")
        case.expect(["codex"], case.env(root), payload(), result("codex", "skipped"))
        require(path.read_bytes() == line("codex"), "locked journal changed")
    case.expect(["codex"], case.env(root), payload(), result("codex", "ok"))
    prefix = line("codex") * 2
    require(journal(root) == prefix, "retry after release")

    pairs = [(vendor, event) for vendor, event in zip(VENDORS * 4, EVENTS[:12])]
    env = case.env(root, NOKO_HOOK_RECORDING="required")
    running = []
    try:
        for vendor, event in pairs:
            data = case.base / f"race-{event}.json"
            data.write_bytes(payload(event))
            running.append(subprocess.Popen([case.noko, "hook", vendor, str(data)], env=env, cwd=case.base,
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for process, (vendor, event) in zip(running, pairs):
            out, err = process.communicate(timeout=60)
            want = (0, result(vendor, "ok", event, target="[REDACTED]"), b"")
            require((process.returncode, out, err) == want, f"race {event}: {process.returncode} {out!r} {err!r}")
    finally:
        for process in running:
            if process.poll() is None:
                process.kill()
                process.wait()
    data = journal(root)
    require(data.startswith(prefix), "earlier bytes changed")
    got = sorted(data[len(prefix):].splitlines(keepends=True))
    require(got == sorted(line(vendor, event) for vendor, event in pairs), "each acknowledged line once")


def broken_output(case):
    root = case.root()
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        done = subprocess.run([case.noko, "hook", "codex"], env=case.env(root), cwd=case.base, input=payload(),
                              stdout=write_end, stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(write_end)
    require(done.returncode == 1 and done.stderr == b"", f"broken output gave {done.returncode} {done.stderr!r}")
    require(journal(root) == line("codex"), "broken output must not repeat the capture")


def gemini_receipt(case):
    root = case.root()
    untouched(root)
    required = case.env(root, NOKO_HOOK_RECORDING="required")
    data = payload("pre-tool-use")
    want = line("gemini", "PreToolUse")

    case.expect(["gemini"], required, data, result("gemini", "ok", "PreToolUse"))
    require(journal(root) == want, "Gemini receipt must append one redacted PreToolUse line")
    modes(root)

    case.refuse(["gemini"], required, payload("pre-tool-use", session_id=""), "InvalidPayload")
    require(journal(root) == want, "malformed Gemini payload changed the journal")
    modes(root)

    case.refuse(["gemini", "--dry-run", "--dry-run"], required, None, "invalid hook arguments", code=2)
    require(journal(root) == want, "duplicate Gemini dry-run changed the journal")
    modes(root)

    case.expect(["gemini"], case.env(root, NOKO_HOOK_RECORDING="off"), data, result("gemini", "skipped"))
    require(journal(root) == want, "disabled Gemini capture changed the journal")
    modes(root)


def main():
    scratch = os.path.realpath(os.environ["RAVEN_RUN_DIR"])
    require(len(sys.argv) > 1, "usage: check.py NOKO [NOKO...]")
    for noko in sys.argv[1:]:
        for check in (sources, arguments, previews, controls, inputs, short_reads, privacy, unsafe, locking,
                      broken_output, gemini_receipt):
            check(Case(str(Path(noko).resolve()), scratch))
            print("ok", Path(noko).name, check.__name__, flush=True)


if __name__ == "__main__":
    main()
