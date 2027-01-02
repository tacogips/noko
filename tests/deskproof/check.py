"""Plan Desk replay lanes, run saved preflights and account for overlap failures."""

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent))
import native_tests
import proof_dispatch as evidence
import check_modes

MODEL = "tests/deskproof/handoff.qnt"
REPLAY = HERE / "replay"
HANDOFF = REPLAY / "handoff"
PRODUCER = "handoff-saved"
TRACE_LIMIT = 16 * 1024
LOG_LIMIT = 4 * 1024 * 1024
FILE_LIMIT = 256 * 1024 * 1024
SQLITE = Path("vendor/hako/lib/libhako_sqlite.a")
PYTHON_INPUTS = (
    "tests/deskproof/check.py", "tests/native_tests.py", "tests/proof_dispatch.py",
    "scripts/check_modes.py",
)
FROZEN_LOADS = (
    "tests/deskproof/regressions/handoff/physicalInit/prefix.itf.json.baseline",
    "tests/deskproof/regressions/handoff/physicalSerialInit/prefix.itf.json.baseline",
)
VET = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
       "-custom-attribute:raven_checked,raven_wrap")
SERIAL_DIFFERENCE = "step=1 field=offer.publish.requested_serial expected=72057594037927935 actual=1"
require = evidence._require


@dataclass(frozen=True)
class Case:
    name: str
    rows: int


CASES = (
    Case("enqueue.itf.json", 5),
    Case("full.itf.json", 7),
    Case("serial-ceiling.itf.json", 2),
)
PINS = (
    "98bcbd5f417bef1c72cbab1ed2701020581273f0719c8beb5fbbebbcd09a1e75",
    "2b8db5120c48e8be5c5d35ae12de8557d9cb9d6738fb9c5ed1c0ef1833eaef9d",
    "7019d7b3a77470d0d1c802784d02f3c905f228682a7084c2a7e0c77e0380f2ff",
)
CONTROLS = (
    ("handoff_public_enqueue_and_capacity", ()),
    ("handoff_rejects_changed_projection_and_serial_divergence", (
        "step=4 field=s.issued expected=1 actual=0", SERIAL_DIFFERENCE,
    )),
    ("handoff_itf_rejects_invalid_final_row", ("step=4 field=state.#meta.index expected=4 actual=3",)),
    ("handoff_physical_ceiling_uses_a_legal_initial_counter", ()),
)

OVERLAP_MODEL = "tests/deskproof/overlap.qnt"
OVERLAP_109 = Path("tests/deskproof/regressions/overlap/109")
OVERLAP_RECEIPT_SHA = "5dbf96af53ceb0b656907c4acfb016eec850ab6eb341805026ff53a004c48559"
OVERLAP_DIFFERENCE = "field=run.abstract_native_correspondence expected=Reserve actual=Stale"
OVERLAP_CONTROL = "overlap.overlap_strict_109_prefix_and_minimum_keep_historical_failure"
# Receipt keys, native operand stems, and counts including initialization.
OVERLAP_WITNESSES = (("minimum", "historical_109_min", 4), ("prefix", "historical_109_prefix", 13))
OVERLAP_BASELINES = ("receipt.baseline", *(f"{stem}.baseline" for _, stem, _ in OVERLAP_WITNESSES))
OVERLAP_ORIGINALS = "saved-overlap-109-originals"
OVERLAP_ACCOUNTING = "saved-overlap-init-accounting"
OVERLAP_ISOLATED = "saved-overlap-init-isolated"
OVERLAP_CORPUS_SIZE = 1000
OVERLAP_CORPUS_KEY = "3b31a9c5d9e02dcb91996a84a5661b99f19a37be0847ccf7a7360dc8b0659e16"
OVERLAP_BATCH_PIN = (5734029, "157fcb609e47c23f7441f233044ceae09108bf0fe4a247ab80c0684fc60d94c2")
OVERLAP_BATCH_TRACE = "109.itf.json"
OVERLAP_BATCH_ORDINAL = 12
OVERLAP_BATCH_MODEL_BYTES = 22912
OVERLAP_DRIVER_SHA = "db129ed80c015adbf2c49ab5cb7e55136fac9f7bb4cca87baedd3d9499cdd157"
_OVERLAP_HISTORY = "/Volumes/NVME 4TB/builds/raven/noko-56eb72958994863e"
OVERLAP_SIM_PARENT = _OVERLAP_HISTORY + "/native-proofs/desk-overlap10.ip76sdxh/sim"
OVERLAP_PRIOR_PARENT = _OVERLAP_HISTORY + "/native-proofs/desk-overlap6.ydrb0og3/sim"
OVERLAP_RESULT_PATH = "/Volumes/NVME 4TB/builds/noko-slices/slots/evidence/3b31a9c5d9e0.dvzd186z/result.json"
ISOLATED_STATUS = {"diagnosticOnly": True, "batchExecuted": False, "originalEvidence": "unverified",
                   "strictGate": "open", "durableClaim": "failed"}
OVERLAP_CORPUS_COUNTS = {"passed": 944, "completeRows": 58013, "failures": 56, "suffix": 2931}
OVERLAP_ORIGINAL_ROWS = 61
OVERLAP_ORIGINAL_FAILURE = 12
OVERLAP_ORIGINAL_BYTES = 100153
OVERLAP_GENERATION_PINS = {
    "original": (229512, "561dd7ced2f049e87ece8ba9769dc5dbdc02ba430267351549160d366787c73a"),
    "current": (229510, "2275b923fd673be3d9060e11625ec2e3d920fce1895dce71f585bfdea6f765f2"),
}
OVERLAP_CURRENT_MODEL_CHANGES = {
    "tests/deskproof/handoff.qnt": "07e0c0182b568cbb38bb85ec84c89028c91bec250709002443e9cb2a195924c3",
    "tests/deskproof/owner.qnt": "fdd7fea847b081a7a26ea53a6b60f4c4553afe693453421958c660a236dcb59a",
}


# Named Rust exports in declaration order. Lengths include init and come
# from deskproof-transport.md and the five approved overlap additions in
# deskproof-overlap-counterexample.md. The transport overlap roster is the
# first eleven entries. Historical 109 witnesses live outside this roster.
_DIRECTED = {
    "owner": (
        ("attach_run", 14),
        ("fence_run", 11),
        ("pre_submit_takeover_run", 11),
        ("aba_run", 10),
        ("replay_challenge_run", 11),
        ("failed_rotation_run", 8),
        ("expired_rotation_run", 9),
        ("replaced_lock_run", 11),
        ("publication_run", 6),
        ("expired_submit_run", 8),
        ("expired_pending_run", 10),
        ("expired_accept_run", 11),
        ("expired_reply_run", 12),
        ("expired_delivery_run", 10),
        ("wrong_nonce_run", 11),
        ("bad_chain_run", 7),
        ("bad_profile_run", 7),
        ("generation_max_run", 12),
        ("unattached_ready_run", 5),
        ("detached_rotation_run", 10),
        ("detached_accept_run", 11),
        ("stopped_pending_run", 10),
        ("rejected_callback_run", 10),
        ("physical_aba_run", 12),
        ("physical_drain_before_claim_run", 19),
        ("physical_ack_fault_run", 14),
        ("physical_rotation_fault_run", 11),
        ("physical_stopped_open_run", 9),
        ("physical_election_history_run", 10),
        ("physical_max_pending_run", 12),
        ("physical_failed_ready_run", 5),
        ("physical_expiry_after_claim_run", 11),
        ("physical_detach_after_claim_run", 11),
        ("physical_max_accepted_run", 14),
        ("physical_stopped_generation_run", 5),
        ("physical_post_submit_takeover_run", 13),
        ("physical_pre_submit_takeover_run", 13),
        ("physical_election_fault_run", 10),
        ("physical_election_publish_run", 14),
        ("physical_election_preserve_run", 22),
        ("physical_read_current_run", 17),
        ("physical_read_switch_run", 17),
        ("physical_read_return_run", 18),
        ("physical_read_expired_run", 16),
        ("physical_prior_pin_run", 8),
        ("physical_prior_records_run", 18),
        ("physical_prior_missing_run", 16),
        ("physical_read_unpublished_run", 16),
        ("physical_read_stop_run", 17),
        ("physical_read_retired_run", 21),
        ("physical_read_retire_fault_run", 18),
        ("physical_read_dead_run", 17),
    ),
    "handoff": (
        ("round_trip_run", 29),
        ("prepared_loss_run", 16),
        ("competing_reserve_run", 16),
        ("start_loss_run", 22),
        ("uncertain_run", 19),
        ("stopped_buffer_run", 20),
        ("intent_only_run", 9),
        ("broken_prepare_run", 8),
        ("broken_reserved_run", 16),
        ("prepared_rename_cut_run", 10),
        ("confirmed_rename_cut_run", 17),
        ("owner_loss_run", 22),
        ("expiry_run", 19),
        ("stale_receipt_run", 19),
        ("offer_run", 12),
        ("full_run", 7),
        ("peer_ack_run", 7),
        ("generation_run", 7),
        ("spawn_peer_before_generation_run", 8),
        ("spawn_peer_mode_run", 7),
        ("untargeted_block_run", 6),
        ("serial_run", 3),
        ("reload_run", 15),
        ("catalog_run", 9),
        ("wrong_birth_run", 18),
        ("wrong_pin_run", 18),
        ("damaged_run", 18),
        ("busy_lifetime_run", 20),
        ("rows_run", 22),
        ("bytes_run", 22),
        ("route_run", 22),
        ("level_run", 22),
        ("grant_run", 22),
        ("stamp_run", 22),
        ("consent_run", 22),
        ("physical_broken_prepare_run", 11),
        ("physical_competitor_before_lock_run", 10),
        ("physical_competitor_while_locked_run", 20),
        ("physical_finish_before_stop_run", 38),
        ("physical_independent_ticket_run", 8),
        ("physical_serial_ceiling_run", 5),
        ("physical_ack_queue_failure_run", 16),
        ("physical_wait_escalation_run", 15),
        ("physical_untargeted_ticket_run", 8),
        ("physical_stale_offer_run", 6),
        ("physical_expiry_pre_sync_regression_run", 12),
        ("physical_serial_expiry_pre_sync_regression_run", 12),
        ("physical_owner_pre_sync_run", 12),
        ("physical_concurrent_broken_after_file_sync_run", 13),
        ("physical_concurrent_broken_after_rename_run", 14),
        ("physical_instance_broken_before_file_sync_run", 12),
        ("physical_instance_broken_before_observation_run", 13),
        ("physical_instance_broken_after_rename_run", 14),
        ("physical_prepare_synced_after_observation_run", 14),
        ("physical_prepare_loss_after_directory_sync_run", 14),
        ("physical_prepare_loss_before_queue_run", 15),
        ("physical_prepare_loss_queued_run", 16),
        ("physical_prepare_loss_flushed_run", 17),
        ("physical_prepare_socket_loss_run", 17),
        ("physical_prepare_refused_receipt_run", 16),
        ("physical_loss_after_prepare_receipt_run", 18),
        ("physical_stopped_buffered_reserved_run", 25),
        ("physical_failed_confirmed_run", 24),
        ("physical_start_queue_failure_run", 24),
        ("physical_start_socket_loss_run", 26),
        ("physical_start_receipt_run", 25),
        ("physical_notice_broken_run", 10),
        ("physical_notice_synced_after_observation_run", 13),
        ("physical_settlement_retirement_run", 17),
    ),
    "overlap": (
        ("full_run", 11),
        ("race_run", 5),
        ("frozen_full_writer_run", 6),
        ("frozen_selection_writer_run", 4),
        ("abstract_101_policy_run", 16),
        ("frozen_101_writer_run", 16),
        ("cancel_run", 13),
        ("precedence_run", 5),
        ("invalid_projection_run", 17),
        ("physical_slots_run", 3),
        ("next_boundary_run", 7),
        ("physical_109_prefix_run", 13),
        ("equal_a_run", 4),
        ("repeated_b_run", 5),
        ("captured_b_run", 4),
        ("fresh_b_after_refusal_run", 5),
    ),
    "approval": (
        ("approved_recovery_run", 7),
        ("lost_reply_run", 7),
        ("negative_reply_run", 7),
        ("preview_complete_run", 4),
        ("clock_zero_run", 3),
        ("ticket_window_run", 3),
        ("monotonic_clock_run", 5),
        ("expiry_minus_one_run", 6),
        ("expiry_equal_run", 8),
        ("expiry_plus_one_run", 5),
        ("expired_fresh_run", 3),
        ("expired_recovery_run", 3),
        ("empty_recovery_desired_run", 3),
        ("argv_binding_run", 4),
        ("caller_binding_run", 4),
        ("run_binding_run", 4),
        ("nonce_binding_run", 4),
        ("verified_binding_run", 4),
        ("verb_binding_run", 4),
        ("source_binding_run", 4),
        ("transaction_binding_run", 4),
        ("incompatible_run", 3),
        ("rollback_pin_run", 3),
        ("stale_root_run", 6),
        ("stale_review_run", 4),
        ("conflict_run", 3),
        ("interrupted_run", 3),
        ("fenced_run", 3),
        ("aliased_run", 3),
        ("foreign_run", 6),
        ("physical_argv_binding_run", 5),
        ("physical_competing_lease_run", 15),
        ("physical_pre_attempt_regression_run", 7),
        ("physical_reply_regression_run", 10),
        ("physical_post_reply_regression_run", 10),
        ("physical_snapshot_regression_run", 5),
        ("physical_grant_regression_run", 6),
        ("physical_expiry_after_reply_run", 9),
        ("physical_recover_complete_run", 7),
    ),
    "custody": (
        ("resume_unlink_run", 18),
        ("missing_top_run", 96),
        ("substituted_inode_run", 9),
        ("substituted_stamp_run", 9),
        ("wrong_sibling_run", 9),
        ("absent_to_present_run", 9),
        ("present_to_absent_run", 9),
        ("pending_file_run", 6),
        ("file_sync_run", 7),
        ("rename_run", 8),
        ("legacy_run", 9),
        ("legacy_drift_run", 5),
        ("codec_run", 6),
        ("copy_run", 9),
        ("stage_seal_run", 10),
        ("metadata_run", 12),
        ("physical_absent_to_present_run", 12),
        ("physical_present_legacy_refusal_run", 3),
        ("physical_legacy_v1_run", 6),
        ("physical_record_bounds_run", 6),
        ("physical_canonical_record_run", 4),
        ("physical_zero_stamp_run", 3),
        ("physical_inverse_before_receipt_run", 6),
        ("physical_retirement_resume_run", 17),
        ("physical_stage_placement_run", 5),
    ),
    "install": (
        ("undo_run", 35),
        ("resume_run", 34),
        ("rollback_run", 18),
        ("rollback_undo_run", 17),
        ("single_upgrade_run", 21),
        ("single_uninstall_run", 21),
        ("incomplete_run", 19),
        ("before_effect_run", 4),
        ("before_sync_run", 9),
        ("between_syncs_run", 10),
        ("observation_fences_run", 20),
        ("sequence_limit_run", 18),
        ("sequence_exhausted_run", 2),
    ),
}


_DIRECTED_VARS = {
    "owner": ("last", "s"),
    "handoff": ("dispatched", "history", "last", "s"),
    "overlap": ("c", "frozen", "frozenAdmission", "fullSeen", "last", "lockedWriter", "raceSeen"),
    "approval": ("dispatched", "last", "s"),
    "custody": ("dispatched", "last", "s"),
    "install": ("last", "s"),
}


def directed_cases(model: str) -> tuple[tuple[str, int], ...]:
    require(type(model) is str and model in _DIRECTED, f"unknown Desk directed model: {model!r}")
    return _DIRECTED[model]


def exact_inventory(lane: Path, names: tuple[str, ...]) -> None:
    require(lane.is_dir(), f"missing Desk inventory directory: {lane}")
    evidence._canonical(lane)
    expected = set(names)
    found = {item.name for item in lane.iterdir()}
    require(found == expected,
            f"wrong Desk inventory at {lane}: missing {sorted(expected - found)}, "
            f"unexpected {sorted(found - expected)}")


def directed_command(binary: Path, lane: Path, model: str, inputs: tuple[evidence.Input, ...],
                     mode: str) -> evidence.Command:
    """Plan one positive directed lane using pins from an independent generation receipt."""
    cases = directed_cases(model)
    require(mode in check_modes.given(("none", "speed")), "invalid Odin mode")
    evidence._canonical(binary)
    names = tuple(f"{name}.itf.json" for name, _ in cases)
    exact_inventory(lane, names)
    require(type(inputs) is tuple and
            all(type(item) is evidence.Input and isinstance(item.path, Path) for item in inputs),
            "expected ordered Desk directed input pins")
    missing = sorted({lane / name for name in names} - {item.path for item in inputs})
    require(not missing, f"missing Desk directed input pins: {', '.join(map(str, missing))}")
    require(tuple(item.path for item in inputs) == tuple(lane / name for name in names),
            f"wrong ordered Desk directed input pins: {lane}")
    limit = 16 * 1024 * 1024 if model == "custody" else sys.maxsize - 1
    for item, (_, rows) in zip(inputs, cases, strict=True):
        require(type(item.sha256) is str and re.fullmatch(r"[0-9a-f]{64}", item.sha256),
                f"invalid Desk directed input pin: {item.path}")
        entry, data = evidence._read(item.path, data=True, limit=limit)
        require(entry["sha256"] == item.sha256, f"Desk directed bytes changed: {item.path}")
        try:
            evidence._trace(data, f"tests/deskproof/{model}.qnt", None, _DIRECTED_VARS[model], rows, rows)
        except ValueError as error:
            raise evidence.Rejected(f"{item.path}: {error}") from error
    argv = (str(binary), model, *(str(item.path) for item in inputs))
    return evidence.Command(f"{model}-directed", argv, ROOT, (), (binary, *inputs), 180,
                            mode=mode, select=r".*", lines=(f"deskproof {model}: {len(cases)} traces passed",))


def fixtures(lane, producer, cases):
    require(producer == PRODUCER and type(cases) is tuple and cases == CASES,
            "wrong saved handoff producer or ordered case list")
    exact_inventory(lane, tuple(case.name for case in CASES))
    inputs = []
    for case, pin in zip(cases, PINS, strict=True):
        path = lane / case.name
        entry, data = evidence._read(path, data=True, limit=TRACE_LIMIT)
        require(entry["sha256"] == pin, f"saved handoff bytes changed: {path}")
        evidence._trace(data, MODEL, None, ("last", "s"), case.rows, case.rows)
        inputs.append(evidence.Input(path, pin))
    return tuple(inputs)


def commands(binary: Path, lane: Path, producer: str, cases: tuple[Case, ...],
             mode: str) -> tuple[evidence.Command, ...]:
    inputs = fixtures(lane, producer, cases)
    evidence._canonical(binary)
    require(mode in check_modes.given(("none", "speed")), "invalid Odin mode")
    plan = []
    for item in inputs:
        expected_exit = int(item.path.name == "serial-ceiling.itf.json")
        if expected_exit:
            lines = (
                f"handoff trace={json.dumps(str(item.path), ensure_ascii=False)} {SERIAL_DIFFERENCE}",
                f"deskproof handoff: failed trace 0 at {item.path}",
            )
        else:
            lines = ("deskproof handoff: 1 traces passed",)
        plan.append(evidence.Command(
            item.path.name.removesuffix(".itf.json"), (str(binary), "handoff", str(item.path)),
            ROOT, (), (binary, item), 60, mode=mode, exit=expected_exit, select=r".*", lines=lines,
        ))
    return tuple(plan)


def replay_verdict(command, status, stdout, stderr):
    expected = ("\n".join(command.lines) + "\n").encode()
    streams = (b"", expected) if command.exit else (expected, b"")
    require((status, stdout, stderr) == (command.exit, *streams),
            f"unexpected Desk replay exit or streams: {command.label}")


def control_verdict(name, differences, scratch, status, stdout, stderr):
    native_tests.clean((f"handoff.{name}",), status, (stdout + b"\n" + stderr).decode("utf-8"))
    require(not any(line.startswith(b"handoff trace=") for line in stdout.splitlines()),
            f"unexpected handoff diagnostic on stdout: {name}")
    observed = [line for line in stderr.decode("utf-8").splitlines() if line.startswith("handoff trace=")]
    require(len(observed) == len(differences), f"wrong handoff diagnostic count: {name}")
    quoted = json.dumps(f"{scratch}/desk-handoff.", ensure_ascii=False)
    prefix = re.escape("handoff trace=" + quoted[:-1])
    trace = prefix + r'[A-Za-z0-9]{6}/trace\.itf\.json" '
    for line, difference in zip(observed, differences, strict=True):
        require(re.fullmatch(trace + re.escape(difference), line) is not None,
                f"wrong handoff diagnostic for {name}: {line}")


def environment(scratch):
    home = scratch / "home"
    config, state, cache = home / ".config", home / ".local/state", home / ".cache"
    for path in (home, home / ".local", config, state, cache):
        path.mkdir(mode=0o700)
    return dict(HOME=str(home), XDG_CONFIG_HOME=str(config), XDG_STATE_HOME=str(state),
                XDG_CACHE_HOME=str(cache), TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch),
                OTEL_SDK_DISABLED="true", NO_COLOR="1", LC_ALL="C")


def foreground(argv, cwd, env, timeout, log):
    log.mkdir(mode=0o700)
    stdout, stderr = log / "stdout.log", log / "stderr.log"
    record = dict(argv=argv, cwd=str(cwd), env=env, timeout=timeout,
                  stdout=str(stdout), stderr=str(stderr), exit=None, state="launch-failed")
    try:
        with evidence._open_new(stdout) as out, evidence._open_new(stderr) as err:
            with subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                  stdout=out, stderr=err, process_group=0) as child:
                record["state"] = "interrupted"
                try:
                    record["exit"] = child.wait(timeout=timeout)
                    record["state"] = "exited"
                except subprocess.TimeoutExpired:
                    record["state"] = "timeout"
                finally:
                    if record["state"] != "exited":
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        record["exit"] = child.wait()
            evidence._sync(out)
            evidence._sync(err)
    finally:
        evidence._write(log / "process.json", evidence._json(record))
    require(record["state"] == "exited", f"no terminal verdict: {log}/process.json")
    return (record["exit"], *(evidence._read(path, data=True, limit=LOG_LIMIT, empty=True)[1]
                              for path in (stdout, stderr)))


def file_mark(path):
    try:
        real = path.resolve(strict=True)
        return (str(path), evidence._describe(real, limit=FILE_LIMIT, linked=True))
    except FileNotFoundError as error:
        raise evidence.Rejected(f"missing preflight input: {path}") from error


def check_marks(marks, stage):
    for path, expected in marks:
        _, current = file_mark(Path(path))
        require(current == expected, f"preflight input changed {stage}: {path}")


def dependency_closure(graph, expected_sources, expected_loads):
    document = evidence._decode(evidence._read(graph, data=True, limit=LOG_LIMIT)[1])
    require(type(document) is dict, f"invalid dependency graph: {graph}")
    paths = set()
    for category, required in (("source_files", expected_sources), ("load_files", expected_loads)):
        items = document.get(category)
        require(type(items) is list and len(items) <= 10_000, f"invalid {category}: {graph}")
        require(all(type(item) is str and "\0" not in item and Path(item).is_absolute()
                    and ".." not in Path(item).parts for item in items), f"invalid dependency path: {graph}")
        vector = tuple(Path(item) for item in items)
        missing = sorted(set(required) - set(vector))
        require(len(set(vector)) == len(vector) and not missing,
                f"duplicate or missing {category}: {graph}: {', '.join(map(str, missing))}")
        paths.update(vector)
    return tuple(file_mark(path) for path in sorted(paths))


def build(odin, package, binary, mode, scratch, output, source, loads=(), *, tests=False):
    graph = output / f"{binary.name}.dependencies.json"
    flags = ("-build-mode:test", native_tests.STATE_LOG, "-define:ODIN_TEST_THREADS=1",
             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true") if tests else ()
    argv = (str(odin), "build", str(package), *flags, *VET, f"-o:{mode}",
            f"-out:{binary}", "-export-dependencies:json", f"-export-dependencies-file:{graph}")
    with tempfile.TemporaryDirectory(prefix="build.", dir=scratch) as work:
        env = environment(Path(work))
        env["PATH"] = os.pathsep.join((str(odin.parent), "/usr/bin", "/bin", "/usr/sbin", "/sbin"))
        status, _, _ = foreground(argv, ROOT, env, 300, output / f"{binary.name}-build")
        require(status == 0, f"build failed: {output}/{binary.name}-build/process.json")
    evidence._canonical(binary)
    require(os.access(binary, os.X_OK), f"build did not produce an executable: {binary}")
    return dependency_closure(graph, source, loads) + (file_mark(graph), file_mark(binary))


def preflight(odin, scratch, output, mode):
    require(mode in check_modes.select(("none", "speed")), "invalid Odin mode")
    originals = HANDOFF / "testdata"
    inputs = fixtures(originals, PRODUCER, CASES)
    entry, tests = REPLAY / "main_darwin.odin", HANDOFF / "replay_darwin_test.odin"
    replay_source = HANDOFF / "replay_darwin.odin"
    frozen = tuple(ROOT / name for name in FROZEN_LOADS)
    helpers = tuple(ROOT / name for name in PYTHON_INPUTS)
    fixed = (odin, ROOT / SQLITE, entry, tests, replay_source, ROOT / MODEL, *frozen,
             *helpers, *(item.path for item in inputs))
    before = tuple(file_mark(path) for path in fixed)
    evidence._canonical(ROOT / SQLITE)
    lane = output / "saved"
    lane.mkdir(mode=0o700)
    # snapshot() takes an empty destination, so give each input its own staging directory.
    for item in inputs:
        with tempfile.TemporaryDirectory(prefix="snapshot.", dir=output) as stage:
            evidence.snapshot(item, Path(stage), max_bytes=TRACE_LIMIT)
            (Path(stage) / item.path.name).rename(lane / item.path.name)

    runner, test_runner = output / "deskproof", output / "handoff-tests"
    closure = build(odin, REPLAY, runner, mode, scratch, output, (entry, replay_source))
    check_marks(before, "during replay build")
    plan = commands(runner, lane, PRODUCER, CASES, mode)
    closure += tuple(file_mark(item.path) for item in fixtures(lane, PRODUCER, CASES))
    test_closure = build(odin, HANDOFF, test_runner, mode, scratch, output, (tests, replay_source),
                         (*frozen, *(item.path for item in inputs)), tests=True)
    check_marks(before + closure, "during native test build")
    sealed = before + closure + test_closure
    evidence._write(output / "inputs.json", evidence._json(sealed))

    def check_inputs():
        check_marks(sealed, "during saved handoff preflight")
        evidence._canonical(ROOT / SQLITE)
        fixtures(originals, PRODUCER, CASES)
        fixtures(lane, PRODUCER, CASES)

    def invoke(label, argv, cwd, timeout, verdict):
        check_inputs()
        with tempfile.TemporaryDirectory(prefix="invoke.", dir=scratch) as work:
            work = Path(work)
            env = environment(work)
            try:
                result = foreground(argv, cwd, env, timeout, output / label)
            finally:
                check_inputs()
            require(sorted(path.name for path in work.iterdir()) == ["home"],
                    f"native scratch was not closed: {output}/{label}")
            verdict(work, *result)

    for command in plan:
        invoke(command.label, command.argv, command.cwd, command.timeout,
               lambda work, *result: replay_verdict(command, *result))
    for name, differences in CONTROLS:
        invoke(name, (str(test_runner), f"-tests:handoff.{name}"), ROOT, 60,
               lambda work, *result: control_verdict(name, differences, work, *result))
    check_inputs()


def overlap_lines(path, failure):
    if failure is None:
        return ("deskproof overlap: 1 traces passed",)
    return (f"overlap trace={path} step={failure} {OVERLAP_DIFFERENCE}",
            f"deskproof overlap: failed trace 0 at {path}")


def overlap_receipt():
    originals = ROOT / OVERLAP_109
    exact_inventory(originals, OVERLAP_BASELINES)
    receipt_path = originals / "receipt.baseline"
    receipt_mark, data = evidence._read(receipt_path, data=True, limit=LOG_LIMIT)
    require(receipt_mark["sha256"] == OVERLAP_RECEIPT_SHA, "saved overlap 109 receipt bytes changed")
    receipt = evidence._decode(data)
    model = ROOT / OVERLAP_MODEL
    model_mark = evidence._describe(model, limit=FILE_LIMIT)
    require(receipt["source"] == OVERLAP_MODEL and model_mark["sha256"] == receipt["sha256"],
            "saved overlap 109 model bytes changed")
    return receipt, ((str(receipt_path), receipt_mark), (str(model), model_mark))


def stage_overlap_witnesses(lane):
    originals = ROOT / OVERLAP_109
    receipt, marks = overlap_receipt()
    fixed = list(marks)
    attempts = receipt["strict"]["attempts"]
    plan = []
    evidence._mkdir(lane)
    for key, stem, rows in OVERLAP_WITNESSES:
        source = originals / f"{stem}.baseline"
        mark, witness = evidence._read(source, data=True, limit=TRACE_LIMIT)
        require(mark["sha256"] == attempts[key]["sha256"], f"saved overlap 109 witness bytes changed: {source}")
        evidence._trace(witness, OVERLAP_MODEL, None, _DIRECTED_VARS["overlap"], rows, rows)
        fixed.append((str(source), mark))
        doc = evidence._decode(witness)
        doc["states"].pop()
        # The tracked exports use compact JSON in source key order with no trailing newline.
        predecessor = json.dumps(doc, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()
        for name, label, data, count, failure in (
            (key, stem, witness, rows, rows - 1),
            (f"{key}-pre", f"{stem}-pre", predecessor, rows - 1, None),
        ):
            expected = attempts[name]
            status = int(failure is not None)
            require(evidence._digest(data) == expected["sha256"],
                    f"saved overlap 109 predecessor bytes changed: {label}")
            require((expected["steps"], expected["exit"], expected["firstFailure"], expected["transcript"])
                    == (count, status, failure, "\n".join(overlap_lines("<trace>", failure)) + "\n"),
                    f"wrong saved overlap 109 receipt expectation: {label}")
            path = lane / f"{label}.itf.json"
            staged = evidence._write(path, data)
            require(staged["sha256"] == expected["sha256"], f"saved overlap 109 staged bytes changed: {path}")
            fixed.append((str(path), staged))
            plan.append({"trace": path.name, "rows": count, "exit": status,
                         "firstFailure": failure, "sha256": expected["sha256"]})
    # The tracked scope has no external custody descriptors or full-history operands.
    missing = [{"case": name, "rows": attempts[name]["steps"], "sha256": attempts[name]["sha256"]}
               for name in ("original", "current")]
    return tuple(fixed), plan, missing


def overlap_control_verdict(status, stdout, stderr):
    native_tests.clean((OVERLAP_CONTROL,), status, (stdout + b"\n" + stderr).decode("utf-8"))
    require(not any(line.startswith(b"overlap trace=") for line in stdout.splitlines()),
            "unexpected overlap diagnostic on stdout")
    expected = (
        f"overlap trace=native strict mutation step=12 {OVERLAP_DIFFERENCE}",
        f"overlap trace=native strict mutation step=3 {OVERLAP_DIFFERENCE}",
        "overlap trace=native strict mutation step=2 field=run.frozen expected=captured admission actual=0",
    )
    observed = tuple(line for line in stderr.decode("utf-8").splitlines() if line.startswith("overlap trace="))
    require(observed == expected, "wrong saved overlap 109 native control diagnostics")


def invoke_overlap(scratch, output, check_inputs, label, argv, verdict):
    check_inputs(f"before {label}")
    with tempfile.TemporaryDirectory(prefix="invoke.", dir=scratch) as work:
        work = Path(work)
        env = environment(work)
        try:
            result = foreground(argv, ROOT, env, 60, output / label)
        finally:
            check_inputs(f"during {label}")
        require(sorted(path.name for path in work.iterdir()) == ["home"],
                f"native scratch was not closed: {output}/{label}")
        verdict(*result)
        return result


def run_overlap_cases(runner, lane, plan, mode, scratch, output, check_inputs):
    for case in plan:
        path = lane / case["trace"]
        label = path.name.removesuffix(".itf.json")
        command = evidence.Command(label, (str(runner), "overlap", str(path)), ROOT, (),
                                   (runner, evidence.Input(path, case["sha256"])), 60, mode=mode,
                                   exit=case["exit"], select=r".*", lines=overlap_lines(path, case["firstFailure"]))
        invoke_overlap(scratch, output, check_inputs, label, command.argv,
                       lambda *result: replay_verdict(command, *result))


def overlap_preflight(odin, scratch, output, mode):
    require(mode in check_modes.select(("none", "speed")), "invalid Odin mode")
    # The public consumer explicitly selects historical initialization in a sim lane.
    lane = output / "sim"
    trace_marks, plan, missing = stage_overlap_witnesses(lane)
    overlap = REPLAY / "overlap"
    entry, replay_source = REPLAY / "main_darwin.odin", overlap / "replay_darwin.odin"
    wire, tests = overlap / "wire_darwin.odin", overlap / "strict_darwin_test.odin"
    archive = ROOT / SQLITE
    evidence._canonical(archive)
    fixed = (odin, archive, entry, replay_source, wire, tests, *(ROOT / name for name in PYTHON_INPUTS))
    sealed = tuple(file_mark(path) for path in fixed)

    def check_inputs(stage):
        check_marks(sealed, stage)
        evidence._canonical(archive)
        exact_inventory(ROOT / OVERLAP_109, OVERLAP_BASELINES)
        evidence._directory(lane, tuple(case["trace"] for case in plan))
        for path, mark in trace_marks:
            operand = Path(path)
            require(evidence._describe(operand, limit=LOG_LIMIT, private=operand.parent == lane) == mark,
                    f"saved overlap 109 input changed: {path}")

    runner, test_runner = output / "deskproof", output / "overlap-tests"
    check_inputs("before replay build")
    sealed += build(odin, REPLAY, runner, mode, scratch, output, (entry, replay_source, wire))
    check_inputs("during replay build")
    sealed += build(odin, overlap, test_runner, mode, scratch, output, (tests, replay_source, wire), tests=True)
    check_inputs("during native test build")
    evidence._write(output / "inputs.json", evidence._json(trace_marks + sealed))

    run_overlap_cases(runner, lane, plan, mode, scratch, output, check_inputs)
    invoke_overlap(scratch, output, check_inputs, OVERLAP_CONTROL.split(".", 1)[1],
                   (str(test_runner), f"-tests:{OVERLAP_CONTROL}"), overlap_control_verdict)
    check_inputs("after saved overlap 109 preflight")
    return {"replays": plan, "controls": [OVERLAP_CONTROL], "missingOriginals": missing}


def absolute_path(value, label):
    path = Path(value)
    require(path.is_absolute() and path.anchor == "/" and ".." not in path.parts
            and value == str(path) and not any(ord(char) < 32 or ord(char) == 127 for char in value),
            f"expected canonical absolute {label}: {value!r}")
    return path


def overlap_generation_inputs(case, receipt, manifest, count):
    origin = receipt["origin109"]
    models = origin["input"]
    if case == "current":
        key = receipt["summaries"]["sim"].get("producer")
        changes = {**OVERLAP_CURRENT_MODEL_CHANGES, OVERLAP_MODEL: receipt["sha256"]}
        models = {path: {**pin, "sha256": changes.get(path, pin["sha256"])} for path, pin in models.items()}
    else:
        key = origin.get("key")
    require(type(key) is str and re.fullmatch(r"[0-9a-f]{64}", key)
            and type(manifest) is dict and manifest.get("key") == key,
            f"wrong overlap generation key: {case}")
    inputs = manifest["inputs"]
    # Match the generation manifest's evidence-key encoding.
    digest = evidence._digest(json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode())
    require(digest == key, f"wrong overlap generation key: {case}")
    require(inputs["files"] == models and inputs["raven"] == origin["raven"],
            f"wrong overlap generation models or Raven commit: {case}")
    require(evidence._json([manifest[k] for k in ("result", "exit", "processExit", "cleanup")])
            == evidence._json(["passed", 0, 0, "complete"]), f"unsuccessful overlap generation: {case}")
    require(inputs["argv"] == origin["argv"] and len(manifest["products"]) == count,
            f"wrong overlap generation arguments or product count: {case}")
    return key, inputs["raven"], models


def overlap_generation(case, receipt, manifest, trace_mark):
    key, raven, models = overlap_generation_inputs(case, receipt, manifest, 1000)
    products = [item for item in manifest["products"] if Path(item["path"]).name == "109.itf.json"]
    require(len(products) == 1, f"expected one overlap generation product 109.itf.json: {case}")
    product = products[0]
    # Recorded paths bind the product to the producer. Only explicit local copies are read.
    location = absolute_path(product["path"], f"{case} recorded product")
    argv = receipt["origin109"]["argv"][:-1] + [str(location.parent / "{seq}.itf.json")]
    require(manifest["argv"] == argv and
            (product["length"], product["sha256"]) == (trace_mark["length"], trace_mark["sha256"]),
            f"wrong overlap generation product binding: {case}")
    return {"key": key, "raven": raven, "models": models, "product": product}


def stage_overlap_originals(lane, sources):
    receipt, marks = overlap_receipt()
    attempts = receipt["strict"]["attempts"]
    prefix_path = ROOT / OVERLAP_109 / "historical_109_prefix.baseline"
    prefix_mark, prefix = evidence._read(prefix_path, data=True, limit=TRACE_LIMIT)
    require(prefix_mark["sha256"] == attempts["prefix"]["sha256"], "saved overlap 109 prefix bytes changed")
    variables = _DIRECTED_VARS["overlap"]
    failure = OVERLAP_ORIGINAL_FAILURE
    rows = OVERLAP_ORIGINAL_ROWS
    evidence._trace(prefix, OVERLAP_MODEL, None, variables, failure + 1, failure + 1)
    prefix_states = evidence._json(evidence._decode(prefix)["states"])
    fixed = [*marks, (str(prefix_path), prefix_mark)]
    paths = [path for pair in sources for path in pair]
    require(len(set(paths)) == len(paths), "duplicate overlap original input paths")
    plan, copies, histories = [], [], []
    for (case, (size, sha256)), (trace_path, manifest_path) in zip(
            OVERLAP_GENERATION_PINS.items(), sources, strict=True):
        manifest_mark, data = evidence._read(manifest_path, data=True, limit=size)
        require((manifest_mark["length"], manifest_mark["sha256"]) == (size, sha256),
                f"overlap generation manifest bytes changed: {case}")
        if case == "original":
            require(receipt["origin109"]["receipt"] == {"length": size, "sha256": sha256},
                    "wrong origin109 manifest binding")
        trace_mark, trace = evidence._read(trace_path, data=True, limit=OVERLAP_ORIGINAL_BYTES)
        attempt = attempts[case]
        require((trace_mark["length"], trace_mark["sha256"]) == (OVERLAP_ORIGINAL_BYTES, attempt["sha256"]),
                f"overlap original trace bytes changed: {case}")
        if case == "original":
            require(receipt["trace109"] == {key: trace_mark[key] for key in ("length", "sha256")},
                    "wrong origin109 trace binding")
        require((attempt["steps"], attempt["exit"], attempt["firstFailure"], attempt["transcript"])
                == (rows, 1, failure, "\n".join(overlap_lines("<trace>", failure)) + "\n"),
                f"wrong overlap original replay expectation: {case}")
        generation = overlap_generation(case, receipt, evidence._decode(data), trace_mark)
        evidence._trace(trace, OVERLAP_MODEL, None, variables, rows, rows)
        states = evidence._decode(trace)["states"]
        require(all(row["lockedWriter"] is False for row in states), f"wrong overlap original start: {case}")
        require(evidence._json(states[:failure + 1]) == prefix_states,
                f"overlap original states disagree with tracked prefix: {case}")
        histories.append(evidence._json(states))
        fixed.extend(((str(trace_path), trace_mark), (str(manifest_path), manifest_mark)))
        name = f"historical_109_{case}.itf.json"
        copies.append((lane / name, trace, trace_mark["sha256"]))
        plan.append({"case": case, "trace": name, "sha256": trace_mark["sha256"], "rows": rows,
                     "exit": 1, "firstFailure": failure, "fullyComparedRows": failure, "failedRows": 1,
                     "unexecutedRows": rows - failure - 1, "generation": {**generation, "manifest": manifest_mark}})
    require(histories[0] == histories[1], "overlap original and current states disagree")
    evidence._mkdir(lane)
    staged = []
    for path, data, sha256 in copies:
        mark = evidence._write(path, data)
        require(mark["sha256"] == sha256, f"staged overlap original bytes changed: {path}")
        staged.append((str(path), mark))
    return tuple(fixed), tuple(staged), plan


def overlap_originals_preflight(odin, scratch, output, mode, sources):
    require(mode in check_modes.select(("none", "speed")), "invalid Odin mode")
    lane = output / "sim"
    trace_marks, staged, plan = stage_overlap_originals(lane, sources)
    overlap = REPLAY / "overlap"
    entry = REPLAY / "main_darwin.odin"
    required = (entry, overlap / "replay_darwin.odin", overlap / "wire_darwin.odin")
    archive = ROOT / SQLITE
    fixed = (odin, archive, *required, *(ROOT / name for name in PYTHON_INPUTS))
    sealed = tuple(file_mark(path) for path in fixed)

    def check_inputs(stage):
        check_marks(sealed, stage)
        evidence._canonical(archive)
        exact_inventory(ROOT / OVERLAP_109, OVERLAP_BASELINES)
        evidence._directory(lane, tuple(case["trace"] for case in plan))
        for _, mark in trace_marks:
            evidence._intact(mark)
        for _, mark in staged:
            evidence._intact(mark, private=True)

    runner = output / "deskproof"
    check_inputs("before replay build")
    sealed += build(odin, REPLAY, runner, mode, scratch, output, required)
    check_inputs("during replay build")
    evidence._write(output / "inputs.json", evidence._json(trace_marks + staged + sealed))
    run_overlap_cases(runner, lane, plan, mode, scratch, output, check_inputs)
    check_inputs("after overlap originals preflight")
    return {"replays": plan, "oldNativeLogs": "missing"}


def overlap_action(event, index):
    # These are the choice operands from overlap.step. The recorded projection
    # and verdict fields are deliberately outside the predictor's inputs.
    message = f"illegal overlap action at row {index}"
    require(type(event) is dict and type(event.get("op")) is str, message)
    operands = []
    for name in ("target", "arg"):
        wrapped = event.get(name)
        require(type(wrapped) is dict and wrapped.keys() == {"#bigint"}, message)
        value = wrapped["#bigint"]
        require(type(value) is str and re.fullmatch(r"0|[1-9][0-9]?", value), message)
        operands.append(int(value))
    op, (target, arg) = event["op"], operands
    if index == 0:
        legal = (op, target, arg) == ("init", 0, 0)
    elif op == "probe":
        legal = (1 <= target <= 22 and arg == 0) or (target == 1 and 1 <= arg <= 3)
    else:
        bounds = {
            "Run": (1, 4, 1), "Reload": (1, 2, 0), "freezeTwo": (1, 1, 0),
            "Start": (1, 4, 0), "Cancel": (1, 4, 1), "Settle": (1, 4, 2),
            "slotProbe": (2, 3, 0),
        }
        low, high, max_arg = bounds.get(op, (1, 0, 0))
        legal = low <= target <= high and arg <= max_arg
    require(legal, message)
    return op, target, arg


def predict_overlap_failure(states):
    actions = [overlap_action(row["last"], index) for index, row in enumerate(states)]
    selection, captured = 1, None
    for index, (op, target, arg) in enumerate(actions[1:], 1):
        if op == "freezeTwo":
            require(captured is None, f"second overlap freeze at row {index}")
            captured = selection
        elif op == "Reload":
            selection = target
        elif op in ("probe", "slotProbe"):
            require(selection == 1 and captured is None, f"illegal overlap probe at row {index}")
        elif op == "Run":
            require(target == 1 and (arg == 0 or captured is not None),
                    f"illegal first overlap Run at row {index}")
            # Under init this Run always appends. The ordinal cannot return
            # to 1, so no later Run can produce the first discrepancy.
            return index if arg == 1 and selection != captured else None
    raise evidence.Rejected("missing overlap Run")


@dataclass(frozen=True)
class OrderEntry:
    index: int
    recorded_path: str
    length: int
    sha256: str


@dataclass(frozen=True)
class DerivedOrder:
    entries: tuple[OrderEntry, ...]


@dataclass(frozen=True)
class PlanTrace:
    first: int | None
    word: tuple[tuple[str, int, int], ...]


@dataclass(frozen=True)
class PinnedBatch:
    names: tuple[str, ...]
    mark: dict[str, object]
    traces: tuple[PlanTrace, ...] | None = None


@dataclass(frozen=True)
class IsolatedOnly:
    pass


def derive_sim_order(products, recorded_parent):
    # The common parent cannot affect the driver's ascending path-string order.
    names = tuple(f"{index}.itf.json" for index in range(OVERLAP_CORPUS_SIZE))
    require(set(products) == set(names), "wrong overlap order product inventory")
    return DerivedOrder(tuple(
        OrderEntry(index, f"{recorded_parent}/{name}", products[name]["length"], products[name]["sha256"])
        for index, name in sorted(enumerate(names), key=lambda item: item[1])
    ))


def overlap_batch_document(path, summary):
    size, sha256 = OVERLAP_BATCH_PIN
    require(summary.get("plan") == {"length": size, "sha256": sha256}, "wrong overlap batch plan receipt")
    try:
        mark, data = evidence._read(path, data=True, limit=size)
    except FileNotFoundError as error:
        raise evidence.Rejected(f"strict gate open, original overlap batch plan unavailable: {path}") from error
    require((mark["length"], mark["sha256"]) == (size, sha256), "overlap batch plan bytes changed")
    return evidence._decode(data), mark


def overlap_argv_order(argv, names):
    require(type(argv) is list and len(argv) == len(names) + 2
            and all(type(arg) is str for arg in argv) and argv[1] == "overlap",
            "strict gate open, original overlap plan has no supported batch argv")
    paths = tuple(Path(arg) for arg in argv[2:])
    order = tuple(path.name for path in paths)
    require(set(order) == set(names) and len(set(order)) == len(order)
            and len({path.parent for path in paths}) == 1
            and all(path.parent.name == "sim" and arg == str(path) and ".." not in path.parts
                    for arg, path in zip(argv[2:], paths, strict=True)),
            "wrong original overlap batch operands")
    return order


def plan_descriptor(value, label, limit):
    require(type(value) is dict and value.keys() == {"path", "length", "sha256"}
            and type(value["path"]) is str and type(value["length"]) is int
            and 0 < value["length"] <= limit and type(value["sha256"]) is str
            and re.fullmatch(r"[0-9a-f]{64}", value["sha256"]), f"invalid overlap plan {label} descriptor")
    return value


def plan_trace(entry):
    rows = OVERLAP_ORIGINAL_ROWS
    first, runs, word = entry["first"], entry["runs"], entry["word"]
    require(first is None or (type(first) is int and 0 < first < rows), "invalid overlap plan first")
    require(type(word) is list and len(word) == rows, "invalid overlap plan word")
    actions = []
    for index, action in enumerate(word):
        require(type(action) is list and len(action) == 3 and type(action[0]) is str
                and all(type(value) is int and 0 <= value <= 99 for value in action[1:]),
                f"invalid overlap plan word at row {index}")
        op, target, arg = action
        actions.append(overlap_action({"op": op, "target": {"#bigint": str(target)},
                                       "arg": {"#bigint": str(arg)}}, index))
    run_indices = [index for index, (op, _, _) in enumerate(actions) if op == "Run"]
    require(type(runs) is list and len(runs) == len(run_indices) and runs, "invalid overlap plan Run inventory")
    reasons = ("Busy", "Unselected", "Exhausted", "Stale", "Reserve")
    for index, run in zip(run_indices, runs, strict=True):
        require(type(run) is list and len(run) == 4 and type(run[0]) is int and run[0] == index
                and all(type(reason) is str and reason in reasons for reason in run[1:]),
                f"invalid overlap plan Run at row {index}")
    require(first == next((index for index, historical, _, writer in runs
                           if historical == "Reserve" and writer == "Stale"), None),
            "overlap plan first disagrees with Run entries")
    return PlanTrace(first, tuple(actions))


def read_pinned_batch(plan, mark, receipt, names, products):
    if type(plan) is dict and plan.keys() == {"argv"}:
        return PinnedBatch(overlap_argv_order(plan["argv"], names), mark)
    require(type(plan) is dict and plan.keys() == {"model", "commit", "exe", "producer", "mode", "files"},
            "strict gate open, original overlap plan has no supported batch argv or producer shape")
    require(plan["mode"] == "sim" and type(plan["commit"]) is str and re.fullmatch(r"[0-9a-f]{40}", plan["commit"]),
            "invalid overlap plan mode or commit")
    model = plan_descriptor(plan["model"], "model", FILE_LIMIT)
    require(model == {"path": OVERLAP_MODEL, "length": OVERLAP_BATCH_MODEL_BYTES, "sha256": receipt["sha256"]},
            "wrong overlap plan model")
    exe = plan_descriptor(plan["exe"], "executable", FILE_LIMIT)
    executable = absolute_path(exe["path"], "recorded overlap executable")
    require(executable.name and {key: exe[key] for key in ("length", "sha256")} == receipt["strict"]["executable"],
            "wrong overlap plan executable")
    producer = plan["producer"]
    require(type(producer) is list and len(producer) == 1 and type(producer[0]) is list
            and len(producer[0]) == 2 and producer[0][0] == receipt["summaries"]["sim"]["producer"],
            "wrong overlap plan producer")
    result = plan_descriptor(producer[0][1], "producer result", LOG_LIMIT)
    size, sha256 = OVERLAP_GENERATION_PINS["current"]
    require(result == {"path": OVERLAP_RESULT_PATH, "length": size, "sha256": sha256},
            "wrong overlap plan producer result")

    files = plan["files"]
    require(type(files) is list and len(files) == len(names), "wrong overlap plan file inventory")
    inputs, traces = [], []
    for name, entry in zip(names, files, strict=True):
        require(type(entry) is dict and entry.keys() == {"input", "prior", "first", "runs", "word"},
                f"invalid overlap plan file entry: {name}")
        current = plan_descriptor(entry["input"], "input", LOG_LIMIT)
        prior = plan_descriptor(entry["prior"], "prior", LOG_LIMIT)
        path = absolute_path(current["path"], "recorded overlap input")
        origin = absolute_path(prior["path"], "recorded prior overlap input")
        require(path.name == origin.name == name and path.parent.name == origin.parent.name == "sim"
                and str(path.parent) == OVERLAP_SIM_PARENT and str(origin.parent) == OVERLAP_PRIOR_PARENT,
                f"wrong overlap plan input or prior path: {name}")
        require(all(current[key] == products[name][key] for key in ("length", "sha256")),
                f"wrong overlap plan product binding: {name}")
        if name == OVERLAP_BATCH_TRACE:
            require((prior["length"], prior["sha256"]) ==
                    (OVERLAP_ORIGINAL_BYTES, receipt["strict"]["attempts"]["original"]["sha256"]),
                    "wrong overlap plan prior witness binding")
        inputs.append(OrderEntry(len(inputs), current["path"], current["length"], current["sha256"]))
        traces.append(plan_trace(entry))
    ordered = tuple(sorted(inputs, key=lambda entry: entry.recorded_path))
    parent = str(Path(inputs[0].recorded_path).parent)
    require(ordered == derive_sim_order(products, parent).entries, "wrong recorded overlap batch sort")
    return PinnedBatch(tuple(names[entry.index] for entry in ordered), mark, tuple(traces))


def overlap_corpus_manifest(path, receipt, names):
    size, sha256 = OVERLAP_GENERATION_PINS["current"]
    mark, data = evidence._read(path, data=True, limit=size)
    require((mark["length"], mark["sha256"]) == (size, sha256), "overlap corpus manifest bytes changed")
    manifest = evidence._decode(data)
    require(type(manifest) is dict and manifest.get("key") == OVERLAP_CORPUS_KEY,
            "wrong overlap corpus generation key")
    overlap_generation_inputs("current", receipt, manifest, len(names))
    destination = absolute_path(manifest["argv"][-1], "recorded overlap output template")
    recorded = destination.parent
    require(manifest["argv"] == receipt["origin109"]["argv"][:-1] + [str(recorded / "{seq}.itf.json")],
            "wrong overlap corpus generation output binding")
    products = {}
    for product in manifest["products"]:
        product_path = absolute_path(product["path"], "recorded overlap product")
        name = product_path.name
        require(product_path.parent == recorded and name not in products
                and type(product["length"]) is int and 0 < product["length"] <= LOG_LIMIT
                and type(product["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", product["sha256"]),
                f"invalid or duplicate overlap product: {product_path}")
        products[name] = product
    require(set(products) == set(names), "wrong overlap manifest product inventory")
    witness = products[OVERLAP_BATCH_TRACE]
    require((witness["length"], witness["sha256"])
            == (OVERLAP_ORIGINAL_BYTES, receipt["strict"]["attempts"]["current"]["sha256"]),
            "wrong overlap corpus 109 product binding")
    return products, mark


def stage_overlap_corpus(lane, products_dir, products, names, summary):
    exact_inventory(products_dir, names)
    evidence._mkdir(lane)
    sources, staged, predictions, negatives = [], [], {}, []
    rows = OVERLAP_ORIGINAL_ROWS
    for index, name in enumerate(names):
        product = products[name]
        source, data = evidence._read(products_dir / name, data=True, limit=product["length"])
        require((source["length"], source["sha256"]) == (product["length"], product["sha256"]),
                f"overlap product bytes changed: {name}")
        try:
            evidence._trace(data, OVERLAP_MODEL, None, _DIRECTED_VARS["overlap"], rows, rows)
            states = evidence._decode(data)["states"]
            require(all(row["lockedWriter"] is False for row in states), "wrong overlap corpus start")
            failure = predict_overlap_failure(states)
        except ValueError as error:
            raise evidence.Rejected(f"{name}: {error}") from error
        if failure is not None:
            negatives.append([index, failure, source["sha256"]])
        predictions[name] = {"index": index, "trace": name, "sha256": source["sha256"], "rows": rows,
                             "predicted": {"exit": int(failure is not None), "firstFailure": failure},
                             "fullyComparedRows": rows if failure is None else failure,
                             "failedRows": int(failure is not None),
                             "unexecutedRows": 0 if failure is None else rows - failure - 1}
        copy = evidence._write(lane / name, data)
        require((copy["length"], copy["sha256"]) == (source["length"], source["sha256"]),
                f"staged overlap product bytes changed: {name}")
        sources.append(source)
        staged.append(copy)
    require(evidence._json(negatives) == evidence._json(summary["negative"]),
            "overlap predictions disagree with the receipt failure ledger")
    counts = {"passed": len(names) - len(negatives),
              "completeRows": sum(row["fullyComparedRows"] for row in predictions.values()),
              "failures": len(negatives),
              "suffix": sum(row["unexecutedRows"] for row in predictions.values())}
    require(counts == summary["counts"] == OVERLAP_CORPUS_COUNTS, "wrong overlap corpus row totals")
    return sources, staged, predictions, counts


def overlap_corpus_preflight(odin, scratch, output, mode, manifest, products_dir, batch_plan):
    require(mode in check_modes.select(("none", "speed")), "invalid Odin mode")
    receipt, receipt_marks = overlap_receipt()
    summary = receipt["summaries"]["sim"]
    plan, plan_mark = overlap_batch_document(batch_plan, summary)
    names = tuple(f"{index}.itf.json" for index in range(OVERLAP_CORPUS_SIZE))
    products, manifest_mark = overlap_corpus_manifest(manifest, receipt, names)
    request = read_pinned_batch(plan, plan_mark, receipt, names, products)
    return _run_sim_corpus(odin, scratch, output, mode, receipt_marks, summary,
                           products_dir, products, manifest_mark, request)


def overlap_isolated_preflight(odin, scratch, output, mode, manifest, products_dir):
    require(mode in check_modes.select(("none", "speed")), "invalid Odin mode")
    receipt, receipt_marks = overlap_receipt()
    names = tuple(f"{index}.itf.json" for index in range(OVERLAP_CORPUS_SIZE))
    products, manifest_mark = overlap_corpus_manifest(manifest, receipt, names)
    return _run_sim_corpus(odin, scratch, output, mode, receipt_marks, receipt["summaries"]["sim"],
                           products_dir, products, manifest_mark, IsolatedOnly())


def check_pinned_trace_words(traces, staged, predictions):
    for trace, mark in zip(traces, staged, strict=True):
        name = Path(mark["path"]).name
        states = evidence._decode(evidence._intact(mark, private=True, data=True))["states"]
        word = tuple(overlap_action(row["last"], index) for index, row in enumerate(states))
        require(trace.word == word, f"overlap plan word disagrees with staged actions: {name}")
        require(trace.first == predictions[name]["predicted"]["firstFailure"],
                f"overlap plan first disagrees with staged prediction: {name}")


def write_derived_order(output, products, predictions):
    order = derive_sim_order(products, OVERLAP_SIM_PARENT)
    entries = []
    for ordinal, entry in enumerate(order.entries):
        name = f"{entry.index}.itf.json"
        entries.append({"ordinal": ordinal, "index": entry.index, "trace": name,
                        "recordedPath": entry.recorded_path, "length": entry.length, "sha256": entry.sha256})
    stop = next(({"ordinal": entry["ordinal"], "index": entry["index"], "trace": entry["trace"],
                  "firstFailure": predictions[entry["trace"]]["predicted"]["firstFailure"]}
                 for entry in entries if predictions[entry["trace"]]["predicted"]["exit"]), None)
    return evidence._write(output / "derived-order.json", evidence._json({
        "kind": "derived", "observed": False, "rule": "ascending Python string order of input.path",
        "provenance": {"driver": "ovall.py", "driverSha256": OVERLAP_DRIVER_SHA,
                       "historicalParent": OVERLAP_SIM_PARENT, "historicalPaths": "transcribed, unverified",
                       "receiptSha256": OVERLAP_RECEIPT_SHA, "producer": OVERLAP_CORPUS_KEY},
        "predictedStop": stop, "entries": entries,
    }))


def overlap_process_marks(log):
    return tuple(evidence._describe(log / name, limit=LOG_LIMIT, private=True, empty=empty)
                 for name, empty in (("process.json", False), ("stdout.log", True), ("stderr.log", True)))


def _run_sim_corpus(odin, scratch, output, mode, receipt_marks, summary, products_dir, products, manifest_mark,
                    request: PinnedBatch | IsolatedOnly):
    require(isinstance(request, (PinnedBatch, IsolatedOnly)), "unsupported overlap corpus request")
    names = tuple(f"{index}.itf.json" for index in range(OVERLAP_CORPUS_SIZE))
    lane = output / "sim"
    sources, staged, predictions, counts = stage_overlap_corpus(lane, products_dir, products, names, summary)
    external = tuple(mark for _, mark in receipt_marks)
    if isinstance(request, PinnedBatch):
        external += (request.mark,)
        if request.traces is not None:
            check_pinned_trace_words(request.traces, staged, predictions)
        first = next((name for name in request.names if predictions[name]["predicted"]["exit"]), None)
        require(first == OVERLAP_BATCH_TRACE and predictions[first]["predicted"]["firstFailure"] == OVERLAP_ORIGINAL_FAILURE
                and type(summary.get("firstUnfilteredExit")) is int and summary["firstUnfilteredExit"] == 1,
                "wrong first failure in original overlap batch order")
        ordinal = request.names.index(first)
        if request.traces is not None:
            require(ordinal == OVERLAP_BATCH_ORDINAL, "wrong first failure ordinal in original overlap batch order")
    external += (manifest_mark,)

    entry = REPLAY / "main_darwin.odin"
    required = (entry, REPLAY / "overlap/replay_darwin.odin", REPLAY / "overlap/wire_darwin.odin")
    archive = ROOT / SQLITE
    fixed = (odin, archive, *required, *(ROOT / name for name in PYTHON_INPUTS))
    seals = tuple(file_mark(path) for path in fixed)
    closure = ()
    published = ()
    runner = output / "deskproof"

    def check_fixed(stage):
        check_marks(seals, stage)
        evidence._canonical(archive)
        for mark in external:
            evidence._intact(mark)
        for mark in published:
            evidence._intact(mark, private=True)

    def check_corpus(stage):
        check_fixed(stage)
        check_marks(closure, stage)
        exact_inventory(products_dir, names)
        evidence._directory(lane, names)
        for source, copy in zip(sources, staged, strict=True):
            evidence._intact(source)
            evidence._intact(copy, private=True)

    if isinstance(request, IsolatedOnly):
        published += (write_derived_order(output, products, predictions),)
    check_corpus("before corpus replay build")
    closure = build(odin, REPLAY, runner, mode, scratch, output, required)
    seals += closure[-2:]  # Dependency graph and runner. Check the full closure at corpus boundaries.
    check_corpus("during corpus replay build")
    log_marks = list(overlap_process_marks(output / "deskproof-build"))
    inputs_mark = evidence._write(output / "inputs.json", evidence._json({
        "fixed": [*external, *seals], "buildClosure": closure, "products": sources, "staged": staged,
    }))
    predictions_mark = evidence._write(output / "predictions.json", evidence._json(list(predictions.values())))
    published += (inputs_mark, predictions_mark)
    if isinstance(request, PinnedBatch):
        failure_path = lane / first
        failure, _ = overlap_lines(failure_path, OVERLAP_ORIGINAL_FAILURE)
        command = evidence.Command("init-batch", (str(runner), "overlap", *(str(lane / name) for name in request.names)),
                                   ROOT, (), (), 60, mode=mode, exit=1,
                                   lines=(failure, f"deskproof overlap: failed trace {ordinal} at {failure_path}"))
        batch_exit, _, _ = invoke_overlap(scratch, output, check_corpus, command.label, command.argv,
                                          lambda *result: replay_verdict(command, *result))
        log_marks.extend(overlap_process_marks(output / command.label))

    records = []
    for name, source, copy in zip(names, sources, staged, strict=True):
        row = predictions[name]
        expected = row["predicted"]
        path = lane / name
        command = evidence.Command(f"init-{row['index']}", (str(runner), "overlap", str(path)),
                                   ROOT, (), (), 60, mode=mode, exit=expected["exit"],
                                   lines=overlap_lines(path, expected["firstFailure"]))

        def check_active(stage):
            check_fixed(stage)
            evidence._intact(source)
            evidence._intact(copy, private=True)

        status, _, _ = invoke_overlap(scratch, output, check_active, command.label, command.argv,
                                      lambda *result: replay_verdict(command, *result))
        # The matched diagnostic supplies the failure row when the exit is 1.
        observed = {"exit": status, "firstFailure": expected["firstFailure"]}
        row = {**row, "observed": observed, "process": str(output / command.label / "process.json"),
               "source": source, "staged": copy}
        log = output / command.label
        log_marks.extend(overlap_process_marks(log))
        log_marks.append(evidence._write(log / "accounting.json", evidence._json(row)))
        records.append(row)
    check_corpus("after isolated overlap replays")
    for mark in log_marks:
        evidence._intact(mark, private=True)
    observed_totals = dict.fromkeys(counts, 0)
    for row in records:
        observed = row["observed"]
        if observed["exit"] == 0:
            observed_totals["passed"] += 1
            observed_totals["completeRows"] += OVERLAP_ORIGINAL_ROWS
        else:
            observed_totals["failures"] += 1
            observed_totals["completeRows"] += observed["firstFailure"]
            observed_totals["suffix"] += OVERLAP_ORIGINAL_ROWS - observed["firstFailure"] - 1
    require(observed_totals == counts and len(records) == len(names)
            and sum(observed_totals[key] for key in ("completeRows", "failures", "suffix"))
            == len(names) * OVERLAP_ORIGINAL_ROWS, "wrong observed overlap corpus row totals")
    results = {"counts": observed_totals, "replays": records}
    if isinstance(request, IsolatedOnly):
        return {**results, **ISOLATED_STATUS, "derivedOrder": str(output / "derived-order.json")}
    return {**results, "strictGate": "open", "durableClaim": "failed",
            "batch": {"exit": batch_exit, "trace": first, "position": ordinal, "firstFailure": OVERLAP_ORIGINAL_FAILURE,
                      "process": str(output / "init-batch/process.json")}}


def raven_output_root():
    value = os.environ.get("RAVEN_OUTPUT_DIR")
    if value is None:
        raven = ROOT / "bin/raven"
        evidence._canonical(raven)
        require(raven.is_file() and os.access(raven, os.X_OK), "checkout Raven executable is unavailable")
        env = {key: os.environ[key] for key in ("HOME", "XDG_CONFIG_HOME", "RAVEN_BUILD_ROOT")
               if key in os.environ}
        env.update(PATH="/usr/bin:/bin", LC_ALL="C")
        result = subprocess.run((str(raven), "home", "--project", str(ROOT)), cwd=ROOT, env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True, timeout=30)
        value = result.stdout.decode("utf-8").removesuffix("\n")
    root = absolute_path(value, "Raven output root")
    evidence._canonical(root)
    require(root.is_dir(), f"Raven output root is not a directory: {root}")
    # Preserve the physical in-checkout layout as well as Raven's external layouts.
    require(root == ROOT / ".raven" or
            not (root.is_relative_to(ROOT) or ROOT.is_relative_to(root)),
            f"Raven output root overlaps the checkout: {root}")
    return root


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("scope", choices=("saved-handoff", "saved-overlap-109", OVERLAP_ORIGINALS,
                                          OVERLAP_ACCOUNTING, OVERLAP_ISOLATED))
    parser.add_argument("--odin", type=Path, required=True, help="resolved pinned Odin executable")
    parser.add_argument("--scratch-parent", type=Path, required=True, help="resolved odin_paths.py output")
    parser.add_argument("--output", required=True, help="new canonical directory under the Raven output root")
    for case in OVERLAP_GENERATION_PINS:
        parser.add_argument(f"--{case}-trace", help=f"absolute path to the recovered {case} trace")
        parser.add_argument(f"--{case}-manifest", help=f"absolute path to the immutable {case} generation receipt")
    parser.add_argument("--products", help="absolute directory containing the 1000 sealed init products")
    parser.add_argument("--batch-plan", help="absolute path to the original ordered init batch plan")
    options = parser.parse_args(argv)
    title = {"saved-handoff": "Saved handoff", "saved-overlap-109": "Saved overlap 109",
             OVERLAP_ORIGINALS: "Saved overlap 109 originals",
             OVERLAP_ACCOUNTING: "Saved overlap init accounting",
             OVERLAP_ISOLATED: "Saved overlap init isolated diagnostic"}[options.scope]
    diagnostic = "Batch was not run. Original evidence is unverified. Durable claim failed. Strict gate remains open."
    try:
        sources = ((options.original_trace, options.original_manifest), (options.current_trace, options.current_manifest))
        if options.scope == OVERLAP_ORIGINALS:
            require(all(value is not None for pair in sources for value in pair),
                    "both original and current trace and manifest paths are required")
            sources = tuple(tuple(absolute_path(value, "overlap original input") for value in pair) for pair in sources)
        elif options.scope == OVERLAP_ACCOUNTING:
            require(options.current_manifest and options.products and options.batch_plan,
                    "strict gate open, current manifest, products and original batch plan are required")
            require(options.current_trace is None and all(value is None for value in sources[0]),
                    f"original and single-trace inputs require the {OVERLAP_ORIGINALS} scope")
            corpus = tuple(absolute_path(value, "overlap corpus input")
                           for value in (options.current_manifest, options.products, options.batch_plan))
            require(os.environ.get("RAVEN_OUTPUT_DIR"), "accounting requires an explicit RAVEN_OUTPUT_DIR")
        elif options.scope == OVERLAP_ISOLATED:
            require(options.batch_plan is None, "isolated diagnostic refuses --batch-plan")
            require(options.current_trace is None and all(value is None for value in sources[0]),
                    f"original and single-trace inputs require the {OVERLAP_ORIGINALS} scope")
            require(options.current_manifest and options.products, "current manifest and products are required")
            corpus = tuple(absolute_path(value, "overlap corpus input")
                           for value in (options.current_manifest, options.products))
            require(os.environ.get("RAVEN_OUTPUT_DIR"), "isolated diagnostic requires an explicit RAVEN_OUTPUT_DIR")
        else:
            require(all(value is None for pair in sources for value in pair),
                    f"trace and manifest paths require the {OVERLAP_ORIGINALS} scope")
        if options.scope not in (OVERLAP_ACCOUNTING, OVERLAP_ISOLATED):
            require(options.products is None and options.batch_plan is None,
                    f"products and batch plan paths require the {OVERLAP_ACCOUNTING} scope")
        require(sys.platform == "darwin", f"{title.lower()} preflight requires Darwin")
        evidence._canonical(options.odin)
        require(os.access(options.odin, os.X_OK), "Odin executable is unavailable")
        evidence._directory(options.scratch_parent)
        output = absolute_path(options.output, "output path")
        root = raven_output_root()
        require(root in output.parents, f"output must be below the Raven output root: {root}")
        scratch_parent = options.scratch_parent
        require(not (output.is_relative_to(scratch_parent) or scratch_parent.is_relative_to(output)),
                f"output overlaps the scratch parent: {scratch_parent}")
        evidence._canonical(output.parent)
        mode = check_modes.tool().removeprefix("-o:")
        evidence._mkdir(output)
        with tempfile.TemporaryDirectory(prefix="run.", dir=scratch_parent) as scratch:
            if options.scope == "saved-handoff":
                preflight(options.odin, Path(scratch), output, mode)
                results = {"replays": [case.name for case in CASES], "controls": [name for name, _ in CONTROLS]}
            elif options.scope == "saved-overlap-109":
                results = overlap_preflight(options.odin, Path(scratch), output, mode)
            elif options.scope == OVERLAP_ORIGINALS:
                results = overlap_originals_preflight(options.odin, Path(scratch), output, mode, sources)
            elif options.scope == OVERLAP_ACCOUNTING:
                results = overlap_corpus_preflight(options.odin, Path(scratch), output, mode, *corpus)
            elif options.scope == OVERLAP_ISOLATED:
                results = overlap_isolated_preflight(options.odin, Path(scratch), output, mode, *corpus)
        evidence._write(output / "preflight.json", evidence._json({
            "scope": options.scope, "mode": mode, "exit": 0, **results,
        }))
        if options.scope == OVERLAP_ACCOUNTING:
            print(f"{title} recorded the strict failure ledger. Strict gate remains open. Logs at {output}")
        elif options.scope == OVERLAP_ISOLATED:
            print(f"{title} recorded isolated results. {diagnostic} Logs at {output}")
        else:
            print(f"{title} preflight passed. Logs at {output}")
    except KeyboardInterrupt:
        if options.scope != OVERLAP_ISOLATED:
            raise
        print(f"{title} interrupted ({options.output}). {diagnostic}", file=sys.stderr)
        return 1
    except (OSError, ValueError, native_tests.Rejected, subprocess.SubprocessError) as error:
        if options.scope == OVERLAP_ACCOUNTING:
            print(f"{title} stopped ({options.output}). Strict gate remains open. {error}", file=sys.stderr)
        elif options.scope == OVERLAP_ISOLATED:
            print(f"{title} stopped ({options.output}). {diagnostic} {error}", file=sys.stderr)
        else:
            print(f"{title} preflight failed ({options.output}): {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
