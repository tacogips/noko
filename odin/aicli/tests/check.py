"""Offline executable tests for `noko ai run` (design.md section 14).

Usage: python check.py ABSOLUTE_PATH_TO_NOKO [--package-command]

--package-command: the binary is odin/aicli/cmd, not the shipped noko.

The real binary, the real adapter and the real Miko driver run against
tests/provider.py, copied under .raven/noko-aicli/ with an absolute interpreter
shebang. There is no network, no real provider and no credential. The parent
environment carries canaries (API-key names, NOKO_AUTHORIZE_LAUNCH) that must
never reach the child. Standard library only.
"""
from contextlib import ExitStack
import fcntl
import json
import os
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

SHIPPED = sys.argv[2:] != ["--package-command"]
if (SHIPPED and len(sys.argv) != 2) or not os.path.isabs(sys.argv[1]) or not os.access(sys.argv[1], os.X_OK):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [--package-command]")
BIN = sys.argv[1]
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir
import check_modes
(ROOT / ".raven" / "noko-aicli").mkdir(parents=True, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix="check-", dir=ROOT / ".raven" / "noko-aicli"))

# Resolve against the real home before constructing any child environment.
# The executable is a verification artifact. Disposable child homes, logs
# and working directories belong in the checkout's hashed build directory.
TMP = build_dir(ROOT)
CHILDREN = tempfile.TemporaryDirectory(prefix="ai-check-", dir=TMP)
CHILD_ROOT = Path(CHILDREN.name)

CLAUDE = WORK / "claude"
CLAUDE.write_text(f"#!{sys.executable}\n" + (HERE / "provider.py").read_text())
CLAUDE.chmod(0o755)

CANARIES = {
    "ANTHROPIC_API_KEY": "CANARY-API-KEY-VALUE",
    "CLAUDE_CODE_OAUTH_TOKEN": "CANARY-OAUTH-VALUE",
    "NOKO_AUTHORIZE_LAUNCH": "CANARY-AUTHORIZE-SENTRY",
    "HOME": str(CHILD_ROOT / "nonexistent-canary-home"),
}
PARENT_ENV = {"PATH": "/usr/bin:/bin", **CANARIES}
# Names a Python interpreter may add to its own environment on macOS.
INTERPRETER_EXTRAS = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING","__PYVENV_LAUNCHER__", "PYTHONUTF8", "PYTHONCOERCECLOCALE"}

SHAPE = re.compile(r"\A(noko: (usage|error|detail): [^\n]+\n|noko: try 'noko ai run --help'\n)*\Z")

failures = []
checked = 0


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}")


class Case:
    """One isolated HOME and one workdir whose last component is the scenario."""

    counter = 0

    def __init__(self, scenario):
        Case.counter += 1
        self.root = CHILD_ROOT / f"case{Case.counter:03d}"
        self.home = self.root / "home"
        self.wd = self.root / "wd" / scenario
        self.home.mkdir(parents=True)
        self.wd.mkdir(parents=True)

    def base(self, *extra, claude=None, wd=None, home=None):
        return [
            "ai", "run", "--authorize-launch",
            "--claude", str(claude or CLAUDE),
            "--workdir", str(wd or self.wd),
            "--home", str(home or self.home),
            *extra,
        ]

    def calls(self):
        log = self.home / "provider.log"
        if not log.exists():
            return []
        records = []
        for line in log.read_text().splitlines():
            try:
                records.append(json.loads(line))
            except ValueError:  # a line still being written
                pass
        return records

    def secrets(self, *more):
        return [str(self.root), str(WORK), *more]


def run(args, *, stdin=b"", env=None, timeout=60, stdout=subprocess.PIPE):
    started = time.monotonic()
    proc = subprocess.run(
        [BIN, *args], input=stdin, stdout=stdout, stderr=subprocess.PIPE,
        env=env if env is not None else PARENT_ENV, timeout=timeout,
    )
    proc.elapsed = time.monotonic() - started
    return proc


def expect(proc, code, out, err_has=None, forbidden=(), what=""):
    check(proc.returncode == code, f"{what}: exit {proc.returncode}, wanted {code}")
    if out is not None:
        check(proc.stdout == out, f"{what}: stdout {proc.stdout!r}, wanted {out!r}")
    err = proc.stderr.decode("utf-8", "replace")
    check(SHAPE.match(err) is not None, f"{what}: stderr has an unexpected shape")
    if err_has:
        check(err_has in err, f"{what}: stderr lacks {err_has!r}")
    for text in forbidden:
        check(text not in err, f"{what}: stderr leaked {text!r}")
    if code == 0:
        check(err == "", f"{what}: stderr must be empty on success")


def provider_gone(pid, seconds=5.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            time.sleep(0.05)
            continue
        try:
            os.kill(-pid, 0)  # the leader's process group
        except ProcessLookupError:
            return True
        except PermissionError:
            pass
        time.sleep(0.05)
    return False


def request_line(text):
    block = {"type": "text", "text": text}
    frame = {"type": "user", "message": {"role": "user", "content": [block]}}
    return json.dumps(frame, ensure_ascii=False, separators=(",", ":")) + "\n"


# --- help, version, syntax: no launch and no stdin wait ---------------------------------

def held_open(args, seconds=10):
    """Run with a stdin pipe that stays open. A command that waits for stdin is
    killed by a timer and reported as such, so a bug cannot hang the suite."""
    proc = subprocess.Popen([BIN, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=PARENT_ENV)
    killed = []
    timer = threading.Timer(seconds, lambda: (killed.append(True), proc.kill()))
    timer.start()
    try:
        out = proc.stdout.read()
        err = proc.stderr.read()
        proc.wait()
    finally:
        timer.cancel()
        proc.stdin.close()
    return subprocess.CompletedProcess(args, proc.returncode, out, err), bool(killed)


# Both gates pass one binary, and the standalone aicli also exits 0 for
# `pdf --help`, so select by the stdout prefix only: `noko pdf:` is the
# composed executable, `noko ai run:` the standalone one, anything else fails.
# Root --help and -h are never used to choose.
probe, _ = held_open(["pdf", "--help"])
composed = probe.returncode == 0 and probe.stdout.startswith(b"noko pdf:")
standalone = probe.returncode == 0 and probe.stdout.startswith(b"noko ai run:")
check(composed != standalone, f"cannot tell composed from standalone binary: exit {probe.returncode}")

help_texts = []
root_texts = []
for args in (["--help"], ["-h"], ["ai", "--help"], ["ai", "run", "--help"],
             ["ai", "run", "--help", "--claude", "relative"]):
    proc, killed = held_open(args)
    check(not killed, f"help {args} waited for stdin")
    check(proc.returncode == 0, f"help {args}: exit {proc.returncode}")
    check(proc.stderr == b"", f"help {args}: stderr must be empty")
    if composed and args in (["--help"], ["-h"]):
        # The composed executable renders the root index; its exact bytes are
        # pinned by odin/operator/tests/check.py.
        check(proc.stdout.startswith(b"noko: shipped operations") and b"noko.ai.run" in proc.stdout,
              f"help {args}: root index")
        root_texts.append(proc.stdout)
        continue
    check(proc.stdout.startswith(b"noko ai run:"), f"help {args}: text")
    check(b"noko: shipped operations" not in proc.stdout, f"help {args}: narrow help has no index")
    help_texts.append(proc.stdout)
check(len(set(help_texts)) == 1, "one help text serves every narrow level")
check(len(set(root_texts)) <= 1, "both root aliases are identical")
check(len(root_texts) == (2 if composed else 0), "root aliases are indexed only by the composed binary")
for needle in (b"--usage", b"--authorize-launch", b"--claude", b"--workdir", b"--home", b"--model",
               b"--deadline-ms", b"--prompt-stdin", b"PATH=/usr/bin:/bin", b"130"):
    check(all(needle in text for text in help_texts), f"help mentions {needle!r}")

proc = run(["--version"])
check(re.fullmatch(rb"noko \S+ \(odin\)\n", proc.stdout) is not None, "version line")
expect(proc, 0, None, what="version")

# Syntax errors, remote rejection and unknown commands never launch.
syntax = [
    (["--bogus"], "unknown option"),
    ([], "unknown command"),
    (["ai"], "unknown command"),
    (["--version", "ai", "run"], "unknown command"),
    (["--", "ai", "run"], "unknown command"),
    (["ai", "run", "--bogus"], "unknown option"),
    (["ai", "run", "--version"], "unknown option"),
    (["ai", "run", "--remote=prod"], "does not support this remote"),
    (["ai", "run", "--remote", "prod"], "does not support this remote"),
    (["ai", "run", "--all-remotes"], "does not support this remote"),
    (["ai", "run", "--claude"], "option requires a value"),
    (["ai", "run", "--claude", "-x"], "looks like an option"),
    (["ai", "run", "--usage=yes"], "does not take a value"),
    (["ai", "run", "--usage", "--usage"], "more than once"),
    (["ai", "run", "--authorize-launch=yes"], "does not take a value"),
    (["ai", "run", "--help=1"], "does not take a value"),
    (["ai", "run", "stray"], "unexpected positional"),
    (["ai", "run", "--authorize-launch", "--authorize-launch"], "more than once"),
]
for args, text in syntax:
    case = Case("ok")
    proc = subprocess.run([BIN, *args], stdin=subprocess.DEVNULL, capture_output=True, env=PARENT_ENV, timeout=10)
    expect(proc, 2, b"", text, ["stray", "prod"], f"syntax {args}")
    check(case.calls() == [], f"syntax {args}: launched")

# A syntax error with otherwise complete run flags and --prompt-stdin neither
# waits on an open stdin nor launches.
case = Case("ok")
full = case.base("--prompt-stdin")
for extra in (["--bogus"], ["--remote=prod"], ["--claude", "/other"], ["stray"]):
    proc, killed = held_open([*full, *extra])
    check(not killed, f"syntax+stdin {extra}: waited for stdin")
    expect(proc, 2, b"", None, ["stray", "prod"], f"syntax+stdin {extra}")
    check(case.calls() == [], f"syntax+stdin {extra}: launched")

# A NUL byte in a stdin prompt is rejected before any launch.
case = Case("ok")
proc = subprocess.run([BIN, *case.base("--prompt-stdin")], input=b"a\x00b", capture_output=True,
                      env=PARENT_ENV, timeout=10)
expect(proc, 2, b"", None, ["a\x00b"], "stdin NUL byte")
check(case.calls() == [], "stdin NUL byte: launched")

# Help and version on a closed stdout fail with exit 1, not a signal death.
for args in (["--help"], ["--version"]):
    read_end, write_end = os.pipe()
    os.close(read_end)
    proc = subprocess.run([BIN, *args], stdin=subprocess.DEVNULL, stdout=write_end,
                          stderr=subprocess.PIPE, env=PARENT_ENV, timeout=10)
    os.close(write_end)
    check(proc.returncode == 1, f"closed stdout {args}: exit {proc.returncode}")

# --- consent and validation ---------------------------------------------------------------

case = Case("ok")
common = ["--claude", str(CLAUDE), "--workdir", str(case.wd), "--home", str(case.home)]
validation = [
    (["ai", "run", *common, "--", "hello"], "launch not authorized"),
    (["ai", "run", *common, "--", "--authorize-launch"], "launch not authorized"),
    (["ai", "run", "--authorize-launch", "--workdir", str(case.wd), "--home", str(case.home), "--", "p"],
     "exactly one of --claude or --codex is required"),
    (["ai", "run", "--authorize-launch", "--claude", "claude", "--workdir", str(case.wd),
      "--home", str(case.home), "--", "p"], "executable must be an absolute path"),
    (["ai", "run", "--authorize-launch", "--claude", str(CLAUDE), "--home", str(case.home), "--", "p"],
     "--workdir is required"),
    (["ai", "run", "--authorize-launch", "--claude", str(CLAUDE), "--workdir", "wd",
      "--home", str(case.home), "--", "p"], "--workdir must be an absolute path"),
    (["ai", "run", "--authorize-launch", "--claude", str(CLAUDE), "--workdir", str(case.wd), "--", "p"],
     "--home is required"),
    (["ai", "run", "--authorize-launch", "--claude", str(CLAUDE), "--workdir", str(case.wd),
      "--home", "home", "--", "p"], "--home must be an absolute path"),
    (["ai", "run", "--authorize-launch", *common, "--model", "", "--", "p"], "--model must not be empty"),
    (["ai", "run", "--authorize-launch", *common], "a prompt is required"),
    (["ai", "run", "--authorize-launch", *common, "--"], "exactly one prompt argument"),
    (["ai", "run", "--authorize-launch", *common, "--", "a", "b"], "exactly one prompt argument"),
    (["ai", "run", "--authorize-launch", *common, "--prompt-stdin", "--", "p"], "not both"),
]
for bad in ("0", "01", "+1", " 1", "1 ", "1ms", "86399001", "123456789", ""):
    validation.append((["ai", "run", "--authorize-launch", *common, "--deadline-ms", bad, "--", "p"],
                       "--deadline-ms must be"))
validation.append((["ai", "run", "--authorize-launch", *common, "--deadline-ms", "-1", "--", "p"],
                   "looks like an option"))
for args, text in validation:
    # stdin is held open: nothing here may wait for it.
    result, killed = held_open(args)
    check(not killed, f"{text}: waited for stdin")
    expect(result, 2, b"", text, [str(case.root), "SECRET"], f"validation {text}")
check(case.calls() == [], "validation cases never launched the provider")

# --- successful turns -----------------------------------------------------------------------

# A literal prompt that looks like options and non-ASCII text, delivered byte for byte.
case = Case("ok")
prompt = '--remote=本番 "承認"\n--help'
proc = run(case.base("--", prompt))
expect(proc, 0, b"Hello\n", None, case.secrets(prompt), "literal prompt")
calls = case.calls()
check(len(calls) == 1, "literal prompt: exactly one launch")
if calls:
    call = calls[0]
    check(call["stdin"] == request_line(prompt), "literal prompt: provider stdin is byte-exact")
    check(call["scenario"] == "ok", "working directory is the --workdir")
    check(os.path.realpath(call["cwd"]) == os.path.realpath(case.wd), "child cwd equals --workdir")
    env = call["env"]
    check(env.get("HOME") == str(case.home), "child HOME equals --home")
    check(env.get("PATH") == "/usr/bin:/bin", "child PATH is fixed")
    extra = set(env) - {"HOME", "PATH"} - INTERPRETER_EXTRAS
    check(not extra, f"child environment has extra names {sorted(extra)}")
    blob = json.dumps(call)
    for name, value in CANARIES.items():
        if name != "HOME":
            check(name not in env and value not in blob, f"canary {name} reached the child")
    check(call["argv"][:1] == ["-p"] and "--tools" in call["argv"], "fixed argument vector")
    check("--model" not in call["argv"], "no --model without --model")

# Stdin prompt, exactly as sent, final newline included.
case = Case("ok")
data = "first line\n  indented\n承認\n".encode()
proc = run(case.base("--prompt-stdin"), stdin=data)
expect(proc, 0, b"Hello\n", None, case.secrets("indented"), "stdin prompt")
calls = case.calls()
check(len(calls) == 1 and calls[0]["stdin"] == request_line(data.decode()), "stdin prompt is byte-exact")

# The answer is printed unchanged plus one LF.
case = Case("tricky")
proc = run(case.base("--", "p"))
expect(proc, 0, 'α\nbeta  gamma "q" \\ end\n'.encode(), None, case.secrets(), "tricky answer")

# --model reaches the provider argv; deadline is accepted.
case = Case("model")
proc = run(case.base("--model", "claude-test-1", "--deadline-ms", "20000", "--", "p"))
expect(proc, 0, b"Hello\n", None, case.secrets("claude-test-1"), "model")
calls = case.calls()
check(len(calls) == 1 and calls[0]["argv"][-2:] == ["--model", "claude-test-1"], "--model in provider argv")

# --- rejected before launch after stdin ----------------------------------------------------

case = Case("ok")
proc = run(case.base("--prompt-stdin"), stdin=b"a" * 1048577)
expect(proc, 2, b"", "larger than 1048576", case.secrets(), "stdin too large")
check(case.calls() == [], "stdin too large: no launch")

case = Case("ok")
proc = run(case.base("--prompt-stdin"), stdin=b"\xff\xfe\xfd")
expect(proc, 2, b"", "prompt is invalid", case.secrets(), "invalid UTF-8 prompt")
check(case.calls() == [], "invalid UTF-8 prompt: no launch")

case = Case("ok")
proc = run(case.base("--prompt-stdin"), stdin=b"  \n\t \n")
expect(proc, 2, b"", "prompt is invalid", case.secrets(), "blank prompt")
check(case.calls() == [], "blank prompt: no launch")

case = Case("ok")
proc = run(case.base("--model", "bad model!", "--", "p"))
# noko refuses in the command and names the route; the package's own command refuses in the adapter.
expect(proc, 2, b"", "model: claude-code: the model must be 1 to 256" if SHIPPED else "error: model is invalid",
       case.secrets("bad model"), "invalid model")
check(case.calls() == [], "invalid model: no launch")

# stdin on a terminal is refused without reading.
case = Case("ok")
master, slave = pty.openpty()
proc = subprocess.run([BIN, *case.base("--prompt-stdin")], stdin=slave, capture_output=True,
                      env=PARENT_ENV, timeout=10)
os.close(slave)
os.close(master)
expect(proc, 2, b"", "standard input is a terminal", case.secrets(), "stdin terminal")
check(case.calls() == [], "stdin terminal: no launch")

# --- provider failures: no answer, at most one launch ------------------------------------

failure_cases = [
    ("nostop", 1, "stop reason is missing or unknown"),
    ("maxtokens", 1, "truncated"),
    ("exit7", 1, None),
    ("blank", 1, None),
    ("denytool", 3, "permission"),
]
for scenario, code, text in failure_cases:
    case = Case(scenario)
    proc = run(case.base("--deadline-ms", "20000", "--", "SECRET-PROMPT"), timeout=40)
    expect(proc, code, b"", text, case.secrets("SECRET-PROMPT"), f"provider {scenario}")
    check(len(case.calls()) == 1, f"provider {scenario}: exactly one launch")
    for call in case.calls():
        check(provider_gone(call["pid"]), f"provider {scenario}: process group is gone")

case = Case("ok")
proc = run(case.base("--", "p", claude=WORK / "no-such-claude"))
check(proc.returncode in (1, 2) and proc.stdout == b"", "missing executable fails without output")
check(case.calls() == [], "missing executable: no launch")

case = Case("ok")
proc = run(case.base("--", "p", wd=case.root / "no-such-dir"))
check(proc.returncode in (1, 2) and proc.stdout == b"", "missing workdir fails without output")
check(SHAPE.match(proc.stderr.decode("utf-8", "replace")) is not None, "missing workdir: stderr shape")
check(len(case.calls()) <= 1, "missing workdir: at most one launch")

# --- deadline ----------------------------------------------------------------------------------

case = Case("stall")
proc = run(case.base("--deadline-ms", "1000", "--", "p"), timeout=60)
expect(proc, 124, b"", "deadline expired", case.secrets(), "deadline")
check(proc.elapsed < 20, f"deadline: bounded time ({proc.elapsed:.1f}s)")
check(len(case.calls()) == 1, "deadline: exactly one launch")
for call in case.calls():
    check(provider_gone(call["pid"]), "deadline: provider is gone")

# --- signals ---------------------------------------------------------------------------------


def wait_for_provider(case, proc, seconds=15.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end and proc.poll() is None:
        if case.calls():
            return case.calls()[0]["pid"]
        time.sleep(0.05)
    return None


for scenario in ("stall", "ignore_term"):
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        case = Case(scenario)
        proc = subprocess.Popen([BIN, *case.base("--", "p")], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=PARENT_ENV)
        pid = wait_for_provider(case, proc)
        check(pid is not None, f"{scenario}/{sig.name}: provider started")
        started = time.monotonic()
        proc.send_signal(sig)
        try:
            out, err = proc.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
            check(False, f"{scenario}/{sig.name}: noko did not stop")
        result = subprocess.CompletedProcess([], proc.returncode, out, err)
        expect(result, 130, b"", "cancelled", case.secrets(), f"{scenario}/{sig.name}")
        check(time.monotonic() - started < 20, f"{scenario}/{sig.name}: bounded time")
        if pid is not None:
            check(provider_gone(pid, 8.0), f"{scenario}/{sig.name}: provider is gone")
        check(len(case.calls()) == 1, f"{scenario}/{sig.name}: exactly one launch")

# A signal while waiting for stdin: no launch, exit 130.
for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    case = Case("ok")
    proc = subprocess.Popen([BIN, *case.base("--prompt-stdin")], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=PARENT_ENV)
    time.sleep(0.4)
    check(proc.poll() is None, f"stdin wait/{sig.name}: noko is still waiting before the signal")
    proc.send_signal(sig)
    # wait() keeps the parent's write end open: communicate() would close it and
    # race EOF (an empty prompt, exit 2) against the signal (exit 130).
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        check(False, f"stdin wait/{sig.name}: noko did not stop")
    out, err = proc.stdout.read(), proc.stderr.read()
    proc.stdin.close()
    result = subprocess.CompletedProcess([], proc.returncode, out, err)
    expect(result, 130, b"", "cancelled", case.secrets(), f"stdin wait/{sig.name}")
    check(case.calls() == [], f"stdin wait/{sig.name}: no launch")

def witnessed_signal(binary, sig):
    case = Case("ok")
    label = f"witnessed stdin poll/{sig.name}"
    with ExitStack() as stack:
        def pipe():
            return [stack.enter_context(os.fdopen(fd, mode, buffering=0)) for fd, mode
                    in zip(os.pipe(), ("rb", "wb"))]

        stdin, writer = pipe()
        witness, child_witness = pipe()
        child_ack, ack = pipe()
        flags = fcntl.fcntl(stdin, fcntl.F_GETFL)
        os.set_blocking(child_witness.fileno(), False)
        os.set_blocking(child_ack.fileno(), False)
        inherited = (child_witness.fileno(), child_ack.fileno())
        env = dict(PARENT_ENV, AICLI_POLL_READY_FD=str(inherited[0]), AICLI_POLL_ACK_FD=str(inherited[1]))
        with subprocess.Popen([binary, *case.base("--deadline-ms", "6000", "--prompt-stdin")],
                              stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=env, pass_fds=inherited) as proc:
            child_witness.close()
            child_ack.close()
            try:
                def event(wanted):
                    ready, _, _ = select.select([witness], [], [], 8)
                    got = witness.read(1) if ready else None
                    if got != wanted:
                        raise RuntimeError(f"{label}: missing {wanted!r} witness, received {got!r}")

                event(b"P")
                proc.send_signal(sig)
                event(b"S")
                if ack.write(b"A") != 1:
                    raise RuntimeError(f"{label}: short acknowledgement")
                out, err = proc.communicate(timeout=10)
                check((proc.returncode, out, err) == (130, b"", b"noko: error: cancelled\n"),
                      f"{label}: cancellation result {(proc.returncode, out, err)}")
                check(fcntl.fcntl(stdin, fcntl.F_GETFL) == flags, f"{label}: stdin flags restored")
                check(case.calls() == [], f"{label}: no launch")
                check(all(marker.encode() not in err for marker in case.secrets()), f"{label}: private diagnostics")
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.communicate()


if not SHIPPED:
    for mode in check_modes.select(("none", "speed")):
        binary = WORK / f"stdin-witness-{mode}"
        subprocess.run(["odin", "build", "odin/aicli/cmd", "-vet", "-vet-packages:main,aicli",
                        f"-o:{mode}", "-define:AICLI_STDIN_POLL_WITNESS=true", f"-out:{binary}"],
                       cwd=ROOT, check=True, timeout=180)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            try:
                witnessed_signal(binary, sig)
            except (RuntimeError, subprocess.TimeoutExpired) as error:
                check(False, str(error))


# A stdin that never ends is bounded by the deadline.
case = Case("ok")
proc = subprocess.Popen([BIN, *case.base("--deadline-ms", "1000", "--prompt-stdin")], stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=PARENT_ENV)
# wait() keeps the parent's write end open; communicate() would close it and the
# child would see EOF, an empty prompt, instead of waiting.
try:
    proc.wait(timeout=15)
except subprocess.TimeoutExpired:
    proc.kill()
    proc.wait()
    check(False, "stdin deadline: noko did not stop")
out, err = proc.stdout.read(), proc.stderr.read()
proc.stdin.close()
expect(subprocess.CompletedProcess([], proc.returncode, out, err), 124, b"", "deadline expired",
       case.secrets(), "stdin deadline")
check(case.calls() == [], "stdin deadline: no launch")

# --- closed stdout -----------------------------------------------------------------------------

case = Case("ok")
read_end, write_end = os.pipe()
os.close(read_end)
proc = subprocess.run([BIN, *case.base("--", "p")], stdin=subprocess.DEVNULL, stdout=write_end,
                      stderr=subprocess.PIPE, env=PARENT_ENV, timeout=60)
os.close(write_end)
check(proc.returncode == 1, f"closed stdout: exit {proc.returncode} (a negative value means a signal)")
check("writing the result failed" in proc.stderr.decode("utf-8", "replace"), "closed stdout: message")
check(len(case.calls()) == 1, "closed stdout: one launch")

print(f"checked {checked} conditions, {len(failures)} failures")
sys.exit(1 if failures else 0)
