#!/usr/bin/env python3
"""Offline gate of the standalone local Cursor route of `noko ai run`.

usage: check.py WORK_DIR CHILD_BINARY CONSUMER_BINARY NOKO_BINARY [NOKO_BINARY ...]

Every case builds a private tree under WORK_DIR with a copy of the compiled
synthetic child, the three empty directories and the child's own launch record
beside the launcher. Nothing outside WORK_DIR is read or written. The child
records its argv, cwd, environment, stdin EOF and pid. No provider, account,
network or user data is involved.
"""
import fcntl
import os
import shutil
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

FAILURES = []
SENTINELS = ("SENTINEL-PAYLOAD", "/Users/someone", "sess-1", "sess-2")


def expect(cond, message):
    if not cond:
        FAILURES.append(message)
        print(f"FAIL: {message}", flush=True)


class Case:
    """One private tree: bin/launcher plus work, home and tmp, all empty and owner private."""

    counter = 0

    def __init__(self, root, child, scenario):
        Case.counter += 1
        self.root = Path(os.path.realpath(root)) / f"case{Case.counter}"
        self.root.mkdir(mode=0o700)
        self.bin = self.root / "bin"
        self.bin.mkdir(mode=0o700)
        self.exe = self.bin / "launcher"
        self.model = os.environ.get("NOKO_CURSOR_TEST_MODEL", f"{Path(child).name}-fixture")
        shutil.copy(child, self.exe)
        self.exe.chmod(0o755)
        self.work, self.home, self.tmp = (self.root / n for n in ("work", "home", "tmp"))
        for d in (self.work, self.home, self.tmp):
            d.mkdir(mode=0o700)
            d.chmod(0o700)
        self.set_scenario(scenario)

    def set_scenario(self, scenario):
        Path(f"{self.exe}.scenario").write_text(scenario)

    def launches(self):
        path = Path(f"{self.exe}.launches")
        return len(path.read_text().splitlines()) if path.exists() else 0

    def record(self):
        path = Path(f"{self.exe}.launch")
        if not path.exists():
            return None
        data = path.read_bytes()
        rec = {"args": [], "env": [], "cwd": None, "stdin_eof": None, "pid": None}
        at = 0
        while at < len(data):
            end = data.index(b"\n", at)
            head = data[at:end]
            if head.startswith(b"arg:"):
                n = int(head[4:])
                rec["args"].append(data[end + 1:end + 1 + n])
                at = end + 1 + n + 1
                continue
            key, _, value = head.partition(b":")
            if key == b"cwd":
                rec["cwd"] = value.decode()
            elif key == b"env":
                rec["env"].append(value.decode())
            elif key == b"stdin_eof":
                rec["stdin_eof"] = value == b"true"
            elif key == b"pid":
                rec["pid"] = int(value)
            at = end + 1
        return rec

    def argv(self, prompt="hello", model=None, usage=False, deadline=None, stdin=False):
        if model is None:
            model = self.model
        out = [
            "ai", "run", "--authorize-launch", "--cursor", str(self.exe), "--trusted-profile",
            "--workdir", str(self.work), "--home", str(self.home), "--tmp-dir", str(self.tmp),
            "--model", model, "--grant-model", model,
        ]
        if deadline is not None:
            out += ["--deadline-ms", str(deadline)]
        if usage:
            out.append("--usage")
        out += ["--prompt-stdin"] if stdin else ["--", prompt]
        return out


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # A zombie still answers; ask ps for its state.
    state = subprocess.run(["ps", "-o", "state=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(state) and not state.startswith("Z")


def wait_dead(pid, seconds=5.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if not alive(pid):
            return True
        time.sleep(0.05)
    return not alive(pid)


def run(binary, argv, stdin=b"", env_extra=None, timeout=60):
    env = {"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"], "NOKO_CANARY": "parent-secret"}
    if env_extra:
        env.update(env_extra)
    done = subprocess.run([binary, *argv], input=stdin, capture_output=True, timeout=timeout, env=env)
    return done.returncode, done.stdout, done.stderr.decode("utf-8", "replace")


def clean_diag(label, stderr, case, prompt="hello"):
    for marker in SENTINELS + (str(case.root), case.model, "parent-secret"):
        expect(marker not in stderr, f"{label}: diagnostics leak {marker!r}")
    if prompt and len(prompt) > 4:
        expect(prompt not in stderr, f"{label}: diagnostics leak the prompt")


def status_line(stderr):
    for text in stderr.splitlines():
        if text.startswith("noko cursor status "):
            return text
    return None


def success_case(label, binary, root, child):
    case = Case(root, child, "normal")
    code, out, err = run(binary, case.argv())
    expect(code == 0 and out == b"final answer\n", f"{label} ok: exit {code} stdout {out!r} {err[-300:]}")
    expect(case.launches() == 1, f"{label} ok: launches {case.launches()}")
    rec = case.record()
    expect(rec is not None, f"{label} ok: no launch record")
    if rec:
        want = [b"--print", b"--output-format", b"stream-json", b"--model", case.model.encode(), b"--", b"hello"]
        expect(rec["args"] == want, f"{label} ok: argv {rec['args']}")
        expect(rec["cwd"] == str(case.work), f"{label} ok: cwd {rec['cwd']}")
        expect(sorted(rec["env"]) == sorted([f"HOME={case.home}", f"TMPDIR={case.tmp}"]), f"{label} ok: env {rec['env']}")
        expect(rec["stdin_eof"] is True, f"{label} ok: stdin was not at EOF")
    line = status_line(err)
    expect(line is not None and "stop=Completed" in line and "publication=complete" in line, f"{label} ok: status {line}")
    for d in (case.work, case.home, case.tmp):
        expect(list(d.iterdir()) == [], f"{label} ok: {d.name} is not empty afterwards")
    clean_diag(f"{label} ok", err, case)


def prompt_forms(label, binary, root, child):
    prompts = ["--model $(touch x); `y` * ?", "--help", "-- -- --", "naïve ✓ 日本語", "line1\nline2", "a" * 5000]
    for text in prompts:
        case = Case(root, child, "normal")
        code, out, err = run(binary, case.argv(prompt=text))
        rec = case.record()
        expect(code == 0 and rec and rec["args"][-1] == text.encode() and rec["args"][-2] == b"--",
               f"{label} literal {text[:16]!r}: exit {code} args {rec and rec['args'][-2:]}")
        case = Case(root, child, "normal")
        code, out, err = run(binary, case.argv(stdin=True), stdin=text.encode())
        rec = case.record()
        expect(code == 0 and out == b"final answer\n" and rec and rec["args"][-1] == text.encode(),
               f"{label} stdin {text[:16]!r}: exit {code} {err[-200:]}")
        expect(rec and rec["stdin_eof"] is True, f"{label} stdin {text[:16]!r}: child stdin not EOF")


def stream_shapes(label, binary, root, child):
    for scenario in ("crlf_coalesced", "no_lf_final", "bytewise", "tool"):
        case = Case(root, child, scenario)
        code, out, err = run(binary, case.argv())
        expect(code == 0 and out == b"final answer\n", f"{label} {scenario}: exit {code} {out!r} {err[-200:]}")
        clean_diag(f"{label} {scenario}", err, case)


USAGE_FULL = "noko: cursor usage input=3 output=2 cached=1 total=5 reasoning=0 context_used=9 window=200000 cost_usd=0.500000000"
USAGE_ZERO = "noko: cursor usage input=0 output=0 cached=? total=? reasoning=? context_used=? window=? cost_usd=?"
USAGE_PART = "noko: cursor usage input=4 output=? cached=? total=? reasoning=? context_used=? window=? cost_usd=?"


def usage_cases(label, binary, root, child):
    for scenario, want in (("usage", USAGE_FULL), ("zero_usage", USAGE_ZERO), ("partial_usage", USAGE_PART)):
        case = Case(root, child, scenario)
        code, out, err = run(binary, case.argv(usage=True))
        expect(code == 0 and out == b"final answer\n", f"{label} {scenario}: exit {code}")
        expect(want in err.splitlines(), f"{label} {scenario}: usage line missing in {err[-400:]}")
        case = Case(root, child, scenario)
        code, out, err = run(binary, case.argv())
        expect(code == 0 and "cursor usage" not in err, f"{label} {scenario}: usage reported without --usage")
    # Honest absence: no usage object means every field is unknown, never zero.
    case = Case(root, child, "no_lf_final")
    code, out, err = run(binary, case.argv(usage=True))
    expect("noko: cursor usage input=? output=? cached=? total=? reasoning=? context_used=? window=? cost_usd=?" in err.splitlines(),
           f"{label} absent usage: {err[-300:]}")
    case = Case(root, child, "bad_usage")
    code, out, err = run(binary, case.argv(usage=True))
    expect(code == 1 and out == b"" and "cursor usage" not in err, f"{label} bad_usage: exit {code} {out!r}")


FAILING = (
    "no_terminal", "no_output", "blank", "unterminated", "malformed", "duplicate_key", "duplicate_result",
    "late_record", "error_then_success", "error_result", "error_record", "exit_after_result",
    "signal_after_result", "oversize", "early_exit", "conflict_id",
)


def failure_cases(label, binary, root, child):
    for scenario in FAILING:
        case = Case(root, child, scenario)
        code, out, err = run(binary, case.argv(usage=True), timeout=90)
        expect(code == 1 and out == b"", f"{label} {scenario}: exit {code} stdout {out!r}")
        line = status_line(err)
        expect(line is not None and "publication=skipped" in line and "stop=Completed" not in line,
               f"{label} {scenario}: status {line}")
        expect("cursor usage" not in err, f"{label} {scenario}: usage printed for a failed turn")
        expect(case.launches() == 1, f"{label} {scenario}: launches {case.launches()}")
        clean_diag(f"{label} {scenario}", err, case)
        rec = case.record()
        if rec and rec["pid"]:
            expect(wait_dead(rec["pid"]), f"{label} {scenario}: child {rec['pid']} survived")


def time_cases(label, binary, root, child):
    for scenario in ("silent", "ignore_term"):
        case = Case(root, child, scenario)
        start = time.monotonic()
        code, out, err = run(binary, case.argv(deadline=1500), timeout=60)
        took = time.monotonic() - start
        expect(code == 124 and out == b"", f"{label} {scenario}: exit {code} stdout {out!r}")
        expect(took < 20, f"{label} {scenario}: took {took:.1f}s")
        line = status_line(err)
        expect(line is not None and "stop=Timed_Out" in line, f"{label} {scenario}: status {line}")
        rec = case.record()
        expect(rec is not None and wait_dead(rec["pid"]), f"{label} {scenario}: child survived")
    # A result followed by a held pipe: group cleanup must reap the grandchild too.
    case = Case(root, child, "held_pipe")
    code, out, err = run(binary, case.argv(deadline=5000), timeout=60)
    grand = Path(f"{case.exe}.grandchild")
    if grand.exists():
        expect(wait_dead(int(grand.read_text())), f"{label} held_pipe: grandchild survived")
    # Floods stay bounded and publish nothing.
    for scenario in ("flood_lines", "trickle", "flood_empty"):
        case = Case(root, child, scenario)
        code, out, err = run(binary, case.argv(deadline=4000), timeout=60)
        expect(code in (1, 124) and out == b"", f"{label} {scenario}: exit {code} stdout {out!r}")
        rec = case.record()
        expect(rec is not None and wait_dead(rec["pid"]), f"{label} {scenario}: child survived")
    # Cancellation after spawn: SIGTERM to the CLI once the child recorded its launch.
    case = Case(root, child, "cancel")
    proc = subprocess.Popen([binary, *case.argv(deadline=60000)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env={"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"]})
    end = time.monotonic() + 20
    while time.monotonic() < end and not Path(f"{case.exe}.launches").exists():
        time.sleep(0.02)
    time.sleep(0.3)
    proc.send_signal(signal.SIGTERM)
    out, err = proc.communicate(timeout=30)
    expect(proc.returncode == 130 and out == b"", f"{label} cancel: exit {proc.returncode} stdout {out!r}")
    line = status_line(err.decode("utf-8", "replace"))
    expect(line is not None and "stop=Cancelled" in line, f"{label} cancel: status {line}")
    rec = case.record()
    expect(rec is not None and wait_dead(rec["pid"]), f"{label} cancel: child survived")


def expect_rejected(label, binary, case, argv, stdin=b"", code_want=2):
    code, out, err = run(binary, argv, stdin=stdin, timeout=30)
    expect(code == code_want and out == b"" and case.launches() == 0,
           f"{label}: exit {code} stdout {out!r} launches {case.launches()} {err[-200:]}")
    clean_diag(label, err, case, prompt="")
    return err


def path_change_cases(label, binary, root, child):
    for changed in (False, True):
        race = Case(root, child, "normal")
        read_end, write_end = os.pipe()
        try:
            with subprocess.Popen([binary, *race.argv(stdin=True, deadline=15000)],
                                  stdin=read_end, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env={"PATH": "/usr/bin:/bin", "HOME": str(race.root)}) as proc:
                try:
                    end = time.monotonic() + 10
                    while not fcntl.fcntl(read_end, fcntl.F_GETFL) & os.O_NONBLOCK:
                        if proc.poll() is not None or time.monotonic() >= end:
                            raise RuntimeError(f"{label} path change: missing stdin-read barrier")
                        time.sleep(0.01)
                    if changed:
                        old = race.work.stat()
                        sibling = race.root / "replacement"
                        sibling.mkdir(mode=0o700)
                        (sibling / "late").write_text("x")
                        sibling.replace(race.work)
                        if race.work.stat().st_ino == old.st_ino or (race.work / "late").read_text() != "x":
                            raise RuntimeError(f"{label} path change: directory substitution failed")
                    if os.write(write_end, b"hello") != len(b"hello"):
                        raise RuntimeError(f"{label} path change: short prompt write")
                    os.close(write_end)
                    write_end = None
                    out, err = proc.communicate(timeout=30)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.communicate()
            if changed:
                wanted = b"noko: error: the launcher grant does not match the filesystem\n"
                expect((proc.returncode, out, err) == (2, b"", wanted)
                       and race.launches() == 0 and race.record() is None,
                       f"{label} predispatch path change refusal: {(proc.returncode, out, err)}"
                       f" launches {race.launches()}")
            else:
                expect((proc.returncode, out) == (0, b"final answer\n") and race.launches() == 1
                       and race.record() is not None,
                       f"{label} unchanged path after stdin barrier: exit {proc.returncode}")
        finally:
            os.close(read_end)
            if write_end is not None:
                os.close(write_end)


def rejection_cases(label, binary, root, child):
    def fresh():
        return Case(root, child, "normal")

    def without(argv, flag, count=1):
        i = argv.index(flag)
        return argv[:i] + argv[i + 1 + count:]

    case = fresh()
    base = case.argv()
    expect_rejected(f"{label} no consent", binary, case, without(base, "--authorize-launch", 0))
    expect_rejected(f"{label} no trust", binary, case, without(base, "--trusted-profile", 0))
    expect_rejected(f"{label} no model", binary, case, without(base, "--model"))
    expect_rejected(f"{label} no grant model", binary, case, without(base, "--grant-model"))
    expect_rejected(f"{label} no tmp", binary, case, without(base, "--tmp-dir"))
    expect_rejected(f"{label} no home", binary, case, without(base, "--home"))
    expect_rejected(f"{label} no workdir", binary, case, without(base, "--workdir"))
    mismatch = list(base)
    mismatch[mismatch.index("--grant-model") + 1] = case.model + "-different"
    expect_rejected(f"{label} grant mismatch", binary, case, mismatch)
    for bad in ("", "-a", "a b", "a\tb", "a\x7f", "é", "a" * 257):
        expect_rejected(f"{label} model {bad[:8]!r}", binary, case, case.argv(model=bad))
    for bad in ("0", "01", "86399001", "-1", "1e3", ""):
        expect_rejected(f"{label} deadline {bad!r}", binary, case, case.argv() [:-2] + ["--deadline-ms", bad, "--", "x"])
    # Mixed selectors in either order, strays and duplicates.
    acp = ["--protocol", "cursor-acp", "--grant-launcher", "cursor-acp", "--executable", str(case.exe),
           "--scratch-root", str(case.tmp)]
    expect_rejected(f"{label} cursor then protocol", binary, case, base[:-2] + ["--protocol", "cursor-acp", "--", "x"])
    expect_rejected(f"{label} protocol then cursor", binary, case,
                    ["ai", "run", "--authorize-launch", *acp, "--cursor", str(case.exe), "--workdir", str(case.work),
                     "--model", case.model, "--grant-model", case.model, "--", "x"])
    expect_rejected(f"{label} cursor and claude", binary, case, base[:-2] + ["--claude", str(case.exe), "--", "x"])
    expect_rejected(f"{label} cursor and codex", binary, case, base[:-2] + ["--codex", str(case.exe), "--", "x"])
    expect_rejected(f"{label} effort", binary, case, base[:-2] + ["--effort", "low", "--", "x"])
    expect_rejected(f"{label} grant launcher", binary, case, base[:-2] + ["--grant-launcher", "cursor", "--", "x"])
    expect_rejected(f"{label} scratch", binary, case, base[:-2] + ["--scratch-root", str(case.tmp), "--", "x"])
    expect_rejected(f"{label} stray tmp", binary, case,
                    ["ai", "run", "--authorize-launch", "--claude", str(case.exe), "--workdir", str(case.work),
                     "--home", str(case.home), "--tmp-dir", str(case.tmp), "--", "x"])
    expect_rejected(f"{label} duplicate", binary, case, base[:-2] + ["--cursor", str(case.exe), "--", "x"])
    expect_rejected(f"{label} two prompts", binary, case, base[:-2] + ["--prompt-stdin", "--", "x"])
    expect_rejected(f"{label} extra prompt", binary, case, base + ["y"])
    # Paths: relative, aliases, nesting, nonempty, symlinks and writable launchers.
    expect_rejected(f"{label} relative exe", binary, case, base[:4] + ["launcher"] + base[5:])
    for key in ("--workdir", "--home", "--tmp-dir"):
        rel = list(base)
        rel[rel.index(key) + 1] = "relative"
        expect_rejected(f"{label} relative {key}", binary, case, rel)
        same = list(base)
        same[same.index(key) + 1] = str(case.exe.parent)
        expect_rejected(f"{label} launcher dir as {key}", binary, case, same)
    nested = fresh()
    inner = nested.work / "inner"
    inner.mkdir(mode=0o700)
    argv = nested.argv()
    argv[argv.index("--home") + 1] = str(inner)
    expect_rejected(f"{label} nested home", binary, nested, argv)
    for d in ("work", "home", "tmp"):
        busy = fresh()
        (getattr(busy, d) / "left-over").write_text("x")
        expect_rejected(f"{label} nonempty {d}", binary, busy, busy.argv())
        hidden = fresh()
        (getattr(hidden, d) / ".hidden").write_text("x")
        expect_rejected(f"{label} hidden {d}", binary, hidden, hidden.argv())
    for d in ("work", "home", "tmp"):
        linked = fresh()
        target = linked.root / f"real-{d}"
        target.mkdir(mode=0o700)
        shutil.rmtree(getattr(linked, d))
        os.symlink(target, getattr(linked, d))
        expect_rejected(f"{label} symlink {d}", binary, linked, linked.argv())
        loose = fresh()
        getattr(loose, d).chmod(0o755)
        expect_rejected(f"{label} open mode {d}", binary, loose, loose.argv())
    writable = fresh()
    writable.exe.chmod(0o775)
    expect_rejected(f"{label} group writable launcher", binary, writable, writable.argv())
    plain = fresh()
    plain.exe.chmod(0o644)
    expect_rejected(f"{label} not executable", binary, plain, plain.argv())
    alias = fresh()
    os.symlink(alias.exe, alias.bin / "alias")
    argv = alias.argv()
    argv[argv.index("--cursor") + 1] = str(alias.bin / "alias")
    expect_rejected(f"{label} launcher symlink", binary, alias, argv)
    missing = fresh()
    argv = missing.argv()
    argv[argv.index("--cursor") + 1] = str(missing.bin / "absent")
    expect_rejected(f"{label} missing launcher", binary, missing, argv)
    # Text: literal bytes cannot hold NUL, so stdin carries the bad forms.
    for name, data in (("invalid utf-8", b"\xff\xfe"), ("nul", b"a\x00b"), ("blank", b"  \n\t "), ("empty", b""),
                       ("oversize stdin", b"a" * (1_048_576 + 1))):
        text = fresh()
        expect_rejected(f"{label} stdin {name}", binary, text, text.argv(stdin=True), stdin=data)
    big = fresh()
    # macOS ARG_MAX is 1 MiB, so a literal above the 1 MiB text cap cannot reach exec.
    # The oversize stdin case covers that cap. This literal exceeds the request cap and fits ARG_MAX.
    expect_rejected(f"{label} literal over request cap", binary, big, big.argv(prompt="a" * 524288))
    # The request itself must fit before spawn: argv plus envp within 128 KiB.
    cap = 131072
    probe = fresh()
    fixed = 2 * 8
    for word in (str(probe.exe), "--print", "--output-format", "stream-json", "--model", probe.model, "--"):
        fixed += len(word.encode()) + 1 + 8
    for entry in (f"HOME={probe.home}", f"TMPDIR={probe.tmp}"):
        fixed += len(entry.encode()) + 1 + 8
    room = cap - fixed - 1 - 8
    over = fresh()
    expect_rejected(f"{label} request one over", binary, over, over.argv(prompt="a" * (room + 1)))
    exact = fresh()
    code, out, err = run(binary, exact.argv(prompt="a" * room))
    expect(code == 0 and exact.launches() == 1, f"{label} request at the limit: exit {code} {err[-200:]}")
    # Static rejection must not wait for stdin: a held-open pipe changes nothing.
    held = fresh()
    argv = held.argv(stdin=True)
    argv.remove("--authorize-launch")
    proc = subprocess.Popen([binary, *argv], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env={"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"]})
    try:
        proc.wait(timeout=10)
        expect(proc.returncode == 2 and held.launches() == 0, f"{label} held stdin: exit {proc.returncode}")
    except subprocess.TimeoutExpired:
        proc.kill()
        expect(False, f"{label} held stdin: the CLI waited for input after a static rejection")
    finally:
        proc.communicate()
    path_change_cases(label, binary, root, child)
    # Help and syntax errors read nothing and start nothing.
    for argv in (["ai", "run", "--help"], ["ai", "run", "--bogus"], ["ai", "run", "--cursor"]):
        proc = subprocess.Popen([binary, *argv], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env={"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"]})
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            expect(False, f"{label} {argv[-1]}: waited for stdin")
        finally:
            out, err = proc.communicate()
        if argv[-1] == "--help":
            expect(proc.returncode == 0 and b"--cursor" in out and b"--tmp-dir" in out and b"non-sensitive" in out,
                   f"{label} help: exit {proc.returncode}")
        else:
            expect(proc.returncode == 2, f"{label} {argv[-1]}: exit {proc.returncode}")
    # A bounded model name of exactly 256 bytes launches once.
    long_model = "m" * 256
    ok = fresh()
    code, out, err = run(binary, ok.argv(model=long_model))
    expect(code == 0 and ok.launches() == 1, f"{label} model of 256 bytes: exit {code}")


def acp_separation(label, binary, root, child):
    """The Cursor ACP profile keeps its route and never reaches the Cursor CLI argv."""
    case = Case(root, child, "normal")
    argv = ["ai", "run", "--authorize-launch", "--protocol", "cursor-acp", "--grant-launcher", "cursor-acp",
            "--executable", str(case.exe), "--workdir", str(case.work), "--scratch-root", str(case.tmp),
            "--model", case.model, "--grant-model", case.model, "--deadline-ms", "3000", "--", "hello"]
    code, out, err = run(binary, argv, timeout=60)
    line = [t for t in err.splitlines() if t.startswith("noko protocol status ")]
    expect(len(line) == 1 and "profile=cursor-acp" in line[0], f"{label} acp: status {line}")
    expect("noko cursor status" not in err, f"{label} acp: Cursor status on the ACP route")
    rec = case.record()
    if rec:
        expect(b"--print" not in rec["args"] and b"stream-json" not in rec["args"],
               f"{label} acp: the ACP route launched the Cursor CLI argv {rec['args']}")
    expect(case.launches() <= 1, f"{label} acp: launches {case.launches()}")


def consumer_cases(label, consumer, root, child):
    def probe(name, prompt="consumer prompt ✓"):
        case = Case(root, child, "normal")
        done = subprocess.run([consumer, name, str(case.exe), str(case.work), str(case.home), str(case.tmp), prompt],
                              capture_output=True, text=True, timeout=60, env={"HOME": str(case.root), "NOKO_PARENT_ONLY": "canary"})
        return case, done

    expected = {
        "ok": (["None 1 1 1", "Duplicate_Dispatch 0 0 0"], 1),
        # A route that is not Cursor reaches Miko with no driver and never launches.
        "acp_route": (["Invalid_Driver 0 0 0"], 0),
        "model_mismatch": (["Authorization_Mismatch 0 0 0"], 0),
        "model_colon": (["Invalid_Model 0 0 0"], 0),
        "effort": (["Unsupported_Feature 0 0 0"], 0),
        "tools": (["Tools_Unavailable 0 0 0"], 0),
        "feature": (["Unsupported_Feature 0 0 0"], 0),
        "system_prompt": (["Unsupported_Feature 0 0 0"], 0),
        "permission": (["Permission_Required 0 0 0"], 0),
        "untrusted": (["Unsupported_Feature 0 0 0"], 0),
        "blank": (["Invalid_Prompt 0 0 0"], 0),
        "cancelled": (["Cancelled 0 0 0"], 0),
        "foreign_route": (["Invalid_Driver 0 0 0"], 0),
        "limits": (["Invalid_Limits 0 0 0"], 0),
        "env": (["Environment_Not_Allowed 0 0 0"], 0),
        "path_changed": (["Authorization_Mismatch 0 0 0"], 0),
        "foreign_claude": (["Authorization_Mismatch 0 0 0"], 0),
        "foreign_codex": (["Authorization_Mismatch 0 0 0"], 0),
        "foreign_protocol": (["Invalid_Driver 0 0 0"], 0),
        "protocol_grant": (["Authorization_Mismatch 0 0 0"], 0),
    }
    for name, (lines, launches) in expected.items():
        case, done = probe(name)
        got = done.stdout.splitlines()
        expect(done.returncode == 0 and got == lines, f"{label} {name}: exit {done.returncode} {got} != {lines} {done.stderr[-300:]}")
        expect(case.launches() == launches, f"{label} {name}: launcher started {case.launches()} times, wanted {launches}")
    case, done = probe("spawn_failure", "x")
    # Approved contract: one attempted open counted before acquisition, no prompt,
    # and no close because no driver was ever held. Contrast: "ok" above is
    # "None 1 1 1" (a held driver is closed exactly once).
    expect(done.returncode == 0 and done.stdout.splitlines() == ["Driver_Rejected 1 0 0"],
           f"{label} spawn_failure: {done.stdout!r} {done.stderr[-300:]}")
    expect(case.launches() == 0, f"{label} spawn_failure: the real launcher ran")
    case, done = probe("faults", "x")
    expect(done.returncode == 0 and done.stdout.strip() == "faults ok", f"{label} faults: {done.stdout!r} {done.stderr[-300:]}")
    expect(case.launches() == 0, f"{label} faults: a launcher ran")
    case, done = probe("route_ids", "x")
    expect(done.returncode == 0 and done.stdout.split() == [str(i) for i in range(10)] + ["5", "9"],
           f"{label} route ids: {done.stdout!r}")


def main():
    work = Path(sys.argv[1]).resolve()
    child, consumer, binaries = sys.argv[2], sys.argv[3], sys.argv[4:]
    work.mkdir(parents=True, exist_ok=True)
    root = Path(os.path.realpath(work))
    consumer_cases("[consumer]", consumer, root, child)
    for binary in binaries:
        label = f"[{Path(binary).parent.name}]"
        for step in (success_case, prompt_forms, stream_shapes, usage_cases, failure_cases, time_cases,
                     rejection_cases, acp_separation):
            step(label, binary, root, child)
    if FAILURES:
        print(f"{len(FAILURES)} local Cursor checks failed", file=sys.stderr)
        sys.exit(1)
    print("Local Cursor route checks passed")


if __name__ == "__main__":
    main()
