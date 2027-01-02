"""Witness reviewed recovery of an upgrade stopped after the native swap."""

import argparse
import hashlib
import json
from pathlib import Path
import shlex
import tempfile

from check import OfflineRun, app_snapshot, fixture_icon, grant_apply, observed, stage, status


def identity(path):
    st = path.lstat()
    return st.st_dev & 0xFFFFFFFF, st.st_ino


def installation_snapshot(root):
    # Include the control record and every installed node. Ignore access time
    # because the native observers read the record and images under custody.
    nodes = {}
    for path in root.rglob("*"):
        st = path.lstat()
        nodes[path.relative_to(root)] = (st.st_dev, st.st_ino, st.st_mode, st.st_size,
                                         st.st_mtime_ns, st.st_ctime_ns)
    return nodes, (root / ".delivery-control/state").read_bytes()


def test_recover_after_upgrade_swap(run, options):
    run.configure_build(options.source, options.toolchain, options.source_digest,
                        options.toolchain_digest, options.revision, fixture_versions=True)
    icon = fixture_icon()
    run.review_icon(icon, hashlib.sha256(icon).hexdigest())
    b, _, b_members = stage(run, "1.0.0", 1, icon)
    a, _, a_members = stage(run, "1.1.0", 2, icon)
    c, _, c_members = stage(run, "1.2.0", 3, icon)

    empty = status(run)
    first, _, _ = grant_apply(run, ["install", "--bundle", b, "--expect", empty["state"]])
    receipt, _, _ = grant_apply(run, ["install", "--bundle", a, "--expect", first["state"]],
                                compatible=(b, a))
    assert (receipt["current"], receipt["previous"], receipt["sequence"]) == (a, b, 2), receipt

    root = run.path / "install"
    current = root / "Noko.app"
    previous = root / ".delivery-previous"
    candidate = root / ".delivery-candidate"
    retired = root / ".delivery-retired-previous"
    a_id, b_id = identity(current), identity(previous)
    assert app_snapshot(current) == a_members and app_snapshot(previous) == b_members

    upgrade = ["install", "--bundle", c, "--expect", receipt["state"]]
    preview, _ = observed(run, upgrade, compatible=(a, c))
    assert preview["status"] == "preview" and preview["review"], preview
    # The upgrade retires Previous, swaps Candidate with Current, then moves
    # Candidate into the now-empty Previous. Block creation at that last
    # destination so the real command leaves its synced intent and old receipt.
    binary = run.command
    fault = run.path / "scratch" / "stop-after-swap"
    profile = ('(version 1) (allow default) (deny network*) '
               f'(deny file-write-create (literal {json.dumps(str(previous), ensure_ascii=False)}))')
    fault.write_text('#!/bin/sh\nexec ' + shlex.join(["/usr/bin/sandbox-exec", "-p", profile, str(binary)])
                     + ' "$@"\n', encoding="utf-8")
    fault.chmod(0o700)
    try:
        run.command = fault
        stopped, _ = observed(run, [*upgrade, "--apply", preview["review"]], exit_code=1,
                              authorize=True, compatible=(a, c))
    finally:
        run.command = binary

    assert stopped["primary"] == "IO" and stopped["cleanup"] == "None", stopped
    assert stopped["phase"] == "Recovery_Required" and stopped["state"] == receipt["state"], stopped
    transaction = stopped["transaction"]
    assert transaction and transaction != receipt["transaction"], stopped
    assert identity(candidate) == a_id and identity(retired) == b_id
    c_id = identity(current)
    assert c_id not in (a_id, b_id) and not previous.exists()
    assert app_snapshot(current) == c_members
    assert app_snapshot(candidate) == a_members and app_snapshot(retired) == b_members
    cut = installation_snapshot(root)
    consumed = run._consumed  # The foreground owner records the accepted ticket serial.
    assert consumed == run._issued
    fenced, _ = observed(run, ["status"], exit_code=1)
    assert (fenced["primary"], fenced["state"], fenced["transaction"]) == (
        "Recovery_Required", receipt["state"], transaction), fenced

    recover = ["recover", "--transaction", transaction, "--expect", receipt["state"]]
    preview, _ = observed(run, recover)
    review = preview["review"]
    changes = preview["changes"]
    assert preview["status"] == "preview" and review and preview["transaction"] == transaction, preview
    assert [(step["effect"], step["source"], step["destination"]) for step in changes] == [
        ("Swap", "Current", "Candidate"), ("Move_Exclusive", "Retired_Previous", "Previous"),
        ("Start_Cleanup", "Candidate", "None"), ("Remove_Tree", "Candidate", "None"),
        ("Clear_Intent", "None", "None"),
    ], changes
    for observed_tree, pin, (device, inode) in (
        (changes[0]["before_source"], c, c_id), (changes[0]["before_destination"], a, a_id),
        (changes[1]["before_source"], b, b_id),
    ):
        assert observed_tree == {"pin": pin, "device": device, "inode": inode}, observed_tree
    assert run._consumed == consumed and installation_snapshot(root) == cut

    reviewed = [*recover, "--apply", review]
    other_review = ("0" if review[0] != "0" else "1") + review[1:]
    bad_transaction = ["recover", "--transaction", receipt["transaction"], *reviewed[3:]]
    bad_state = [*recover[:4], first["state"], "--apply", review]
    for args, authorized, decision, primary in (
        (reviewed, False, "Unauthorized", "Authority"),
        ([*recover, "--apply", other_review], True, "Stale", "Stale"),
        (bad_transaction, True, "Stale", "Stale"),
        (bad_state, True, "Stale", "Stale"),
    ):
        refused, _ = observed(run, args, exit_code=1, authorize=authorized)
        assert (refused["decision"], refused["primary"], refused["cleanup"], refused["phase"]) == (
            decision, primary, "None", "Recovery_Required"), refused
        assert run._consumed == consumed and installation_snapshot(root) == cut

    serial = run._issued + 1
    restored, _ = observed(run, reviewed, authorize=True)
    assert run._issued == run._consumed == serial
    assert_complete(restored, receipt, transaction)
    assert (identity(current), identity(previous)) == (a_id, b_id)
    assert app_snapshot(current) == a_members and app_snapshot(previous) == b_members
    assert {path.name for path in root.iterdir()} == {current.name, previous.name, ".delivery-control"}
    settled = installation_snapshot(root)
    for args, authorized in ((recover, False), (reviewed, True)):
        repeated, _ = observed(run, args, authorize=authorized)
        assert_complete(repeated, receipt, transaction)
        assert run._consumed == serial and installation_snapshot(root) == settled
    clean = status(run)
    assert (clean["state"], clean["transaction"]) == (receipt["state"], receipt["transaction"]), clean
    assert run._consumed == serial and installation_snapshot(root) == settled


def assert_complete(result, receipt, transaction):
    assert (result["status"], result["decision"], result["primary"], result["cleanup"], result["phase"]) == (
        "ok", "Allow", "None", "None", "Unchanged"), result
    assert result["transaction"] == transaction and not result["changes"], result
    for key in ("state", "sequence", "current", "previous"):
        assert result[key] == receipt[key], result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("command", "build-root", "source", "toolchain"):
        parser.add_argument(f"--{arg}", type=Path, required=True)
    for arg in ("source-digest", "toolchain-digest", "revision"):
        parser.add_argument(f"--{arg}", required=True)
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="command-recover.", dir=options.build_root) as private:
        with OfflineRun(options.command, private) as run:
            test_recover_after_upgrade_swap(run, options)
    print("Passed test_recover_after_upgrade_swap", flush=True)


if __name__ == "__main__":
    main()
