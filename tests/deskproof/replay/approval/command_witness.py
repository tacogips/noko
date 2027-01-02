"""Check approved recovery through the foreground desktop delivery command."""

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile


def load_command_fixture():
    repo = Path(__file__).resolve().parents[4]
    path = repo / "tests/desktop_delivery/command/check.py"
    spec = importlib.util.spec_from_file_location("deskproof_delivery_fixture", path)
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    return fixture


def same(field, expected, actual):
    if expected != actual:
        raise AssertionError(f"foreground recovery field={field} expected={expected!r} actual={actual!r}")


def tree_id(path):
    info = path.lstat()
    return info.st_dev, info.st_ino


def verify_ticket_binding(fixture, options, private):
    class FaultRun(fixture.OfflineRun):
        fault = None

        def _spawn(self, args, env, frame, nonce, deadline):
            # This outer ticket mutation uses only synthetic fixture data.
            # The native command reads and validates the resulting frame.
            deadline_offset = struct.calcsize(">8s6Q64s")
            argv_offset = deadline_offset + struct.calcsize(">Q")
            if self.fault == "argv":
                frame = frame[:argv_offset] + bytes([frame[argv_offset] ^ 1]) + frame[argv_offset + 1:]
            if self.fault == "window":
                # Leave transit margin so the command still samples outside
                # its ticket window. Exact simulated bounds belong to ITF.
                frame = (frame[:deadline_offset] + struct.pack(">Q", deadline + 5_000_000_000)
                         + frame[argv_offset:])
            return super()._spawn(args, env, frame, nonce, deadline)

    with FaultRun(options.command, private) as run:
        empty = fixture.status(run)
        for fault in ("argv", "window"):
            run.fault = fault
            refused, _ = fixture.observed(run, ["status"], exit_code=1)
            same(f"{fault}.decision", "Unauthorized", refused["decision"])
            same(f"{fault}.primary", "Authority", refused["primary"])
            same(f"{fault}.consume", 0, run._consumed)
            run.fault = None
            same(f"{fault}.receipt", empty["state"], fixture.status(run)["state"])
    print("Launcher argv digest and over-window ticket refused.", flush=True)


def verify_recovery(run, fixture, options, scratch):
    run.configure_build(options.source.resolve(), options.toolchain.resolve(),
                        options.source_digest, options.toolchain_digest,
                        options.revision, fixture_versions=True)
    icon = fixture.fixture_icon()
    run.review_icon(icon, hashlib.sha256(icon).hexdigest())
    previous, current, target = [
        fixture.stage(run, f"1.0.{i}", i, icon)[0] for i in range(1, 4)
    ]
    helper_env = dict(run.env, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
    subprocess.run(
        [options.cut_helper.resolve(strict=True), str(run.run_fd), previous, current, target],
        pass_fds=(run.run_fd,), env=helper_env, cwd=run.path / "scratch", check=True, timeout=60,
    )
    root = run.path / "install"
    installed = root / "Noko.app"
    prior = root / ".delivery-previous"
    candidate, retired = root / ".delivery-candidate", root / ".delivery-retired-previous"
    restored_ids = tree_id(candidate), tree_id(retired)
    cut_ids = (tree_id(installed), *restored_ids)
    record = root / ".delivery-control/state"
    cut_record = tree_id(record), record.read_bytes()
    stopped, _ = fixture.observed(run, ["status"], exit_code=1)
    same("cut.primary", "Recovery_Required", stopped["primary"])
    same("cut.receipt", (current, previous, 2),
         (stopped["current"], stopped["previous"], stopped["sequence"]))
    same("cut.hasTransaction", True, bool(stopped["transaction"]))
    recover = ["recover", "--transaction", stopped["transaction"], "--expect", stopped["state"]]
    before = run._consumed
    preview, _ = fixture.observed(run, recover)
    same("preview.status", "preview", preview["status"])
    same("preview.review", True, bool(preview["review"]))
    same("preview.consume", before, run._consumed)
    same("preview.record", cut_record, (tree_id(record), record.read_bytes()))

    code, raw, errors = run.invoke([*recover, "--apply", preview["review"]], authorize=True)
    if code:
        # Keep the command divergence visible and show whether authority was
        # attempted and whether any pinned state moved before the refusal.
        same("refused.consume", before, run._consumed)
        same("refused.slots", cut_ids, (tree_id(installed), tree_id(candidate), tree_id(retired)))
        same("refused.record", cut_record, (tree_id(record), record.read_bytes()))
        same("apply.exit", 0, (code, raw, errors))
    restored = json.loads(raw)
    same("apply.diagnostics", b"", errors)
    same("apply.consume", run._issued, run._consumed)
    same("apply.consumeCount", before + 1, run._consumed)
    same("apply.phase", "Unchanged", restored["phase"])
    same("apply.primary", "None", restored["primary"])
    same("apply.cleanup", "None", restored["cleanup"])
    same("apply.transaction", stopped["transaction"], restored["transaction"])
    same("apply.receipt", stopped["state"], restored["state"])
    same("apply.slots", restored_ids, (tree_id(installed), tree_id(prior)))
    for scratch_slot in (candidate, retired, root / ".delivery-retired-current"):
        same(scratch_slot.name, False, scratch_slot.exists())
    settled_record = tree_id(record), record.read_bytes()
    repeated, _ = fixture.observed(run, recover)
    same("repeat.status", "ok", repeated["status"])
    same("repeat.phase", "Unchanged", repeated["phase"])
    same("repeat.transaction", stopped["transaction"], repeated["transaction"])
    same("repeat.receipt", stopped["state"], repeated["state"])
    same("repeat.consume", before + 1, run._consumed)
    same("repeat.slots", restored_ids, (tree_id(installed), tree_id(prior)))
    same("repeat.record", settled_record, (tree_id(record), record.read_bytes()))
    print("Approved recovery consumed once, restored A/B and repeated read-only.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", type=Path, required=True)
    parser.add_argument("--cut-helper", type=Path, required=True,
                        help="coordinator executable accepting RUN_FD B_PIN A_PIN C_PIN")
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--toolchain", type=Path, required=True)
    parser.add_argument("--source-digest", required=True)
    parser.add_argument("--toolchain-digest", required=True)
    parser.add_argument("--revision", required=True)
    options = parser.parse_args()
    scratch = Path(os.environ["TMPDIR"]).resolve(strict=True)
    fixture = load_command_fixture()
    with tempfile.TemporaryDirectory(prefix="desk-approval-command.", dir=scratch) as private:
        verify_ticket_binding(fixture, options, Path(private))
        with fixture.OfflineRun(options.command, Path(private)) as run:
            verify_recovery(run, fixture, options, scratch)


if __name__ == "__main__":
    main()
