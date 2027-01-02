#!/usr/bin/env python3
"""Historical profile reads through the real noko CLI.

usage: history_check.py ABSOLUTE_PATH_TO_NOKO ABSOLUTE_PATH_TO_DRIVER_NOKO

Offline only. Scratch writers make the earlier records. Every read is compared
with the writer's own output and every refusal with a full store inventory.
Earlier records are read by a scratch reader that knows the synthetic earlier
model. Controls on current records run the original binaries.
"""
import fcntl
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import time

import check
import history_fixtures as hf
import sources
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ensure = check.check
BIN = check.BIN
ERROR = r"noko: workflow {verb}: [a-z_0-9]+\n"


def inventory(root):
    out = {}
    for p in sorted([root, *root.rglob("*")]):
        s = p.lstat()
        data = os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None
        out[str(p.relative_to(root))] = (stat.S_IMODE(s.st_mode), s.st_ino, s.st_mtime_ns, data)
    return out


def refused(c, args, what):
    before, launched = inventory(c.store), len(c.launches())
    r = hf.invoke(check.reader(), args)
    ensure(r.returncode != 0 and r.stdout == "" and re.fullmatch(ERROR.format(verb=args[1]), r.stderr) is not None,
           f"{what}: {args[1]} is refused: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")
    ensure(inventory(c.store) == before, f"{what}: {args[1]} writes nothing")
    ensure(len(c.launches()) == launched, f"{what}: {args[1]} starts nothing")


def same_reads(c, rid, status, resume, what, binary=None):
    binary = binary or check.reader()
    before, launched = inventory(c.store), len(c.launches())
    for args, want in ((hf.status_args(c, rid), status), (hf.resume_args(c, rid), resume),
                       (hf.resume_args(c, rid, grant=False), resume)) * 2:
        r = hf.invoke(binary, args)
        ensure((r.returncode, r.stdout, r.stderr) == (want.returncode, want.stdout, want.stderr),
               f"{what}: {args[1]} equals the writer: {r.returncode} {r.stderr!r}")
    ensure(inventory(c.store) == before, f"{what}: reads write nothing")
    ensure(len(c.launches()) == launched, f"{what}: reads start nothing")


def patch(path, edit):
    """Rewrite in place so the file keeps its identity and mode."""
    data = edit(bytearray(path.read_bytes()))
    with open(path, "r+b") as handle:
        handle.write(bytes(data))
        handle.truncate()


def flip(at, checked=None):
    """Flip one byte. `checked` is the length covered by a trailing SHA-256."""
    def edit(data):
        data[at] ^= 1
        if checked is not None:
            n = checked if checked > 0 else len(data) - 32
            data[n:n + 32] = hashlib.sha256(bytes(data[:n])).digest()
        return data
    return edit


def relabel(data):
    data[:8] = b"NOKOPLN3"
    data[200:232] = hashlib.sha256(bytes(data[:200])).digest()
    return data


def damage_cases(c, rid, earlier_receipt, other_receipt):
    h = hf.host(c, rid)
    receipt, history, manifest, binding = (h / n for n in ("receipt", "models.hist", "model-manifest", "binding"))

    def replace_with_link(path):
        copy = path.with_name(path.name + ".copy")
        copy.write_bytes(path.read_bytes())
        copy.chmod(0o600)
        path.unlink()
        path.symlink_to(copy.name)

    def results():
        found = [p for p in h.glob("r-*") if p.stat().st_size > 0]
        ensure(found != [], "a result file exists to damage")
        for p in found:
            patch(p, flip(0))

    journal = c.store / f"{rid:016x}" / "journal"
    cuts = {
        "binding checksum": lambda: patch(binding, flip(231)),
        "binding commitment": lambda: patch(binding, flip(168, 200)),
        "binding relabelled as a plan": lambda: patch(binding, relabel),
        "manifest fingerprint": lambda: patch(manifest, flip(len(manifest.read_bytes()) - 33, 0)),
        "manifest tuple": lambda: patch(manifest, flip(manifest.read_bytes().index(hf.OLD.encode()) + len(hf.OLD) - 1, 0)),
        "model lock missing": lambda: (h / "models.lock").unlink(),
        "model lock not empty": lambda: (h / "models.lock").write_bytes(b"x"),
        "owner lock missing": lambda: (c.store / "owner.lock").unlink(),
        "source": lambda: patch(h / "source", flip(1)),
        "journal": lambda: patch(journal, flip(journal.stat().st_size // 2)),
        "result": results,
        "history anchor": lambda: patch(history, flip(84 + 12, 0)),
        "history mask": lambda: patch(history, flip(84 + 44, 0)),
        "receipt missing": lambda: receipt.unlink(),
        "receipt truncated": lambda: patch(receipt, lambda d: d[:-1]),
        "receipt linked": lambda: replace_with_link(receipt),
        "receipt stale but valid": lambda: patch(receipt, lambda d: bytearray(earlier_receipt)),
        "receipt divergent": lambda: patch(receipt, flip(248, 733)),
        "receipt wrong run": lambda: patch(receipt, lambda d: bytearray(other_receipt)),
        "receipt wrong terminal": lambda: patch(receipt, flip(368, 733)),
    }
    backup = c.dir / "backup"
    shutil.copytree(c.store, backup, symlinks=True)
    good = hf.invoke(check.reader(), hf.status_args(c, rid))
    for name, cut in cuts.items():
        cut()
        refused(c, hf.status_args(c, rid), name)
        refused(c, hf.resume_args(c, rid), name)
        shutil.rmtree(c.store)
        shutil.copytree(backup, c.store, symlinks=True)
        ensure(hf.invoke(check.reader(), hf.status_args(c, rid)).stdout == good.stdout, f"{name}: restoration reopens")


def case_completed_earlier_run(writer):
    rid = 71
    c, earlier = hf.terminal_run(writer, rid)
    h = hf.host(c, rid)
    ensure((h / "binding").read_bytes()[:8] == b"NOKOHST3" and not (h / "instance").exists(),
           "the writer makes a native pre-plan profile binding")
    ensure(hf.OLD.encode() in (h / "model-manifest").read_bytes(), "the writer seals the earlier model")
    status = hf.invoke(writer, hf.status_args(c, rid))
    resume = hf.invoke(writer, hf.resume_args(c, rid))
    ensure(status.returncode == 0 and resume.returncode == 0 and "planInstance" not in status.stdout,
           f"the writer reads its run: {status.stderr!r} {resume.stderr!r}")
    same_reads(c, rid, status, resume, "completed")
    (h / "instance").write_bytes(bytes(32))
    (h / "instance").chmod(0o600)
    same_reads(c, rid, status, resume, "stray pin")
    (h / "instance").unlink()
    hidden = [p.rename(p.with_name("hidden-" + p.name)) for p in c.exe.values()]
    before = inventory(c.store)
    for args, want in ((hf.status_args(c, rid), status), (hf.resume_args(c, rid, grant=False), resume)):
        r = hf.invoke(check.reader(), args)
        ensure((r.returncode, r.stdout) == (0, want.stdout), f"no provider is needed: {r.stderr!r}")
    ensure(inventory(c.store) == before, "provider-free reads write nothing")
    for path, original in zip(hidden, c.exe.values()):
        path.rename(original)
    refused(c, hf.cancel_args(c, rid), "completed")
    for rev, profile in (("0", "agy"), ("1", "codex")):
        args = ["workflow", "model", "set", *c.base(rid), "--if-revision", rev, "--step", "b", "--profile", profile]
        before = inventory(c.store)
        r = hf.invoke(check.reader(), args)
        ensure(r.returncode == 1 and r.stdout == "" and inventory(c.store) == before,
               f"set and exact retry stay refused: {r.returncode} {r.stderr!r}")
    other, _ = hf.terminal_run(writer, 72)
    damage_cases(c, rid, earlier, (hf.host(other, 72) / "receipt").read_bytes())

    # A scratch reader that dies on any publication attempt still reads.
    tree = sources.reader_tree(check.WORK / "trap", [(
        "odin/runhost/receipt_darwin.odin",
        "publish_receipt :: proc(s: ^Session, predecessor: st.Stamp = {}) -> st.Reason {\n",
        "publish_receipt :: proc(s: ^Session, predecessor: st.Stamp = {}) -> st.Reason {\n\tif true {posix.exit(97)}\n")])
    trap = sources.build(tree / "odin/cmd/noko", tree / "noko")
    same_reads(c, rid, status, resume, "publication trap", binary=trap)
    current, _ = hf.terminal_run(BIN_DRIVER, 73, sealed=hf.CUR)
    r = hf.invoke(trap, hf.resume_args(current, 73))
    ensure(r.returncode == 97, f"the trap is armed for current runs: {r.returncode}")


def case_current_controls():
    rid = 74
    c, _ = hf.terminal_run(BIN_DRIVER, rid, sealed=hf.CUR)
    status = hf.invoke(BIN, hf.status_args(c, rid))
    receipt = hf.host(c, rid) / "receipt"
    want = receipt.read_bytes()
    receipt.unlink()
    r = hf.invoke(BIN, hf.resume_args(c, rid))
    ensure(r.returncode == 0 and receipt.read_bytes() == want, f"current receipt repair remains: {r.stderr!r}")
    (c.store / "owner.lock").unlink()
    r = hf.invoke(BIN, hf.status_args(c, rid))
    ensure(r.returncode == 0 and r.stdout == status.stdout and (c.store / "owner.lock").is_file(),
           f"current status keeps ordinary lock creation: {r.stderr!r}")


def held(c):
    handle = open(c.store / "owner.lock", "r+b")
    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return handle


def case_live_earlier_run(writer):
    rid = 75
    c = hf.live_run(writer, rid)
    for args in (hf.status_args(c, rid), hf.resume_args(c, rid), hf.resume_args(c, rid, grant=False),
                 hf.cancel_args(c, rid)):
        refused(c, args, "live earlier run")
    with held(c):
        refused(c, hf.cancel_args(c, rid), "busy earlier run")
        refused(c, hf.status_args(c, rid), "busy earlier run")
    current = hf.live_run(BIN_DRIVER, 76, sealed=hf.CUR)
    with held(current):
        before = inventory(current.store)
        r = hf.invoke(BIN, hf.cancel_args(current, 76))
        ensure("requested" in r.stdout and inventory(current.store) != before,
               f"a busy current run still takes the cancel marker: {r.stdout!r} {r.stderr!r}")


def case_pending_earlier_question(writer):
    rid = 77
    c = check.Case()
    c.expect_claude(hf.OLD)
    wf = c.write_wf(hf.QUESTION_WF)
    r = hf.invoke(writer, ["workflow", "run", *c.base(rid), *c.grant(models=dict(check.MODELS, claude=hf.OLD)), str(wf)])
    ensure(r.returncode == 0 and "pending_question" in r.stdout, f"the writer parks a question: {r.stderr!r}")
    ensure((hf.host(c, rid) / "binding").read_bytes()[:8] == b"NOKOHST3", "parked profile binding")
    for args in (hf.status_args(c, rid), hf.resume_args(c, rid), hf.cancel_args(c, rid)):
        refused(c, args, "pending question")


# The adapter's real-time backstop is this plus one second. It stays above the
# 60 second bound of hf.invoke, so machine load cannot end the writer first.
SAFETY_DEADLINE_MS = 120_000


def cut_with_pinned_clock(writer, rid, back_ms):
    """Cut after step a's receipt while the writer's clock stands at its start.

    `back_ms` sets that start before the real clock. No time has to pass.
    """
    for n in range(1, 6):
        c = check.Case()
        c.expect_claude(hf.OLD)
        clock = {"RH_STORE": str(c.store), "RH_RUN_ID": str(rid), "RH_CLOCK": "0,0,1,0"}
        if back_ms:
            clock["RH_ORIGIN_BACK"] = str(back_ms)
        r = hf.invoke(writer, ["workflow", "run", *c.base(rid), "--deadline-ms", str(SAFETY_DEADLINE_MS),
                               *c.grant(models=dict(check.MODELS, claude=hf.OLD)), str(c.wf)],
                      crash=f"after_receipt_commit:{n}", extra=clock)
        if r.returncode != 42 or len(c.launches()) >= 1:
            break
    ensure(r.returncode == 42 and len(c.launches()) == 1, f"safety cut: {r.returncode} {r.stderr!r}")
    return c


def past_deadline_ms(c, rid):
    """Milliseconds the real clock is past the sealed deadline. Negative while live."""
    binding = (hf.host(c, rid) / "binding").read_bytes()
    start, budget = (int.from_bytes(binding[at:at + 8], "little") for at in (96, 104))
    ensure(budget == SAFETY_DEADLINE_MS, f"the binding seals the deadline: {budget}")
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1_000_000 - (start + budget)


def case_safety_only_earlier_run(writer):
    """An expired earlier run is refused, although expiry waives the grant for a current one."""
    expired = cut_with_pinned_clock(writer, 78, SAFETY_DEADLINE_MS)
    live = cut_with_pinned_clock(writer, 85, 0)
    ensure(past_deadline_ms(expired, 78) >= 0, "the earlier run is past its deadline")
    ensure(past_deadline_ms(live, 85) < 0, "the control run is before its deadline")
    for c, rid, what in ((expired, 78, "expired earlier run"), (live, 85, "unexpired earlier run")):
        refused(c, hf.resume_args(c, rid, grant=False), what)
        refused(c, hf.resume_args(c, rid), what)
    # The writer still accepts its own record. Only the expired one ends without a grant.
    r = hf.invoke(writer, hf.resume_args(live, 85, grant=False))
    ensure((r.returncode, r.stdout, r.stderr) == (1, "", check.err("resume", "denied")),
           f"the writer needs a grant before the deadline: {r.returncode} {r.stderr!r}")
    r = hf.invoke(writer, hf.resume_args(expired, 78, grant=False))
    ensure(r.returncode == 124 and json.loads(r.stdout)["terminal"]["cause"] == "timeout"
           and len(expired.launches()) == 1, f"the writer ends its expired run: {r.returncode} {r.stderr!r}")


def consumer(binary, c, rid, *mode):
    r = hf.invoke(binary, [str(c.store), str(rid), *mode])
    ensure(r.returncode == 0, f"control consumer {mode[0]}: {r.returncode} {r.stderr!r}")
    return r.stdout


def case_public_and_guarded_entries(writer, binary):
    """Only the workflow CLI may observe. Public and guarded calls stay strict."""
    done_id, live_id, now_id, next_id = 80, 81, 82, 83
    done, _ = hf.terminal_run(writer, done_id)
    live = hf.live_run(writer, live_id)
    current, _ = hf.terminal_run(BIN_DRIVER, now_id, sealed=hf.CUR)
    running = hf.live_run(BIN_DRIVER, next_id, sealed=hf.CUR)

    def revision(reader, c, rid):
        r = hf.invoke(reader, hf.status_args(c, rid))
        ensure(r.returncode == 0, f"status gives a revision: {r.stderr!r}")
        return json.loads(r.stdout)["revision"]

    for c, rid, what in ((done, done_id, "completed"), (live, live_id, "live")):
        rev = revision(writer, c, rid)
        before, launched = inventory(c.store), len(c.launches())
        out = consumer(binary, c, rid, "cancel", rev)
        ensure(out == "outcome=Failed checks=0 admissions=0\n", f"guarded cancel of a {what} earlier run: {out!r}")
        with held(c):
            out = consumer(binary, c, rid, "cancel", rev)
        ensure(out == "outcome=Unavailable checks=0 admissions=0\n", f"busy guarded cancel of a {what} run: {out!r}")
        out = consumer(binary, c, rid, "snapshot")
        ensure(out == "kind=Error code=1\n", f"public snapshot of a {what} earlier run is strict: {out!r}")
        out = consumer(binary, c, rid, "resume", rev)
        ensure(out == "outcome=Failed checks=0 admissions=0\n", f"guarded resume of a {what} earlier run: {out!r}")
        with held(c):
            out = consumer(binary, c, rid, "resume", rev)
        ensure(out == "outcome=Unavailable checks=0 admissions=0\n", f"busy guarded resume of a {what} run: {out!r}")
        ensure(inventory(c.store) == before and len(c.launches()) == launched,
               f"public and guarded calls on a {what} earlier run change nothing")

    out = consumer(binary, current, now_id, "snapshot")
    ensure(out == "kind=View_Report code=0\n", f"public snapshot of a current run: {out!r}")
    # A current manifest opens and reaches the owner check, which refuses a terminal head.
    out = consumer(binary, current, now_id, "resume", revision(BIN, current, now_id))
    ensure(out == "outcome=Refused checks=1 admissions=0\n", f"guarded resume of a current run: {out!r}")
    out = consumer(binary, running, next_id, "cancel", revision(BIN, running, next_id))
    ensure(out == "outcome=Confirmed checks=1 admissions=1\n", f"guarded cancel of a current run: {out!r}")


def case_allocation_failure(writer, binary):
    rid = 84
    c, _ = hf.terminal_run(writer, rid)
    before, launched = inventory(c.store), len(c.launches())
    out = consumer(binary, c, rid, "alloc", str(c.dir))
    rows = [dict(item.split("=") for item in line.split()) for line in out.splitlines()]
    ensure(len(rows) >= 3 and rows[0]["code"] == "0" and rows[0]["printed"] == "same",
           f"the uninjected read succeeds: {out!r}")
    ensure(rows != [] and rows[-1]["injected"] == "false" and rows[-1]["code"] == "0"
           and rows[-1]["printed"] == "same", f"every allocation was failed once: {out!r}")
    for row in rows:
        ensure((row["live"], row["bad"]) == ("0", "0"), f"allocation {row['at']} releases everything: {row}")
        ensure((row["code"], row["printed"]) == ("0", "same") or (row["code"] != "0" and row["printed"] == "empty"),
               f"allocation {row['at']} gives the whole view or none: {row}")
    ensure(any(row["injected"] == "true" and row["code"] != "0" for row in rows), "a failed allocation is refused")
    ensure(inventory(c.store) == before and len(c.launches()) == launched, "failed reads change nothing")


def case_completed_plan_record():
    rid = 79
    c, _ = hf.terminal_run(hf.plan_writer(), rid)
    ensure((hf.host(c, rid) / "binding").read_bytes()[:8] == b"NOKOPLN3", "the plan writer pins its binding")
    for args in (hf.status_args(c, rid), hf.resume_args(c, rid), hf.cancel_args(c, rid)):
        refused(c, args, "completed plan record")


if __name__ == "__main__":
    if check.DRIVER is None:
        sys.exit("usage: history_check.py ABSOLUTE_PATH_TO_NOKO ABSOLUTE_PATH_TO_DRIVER_NOKO")
    BIN_DRIVER = check.DRIVER
    legacy = hf.legacy_writer(check.WORK)
    control = sources.reader_tree(check.WORK / "history-control-tree",
                                  extra=("tests/launch_profiles/history_control",))
    for mode in check_modes.select(("none", "speed")):
        public = sources.build(control / "tests/launch_profiles/history_control",
                               check.WORK / f"history-control-{mode}", f"-o:{mode}")
        for case in (case_public_and_guarded_entries, case_allocation_failure):
            try:
                case(legacy, public)
            except Exception as exc:  # a crashed case is a failed check
                ensure(False, f"{case.__name__} raised {exc!r}")
    for case in (lambda: case_completed_earlier_run(legacy), case_current_controls,
                 lambda: case_live_earlier_run(legacy), lambda: case_pending_earlier_question(legacy),
                 lambda: case_safety_only_earlier_run(legacy), case_completed_plan_record):
        try:
            case()
        except Exception as exc:  # a crashed case is a failed check
            ensure(False, f"case raised {exc!r}")
    print(f"checked={check.checked} failures={len(check.failures)}")
    sys.exit(1 if check.failures else 0)
