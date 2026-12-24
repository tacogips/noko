#!/usr/bin/env python3
"""Real `noko ai run` for the five local protocol profiles, debug and speed builds.

usage: check.py WORK_DIR NOKO_BINARY [NOKO_BINARY ...]

Every case gets a fresh private synthetic launcher (child.py) whose path holds
spaces and non-ASCII characters, an empty private working directory and an empty
private scratch root. The launcher records what it saw beside itself. Nothing
here uses a provider, a credential, the network or a real agent, and nothing is
deleted: the Raven run directory owns cleanup.
"""
import hashlib
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHILD = (HERE / "child.py").read_text(encoding="utf-8")
FAILURES = []
COUNTER = [0]

PI_FIXED = ["--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates",
            "--no-themes", "--no-context-files", "--no-mcp", "--no-approve", "--no-tools"]

# profile -> (concrete model, scenario options that make the peer advertise models)
PROFILES = {
    "pi-rpc": ("openai/gpt-test", ""),
    "cursor-acp": ("cursor-model-1", "models"),
    "kiro-acp": ("kiro-model:2", "models"),
    "opencode-acp": ("opencode/model-3", ""),
    "muse-acp": ("muse-model.4", ""),
}
BAD_DEFAULT = {"pi-rpc": "pi", "cursor-acp": "", "kiro-acp": "", "opencode-acp": "opencode", "muse-acp": "muse"}


def fail(message):
    FAILURES.append(message)
    print("FAIL:", message, file=sys.stderr, flush=True)


def expect(cond, message):
    if not cond:
        fail(message)
    return cond


def reply_text(prompt):
    data = prompt.encode("utf-8")
    return "R:" + hashlib.sha256(data).hexdigest()[:16] + ":" + str(len(data))


class Case:
    """One fresh launcher, working directory and scratch root."""

    def __init__(self, root, profile, scenario="ok", options=None):
        COUNTER[0] += 1
        self.profile = profile
        self.model = PROFILES[profile][0]
        base = root / f"case{COUNTER[0]:04d}"
        base.mkdir(mode=0o755)
        self.exe_dir = base / "launcher dir é 日本"
        self.exe_dir.mkdir(mode=0o755)
        self.exe = self.exe_dir / "peer ✓"
        self.work = base / "work dir ü"
        self.scratch = base / "scratch root ✓"
        for d in (self.work, self.scratch):
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
        self.exe.write_text(f"#!{sys.executable} -I\n" + CHILD, encoding="utf-8")
        os.chmod(self.exe, 0o700)
        opt = PROFILES[profile][1] if options is None else options
        self.set_scenario(scenario, opt)
        self.obs = Path(str(self.exe) + ".obs")

    def set_scenario(self, scenario, options=""):
        Path(str(self.exe) + ".scenario").write_text((scenario + " " + options).strip() + "\n", encoding="utf-8")

    def argv(self, binary, prompt=None, extra=(), drop=(), replace=None):
        args = [
            "--authorize-launch", "--protocol", self.profile, "--grant-launcher", self.profile,
            "--executable", str(self.exe), "--workdir", str(self.work), "--scratch-root", str(self.scratch),
            "--model", self.model, "--grant-model", self.model,
        ]
        i = 0
        out = []
        while i < len(args):
            name = args[i]
            takes = name not in ("--authorize-launch",)
            if name in drop:
                i += 2 if takes else 1
                continue
            if replace and name in replace:
                out += [name, replace[name]]
                i += 2
                continue
            out += args[i : i + (2 if takes else 1)]
            i += 2 if takes else 1
        out += list(extra)
        if prompt is None:
            out += ["--prompt-stdin"]
        else:
            out += ["--", prompt]
        return [str(binary), "ai", "run", *out]

    def observations(self):
        if not self.obs.exists():
            return []
        return [json.loads(row) for row in self.obs.read_text(encoding="utf-8").splitlines() if row]

    def commands(self):
        return [r["name"] for r in self.observations() if r.get("kind") == "cmd"]


def clean_env(root):
    home = root / "caller-home"
    home.mkdir(exist_ok=True)
    # A canary the peer must never see; no PATH beyond the basics for noko itself.
    return {"PATH": "/usr/bin:/bin", "HOME": str(home), "NOKO_PROTOCOL_CANARY": "secret-canary",
            "OPENROUTER_API_KEY": "sk-canary-not-a-key"}


def run(case, binary, root, prompt=None, stdin=None, timeout=40, **kw):
    args = case.argv(binary, prompt, **kw)
    feed = {"input": stdin if stdin is not None else b""} if prompt is None else {"stdin": subprocess.DEVNULL}
    return subprocess.run(args, capture_output=True, env=clean_env(root), timeout=timeout, **feed)


def pid_gone(pid):
    for _ in range(40):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.1)
    return False


def hold_pids(case):
    return [r["pid"] for r in case.observations() if r.get("kind") == "hold"]


def no_leftovers(case, label, planted=()):
    # Only entries the test itself planted may remain; nothing the launch created.
    expect(sorted(os.listdir(case.work)) == sorted(planted), f"{label}: working directory is not empty afterwards")
    expect(os.listdir(case.scratch) == [], f"{label}: private scratch directory left behind")
    for pid in hold_pids(case):
        expect(pid_gone(pid), f"{label}: orphaned child {pid}")


def expected_start(profile, model):
    if profile == "pi-rpc":
        return PI_FIXED + ["--provider", "openrouter", "--model", model], ["HOME", "TEMP", "TMP", "TMPDIR"]
    argv = ["acp"] + (["--model", model] if profile == "muse-acp" else [])
    env = ["HOME", "TMP", "TMPDIR"] + (["OPENCODE_CONFIG_CONTENT"] if profile == "opencode-acp" else [])
    return argv, sorted(env)


def expected_commands(profile, advertised):
    if profile == "pi-rpc":
        return ["get_state", "set_model", "prompt"]
    base = ["initialize", "session/new"]
    if advertised:
        base.append("session/set_model")
    return base + ["session/prompt"]


def check_success(label, case, done, prompt, advertised=None):
    profile = case.profile
    if advertised is None:
        advertised = bool(PROFILES[profile][1])
    ok = expect(done.returncode == 0, f"{label}: exit {done.returncode}, stderr={done.stderr[-400:]!r}")
    expect(done.stdout == (reply_text(prompt) + "\n").encode(), f"{label}: stdout {done.stdout[-80:]!r}")
    expect(b"noko protocol status profile=" + profile.encode() + b" stop=Completed" in done.stderr,
           f"{label}: no completed status line: {done.stderr[-300:]!r}")
    for secret in (b"secret-canary", b"sk-canary", str(case.exe).encode(), str(case.work).encode()):
        expect(secret not in done.stderr and secret not in done.stdout, f"{label}: leaked {secret!r}")
    rows = case.observations()
    starts = [r for r in rows if r["kind"] == "start"]
    if expect(len(starts) == 1, f"{label}: launched {len(starts)} times"):
        argv, env = expected_start(profile, case.model)
        expect(starts[0]["argv"] == argv, f"{label}: argv {starts[0]['argv']}")
        expect(starts[0]["env"] == env, f"{label}: environment {starts[0]['env']}")
        expect(starts[0]["cwd"] == str(case.work), f"{label}: cwd {starts[0]['cwd']}")
        for key in ("home", "tmp", "tmpdir"):
            expect(starts[0][key].startswith(str(case.scratch) + "/"),
                   f"{label}: {key} not under the private scratch root: {starts[0][key]}")
    expect(case.commands() == expected_commands(profile, advertised), f"{label}: commands {case.commands()}")
    prompts = [r for r in rows if r.get("name") in ("prompt", "session/prompt")]
    if expect(len(prompts) == 1, f"{label}: {len(prompts)} prompts"):
        data = prompt.encode("utf-8")
        expect(prompts[0]["sha"] == hashlib.sha256(data).hexdigest() and prompts[0]["size"] == len(data),
               f"{label}: prompt did not round-trip")
    for r in rows:
        if r.get("name") in ("set_model", "session/set_model"):
            expect(r["model"] == case.model, f"{label}: selected {r['model']}")
    if profile == "opencode-acp":
        cfg = [r for r in rows if r["kind"] == "opencode_config"]
        if expect(len(cfg) == 1, f"{label}: no opencode config"):
            parsed = json.loads(cfg[0]["config"])
            expect(parsed.get("model") == case.model and parsed.get("small_model") == case.model, f"{label}: config model")
            expect(parsed.get("permission", {}).get("*") == "ask", f"{label}: config permission")
    no_leftovers(case, label)
    return ok


def check_refused(label, case, done, code=2, planted=()):
    expect(done.returncode == code, f"{label}: exit {done.returncode} != {code}, stderr={done.stderr[-300:]!r}")
    expect(done.stdout == b"", f"{label}: stdout not empty")
    expect(not case.obs.exists(), f"{label}: the launcher ran for a refused request")
    expect(b"noko protocol status" not in done.stderr, f"{label}: status line without a dispatch")
    for secret in (b"secret-canary", b"sk-canary", str(case.exe).encode(), str(case.work).encode()):
        expect(secret not in done.stderr, f"{label}: diagnostic leaked {secret!r}")
    no_leftovers(case, label, planted)


def status_fields(done):
    m = re.search(rb"noko protocol status (.*)\n", done.stderr)
    fields = {}
    if m:
        for part in m.group(1).decode().split(" "):
            if "=" in part:
                k, v = part.split("=", 1)
                fields[k] = v
    return fields


def positive(binary, root, label):
    for profile, (model, options) in PROFILES.items():
        # Unicode and option-like literal prompt.
        prompt = "日本語 ü --help -- --protocol=x \"quoted\" `tick` $HOME\n  trailing  "
        case = Case(root, profile)
        check_success(f"{label} {profile} literal", case, run(case, binary, root, prompt=prompt), prompt)
        # Stdin, large and byte exact. ACP frames are bounded tighter than the input limit.
        size = 1_048_576 if profile == "pi-rpc" else 600_000
        big = ("é" + "x" * 61 + "\n") * (size // 64)
        case = Case(root, profile)
        check_success(f"{label} {profile} stdin", case, run(case, binary, root, stdin=big.encode("utf-8")), big)
        # Usage rendered before stdout of the final answer; field order of Claude and Codex.
        case = Case(root, profile, "usage")
        done = run(case, binary, root, prompt="usage", extra=["--usage"])
        check_success(f"{label} {profile} usage", case, done, "usage")
        counts = (b"cached=? total=42 reasoning=? window=?" if profile == "pi-rpc"
                  else b"cached=? total=? reasoning=? window=100")
        line = b"noko: " + profile.encode() + b" usage serial=1 input=7 output=3 " + counts + b" cost_usd=?"
        expect(line in done.stderr.splitlines(), f"{label} {profile} usage line: {done.stderr[-300:]!r}")
        case = Case(root, profile, "ok")
        done = run(case, binary, root, prompt="nousage", extra=["--usage"])
        check_success(f"{label} {profile} usage unknown", case, done, "nousage")
        line = (b"noko: " + profile.encode() +
                b" usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?")
        expect(line in done.stderr.splitlines(),
               f"{label} {profile} unknown usage kept distinct from zero: {done.stderr[-300:]!r}")
    # Both ACP wire versions, and models advertised by the two profiles that may omit them.
    for profile in ("cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"):
        case = Case(root, profile, "v1")
        check_success(f"{label} {profile} v1", case, run(case, binary, root, prompt="v1"), "v1")
    for profile in ("opencode-acp", "muse-acp"):
        case = Case(root, profile, "ok", "models")
        check_success(f"{label} {profile} models", case, run(case, binary, root, prompt="m"), "m", advertised=True)


def negative_args(binary, root, label):
    for profile, (model, _) in PROFILES.items():
        other = "muse-acp" if profile != "muse-acp" else "pi-rpc"
        mutations = {
            "unknown profile": dict(replace={"--protocol": "pi"}),
            "wrong grant vendor": dict(replace={"--grant-launcher": other}),
            "missing grant": dict(drop=["--grant-launcher"]),
            "missing executable": dict(drop=["--executable"]),
            "missing scratch": dict(drop=["--scratch-root"]),
            "missing workdir": dict(drop=["--workdir"]),
            "missing grant model": dict(drop=["--grant-model"]),
            "missing model": dict(drop=["--model"]),
            "model mismatch": dict(replace={"--grant-model": model + "x"}),
            "empty model": dict(replace={"--model": "", "--grant-model": ""}),
            "default sentinel": dict(replace={"--model": BAD_DEFAULT[profile], "--grant-model": BAD_DEFAULT[profile]}),
            # Only pi needs a provider/model shape; the ACP routes take any visible text.
            **({"slash model": dict(replace={"--model": "a//b", "--grant-model": "a//b"})} if profile == "pi-rpc" else {}),
            "alias model": dict(replace={"--model": "-" + model, "--grant-model": "-" + model}),
            "relative executable": dict(replace={"--executable": "peer"}),
            "unclean workdir": dict(replace={"--workdir": "PLACEHOLDER/../x"}),
            "effort none": dict(extra=["--effort", "none"]),
            "effort medium": dict(extra=["--effort", "medium"]),
            "home": dict(extra=["--home", "/tmp"]),
            "trusted profile": dict(extra=["--trusted-profile"]),
            "claude mix": dict(extra=["--claude", "/bin/true"]),
            "codex mix": dict(extra=["--codex", "/bin/true"]),
            "duplicate model": dict(extra=["--model", model]),
            "bad deadline": dict(extra=["--deadline-ms", "0"]),
            "unknown option": dict(extra=["--plugin", "x"]),
            "session reuse": dict(extra=["--session", "x"]),
        }
        for name, kw in mutations.items():
            case = Case(root, profile)
            kw = dict(kw)
            if kw.get("replace", {}).get("--workdir") == "PLACEHOLDER/../x":
                kw["replace"] = {"--workdir": str(case.work) + "/../x"}
            check_refused(f"{label} {profile} {name}", case, run(case, binary, root, prompt="x", **kw))
        # Filesystem identity: each of these fails after parsing and before any launch.
        case = Case(root, profile)
        (case.work / "stray").write_text("x")
        check_refused(f"{label} {profile} nonempty workdir", case, run(case, binary, root, prompt="x"), planted=("stray",))
        case = Case(root, profile)
        os.chmod(case.work, 0o755)
        check_refused(f"{label} {profile} public workdir", case, run(case, binary, root, prompt="x"))
        case = Case(root, profile)
        os.chmod(case.exe, 0o770)
        check_refused(f"{label} {profile} group writable launcher", case, run(case, binary, root, prompt="x"))
        case = Case(root, profile)
        os.chmod(case.exe, 0o600)
        check_refused(f"{label} {profile} non executable launcher", case, run(case, binary, root, prompt="x"))
        case = Case(root, profile)
        link = case.exe_dir / "link"
        os.symlink(case.exe, link)
        check_refused(f"{label} {profile} symlinked launcher", case, run(case, binary, root, prompt="x", replace={"--executable": str(link)}))
        case = Case(root, profile)
        check_refused(f"{label} {profile} launcher inside workdir", case,
                      run(case, binary, root, prompt="x", replace={"--executable": str(case.work / "peer")}))
        case = Case(root, profile)
        check_refused(f"{label} {profile} overlapping scratch", case,
                      run(case, binary, root, prompt="x", replace={"--scratch-root": str(case.work / "inner")}))
        case = Case(root, profile)
        check_refused(f"{label} {profile} two prompts", case, run(case, binary, root, prompt="x", extra=["--prompt-stdin"]))
        case = Case(root, profile)
        check_refused(f"{label} {profile} missing consent", case, run(case, binary, root, prompt="x", drop=["--authorize-launch"]))
    # Reuse of one grant is impossible on the command line: a second protocol is a duplicate option.
    case = Case(root, "pi-rpc")
    check_refused(f"{label} duplicate protocol", case, run(case, binary, root, prompt="x", extra=["--protocol", "pi-rpc"]))


def negative_wire(binary, root, label):
    for profile, (model, options) in PROFILES.items():
        # Malformed and truncated peers: no premature or partial answer.
        for scenario, codes in (("malformed", {1}), ("eof", {1}), ("empty", {1}), ("tool", {1, 3}),
                                ("model_reject", {1, 3}), ("exit_nonzero", {0, 1})):
            if scenario == "tool" and profile != "pi-rpc":
                continue
            if scenario == "model_reject" and profile in ("opencode-acp", "muse-acp"):
                continue  # these two send no selection unless the peer advertises models
            case = Case(root, profile, scenario)
            done = run(case, binary, root, prompt="wire")
            ran = case.observations()
            expect(done.returncode in codes, f"{label} {profile} {scenario}: exit {done.returncode}, {done.stderr[-300:]!r}")
            expect((done.returncode == 0) == (done.stdout == (reply_text("wire") + "\n").encode()),
                   f"{label} {profile} {scenario}: stdout {done.stdout!r} with exit {done.returncode}")
            if scenario in ("malformed", "eof", "empty"):
                expect(done.stdout == b"", f"{label} {profile} {scenario}: published text")
            expect(len([r for r in ran if r.get("name") in ("prompt", "session/prompt")]) <= 1,
                   f"{label} {profile} {scenario}: duplicate turn")
            if scenario == "model_reject":
                expect(not [r for r in ran if r.get("name") in ("prompt", "session/prompt")],
                       f"{label} {profile}: a prompt followed a rejected model selection")
            if scenario == "eof":
                expect(status_fields(done).get("unknown_outcome") == "true", f"{label} {profile} eof: uncertainty lost: {status_fields(done)}")
            expect(b"partial" not in done.stdout, f"{label} {profile} {scenario}: partial text published")
            no_leftovers(case, f"{label} {profile} {scenario}")
        # A denied request is blocked, never approved.
        case = Case(root, profile, "denied")
        done = run(case, binary, root, prompt="deny")
        expect(done.returncode in (1, 3), f"{label} {profile} denied: exit {done.returncode}, {done.stderr[-300:]!r}")
        expect(done.stdout == b"", f"{label} {profile} denied: stdout")
        no_leftovers(case, f"{label} {profile} denied")
        # Replies fragmented inside multibyte characters still yield the exact answer, once.
        case = Case(root, profile, "frag")
        done = run(case, binary, root, prompt="断片 ü fragment")
        expect(done.returncode == 0 and done.stdout == (reply_text("断片 ü fragment") + "\n").encode(),
               f"{label} {profile} frag: exit {done.returncode}, stdout {done.stdout!r}, {done.stderr[-300:]!r}")
        expect(len([r for r in case.observations() if r.get("name") in ("prompt", "session/prompt")]) == 1, f"{label} {profile} frag: turns")
        no_leftovers(case, f"{label} {profile} frag")
        # Late frames and a late second terminal never add a second turn.
        case = Case(root, profile, "late")
        done = run(case, binary, root, prompt="late")
        expect((done.returncode == 0) == (done.stdout == (reply_text("late") + "\n").encode()), f"{label} {profile} late")
        expect(len([r for r in case.observations() if r.get("name") in ("prompt", "session/prompt")]) == 1, f"{label} {profile} late: turns")
        no_leftovers(case, f"{label} {profile} late")
        # Invalid usage fails closed.
        case = Case(root, profile, "usage_bad")
        done = run(case, binary, root, prompt="bad", extra=["--usage"])
        expect(done.returncode != 0 and done.stdout == b"", f"{label} {profile} usage_bad: {done.returncode} {done.stdout!r}")
        no_leftovers(case, f"{label} {profile} usage_bad")
        # ACP profiles that need model selection refuse a peer that offers none.
        if profile in ("cursor-acp", "kiro-acp"):
            case = Case(root, profile, "no_models")
            done = run(case, binary, root, prompt="nm")
            expect(done.returncode in (1, 3) and done.stdout == b"", f"{label} {profile} no models: {done.returncode}")
            expect(not [r for r in case.observations() if r.get("name") == "session/prompt"], f"{label} {profile} prompted without selection")
            no_leftovers(case, f"{label} {profile} no_models")
        if profile in ("opencode-acp", "muse-acp"):
            case = Case(root, profile, "model_reject", "models")
            done = run(case, binary, root, prompt="mr")
            expect(done.returncode in (1, 3) and done.stdout == b"", f"{label} {profile} rejected selection: {done.returncode}")
            expect(not [r for r in case.observations() if r.get("name") == "session/prompt"], f"{label} {profile} prompted after rejected selection")
        if profile == "pi-rpc":
            for scenario in ("state_fail", "model_conflict", "prompt_failed", "handled"):
                case = Case(root, profile, scenario)
                done = run(case, binary, root, prompt="p")
                expect(done.returncode in (1, 3) and done.stdout == b"", f"{label} pi {scenario}: {done.returncode} {done.stdout!r}")
                expect(len([r for r in case.observations() if r.get("name") == "prompt"]) <= 1, f"{label} pi {scenario}: turns")
                no_leftovers(case, f"{label} pi {scenario}")
        # Deadline and slow exit: killed, reaped, no orphan.
        for scenario in ("hold", "stubborn"):
            case = Case(root, profile, scenario)
            started = time.time()
            done = run(case, binary, root, prompt="slow", extra=["--deadline-ms", "2000"], timeout=40)
            expect(done.returncode == 124, f"{label} {profile} {scenario}: exit {done.returncode}, {done.stderr[-300:]!r}")
            expect(done.stdout == b"", f"{label} {profile} {scenario}: stdout")
            expect(time.time() - started < 30, f"{label} {profile} {scenario}: not bounded")
            expect(len(hold_pids(case)) == 1, f"{label} {profile} {scenario}: peer did not reach the hold")
            no_leftovers(case, f"{label} {profile} {scenario}")
        # Cancellation by signal while a turn is in flight.
        case = Case(root, profile, "hold")
        proc = subprocess.Popen(case.argv(binary, "cancel me"), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=clean_env(root))
        for _ in range(200):
            if hold_pids(case) or proc.poll() is not None:
                break
            time.sleep(0.05)
        expect(bool(hold_pids(case)), f"{label} {profile} cancel: turn never started")
        proc.send_signal(signal.SIGINT)
        try:
            out, err = proc.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
            fail(f"{label} {profile} cancel: did not stop")
        expect(proc.returncode == 130 and out == b"", f"{label} {profile} cancel: exit {proc.returncode}, {err[-300:]!r}")
        expect(len([r for r in case.observations() if r.get("name") in ("prompt", "session/prompt")]) == 1, f"{label} {profile} cancel: turns")
        no_leftovers(case, f"{label} {profile} cancel")


def old_paths(binary, root, label):
    """Existing Claude and Codex contracts: help, refusals and the root registry."""
    env = clean_env(root)

    def go(*args, timeout=15):
        return subprocess.run([str(binary), *args], capture_output=True, env=env, stdin=subprocess.DEVNULL, timeout=timeout)

    help_run = go("ai", "run", "--help")
    expect(help_run.returncode == 0 and help_run.stderr == b"", f"{label} ai run --help")
    for token in (b"--protocol", b"--grant-launcher", b"--executable", b"--scratch-root", b"--grant-model",
                  b"--claude", b"--codex", b"--trusted-profile", b"--effort", b"pi-rpc", b"muse-acp", b"--usage"):
        expect(token in help_run.stdout, f"{label}: help lacks {token!r}")
    expect(go("ai", "--help").stdout.startswith(b"noko ai run:"), f"{label}: ai --help")
    root_help = go("--help")
    ids = re.findall(rb"^  (noko\.[-\w.]+)  ", root_help.stdout, re.M)
    expect(root_help.returncode == 0 and len(ids) == len(set(ids)) and ids.count(b"noko.ai.run") == 1, f"{label}: root registry {len(ids)}")
    expect(b"--protocol PROFILE" in root_help.stdout, f"{label}: root help lacks the protocol syntax")
    cases = [
        (["ai", "run", "--claude", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--", "x"], 2, b"launch not authorized"),
        (["ai", "run", "--authorize-launch", "--workdir", "/tmp", "--home", "/tmp", "--", "x"], 2, b"exactly one of --claude or --codex"),
        (["ai", "run", "--authorize-launch", "--claude", "/bin/true", "--codex", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--", "x"], 2, b"choose exactly one"),
        (["ai", "run", "--authorize-launch", "--codex", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--model", "m", "--", "x"], 2, b"--trusted-profile is required for Codex"),
        (["ai", "run", "--authorize-launch", "--claude", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--effort", "low", "--", "x"], 2, b"Codex options require --codex"),
        (["ai", "run", "--authorize-launch", "--claude", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--executable", "/bin/true", "--", "x"], 2, b"--grant-launcher"),
        (["ai", "run", "--authorize-launch", "--claude", "/bin/true", "--workdir", "/tmp", "--home", "/tmp", "--protocol", "pi-rpc", "--", "x"], 2, b"cannot be combined"),
    ]
    for args, code, text in cases:
        done = go(*args)
        expect(done.returncode == code and text in done.stderr and done.stdout == b"", f"{label}: old refusal {args[:4]} -> {done.returncode} {done.stderr[:200]!r}")


def main():
    work = Path(sys.argv[1]).resolve()
    binaries = [Path(p).resolve() for p in sys.argv[2:]]
    if not binaries:
        sys.exit("usage: check.py WORK_DIR NOKO_BINARY...")
    work.mkdir(parents=True, exist_ok=True)
    for index, binary in enumerate(binaries):
        label = f"[{binary.parent.name}]"
        root = Path(os.path.realpath(work)) / f"build{index}"
        root.mkdir(exist_ok=True)
        old_paths(binary, root, label)
        positive(binary, root, label)
        negative_args(binary, root, label)
        negative_wire(binary, root, label)
        print(f"{label} protocol routes checked", flush=True)
    if FAILURES:
        print(f"{len(FAILURES)} failures", file=sys.stderr)
        sys.exit(1)
    print(f"Protocol routes passed ({COUNTER[0]} private launchers)")


if __name__ == "__main__":
    main()
