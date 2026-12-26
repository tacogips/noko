#!/usr/bin/env python3
"""Phase 6 restart, fault and integrity checks of real noko processes.

    python -B tests/prompt_stress/check.py NOKO NOKO_DRIVER READER TYPED WORK_DIRECTORY

NOKO is the checked CLI, NOKO_DRIVER the same CLI built with
RUNHOST_DRIVER=true (test-only process cuts) and READER the native reader in
reader/. TYPED runs the public typed host entry and records store access.
"check.py --scan-logs LOG..." scans finished tool logs. The case helpers, the independent wire encoder and the ordinary
control scenarios are those of tests/prompt_turns/check.py. The provider is its
offline fixture, changed to claim its start marker on entry. Offline: no
network, credential or user data.
"""
import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("prompt_turns_check", HERE.parent / "prompt_turns" / "check.py")
turns = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(turns)

check = turns.check
size = turns.size
record_bytes = turns.record_bytes
OVERFLOW = turns.OVERFLOW_LINE
REFUSAL = turns.REFUSAL_LINE
REPLACEMENT = turns.REPLACEMENT
CREDENTIAL_CANARY = "canary-cred-3b8e"
DRIVER_EXIT = 42
WAIT_SECONDS = 60

# Every case this run must observe, independently of what the scenarios report.
MANIFEST = (
    ["control-" + n for n in ("success-models", "provider-recovery", "repeated-refusal", "interrupted-repair",
                              "cancellation", "never-parks", "long-deadline", "malformed", "denied-repairs",
                              "renewal")]
    + ["wire-escapes", "wire-handover-escapes", "initial-refusal-at-limit", "start-before-stdin"]
    + [f"local-bound-{d}" for d in ("below", "equal", "above")] + ["local-body-fits-handover-crosses"]
    + [f"provider-bound-{d}" for d in ("smaller", "equal", "larger")] + ["provider-larger-encoded"]
    + ["restart-history", "race-first", "race-swapped", "busy-cancel-damaged"]
    + ["integrity-parked", "integrity-completed", "legacy-repair", "monitored-repair"]
    + ["zero-replacements", "terminal-step-limit", "content-bounds", "changed-boot", "expired-deadline"]
    + ["cut-" + n for n in ("run-before-reserve", "run-after-reserve", "run-before-dispatch",
                            "run-after-dispatch", "run-seed-receipt", "run-agent-dispatch",
                            "retry-before-rename", "retry-after-ack", "retry-before-dispatch",
                            "retry-after-dispatch", "retry-after-receipt")]
    + ["cut-host-" + n for n in ("image", "pending", "renamed", "directory", "volume", "result", "lost-ack")]
    + ["cut-reopen", "fault-sync", "receipt-walk", "sealed-route", "typed-zero-open", "privacy"]
)

observed = []
sources = {}
streams = {"stdout": [], "stderr": []}
last_checked = 0


def done(name):
    """A case counts only when it asserted something."""
    global last_checked
    check(turns.checked > last_checked, f"{name}: no assertion ran")
    last_checked = turns.checked
    observed.append(name)
    print(f"case {name}", flush=True)


def complete(rows):
    return sorted(rows) == sorted(MANIFEST) and len(set(rows)) == len(rows)


def swap(text, old, new):
    if text.count(old) != 1:
        raise SystemExit(f"fixture site is missing: {old!r}")
    return text.replace(old, new)


def entry_fake(text):
    """Count a start before reading stdin and signal readiness after the records."""
    text = swap(text, "    raw = sys.stdin.buffer.read()\n    n = claim_start()\n",
                "    n = claim_start()\n"
                "    if os.path.exists(os.path.join(RECORD, f\"die-{n}\")):\n"
                "        sys.exit(9)\n"
                "    raw = sys.stdin.buffer.read()\n")
    argv_line = '    write_exclusive(f"argv-{n}.json", json.dumps(sys.argv[1:]).encode())\n'
    return swap(text, argv_line, argv_line +
                '    write_exclusive(f"exe-{n}", os.fsencode(sys.argv[0]))\n'
                '    write_exclusive(f"ready-{n}", b"1")\n')


def private_environment(self):
    """The command and its tools see only the fixture's private configuration."""
    env = {"PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": CREDENTIAL_CANARY}
    for name, keys in (("cli-cwd", ()), ("cli-home", ("HOME",)), ("cli-tmp", ("TMPDIR", "TMP", "TEMP"))):
        path = self.dir / name
        path.mkdir(mode=0o700, exist_ok=True)
        env.update({key: str(path) for key in keys})
    # The user's default for a command that omits --model, as in prompt_turns.
    config = self.dir / "cli-home" / ".noko" / "nokoapp"
    if not (config / "models.conf").exists():
        config.mkdir(mode=0o700, parents=True, exist_ok=True)
        (self.dir / "cli-home" / ".noko").chmod(0o700)
        config.chmod(0o700)
        (config / "models.conf").write_bytes((self.dir / ".noko" / "nokoapp" / "models.conf").read_bytes())
        (config / "models.conf").chmod(0o600)
    return env


def private_cli(self, argv, binary=None, extra=None):
    sources.setdefault(self.store, self.file.read_bytes())
    env = private_environment(self)
    env.update(extra or {})
    r = subprocess.run([binary or self.noko, *argv], capture_output=True, timeout=120, env=env,
                       cwd=self.dir / "cli-cwd")
    capture(r.stdout, r.stderr)
    view = json.loads(r.stdout) if r.stdout.startswith(b"{") else None
    return r.returncode, view, r.stderr.decode("utf-8", "replace")


def capture(stdout, stderr):
    turns.outputs.append(stdout + stderr)
    streams["stdout"].append(stdout)
    streams["stderr"].append(stderr)


def finished(running):
    try:
        stdout, stderr = running.communicate(timeout=WAIT_SECONDS)
    except subprocess.TimeoutExpired:
        running.kill()
        running.communicate(timeout=5)
        raise
    capture(stdout, stderr)
    view = json.loads(stdout) if stdout.startswith(b"{") else None
    return running.returncode, view, stderr.decode("utf-8", "replace")


class Run:
    def __init__(self, work, noko, driver, reader, typed):
        self.work, self.noko, self.driver, self.reader, self.typed = work, noko, driver, reader, typed

    def case(self, label, script, text=turns.INPUT):
        c = turns.Case(self.work, self.noko, label, script, text=text)
        sources[c.store] = c.file.read_bytes()
        return c

    def read(self, c, receipts=None):
        """A fresh process verifies the store through the public host."""
        env = private_environment(c)
        if receipts is not None:
            env["RH_PROMPT_RECEIPTS"] = "1"
        r = subprocess.run([self.reader, str(c.store)], capture_output=True, timeout=120, env=env, cwd=c.dir)
        capture(r.stdout, r.stderr)
        if receipts is not None:
            receipts.extend(r.stderr.decode().splitlines())
        check(r.returncode == 0, f"{c.label}: reader {r.returncode} {r.stderr!r}")
        return json.loads(r.stdout) if r.returncode == 0 else {}


def tree(root):
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()}


def host_dir(c):
    return c.store / "h-0000000000000007"


def wait_ready(c, n, running):
    """Condition: the fixture closed its records. A bounded wait, never an assumption."""
    path = c.record / f"ready-{n}"
    end = time.monotonic() + WAIT_SECONDS
    while not path.exists() and running.poll() is None and time.monotonic() < end:
        time.sleep(0.01)
    check(path.exists(), f"{c.label}: start {n} never signalled readiness")


def release(c, n):
    (c.record / f"release-{n}").write_bytes(b"1")


def stop(c, running):
    if running.poll() is None:
        release(c, 2)
    try:
        running.communicate(timeout=WAIT_SECONDS)
    except subprocess.TimeoutExpired:
        running.kill()
        running.communicate(timeout=5)
        raise


def spawn(c, argv):
    return subprocess.Popen([c.noko, *argv], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=private_environment(c), cwd=c.dir)


def controls(run):
    for name, scenario in (("success-models", turns.success_and_models),
                           ("provider-recovery", turns.provider_recovery),
                           ("repeated-refusal", turns.repeated_refusal),
                           ("interrupted-repair", turns.interrupted_repair),
                           ("cancellation", turns.cancellation), ("never-parks", turns.never_parks),
                           ("long-deadline", turns.long_deadline), ("malformed", turns.refused_before_creation),
                           ("denied-repairs", turns.denied_repairs), ("renewal", turns.renewal)):
        scenario(run.work, run.noko)
        done("control-" + name)


def wire(run):
    text = ('q"uote back\\slash \b\f\n\r\t \x01\x0b\x1f\x7f  keep  é日本 \u2028\u2029 \U0001F600 '
            + turns.INPUT_CANARY)
    c = run.case("wire", ["ok"], text)
    c.ended(c.cli(c.run_argv(size(text))), 0, "succeeded", 1)
    got = c.stdin(1)
    check(got == record_bytes(text), "wire: stdin differs")
    check(got is not None and got.endswith(b"}\n") and got.count(b"\n") == 1, "wire: not exactly one final LF")
    # The comparator rejects each independently mutated expectation.
    for what, other in (("no LF", record_bytes(text)[:-1]), ("a second LF", record_bytes(text) + b"\n"),
                        ("an unescaped tab", record_bytes(text).replace(b"\\t", b"\t")),
                        ("a short escape", record_bytes(text).replace(b"\\u000b", b"\\v")),
                        ("a handover", record_bytes(OVERFLOW + text))):
        check(other != got, f"wire: the comparator accepts {what}")
    done("wire-escapes")

    repair = 'r "q" \\ \b\f\n\r\t \x0b \u2028 \U0001F600'
    old = "z" * 700
    c = run.case("wire-handover", ["refuse", "ok"], old)
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.ended(c.cli(c.repair_argv(repair, head)), 0, "succeeded", 2)
    check(c.stdin(2) == record_bytes(REFUSAL + repair), "wire-handover: stdin differs")
    check(c.stdin(2) != record_bytes(OVERFLOW + repair), "wire-handover: the other handover matches")
    view = run.read(c)
    check(view.get("successor_frame") == size(REFUSAL + repair), f"wire-handover: receipt length {view}")
    check(view.get("parent_frame") == size(old), f"wire-handover: parent length {view}")
    done("wire-handover-escapes")

    c = run.case("initial-at-limit", ["refuse"], old)
    c.parked(c.cli(c.run_argv(size(old))), 1)
    view = run.read(c)
    check(view.get("rejection") == "Provider_Refusal" and view.get("parent_frame") == size(old),
          f"initial-at-limit: {view}")
    done("initial-refusal-at-limit")

    c = run.case("early-death", [])
    (c.record / "die-1").write_bytes(b"1")
    code, view, err = c.cli(c.run_argv(4000))
    check(code != 0 and c.starts() == 1 and c.stdin(1) is None, f"early-death: {code} {c.starts()} {err}")
    head = int(c.status().get("revision", "0"))
    c.refused(c.repair_argv(REPLACEMENT, head), "a repair after an early death")
    done("start-before-stdin")


def boundaries(run):
    old = "x" * 600
    frame = size(OVERFLOW + REPLACEMENT)
    for name, delta in (("below", -1), ("equal", 0), ("above", 1)):
        c = run.case("local-" + name, ["ok"], old)
        head = c.parked(c.cli(c.run_argv(frame + delta)), 0)
        if delta < 0:
            c.refused(c.repair_argv(REPLACEMENT, head), "a repair above the limit", "repair_too_large")
            view = run.read(c)
            check(view.get("phase") == "Parked" and view.get("charged") == 0, f"local-{name}: {view}")
        else:
            c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 1)
            check(c.stdin(1) == record_bytes(OVERFLOW + REPLACEMENT), f"local-{name}: stdin differs")
            view = run.read(c)
            check(view.get("successor_frame") == frame and view.get("charged") == 1, f"local-{name}: {view}")
        done("local-bound-" + name)

    c = run.case("local-body-fits", ["ok"], old)
    head = c.parked(c.cli(c.run_argv(size(REPLACEMENT))), 0)
    c.refused(c.repair_argv(REPLACEMENT, head), "a body that fits without its handover", "repair_too_large")
    done("local-body-fits-handover-crosses")

    old = "z" * 400
    base = size(REFUSAL)
    for name, delta in (("smaller", -1), ("equal", 0), ("larger", 1)):
        c = run.case("provider-" + name, ["refuse", "ok"], old)
        head = c.parked(c.cli(c.run_argv(4000)), 1)
        body = "y" * (size(old) + delta - base)
        check(size(REFUSAL + body) == size(old) + delta, f"provider-{name}: fixture size")
        if delta < 0:
            c.ended(c.cli(c.repair_argv(body, head)), 0, "succeeded", 2)
            check(c.stdin(2) == record_bytes(REFUSAL + body), f"provider-{name}: stdin differs")
        else:
            c.refused(c.repair_argv(body, head), f"a {name} frame", "repair_not_smaller")
        done("provider-bound-" + name)

    c = run.case("provider-encoded", ["refuse"], old)
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.refused(c.repair_argv("\x01" * 100, head), "a shorter body with a larger frame", "repair_not_smaller")
    done("provider-larger-encoded")


def restart_history(run):
    c = run.case("history", ["refuse", "hold"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    parked = run.read(c)
    check(parked.get("phase") == "Parked" and parked.get("charged") == 0 and parked.get("launches") == 1
          and parked.get("revision") == head, f"history: parked {parked}")
    argv = c.repair_argv(REPLACEMENT, head)
    replacement = Path(argv[argv.index("--retry-prompt") + 1])
    running = spawn(c, argv)
    try:
        wait_ready(c, 2, running)
        # The frozen bytes were issued. A later change of the file is not read.
        replacement.write_bytes(b"changed after the snapshot")
        release(c, 2)
        c.ended(turns.finished(running), 0, "succeeded", 2)
    finally:
        stop(c, running)
    replacement.write_bytes(REPLACEMENT.encode("utf-8"))
    check(c.stdin(2) == record_bytes(REFUSAL + REPLACEMENT), "history: issued bytes changed")
    check(c.argv(1) is not None and c.argv(1) == c.argv(2), "history: the successor changed its argv")
    after = run.read(c)
    check(after.get("phase") == "Retried" and after.get("charged") == 1 and after.get("launches") == 2,
          f"history: settled {after}")
    check(after.get("terminal") == "Succeeded" and after.get("blocked") == "false", f"history: end {after}")
    check(after.get("scheduler_used") == parked.get("scheduler_used"), "history: a second scheduler claim")
    check(after.get("parent_attempt") == parked.get("parent_attempt")
          and after.get("successor_attempt") == after.get("parent_attempt", 0) + 1
          and after.get("successor_step") == after.get("parent_step")
          and after.get("successor_serial") == after.get("parent_serial"), f"history: keys {after}")
    check(after.get("parked_revision") == head and after.get("retried_revision") == head + 1
          and after.get("retry_id") == 1 and after.get("retry_head") == head, f"history: revisions {after}")
    status = c.status()
    check(int(status.get("revision", "0")) == after.get("revision"), "history: status and reader differ")
    code, view, err = c.cli(argv)
    check(code == 0 and view is not None and c.starts() == 2, f"history: repeat {code} {err}")
    c.refused(c.repair_argv(REPLACEMENT + " changed", head), "a changed repeat", "retry_conflict")
    c.refused(c.repair_argv(REPLACEMENT, head, rid=2), "another request", "retry_consumed")
    c.refused(c.repair_argv(REPLACEMENT, head, model=turns.OTHER_MODEL), "a repeat under another grant")
    unconsented = [a for a in argv if a != "--authorize-launch"]
    c.refused(unconsented, "a repeat without consent")
    check(run.read(c).get("digest") == after.get("digest"), "history: reopening changed the history")
    done("restart-history")


def race(run):
    first, second = REPLACEMENT, REPLACEMENT + " other"
    for name, winner, other in (("first", first, second), ("swapped", second, first)):
        c = run.case("race-" + name, ["refuse", "hold"])
        head = c.parked(c.cli(c.run_argv(4000)), 1)
        running = spawn(c, c.repair_argv(winner, head))
        losers = (("identical", winner, 1), ("conflicting", other, 1), ("distinct", winner, 2))
        try:
            wait_ready(c, 2, running)
            # The winner holds its provider turn, so every caller here overlaps it.
            for what, text, rid in losers:
                code, _, err = c.cli(c.repair_argv(text, head, rid=rid))
                check(code != 0 and "busy" in err, f"race-{name}: {what} during the turn: {code} {err}")
                check(running.poll() is None, f"race-{name}: the winner was not live")
            check(c.starts() == 2, f"race-{name}: starts {c.starts()}")
            release(c, 2)
            c.ended(turns.finished(running), 0, "succeeded", 2)
        finally:
            stop(c, running)
        c.ended(c.cli(c.repair_argv(winner, head)), 0, "succeeded", 2)
        c.refused(c.repair_argv(other, head), "the conflicting loser", "retry_conflict")
        c.refused(c.repair_argv(winner, head, rid=2), "the distinct loser", "retry_consumed")
        view = run.read(c)
        check(view.get("charged") == 1 and view.get("launches") == 2, f"race-{name}: {view}")
        check(c.stdin(2) == record_bytes(REFUSAL + winner), f"race-{name}: the wrong input was issued")
        done("race-" + name)


# Byte widths and offsets from runstore's prompt framing and receipt codecs.
HEADER_BYTES, FRAME_BYTES, SEAL_BYTES = 144, 3136, 80
BODY_START, RECEIPT_START, DIGEST_START = 14, 1056, 3104
REQUEST_OP, START_REQUEST = 402, 3


def digest(data):
    return hashlib.sha256(data).digest()


def selected_frames(c):
    """Read one selected image and verify its structure and digest chain."""
    blob = (c.store / "0000000000000007/journal").read_bytes()
    header, seal = blob[:HEADER_BYTES], blob[-SEAL_BYTES:]
    rev = int.from_bytes(seal[8:16], "little")
    if (rev < 1 or header[:8] != b"NOKORUN1" or seal[:8] != b"NOKOEND1"
            or len(blob) != HEADER_BYTES + (rev - 1) * FRAME_BYTES + SEAL_BYTES):
        raise AssertionError(f"{c.label}: invalid selected journal shape")
    journal = digest(header[:112])
    if journal != header[112:] or digest(seal[:48]) != seal[48:]:
        raise AssertionError(f"{c.label}: invalid selected header or seal")
    receipt_digest = (host_dir(c) / "prompt").read_bytes()[-32:]
    rows = []
    for number in range(2, rev + 1):
        start = HEADER_BYTES + (number - 2) * FRAME_BYTES
        frame = blob[start:start + FRAME_BYTES]
        body, receipt = frame[BODY_START:RECEIPT_START], frame[RECEIPT_START:DIGEST_START]
        linked_rev = int.from_bytes(receipt[82:90], "little")
        if (frame[:8] != b"NOKOPRC1" or receipt[:8] != b"NOKOPRR1" or linked_rev != number
                or receipt[90:186] != journal + receipt_digest + digest(body)):
            raise AssertionError(f"{c.label}: invalid receipt links at revision {number}")
        next_journal = digest(journal + frame[:DIGEST_START])
        if frame[DIGEST_START:] != next_journal:
            raise AssertionError(f"{c.label}: invalid frame digest at revision {number}")
        next_receipt = digest(receipt)
        rows.append((number, receipt[REQUEST_OP], journal, receipt_digest, digest(body), next_receipt, next_journal))
        journal, receipt_digest = next_journal, next_receipt
    if journal != seal[16:48]:
        raise AssertionError(f"{c.label}: selected seal disagrees with the frames")
    return rows


def owner_settled(c, running, parked_revision):
    """The held successor's Start must already be in the selected history."""
    end = time.monotonic() + WAIT_SECONDS
    while running.poll() is None and time.monotonic() < end:
        if any(rev > parked_revision and request == START_REQUEST for rev, request, *_ in selected_frames(c)):
            return
        time.sleep(0.01)
    raise AssertionError(f"{c.label}: no committed successor Start while the worker was held")


def damaged_cancel(run):
    c = run.case("cancel-damaged", ["refuse", "hold"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    parked = run.read(c)
    image = host_dir(c) / f"i-{parked['image']}"
    saved = image.read_bytes()
    running = spawn(c, c.repair_argv(REPLACEMENT, head))
    try:
        wait_ready(c, 2, running)
        owner_settled(c, running, head)
        image.write_bytes(saved[:-1])
        try:
            code, _, err = c.cli(c.base("cancel"))
            check(code != 0, f"cancel-damaged: a damaged history was accepted: {err}")
            check(not (host_dir(c) / "cancel").exists(), "cancel-damaged: a marker was placed")
            check(running.poll() is None, "cancel-damaged: the owner was not live")
        finally:
            image.write_bytes(saved)
        code, _, err = c.cli(c.base("cancel"))
        check(code == 0, f"cancel-damaged: restored cancel failed: {code} {err}")
        check((host_dir(c) / "cancel").exists(), "cancel-damaged: restored cancel placed no marker")
        release(c, 2)
        c.ended(turns.finished(running), 130, "cancelled", 2)
    finally:
        stop(c, running)
    done("busy-cancel-damaged")


def damage_every_file(run, c, head):
    """Each selected file, damaged alone, refuses every entry point unchanged."""
    good = run.read(c)
    files = [c.store / "0000000000000007" / "journal"] + sorted(p for p in host_dir(c).iterdir() if p.is_file())
    images = [p for p in files if p.name.startswith("i-")]
    check({"journal", "binding", "prompt", "source"} <= {p.name for p in files} and len(images) >= 2,
          f"{c.label}: incomplete inventory {[p.name for p in files]}")
    for path in files:
        saved = path.read_bytes()
        flipped = bytearray(saved)
        flipped[len(flipped) // 2] ^= 0xff
        variants = [("removed", None), ("truncated", saved[:-1]), ("flipped", bytes(flipped))]
        if path in images:
            # A valid image of the same run under the wrong name.
            other = next(p for p in images if p.read_bytes() != saved)
            variants.append(("substituted", other.read_bytes()))
        for what, data in variants:
            label = f"{c.label}: {what} {path.name[:12]}"
            if data is None:
                path.unlink()
            else:
                path.write_bytes(data)
            before, starts = tree(c.store), c.starts()
            for verb, argv in (("status", c.base("status")), ("resume", c.base("resume") + c.grant()),
                               ("repair", c.repair_argv(REPLACEMENT, head)), ("cancel", c.base("cancel"))):
                code, _, _ = c.cli(argv)
                check(code != 0, f"{label}: {verb} accepted it")
            check(tree(c.store) == before and c.starts() == starts, f"{label}: a refusal wrote or started")
            path.write_bytes(saved)
            path.chmod(0o600)
        check(run.read(c).get("digest") == good.get("digest"), f"{c.label}: restoring {path.name[:12]} failed")
    debris = host_dir(c) / ("i-" + "0" * 64)
    debris.write_bytes(b"unselected")
    debris.chmod(0o600)
    check(run.read(c).get("digest") == good.get("digest"), f"{c.label}: unselected debris mattered")


def integrity(run):
    c = run.case("integrity-parked", ["refuse"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    damage_every_file(run, c, head)
    done("integrity-parked")

    c = run.case("integrity-completed", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)
    damage_every_file(run, c, head)
    done("integrity-completed")

    for name, flags in (("legacy-repair", []), ("monitored-repair", ["--stall-seconds", "30",
                                                                    "--max-replacements", "1"])):
        # No canary: the store layout of older runs is not this lane's subject.
        c = run.case(name, ["ok"], "plain historical input")
        argv = c.base("run") + flags + c.grant(turns.DEFAULT_MODEL) + [str(c.file)]
        c.ended(c.cli(argv), 0, "succeeded", 1)
        before = tree(c.store)
        status = c.status()
        code, _, err = c.cli(c.repair_argv(REPLACEMENT, int(status.get("revision", "1"))))
        check(code != 0, f"{name}: an explicit repair was accepted")
        check(tree(c.store) == before and c.starts() == 1, f"{name}: the refusal wrote or started")
        check(c.status().get("digest") == status.get("digest"), f"{name}: historical read changed")
        done(name)


def limits(run):
    c = run.case("zero-replacements", ["refuse"])
    argv = c.run_argv(4000, steps=2, ceiling=3)
    argv[argv.index("--max-replacements") + 1] = "0"
    head = c.parked(c.cli(argv), 1)
    c.refused(c.repair_argv(REPLACEMENT, head), "no allowance", "repair_allowance")
    c.refused(c.repair_argv(REPLACEMENT, head, renew=3), "no allowance with renewal", "repair_allowance")
    check(run.read(c).get("charged") == 0, "zero-replacements: charged")
    done("zero-replacements")

    c = run.case("step-limit", ["ok"])
    code, _, err = c.cli(c.run_argv(4000, steps=1, ceiling=6))
    ended = run.read(c)
    check(code != 0 and ended["terminal"] == "Step_Limit" and ended["charged"] == 0
          and c.starts() == 0, f"step-limit: {code} {err} {ended}")
    c.refused(c.repair_argv(REPLACEMENT, ended["revision"], renew=6), "a terminal step limit")
    check(run.read(c) == ended and c.starts() == 0, "step-limit: a denied repair changed the history")
    done("terminal-step-limit")

    c = run.case("content", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    c.refused(c.repair_argv("a\x00b", head), "a NUL", "invalid_input")
    argv = c.repair_argv("placeholder", head)
    Path(argv[argv.index("--retry-prompt") + 1]).write_bytes(b"bad \xff utf8")
    c.refused(argv, "malformed UTF-8", "invalid_input")
    fits = "x" * (4096 - len(REFUSAL.encode()))
    c.refused(c.repair_argv(fits + "x", head), "4097 assembled bytes", "invalid_input")
    code, _, err = c.cli(c.repair_argv(fits, head))
    check(code != 0 and err.strip().endswith((": repair_not_smaller", ": repair_too_large")),
          f"content: 4096 assembled bytes reported {err!r}")
    check(run.read(c).get("charged") == 0 and c.starts() == 1, "content: a denial charged or started")
    c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)
    done("content-bounds")

    c = run.case("boot", ["refuse"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    before = run.read(c)
    code, _, err = c.cli(c.repair_argv(REPLACEMENT, head), binary=run.driver, extra={"RH_FAKE_BOOT": "1"})
    check(code != 0 and "clock" in err, f"boot: {code} {err}")
    check(run.read(c).get("digest") == before.get("digest") and c.starts() == 1, "boot: wrote or started")
    done("changed-boot")

    c = run.case("expired", ["refuse"])
    began = time.monotonic()
    head = c.parked(c.cli(c.run_argv(4000, stall=1, deadline=4000)), 1)
    # The deadline is original and monotonic: wait it out, then repair.
    time.sleep(max(0.0, began + 6.0 - time.monotonic()))
    code, _, err = c.cli(c.repair_argv(REPLACEMENT, head))
    check(code != 0, f"expired: {code} {err}")
    view = run.read(c)
    check(view.get("charged") == 0 and view.get("retry_id") == 0 and c.starts() == 1, f"expired: {view}")
    done("expired-deadline")


def blocked_after_cut(run, c, starts):
    """Nothing but an explicit repair of an unspent park may start again."""
    before = run.read(c)
    c.refused(c.base("resume") + c.grant(), "a plain resume after a cut")
    check(c.starts() == starts, f"{c.label}: redispatched")
    return before


def cut(c, run, argv, point, variable="RH_CRASH_POINT"):
    code, _, err = c.cli(argv, binary=run.driver, extra={variable: point})
    check(code == DRIVER_EXIT, f"{c.label}: the cut {point} was not hit: {code} {err}")
    scan_stores([c.store], c.label)


def run_cuts(run):
    # The exact revision is fixed for the first records of a run.
    for name, point, revision in (("run-before-reserve", "prompt_before_rename:reserve", 1),
                                  ("run-after-reserve", "prompt_after_ack:reserve", 2),
                                  ("run-before-dispatch", "prompt_before_rename:dispatch", 2),
                                  ("run-after-dispatch", "prompt_after_ack:dispatch", 3),
                                  ("run-seed-receipt", "after_receipt_commit:1", None),
                                  ("run-agent-dispatch", "after_dispatch:2", None)):
        c = run.case(name, ["refuse"])
        cut(c, run, c.run_argv(4000), point)
        check(c.starts() == 0, f"{name}: a process started")
        view = blocked_after_cut(run, c, 0)
        check(view.get("phase") == "None" and view.get("charged") == 0 and view.get("terminal") == "None",
              f"{name}: {view}")
        if revision is not None:
            check(view.get("revision") == revision, f"{name}: revision {view.get('revision')} want {revision}")
        c.refused(c.repair_argv(REPLACEMENT, view.get("revision", 1)), "a repair of an unparked run")
        code, closed, err = c.cli(c.base("cancel"))
        check(code == 0 and closed is not None and c.starts() == 0, f"{name}: cancel {code} {err}")
        done("cut-" + name)


def retry_cuts(run):
    for name, point in (("retry-before-rename", "prompt_before_rename:retry"),
                        ("retry-after-ack", "prompt_after_ack:retry"),
                        ("retry-before-dispatch", "prompt_before_rename:dispatch"),
                        ("retry-after-dispatch", "after_dispatch:1"),
                        ("retry-after-receipt", "after_receipt_commit:1")):
        c = run.case(name, ["refuse", "ok"])
        head = c.parked(c.cli(c.run_argv(4000)), 1)
        parked = run.read(c)
        argv = c.repair_argv(REPLACEMENT, head)
        cut(c, run, argv, point)
        starts = 2 if name == "retry-after-receipt" else 1
        check(c.starts() == starts, f"{name}: starts {c.starts()} want {starts}")
        view = run.read(c)
        if name == "retry-before-rename":
            check(view.get("digest") == parked.get("digest") and view.get("charged") == 0
                  and view.get("phase") == "Parked", f"{name}: not the old prefix {view}")
            c.ended(c.cli(argv), 0, "succeeded", 2)
        else:
            check(view.get("phase") == "Retried" and view.get("charged") == 1, f"{name}: {view}")
            if name in ("retry-after-ack", "retry-before-dispatch"):
                check(view.get("revision") == head + 1 and view.get("blocked") == "true", f"{name}: {view}")
            if name == "retry-after-receipt":
                # The successor's result closed the run: a plain resume is history.
                check(view.get("terminal") == "Succeeded", f"{name}: {view}")
                c.ended(c.cli(c.base("resume") + c.grant()), 0, "succeeded", starts)
            else:
                blocked_after_cut(run, c, starts)
            code, repeated, err = c.cli(argv)
            check(repeated is not None and c.starts() == starts, f"{name}: repeat {code} {err}")
            c.refused(c.repair_argv(REPLACEMENT + " changed", head), "a changed repeat", "retry_conflict")
            c.refused(c.repair_argv(REPLACEMENT, head, rid=2), "another request", "retry_consumed")
            check(run.read(c).get("digest") == view.get("digest"), f"{name}: history changed")
        done("cut-" + name)


def host_cuts(run):
    cases = (
        ("image", "prompt_after_image", "RH_CRASH_POINT", "retry"),
        ("pending", "prompt_pending_synced", "RH_CUT_EXIT", "old"),
        ("renamed", "select_renamed", "RH_CUT_EXIT", "retry"),
        ("directory", "select_directory", "RH_CUT_EXIT", "retry"),
        ("volume", "select_volume", "RH_CUT_EXIT", "retry"),
        ("result", "prompt_after_result", "RH_CRASH_POINT", "result"),
        ("lost-ack", "prompt_after_ack:complete", "RH_CRASH_POINT", "complete"),
    )
    for name, point, variable, expected in cases:
        c = run.case("cut-host-" + name, ["refuse", "ok"])
        head = c.parked(c.cli(c.run_argv(4000)), 1)
        parked = run.read(c)
        argv = c.repair_argv(REPLACEMENT, head)
        cut(c, run, argv, point, variable)
        view = run.read(c)
        starts = 2 if expected in ("result", "complete") else 1
        check(c.starts() == starts, f"{name}: expected {starts} starts, got {c.starts()}")
        check(run.read(c) == view, f"{name}: reopening changed the selected prefix")
        if expected == "old":
            check(view == parked, f"{name}: expected the old parked prefix: {view}")
            c.ended(c.cli(argv), 0, "succeeded", 2)
            final = run.read(c)
            c.ended(c.cli(argv), 0, "succeeded", 2)
            check(run.read(c) == final, f"{name}: repeated repair changed history")
        else:
            check(view["phase"] == "Retried" and view["charged"] == 1 and view["digest"] != parked["digest"],
                  f"{name}: expected one selected retry: {view}")
            if expected == "retry":
                check(view["revision"] == head + 1 and view["blocked"] == "true" and view["terminal"] == "None",
                      f"{name}: successor unexpectedly selected: {view}")
            elif expected == "result":
                frames = selected_frames(c)
                check(view["revision"] > head + 1 and view["terminal"] == "None"
                      and any(rev > head and req == START_REQUEST for rev, req, *_ in frames),
                      f"{name}: expected a selected Start with unsettled completion: {view}")
                check(bool(list(host_dir(c).glob("r-*"))), f"{name}: result was not staged")
            else:
                check(view["revision"] > head + 1 and view["terminal"] == "Succeeded", f"{name}: {view}")
                c.ended(c.cli(c.base("resume") + c.grant()), 0, "succeeded", 2)
            code, repeated, err = c.cli(argv)
            check(repeated is not None and c.starts() == starts, f"{name}: repeat {code} {err}")
            check(run.read(c) == view, f"{name}: history-only repeat changed the prefix")
        done("cut-host-" + name)

    c = run.case("cut-reopen", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    argv = c.repair_argv(REPLACEMENT, head)
    cut(c, run, argv, "select_renamed", "RH_CUT_EXIT")
    selected = run.read(c)
    cut(c, run, argv, "prompt_after_reopen")
    check(run.read(c) == selected and c.starts() == 1 and selected["revision"] == head + 1
          and selected["phase"] == "Retried" and selected["charged"] == 1, f"reopen: {selected}")
    code, repeated, err = c.cli(argv)
    check(repeated is not None and c.starts() == 1 and run.read(c) == selected, f"reopen repeat {code} {err}")
    done("cut-reopen")


def fault_sync(run):
    for point in ("prompt_sync", "select_sync"):
        c = run.case(point, ["refuse", "ok"])
        head = c.parked(c.cli(c.run_argv(4000)), 1)
        parked = run.read(c)
        argv = c.repair_argv(REPLACEMENT, head)
        code, _, err = c.cli(argv, binary=run.driver, extra={"RH_FAULT_POINT": point})
        check(code not in (0, DRIVER_EXIT) and c.starts() == 1, f"{point}: {code} {err}")
        view = run.read(c)
        if point == "prompt_sync":
            check(view == parked, f"{point}: pending failure selected a record")
            c.ended(c.cli(argv), 0, "succeeded", 2)
        else:
            check("unknown" in err and view["digest"] != parked["digest"] and view["revision"] == head + 1
                  and view["charged"] == 1 and view["phase"] == "Retried", f"{point}: {err} {view}")
            code, repeated, err = c.cli(argv)
            check(repeated is not None and c.starts() == 1 and run.read(c) == view, f"repeat {point}: {code} {err}")
    done("fault-sync")


def complete_receipt_walk(rows, expected):
    return rows == expected


def receipt_walk(run):
    c = run.case("receipt-walk", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    for phase in ("Parked", "Retried"):
        rows = []
        view = run.read(c, rows)
        frames = selected_frames(c)
        expected = [" ".join(("prompt-receipt", str(rev), *(d.hex() for d in (journal, prior, record, current))))
                    for rev, _, journal, prior, record, current, _ in frames]
        check(len(expected) == view["revision"] - 1 and frames[-1][-1].hex() == view["digest"],
              f"{phase}: reader and selected head disagree")
        check(complete_receipt_walk(rows, expected), f"{phase}: incomplete or disordered receipt walk")
        for altered in (rows[:-1], rows[::-1], rows + rows[:1]):
            check(not complete_receipt_walk(altered, expected), f"{phase}: accepted an altered receipt walk")
        check(view["phase"] == phase, f"{phase}: {view}")
        if phase == "Parked":
            c.ended(c.cli(c.repair_argv(REPLACEMENT, head)), 0, "succeeded", 2)
        else:
            check(view["terminal"] == "Succeeded", f"receipt walk: {view}")
    done("receipt-walk")


def sealed_route(run):
    c = run.case("sealed-route", ["refuse", "ok"])
    head = c.parked(c.cli(c.run_argv(4000)), 1)
    decoy = c.dir / "decoy"
    decoy.mkdir(mode=0o700)
    executable = decoy / "claude"
    executable.write_text(f"#!/bin/sh\necho unexpected > '{decoy}/start'\nexit 1\n")
    executable.chmod(0o700)
    env = private_environment(c)
    config = Path(env["HOME"]) / ".noko/nokoapp/models.conf"
    original = config.read_bytes()
    sealed_model = next(line[5:] for line in original.decode().splitlines() if line.startswith("user="))
    changed = sealed_model + "-alternate"
    config.write_bytes(original.replace(sealed_model.encode(), changed.encode()))
    try:
        c.refused(c.repair_argv(REPLACEMENT, head, model=changed), "a substituted grant")
        check(c.starts() == 1, "sealed-route: the alternate grant started a provider")
        argv = c.repair_argv(REPLACEMENT, head, model=sealed_model)
        c.ended(c.cli(argv, extra={"PATH": f"{decoy}:/usr/bin:/bin", "ANTHROPIC_MODEL": changed}), 0, "succeeded", 2)
        check(c.argv(2) == c.argv(1) and (c.record / "exe-2").read_bytes() == (c.record / "exe-1").read_bytes(),
              "sealed-route: the two launches used different executable or argv")
        check(not (decoy / "start").exists() and run.read(c)["terminal"] == "Succeeded",
              "sealed-route: a decoy started or the original route did not finish")
    finally:
        config.write_bytes(original)
    done("sealed-route")


def typed_zero_open(run):
    variants = ("valid", "grant", "window", "profile", "progress", "operation", "limit", "grammar")
    for name in variants:
        c = run.case("typed-" + name, ["refuse"])
        access = c.dir / "access.log"
        env = {**private_environment(c), "RH_ACCESS_LOG": str(access)}
        args = c.run_argv(200)[2:]
        if name == "grammar":
            args = [*args, "--prompt-limit", "0"]
        result = subprocess.run([run.typed, name, *args], cwd=c.dir, env=env, capture_output=True, timeout=120)
        capture(result.stdout, result.stderr)
        check(result.returncode == 0, f"typed {name}: {result.returncode} {result.stdout!r} {result.stderr!r}")
        evidence = access.read_bytes()
        rows = evidence.decode().splitlines()
        check(evidence.endswith(b"\n") and len(rows) >= 2 and rows[0] == "start"
              and rows[-1] == f"done\t{len(rows) - 2}", f"typed {name}: incomplete access evidence")
        calls = [line.split("\t", 1) for line in rows[1:-1]]
        check(all(len(item) == 2 and "?" not in item[1] for item in calls), f"typed {name}: malformed access record")
        opened = sum(op == "open" and (path == str(c.store) or path.startswith(str(c.store) + "/"))
                     for op, path in calls)
        snapshots = re.match(rb"^snapshots (\d+) ", result.stdout)
        check(snapshots is not None and int(snapshots[1]) == (1 if name == "valid" else 0),
              f"typed {name}: unexpected snapshots {result.stdout!r}")
        check(opened > 0 if name == "valid" else opened == 0, f"typed {name}: {opened} store opens")
        check(c.starts() == 0, f"typed {name}: a provider started")
    done("typed-zero-open")


def forms(canary):
    return turns.forms(canary) | {json.dumps(canary)[1:-1].encode()}


def hits(blobs, canary):
    """(sink, offset) of every raw or escaped occurrence."""
    return [(sink, blob.find(form)) for sink, blob in blobs for form in forms(canary) if form in blob]


def store_blobs(stores):
    blobs, plans = [], []
    for store in stores:
        for name, data in tree(store).items():
            row = (f"{store.parent.name}/{name}", data)
            if name == "h-0000000000000007/source" and store in sources and data == sources[store]:
                plans.append(row)
            else:
                if name == "h-0000000000000007/source" and store in sources:
                    check(False, f"privacy: {store.parent.name} source differs from its plan")
                blobs.append(row)
    return blobs, plans


def scan_stores(stores, label):
    blobs, plans = store_blobs(stores)
    check(len(blobs) > 0, f"{label}: nothing to scan")
    for canary in (turns.INPUT_CANARY, turns.REPLACEMENT_CANARY, turns.REPLY_CANARY, CREDENTIAL_CANARY):
        # The plan itself holds the authored input and nothing else.
        searched = blobs if canary == turns.INPUT_CANARY else blobs + plans
        found = hits(searched, canary)
        check(not found, f"{label}: a canary in the store at {found[:3]}")


def privacy(run):
    scan_stores(turns.stores, "privacy")
    outputs = [(f"output-{i}", blob) for i, blob in enumerate(turns.outputs)]
    argvs = [(f"{p.parent.parent.name}/{p.name}", p.read_bytes()) for p in run.work.glob("*/record/argv-*.json")]
    check(len(outputs) > 0 and len(argvs) > 0, "privacy: empty evidence")
    for canary in (turns.INPUT_CANARY, turns.REPLACEMENT_CANARY, turns.REPLY_CANARY, CREDENTIAL_CANARY):
        for form in forms(canary):
            check(len(hits([("seed", b"x" + form)], canary)) > 0, "privacy: a seeded leak was missed")
        for sink, blobs in (("output", outputs), ("argv", argvs)):
            found = hits(blobs, canary)
            check(not found, f"privacy: a canary in {sink} at {found[:3]}")
    store, _ = store_blobs(turns.stores)
    samples = [("store file", store[0][1]), ("argv record", argvs[0][1])]
    for sink, seen in streams.items():
        check(len(seen) > 0, f"privacy: no dedicated {sink} observations")
        samples.append((sink, b"\n".join(seen)))
    sink_controls(samples)
    done("privacy")


def sink_controls(sinks):
    for sink, blob in sinks:
        for canary in (turns.INPUT_CANARY, turns.REPLACEMENT_CANARY, turns.REPLY_CANARY, CREDENTIAL_CANARY):
            if hits([(sink, blob)], canary):
                raise SystemExit(f"scan-sinks: unseeded {sink} contains a canary")
            for form in forms(canary):
                corrupted = [(sink, blob + b"\n" + form)]
                if not any(found == sink for found, _ in hits(corrupted, canary)):
                    raise SystemExit(f"scan-sinks: missed seeded {sink}")


def log_bytes(blobs):
    if not blobs or any(not blob.endswith(b"\n") for _, blob in blobs):
        raise ValueError("log scan: missing, empty or unterminated evidence")
    return blobs


def scan_logs(paths):
    """The complete tool logs, scanned after their writers have exited."""
    blobs = log_bytes([(Path(p).name, Path(p).read_bytes()) for p in paths])
    for canary in (turns.INPUT_CANARY, turns.REPLACEMENT_CANARY, turns.REPLY_CANARY, CREDENTIAL_CANARY):
        if not all(hits([("seed", b"x" + form)], canary) for form in forms(canary)):
            raise SystemExit("log scan: a seeded leak was missed")
        found = hits(blobs, canary)
        if found:
            raise SystemExit(f"log scan: a canary at {found[:3]}")
    sink_controls(blobs)
    try:
        log_bytes([("unterminated", b"line")])
    except ValueError:
        pass
    else:
        raise SystemExit("scan-sinks: an unterminated log passed")
    print(f"prompt stress logs clean: {len(blobs)}", flush=True)
    print("case scan-sinks", flush=True)
    return 0


def main():
    if sys.argv[1:2] == ["--scan-logs"]:
        return scan_logs(sys.argv[2:])
    if len(sys.argv) != 6:
        raise SystemExit("usage: check.py NOKO NOKO_DRIVER READER TYPED WORK_DIRECTORY")
    noko, driver, reader, typed = (str(Path(a).resolve(strict=True)) for a in sys.argv[1:5])
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="ps.", dir=Path(sys.argv[5]).resolve(strict=True))))
    turns.FAKE = entry_fake(turns.FAKE)
    turns.Case.cli = private_cli
    turns.finished = finished
    run = Run(work, noko, driver, reader, typed)
    for scenario in (controls, wire, boundaries, restart_history, race, damaged_cancel, integrity, limits,
                     run_cuts, retry_cuts, host_cuts, fault_sync, receipt_walk, sealed_route, typed_zero_open, privacy):
        scenario(run)
    # The comparator itself must reject a partial, a duplicated and an extra row.
    check(not complete(MANIFEST[:-1]) and not complete(MANIFEST + MANIFEST[:1])
          and not complete(MANIFEST + ["extra"]), "manifest comparator accepts a bad inventory")
    check(complete(observed), f"inventory differs: missing {sorted(set(MANIFEST) - set(observed))}"
          f" extra {sorted(set(observed) - set(MANIFEST))} observed {len(observed)}")
    print(f"prompt stress: cases={len(observed)} checked={turns.checked} failures={len(turns.failures)} work={work}",
          flush=True)
    return 1 if turns.failures else 0


if __name__ == "__main__":
    sys.exit(main())
