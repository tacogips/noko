"""Fail-fast executor of the window gates.

usage: python -B tests/window_verification/run.py durable|fanout|windows|quick

Run from the checkout root inside `raven builds run`. Binaries are taken only
from this process and this run directory, never from an earlier run. Steps run
at most NOKO_CHECK_WORKERS at a time, each after what it needs, see
docs/migration/noko-parallel-checks.md. With 1 worker they run in plan order.
"""
from collections import Counter
import copy
import json
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

from plan import FOCUSED, REPORT, PlanError, plan, selected, test as plan_test

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/parallel"))
import check_modes  # noqa: E402
import test_completion  # noqa: E402
import pool  # noqa: E402

# The long builds that the longest suites wait for: those of the last mode that runs.
LAST = check_modes.last("debug")
FIRST = (f"compile noko {LAST}", f"compile noko driver-{LAST}")
FORBIDDEN = re.compile(r"\b(sorry|admit|axiom|native_decide)\b")
AUDIT = re.compile(r"axiom audit ok: .*\([0-9]+ declarations, [1-9][0-9]* theorems?, "
                   r"only propext/Classical.choice/Quot.sound\)")
PROC = re.compile(r"\s*([A-Za-z_]\w*)\s*::\s*proc\(t: \^testing\.T\)")
QUICK_UNIT = tuple(f"unit_check ok odin/{package} none {count} tests" for package, count in
                   (("runstate", 14), ("runhost", 50), ("runstore", 11), ("flowplan/local", 10)))


# Reviewed independently of the counted child's source discovery.
HOST = tuple("runhost." + name for name in """
window_flag_is_consumed_once_after_the_run_id
window_flag_refusals_are_usage
window_parse_request_admits_the_flag
legacy_tails_do_not_see_the_window_hook
typed_window_requests_follow_the_same_rules
mode_agreement_covers_both_directions
window_binding_has_its_own_version_and_integrity
valid_windows_open_with_full_capacity_and_no_truncation
oversize_and_malformed_windows_are_refused
run_admission_requires_matching_authority_without_implicit_grants
seal_and_unseal_pin_the_exact_bytes
seal_limit_is_the_lower_of_request_and_plan_cap
seal_refuses_wrong_authority_and_mode
resume_authority_checks_fresh_grants_against_the_seal
allocation_failures_leave_nothing_behind
window_records_reopen_with_their_generation
window_driver_pure_run_reaches_exact_join_and_receipt
window_driver_empty_window_joins_an_empty_array
window_driver_one_short_budget_starts_nothing
window_driver_agent_workers_start_once_each_and_are_reaped
window_driver_missing_or_wrong_grant_never_starts
window_driver_cancel_before_start_freezes_without_launch
window_driver_restart_replaces_reserved_and_runs_to_the_join
window_driver_restart_with_dispatched_sibling_is_ambiguous_and_never_repeats
window_driver_grant_free_resume_recovers_without_a_start
window_driver_stale_forged_and_duplicate_replies_change_nothing
window_host_admits_the_typed_mode_and_refuses_invalid_forms
window_host_pure_run_reopens_by_id_in_both_directions
window_host_empty_window_commits_source_and_join_only
window_host_refuses_bad_admission_before_any_write
window_host_agent_run_starts_once_per_index_and_checks_the_grant
window_host_cancel_before_the_first_start_freezes_without_launch
window_host_unauthorized_resume_preserves_missing_or_stale_receipt
window_host_cancel_of_a_reserved_run_freezes_cancelled_without_recover
window_host_transient_clock_loss_stops_a_reserved_run_without_recover
window_journal_pure_run_commits_swaps_and_publishes_receipts
window_journal_recovery_replaces_reserved_and_freezes_dispatched
window_journal_recovery_with_nothing_outstanding_releases_the_fence_without_a_write
window_journal_rejects_forged_foreign_and_stale_records
window_journal_receipt_predecessor_claim_is_exact
window_journal_receipt_error_stops_then_reopen_and_repair_continue
window_journal_agent_bytes_are_staged_read_back_and_revalidated
window_journal_overflow_exact_boundary_succeeds_and_one_more_reply_fails_durably
window_journal_overflow_with_a_live_sibling_closes_it_and_reopens
window_journal_overflow_cancellation_after_staging_wins_and_orphan_evidence_is_inert
window_journal_overflow_forged_against_a_fitting_prefix_is_refused
window_journal_init_validates_and_frees_on_every_allocation_failure
window_receipt_roundtrips_canonical_v4
window_receipt_keeps_legacy_bytes
window_receipt_refuses_bad_bindings_and_revisions
""".split())


class Failure(Exception):
    status = 1


class Interrupted(Failure):
    def __init__(self, status):
        super().__init__(f"interrupted, status {status}")
        self.status = status


def launch(argv, cwd, capture):
    """Runs one foreground command. Output is streamed unless it is captured."""
    if not capture:
        return pool.call(argv, cwd=cwd), ""
    with tempfile.TemporaryFile() as out:
        code = pool.call(argv, cwd=cwd, stdout=out, stderr=subprocess.STDOUT)
        out.seek(0)
        return code, out.read().decode("utf-8", "replace")


def sources(root):
    """Content digest of the Odin inputs that shared tests and builds compile."""
    digest = sha256()
    for top in ("odin", "vendor"):
        for path in sorted((root / top).rglob("*.odin")):
            if path.is_file():
                for part in (os.fsencode(path.relative_to(root)), path.read_bytes()):
                    digest.update(len(part).to_bytes(8, "big") + part)
    return digest.hexdigest()


def declared(path, package):
    lines = path.read_text().splitlines()
    for i, line in enumerate(lines):
        if line.strip() != "@(test)":
            continue
        match = PROC.match(lines[i + 1]) if i + 1 < len(lines) else None
        if not match:
            raise Failure(f"{path.name}:{i + 1}: @(test) without a test procedure")
        yield f"{package}.{match.group(1)}"


def require_selected(path):
    found = Counter(declared(path, "flowcore"))
    wrong = [name for name in FOCUSED if found[name] != 1]
    if wrong or len(set(FOCUSED)) != len(FOCUSED):
        raise Failure(f"{path.name}: selected tests missing or duplicated: {wrong}")


def require_host(root):
    found = Counter(name for path in (root / "odin/runhost").glob("window*_test.odin")
                    for name in declared(path, "runhost"))
    wanted = Counter(HOST)
    if found != wanted:
        raise Failure(f"host inventory differs: missing {list(wanted - found)}, unexpected {list(found - wanted)}")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate key {key}")
        result[key] = value
    return result


def require_report(path, expected, *, exact):
    try:
        report = json.loads(path.read_text(), object_pairs_hook=unique_object)
        names = set()
        for package, rows in report["packages"].items():
            if not isinstance(rows, list):
                raise ValueError(f"invalid rows for {package}")
            for row in rows:
                name = package + "." + row["name"]
                start, end = row["start_time"], row["end_time"]
                if (name in names or row["success"] is not True
                        or type(start) is not int or type(end) is not int or not 0 < start <= end):
                    raise ValueError(f"invalid or duplicate execution {name}")
                names.add(name)
        if any(type(report[k]) is not int or report[k] != len(names) for k in ("total", "success")):
            raise ValueError("inconsistent success totals")
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        raise Failure(f"{path.name}: invalid test report: {error}") from error
    missing = set(expected) - names
    extra = names - set(expected) if exact else set()
    if missing or extra:
        raise Failure(f"executed names differ: missing {sorted(missing)}, unexpected {sorted(extra)}")


class Executor:
    def __init__(self, root, work, runner=launch, snapshot=sources, workers=1):
        self.workers = workers
        self.root, self.work = Path(root), str(work)
        self.runner, self.snapshot = runner, snapshot
        self.built = set()
        self.shared = {}  # share name -> input digest before the successful run

    def expand(self, argv):
        return [a.replace("{work}", self.work).replace("{root}", str(self.root)) for a in argv]

    def command(self, step, capture=False):
        cwd = self.root
        if step.cwd.startswith("fixture:"):
            name = step.cwd.partition(":")[2]
            cwd = Path(tempfile.mkdtemp(prefix=f"{name}-fixture.", dir=self.work))
            (cwd / ".raven").mkdir()
        argv = self.expand(step.argv)
        reports = [a.removeprefix(REPORT) for a in argv if a.startswith(REPORT)]
        checked = step.kind in ("focused", "host")
        if reports or checked:
            expected_report = Path(self.work, step.output + ".json")
            if not checked or reports != [str(expected_report)] or os.path.lexists(expected_report):
                raise Failure(f"invalid or already existing test report path: {reports}")
        if step.kind == "focused":
            candidates = (plan_test("flowcore", mode, label="window", focused=True)
                          for mode in selected(None))
            expected = next((candidate for candidate in candidates
                             if (candidate.phase, candidate.output) == (step.phase, step.output)), None)
            selectors = [a for a in argv if a.startswith("-define:ODIN_TEST_NAMES")]
            if (expected is None or cwd != self.root or argv != self.expand(expected.argv)
                    or selectors != ["-define:ODIN_TEST_NAMES=" + ",".join(FOCUSED)]):
                raise Failure("invalid focused target or selectors")
        status, out = self.runner(argv, cwd, capture)
        if capture:
            pool.say(out, end="")
        if status != 0:
            raise Failure(f"exit status {status}")
        return out

    def step(self, step):
        if step.kind == "require":
            if not (self.root / step.argv[0]).is_file():
                raise Failure(f"missing {step.argv[0]}")
            return
        if step.kind == "reuse":
            if step.share not in self.shared:
                raise Failure(f"{step.share} has no earlier success")
            if self.shared[step.share] != self.snapshot(self.root):
                raise Failure(f"inputs of {step.share} changed during the run")
            if step.output in self.built and not Path(self.work, step.output).is_file():
                raise Failure(f"{step.output} disappeared")
            return
        for needed in step.needs:
            if needed not in self.built or not Path(self.work, needed).is_file():
                raise Failure(f"{needed} was not built by this run")
        builds = step.argv[:2] == ("odin", "build")
        if step.output:
            target = Path(self.work, step.output)
            if os.path.lexists(target):
                raise Failure(f"{step.output} already exists")
            if builds:
                target.parent.mkdir()
        before = self.snapshot(self.root) if step.share else ""
        if step.argv[2:3] == ("tests/durable_window/unit_check.py",):
            require_host(self.root)
        if step.kind == "proof":
            self.proof(step)
        elif step.kind == "unit":
            lines = self.command(step, capture=True).splitlines()
            found = [line for line in lines if line.startswith("unit_check ok ")]
            if sorted(found) != sorted(QUICK_UNIT):
                raise Failure(f"counted unit results differ: {found}")
        elif step.kind == "focused":
            require_selected(self.root / "odin/flowcore/window_test.odin")
            # command has already refused a nonzero exit status.
            found = test_completion.problem(self.command(step, capture=True), len(FOCUSED), 0)
            if found:
                raise Failure(f"expected {len(FOCUSED)} tests once: {found}")
            require_report(Path(self.work, step.output + ".json"), FOCUSED, exact=True)
        elif step.kind == "host":
            self.command(step)
            require_report(Path(self.work, step.output + ".json"), HOST, exact=False)
        elif step.kind == "run":
            self.command(step)
        else:
            raise Failure(f"unknown record kind {step.kind}")
        if builds:
            if not Path(self.work, step.output).is_file():
                raise Failure(f"{step.output} was not produced")
            self.built.add(step.output)
        if step.share:
            self.shared[step.share] = before

    def proof(self, step):
        text = (self.root / step.argv[-1]).read_text()
        code = "\n".join(re.sub(r"--.*", "", line) for line in text.splitlines())
        if FORBIDDEN.search(code):
            raise Failure("Window.lean has an unproved or extra axiom")
        log = Path(self.work, "window-lean.log")
        status, out = self.runner(self.expand(step.argv), self.root, True)
        log.write_text(out)
        pool.say(out, end="")
        if status != 0:
            raise Failure(f"exit status {status}")
        if not AUDIT.search(out):
            raise Failure("no successful axiom audit line")

    def execute(self, steps):
        if self.workers > 1:
            return self.execute_pool(steps)
        for step in steps:
            self.perform(step)

    def perform(self, step):
        pool.say(f"window-verify: start {step.phase}")
        started, outcome = time.monotonic(), "FAIL"
        try:
            self.step(step)
            outcome = "ok"
        except OSError as error:
            raise Failure(f"{step.phase}: {error.__class__.__name__}: {error.strerror}") from error
        except Failure as error:
            raise Failure(f"{step.phase}: {error}") from error
        finally:
            pool.say(f"window-verify: {time.monotonic() - started:9.1f}s {outcome} {step.phase}")

    def jobs(self, steps, logs, failures):
        """One job per step, after the producers of its binaries and of what it reuses."""
        producers = {s.output: s.phase for s in steps if s.output and s.kind != "reuse"}
        shared = {s.share: s.phase for s in steps if s.share and s.kind != "reuse"}
        jobs = []
        for number, step in enumerate(steps, 1):  # number names the temporary directory
            needs = [producers[needed] for needed in step.needs if needed in producers]
            if step.kind == "reuse" and step.share in shared:
                needs.append(shared[step.share])
            # Beside the caller's own temporary files, removed only after a pass.
            temp = tempfile.mkdtemp(prefix=f"window-{number}.")

            def action(step=step, temp=temp):
                try:
                    # A missing producer is refused by the step itself.
                    copy.copy(self).perform(step)
                except Failure as error:
                    failures.append(str(error))
                    pool.say(f"window-verify: {error}")
                    return 1
                shutil.rmtree(temp, ignore_errors=True)
                return 0

            jobs.append(pool.Job(step.phase, action, needs=tuple(dict.fromkeys(needs)),
                                 first=step.phase in FIRST, temp=temp))
        return jobs

    def execute_pool(self, steps):
        logs = Path(tempfile.mkdtemp(prefix="pool.", dir=self.work))
        failures = []
        with pool.Control() as control:
            result = pool.run_jobs(
                self.jobs(steps, logs, failures), self.workers, control, logs=logs,
                emit=lambda text: pool.line(f"window-verify: {text}"),
            )
            if control.received:
                raise Interrupted(128 + control.received[0])
        if result.status:
            unfinished = [name for name, outcome in result.outcomes.items() if outcome != pool.PASSED]
            raise Failure(failures[0] if failures else f"not passed: {unfinished}")


def main(argv):
    if len(argv) != 1:
        print("usage: run.py durable|fanout|windows|quick", file=sys.stderr)
        return 2
    work = os.environ.get("RAVEN_RUN_DIR", "")
    if not os.path.isabs(work) or not os.path.isdir(work) or Path.cwd().resolve() != ROOT:
        print("window-verify: run from the checkout root inside a Raven run", file=sys.stderr)
        return 2
    started = time.monotonic()
    try:
        Executor(ROOT, work, workers=pool.worker_count()).execute(plan(argv[0]))
    except (Failure, PlanError) as error:
        print(f"window-verify: FAILED {error}", file=sys.stderr)
        return getattr(error, "status", 1)
    print(f"window-verify: {time.monotonic() - started:9.1f}s ok total {argv[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
