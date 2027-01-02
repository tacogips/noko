#!/usr/bin/env python3
"""Real process checks of the monitored prompt turn on the production noko CLI.

    python -B tests/prompt_turns/check.py NOKO_BINARY WORK_DIRECTORY

Every command is a separate noko process. The only provider is fake_claude.py,
installed as an executable named `claude` and reached through a real launch
grant. Start counts, argv and stdin bytes come from the fixture's own record.
The expected stdin record is built here by an independent encoder. Offline: no
network, credential or user data.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
FAKE = (HERE / "fake_claude.py").read_text()
DEFAULT_MODEL = "fake-claude-default"
OTHER_MODEL = "claude-opus-5-6"
INPUT_CANARY = 'canary-input-"7a2c'
REPLACEMENT_CANARY = 'canary-repl-"9d4b'
REPLY_CANARY = "canary-reply-5e1f"
OVERFLOW_LINE = "[local handover: local overflow]\n"
REFUSAL_LINE = "[local handover: provider refusal]\n"
INPUT = ('say "hi" back\\slash\nnext\ttab\rcr \x01 é 日本 \U0001F600 ' + INPUT_CANARY + " ") + "x" * 160
REPLACEMENT = 'short "r" \\ \n\t\b\f\x01 é \U0001F600 ' + REPLACEMENT_CANARY

checked = 0
failures = []
outputs = []
stores = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def escaped(text):
    short = {'"': '\\"', "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\b": "\\b", "\f": "\\f"}
    return "".join(short.get(c) or ("\\u%04x" % ord(c) if ord(c) < 0x20 else c) for c in text)


def record_bytes(text):
    """The one stdin line the pinned driver writes for an empty system prompt."""
    line = ('{"type":"user","message":{"role":"user","content":[{"type":"text","text":"'
            + escaped(text) + '"}]}}\n')
    return line.encode("utf-8")


def size(text):
    return len(record_bytes(text))


def plan(text, agents=1):
    nodes = [{"id": "seed", "kind": "literal", "text": text}]
    steps = [{"id": "start", "nodeId": "seed"}]
    transitions = []
    previous = "start"
    for i in range(agents):
        nodes.append({"id": f"ag{i}", "kind": "agent"})
        steps.append({"id": f"work{i}", "nodeId": f"ag{i}"})
        transitions.append({"fromStepId": previous, "target": {"kind": "local", "toStepId": f"work{i}"}})
        previous = f"work{i}"
    return json.dumps({"format": "noko-local-v1", "id": "repair", "entryStepId": "start",
                       "nodes": nodes, "steps": steps, "transitions": transitions},
                      ensure_ascii=False, separators=(",", ":"))


class Case:
    count = 0

    def __init__(self, work, noko, label, script, text=INPUT, agents=1):
        Case.count += 1
        self.label = label
        self.noko = noko
        self.dir = work / f"{Case.count:02d}-{label}"
        self.record = self.dir / "record"
        self.wd = self.dir / "wd"
        self.home = self.wd / "home"
        self.store = self.dir / "store"
        for d in (self.dir, self.record, self.wd, self.home, self.store, self.dir / "bin"):
            d.mkdir(mode=0o700)
        stores.append(self.store)
        self.claude = self.dir / "bin" / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + FAKE.replace("__RECORD__", str(self.record)))
        self.claude.chmod(0o755)
        (self.record / "script.json").write_text(json.dumps(script))
        self.file = self.dir / "plan.json"
        self.file.write_text(plan(text, agents), encoding="utf-8")
        # The user's default, used only when a command omits --model.
        config = self.dir / ".noko" / "nokoapp"
        config.mkdir(mode=0o700, parents=True)
        os.chmod(self.dir / ".noko", 0o700)
        (config / "models.conf").write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={DEFAULT_MODEL}\n")
        os.chmod(config / "models.conf", 0o600)

    def grant(self, model=DEFAULT_MODEL):
        argv = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home)]
        return argv + (["--model", model] if model else [])

    def base(self, verb):
        return ["workflow", verb, "--store", str(self.store), "--run-id", "7"]

    def run_argv(self, limit, steps=8, ceiling=None, stall=30, model=DEFAULT_MODEL, extra=(), deadline=600000):
        argv = self.base("run") + ["--stall-seconds", str(stall), "--max-replacements", "1",
                                   "--max-steps", str(steps), "--deadline-ms", str(deadline),
                                   "--prompt-limit", str(limit)]
        if ceiling is not None:
            argv += ["--retry-step-ceiling", str(ceiling)]
        return argv + list(extra) + self.grant(model) + [str(self.file)]

    def repair_argv(self, text, head, rid=1, renew=None, model=DEFAULT_MODEL):
        path = self.dir / f"replacement-{len(list(self.dir.glob('replacement-*')))}"
        path.write_bytes(text.encode("utf-8"))
        argv = self.base("resume") + ["--retry-prompt", str(path), "--retry-id", str(rid), "--if-revision", str(head)]
        if renew is not None:
            argv += ["--renew-steps", str(renew)]
        return argv + self.grant(model)

    def cli(self, argv):
        r = subprocess.run([self.noko, *argv], capture_output=True, timeout=120, env={"PATH": "/usr/bin:/bin", "HOME": str(self.dir)})
        outputs.append(r.stdout + r.stderr)
        view = None
        if r.stdout.startswith(b"{"):
            view = json.loads(r.stdout)
        return r.returncode, view, r.stderr.decode("utf-8", "replace")

    def status(self):
        code, view, err = self.cli(self.base("status"))
        check(code == 0 and view is not None, f"{self.label}: status failed {code} {err}")
        return view or {}

    def starts(self):
        return len(list(self.record.glob("start-*")))

    def stdin(self, n):
        path = self.record / f"stdin-{n}"
        return path.read_bytes() if path.exists() else None

    def argv(self, n):
        path = self.record / f"argv-{n}.json"
        return json.loads(path.read_text()) if path.exists() else None

    def parked(self, result, starts):
        code, view, err = result
        phases = [a["phase"] for a in (view or {}).get("active", [])]
        check(code == 1 and phases == ["rejected"] and view["terminal"] is None,
              f"{self.label}: expected a parked turn, got {code} {view} {err}")
        check(self.starts() == starts, f"{self.label}: starts {self.starts()} want {starts}")
        return int((view or {}).get("revision", "0"))

    def accounting(self, highest, active, receipts):
        """Independent reopen: scheduler claims, attempt keys and receipts."""
        view = self.status()
        keys = [(a["key"][0], a["key"][4]) for a in view.get("active", [])]
        rows = [(r["key"][0], r["key"][4], r["disposition"]) for r in view.get("receipts", [])]
        got = (view.get("used"), view.get("highest_attempt"), keys, rows)
        # The one logical agent ticket keeps its single claim across the repair.
        check(got == ("2", highest, active, receipts), f"{self.label}: accounting {got}")

    def ended(self, result, code, cause, starts):
        got, view, err = result
        terminal = (view or {}).get("terminal") or {}
        check(got == code and terminal.get("cause") == cause,
              f"{self.label}: expected {cause} exit {code}, got {got} {view} {err}")
        check(self.starts() == starts, f"{self.label}: starts {self.starts()} want {starts}")

    def refused(self, argv, what, code_name=None):
        """A refused command starts nothing and selects no new revision."""
        before, starts = self.status(), self.starts()
        code, _, err = self.cli(argv)
        check(code != 0, f"{self.label}: {what} was accepted")
        if code_name:
            check(err.strip().endswith(": " + code_name), f"{self.label}: {what} reported {err!r} want {code_name}")
        after = self.status()
        check(self.starts() == starts, f"{self.label}: {what} started a process")
        check(after.get("digest") == before.get("digest"), f"{self.label}: {what} wrote history")


def success_and_models(work, noko):
    # The ordinary run gives the argv the prompt turn must reproduce.
    plain = Case(work, noko, "plain", ["ok"])
    argv = plain.base("run") + plain.grant(DEFAULT_MODEL) + [str(plain.file)]
    plain.ended(plain.cli(argv), 0, "succeeded", 1)
    for label, model, want in (("default-model", None, DEFAULT_MODEL), ("explicit-model", OTHER_MODEL, OTHER_MODEL)):
        c = Case(work, noko, label, ["ok"])
        c.ended(c.cli(c.run_argv(4000, model=model)), 0, "succeeded", 1)
        check(c.stdin(1) == record_bytes(INPUT), f"{label}: stdin differs from the measured record")
        got = c.argv(1) or []
        check("--model" in got and got[got.index("--model") + 1] == want, f"{label}: model in {got}")
        reference = [want if a == DEFAULT_MODEL else a for a in (plain.argv(1) or [])]
        check(got == reference, f"{label}: argv {got} differs from the ordinary launch {reference}")


def exact_boundary(work, noko):
    exact = size(INPUT)
    for label, limit, fits in (("below", exact - 1, False), ("equal", exact, True), ("above", exact + 1, True)):
        c = Case(work, noko, "bound-" + label, ["ok"])
        if fits:
            c.ended(c.cli(c.run_argv(limit)), 0, "succeeded", 1)
            check(len(c.stdin(1) or b"") == exact, f"bound-{label}: stdin length")
        else:
            c.parked(c.cli(c.run_argv(limit)), 0)


def local_recovery(work, noko):
    c = Case(work, noko, "local", ["ok"])
    limit = size(OVERFLOW_LINE + REPLACEMENT)
    check(limit < size(INPUT) - 1, "local: fixture sizes do not overflow")
    head = c.parked(c.cli(c.run_argv(limit)), 0)
    # One byte more after the handover line crosses the limit.
    c.refused(c.repair_argv(REPLACEMENT + "y", head), "a handover crossing the limit", "repair_too_large")
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 1)
    check(c.stdin(1) == record_bytes(OVERFLOW_LINE + REPLACEMENT), "local: repaired stdin differs")


def provider_recovery(work, noko):
    c = Case(work, noko, "provider", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    check(c.status().get("terminal", 0) is None, "provider: status closed the parked turn")
    c.accounting("2", [("2", "2")], [("1", "1", "success")])
    c.refused(c.base("resume") + c.grant(), "a plain resume", "unsupported")
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)
    check(c.stdin(2) == record_bytes(REFUSAL_LINE + REPLACEMENT), "provider: repaired stdin differs")
    check((c.argv(1) or 1) == (c.argv(2) or 2), "provider: the successor changed its argv")
    c.accounting("3", [], [("1", "1", "success"), ("2", "3", "success")])
    # A repeat is history. A changed or second request is refused.
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)
    c.refused(c.repair_argv(REPLACEMENT + " changed", head), "a changed repeat", "retry_conflict")
    c.refused(c.repair_argv(REPLACEMENT, head, rid=2), "a second repair", "retry_consumed")


def repeated_refusal(work, noko):
    c = Case(work, noko, "repeated", ["refuse", "refuse"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 1, "failed", 2)
    c.refused(c.repair_argv(REPLACEMENT + " again", head, rid=2), "a third attempt", "retry_consumed")


def denied_repairs(work, noko):
    c = Case(work, noko, "denied", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.refused(c.repair_argv(INPUT, head), "the same body", "repair_same_body")
    c.refused(c.repair_argv(INPUT + " longer", head), "a longer body", "repair_not_smaller")
    c.refused(c.repair_argv(" \n ", head), "a blank body", "invalid_input")
    c.refused(c.repair_argv("x" * 4096, head), "an oversized assembly", "invalid_input")
    c.refused(c.repair_argv(REPLACEMENT, head - 1), "a stale revision")
    c.refused(c.repair_argv(REPLACEMENT, head, renew=9), "an unused renewal", "repair_unused_renewal")
    c.refused(c.repair_argv(REPLACEMENT, head, model=OTHER_MODEL), "another model")
    argv = c.repair_argv(REPLACEMENT, head)
    argv.remove("--authorize-launch")
    c.refused(argv, "missing consent")
    # Every denial left the one repair available.
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)


def renewal(work, noko):
    c = Case(work, noko, "renewal", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000, steps=2, ceiling=3)), 1)
    c.refused(c.repair_argv(REPLACEMENT, head), "a depleted step limit", "repair_step_limit")
    c.refused(c.repair_argv(REPLACEMENT, head, renew=2), "an equal renewal", "repair_bad_renewal")
    c.refused(c.repair_argv(REPLACEMENT, head, renew=4), "an excessive renewal", "repair_bad_renewal")
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head, renew=3)), 0, "succeeded", 2)


def never_parks(work, noko):
    c = Case(work, noko, "truncated", ["truncate"])
    # Truncation holds no terminal receipt, so its effects may settle as unknown.
    code, view, err = c.cli(c.run_argv(4000))
    cause = ((view or {}).get("terminal") or {}).get("cause")
    check(code == 1 and cause in ("failed", "ambiguous"), f"truncated: {code} {view} {err}")
    check(c.starts() == 1, "truncated: retried")
    head = int(c.status().get("revision", "0"))
    c.refused(c.repair_argv(REPLACEMENT, head), "a repair after truncation")
    c = Case(work, noko, "crashed", ["fail"])
    code, view, err = c.cli(c.run_argv(4000))
    check(code != 0 and view is not None and view["terminal"] is not None, f"crashed: {code} {view} {err}")
    check(c.starts() == 1, "crashed: retried")
    c = Case(work, noko, "stalled", ["hold"])
    code, view, err = c.cli(c.run_argv(4000, stall=1))
    cause = ((view or {}).get("terminal") or {}).get("cause")
    check(code != 0 and cause in ("timeout", "ambiguous"), f"stalled: {code} {view} {err}")
    check(c.starts() == 1, "stalled: replaced")


def long_deadline(work, noko):
    # A run deadline above the turn cap stays usable: each turn is bounded apart.
    for label, deadline in (("cap", 300000), ("over-cap", 300001), ("day", 86399000)):
        c = Case(work, noko, "deadline-" + label, ["refuse", "ok"])
        head = c.parked(c.cli(c.run_argv(4000, deadline=deadline)), 1)
        c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)


def held_repair(noko, c, head):
    """Start the repair and wait until its held provider turn has its input."""
    running = subprocess.Popen([noko, *c.repair_argv(REPLACEMENT, head)], stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env={"PATH": "/usr/bin:/bin"})
    end = time.monotonic() + 30
    while c.stdin(2) is None and running.poll() is None and time.monotonic() < end:
        time.sleep(0.01)
    check(c.stdin(2) is not None, f"{c.label}: the repaired turn never started")
    return running


def finished(running):
    try:
        out, err = running.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        running.kill()
        out, err = running.communicate()
    outputs.append(out + err)
    view = json.loads(out) if out.startswith(b"{") else None
    return running.returncode, view, err.decode("utf-8", "replace")


def interrupted_repair(work, noko):
    # Busy cancel of the repaired turn: it closes once and never comes back.
    c = Case(work, noko, "cancel-repair", ["refuse", "hold"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    running = held_repair(noko, c, head)
    c.cli(c.base("cancel"))
    c.ended(finished(running), 130, "cancelled", 2)
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 130, "cancelled", 2)
    c.refused(c.repair_argv(REPLACEMENT, head, rid=2), "a second repair after cancel", "retry_consumed")

    # A stalled repaired turn is stopped under the sealed stall and not replaced.
    c = Case(work, noko, "stall-repair", ["refuse", "hold"])
    head = c.parked(c.cli(c.run_argv(4000, stall=3)), 1)
    code, view, err = finished(held_repair(noko, c, head))
    cause = ((view or {}).get("terminal") or {}).get("cause")
    check(code != 0 and cause in ("timeout", "ambiguous"), f"stall-repair: {code} {view} {err}")
    check(c.starts() == 2, "stall-repair: replaced")
    c.refused(c.repair_argv(REPLACEMENT, head, rid=2), "a repair after a stall", "retry_consumed")


def cancellation(work, noko):
    c = Case(work, noko, "cancel-parked", ["refuse"])
    c.parked(c.cli(c.run_argv(4000)), 1)
    code, view, err = c.cli(c.base("cancel"))
    check(code == 0 and view["terminal"]["cause"] == "cancelled", f"cancel-parked: {code} {view} {err}")
    head = int(c.status().get("revision", "0"))
    c.refused(c.repair_argv(REPLACEMENT, head), "a repair after cancel")

    c = Case(work, noko, "cancel-running", ["hold"])
    running = subprocess.Popen([noko, *c.run_argv(4000)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               env={"PATH": "/usr/bin:/bin"})
    end = time.monotonic() + 30
    while c.stdin(1) is None and time.monotonic() < end:
        time.sleep(0.01)
    check(c.stdin(1) is not None, "cancel-running: the fixture never started")
    c.cli(c.base("cancel"))
    try:
        out, err = running.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        running.kill()
        out, err = running.communicate()
    outputs.append(out + err)
    check(running.returncode == 130, f"cancel-running: exit {running.returncode} {out} {err}")
    check(c.status().get("terminal", {}).get("cause") == "cancelled", "cancel-running: not cancelled")
    check(c.starts() == 1, "cancel-running: resurrected")


def refused_before_creation(work, noko):
    def untouched(c, argv, code_want, what):
        code, _, err = c.cli(argv)
        check(code == code_want, f"{c.label}: {what} exit {code} want {code_want} {err}")
        check(c.starts() == 0 and not any(c.store.iterdir()), f"{c.label}: {what} created state or a process")

    c = Case(work, noko, "malformed", [])
    good = c.run_argv(4000)
    for flag, value in (("--prompt-limit", "0"), ("--prompt-limit", "04"), ("--prompt-limit", "262145"),
                        ("--deadline-ms", "0600000")):
        argv = list(good)
        argv[argv.index(flag) + 1] = value
        untouched(c, argv, 2, f"{flag} {value}")
    untouched(c, c.run_argv(4000, steps=8, ceiling=7), 2, "a ceiling below the limit")
    untouched(c, c.run_argv(4000, extra=("--retry-id", "1")), 2, "a repair flag on run")
    untouched(c, c.run_argv(4000, extra=("--allow-model", OTHER_MODEL)), 2, "an alternate model")
    argv = list(good)
    argv[argv.index("--home") + 1] = str(c.wd)
    untouched(c, argv, 2, "HOME equal to the workdir")
    argv = list(good)
    argv.remove("--authorize-launch")
    untouched(c, argv, 2, "missing consent")
    # Launch inputs the policy layer would refuse later are refused before any open.
    for flag, value in (("--home", str(c.home) + "/"), ("--home", str(c.wd) + "/../wd/home"),
                        ("--home", str(c.wd) + "-beside"), ("--home", str(c.dir)),
                        ("--workdir", str(c.wd) + "/."), ("--claude", str(c.dir) + "//bin/claude"),
                        ("--claude", "/" + "a" * 1023)):
        argv = list(good)
        argv[argv.index(flag) + 1] = value
        untouched(c, argv, 2, f"{flag} {value[-40:]}")
    untouched(c, c.run_argv(4000, model="bad model"), 2, "a bad model")
    untouched(c, good[:-1], 2, "a missing FILE")
    # A malformed repair opens nothing either.
    for what, argv in (("a zero retry id", c.repair_argv(REPLACEMENT, 4, rid=0)),
                       ("a zero revision", c.repair_argv(REPLACEMENT, 0)),
                       ("a zero renewal", c.repair_argv(REPLACEMENT, 4, renew=0)),
                       ("a ceiling on resume", c.base("resume") + ["--retry-step-ceiling", "4"] + c.grant())):
        untouched(c, argv, 2, what)
    two = Case(work, noko, "two-agents", [], agents=2)
    untouched(two, two.run_argv(4000), 1, "two agent steps")
    # The plan loader rejects a blank authored literal before opening the store.
    # A blank repair on an existing plan reaches prompt validation instead.
    for i, body in enumerate((" \n ", "\t", "\u3000", " ")):
        blank = Case(work, noko, f"blank-{i}", [], text=body)
        code, view, err = blank.cli(blank.run_argv(4000))
        check(code == 1 and view is None and err.strip() == "noko: workflow run: invalid_plan",
              f"{blank.label}: {code} {err}")
        check(blank.starts() == 0 and not any(blank.store.iterdir()), f"{blank.label}: created state or a process")


def forms(canary):
    return {canary.encode(), escaped(canary).encode()}


def leaks(blobs, canary):
    return any(form in blob for blob in blobs for form in forms(canary))


def privacy():
    """New records and reports carry no prompt or reply. `source` is the plan itself."""
    records = [p.read_bytes() for s in stores for p in s.rglob("*") if p.is_file() and p.name != "source"]
    everything = [p.read_bytes() for s in stores for p in s.rglob("*") if p.is_file()]
    check(len(records) > 0 and len(outputs) > 0, "privacy: nothing to scan")
    check(leaks(records + [b"x" + escaped(INPUT_CANARY).encode()], INPUT_CANARY), "privacy: the seeded leak was missed")
    check(not leaks(records, INPUT_CANARY), "privacy: input text in a record")
    check(not leaks(everything, REPLACEMENT_CANARY), "privacy: replacement text in the store")
    check(not leaks(everything, REPLY_CANARY), "privacy: refused output in the store")
    for canary in (INPUT_CANARY, REPLACEMENT_CANARY, REPLY_CANARY):
        check(not leaks(outputs, canary), f"privacy: {canary} in command output")


SCENARIOS = [
    success_and_models, exact_boundary, local_recovery, provider_recovery, repeated_refusal,
    denied_repairs, renewal, never_parks, cancellation, refused_before_creation,
    long_deadline, interrupted_repair,
]


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: check.py NOKO_BINARY WORK_DIRECTORY")
    noko = Path(sys.argv[1]).resolve(strict=True)
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="pt.", dir=Path(sys.argv[2]).resolve(strict=True))))
    done = 0
    for scenario in SCENARIOS:
        scenario(work, str(noko))
        done += 1
    privacy()
    print(f"prompt turns: scenarios={done} checked={checked} failures={len(failures)} work={work}", flush=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
