"""Run the reviewed TaskProof negative controls and retain each child receipt."""

import argparse
from contextlib import suppress
from dataclasses import asdict, dataclass
from difflib import unified_diff
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402

VET = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", "-vet-packages:main")
CHILD_TIMEOUT = 180
POLICY = "odin/taskcommand/run_policy.odin"
WRITER = "odin/taskreconcile/local/task_run_darwin.odin"
VECTOR_ID = "meter_repeat"


class ControlError(Exception):
    """An acceptance obligation failed."""


def require(condition, message):
    if not condition:
        raise ControlError(message)


@dataclass(frozen=True)
class Witness:
    model: str
    name: str
    row: int
    field: str
    expected: str
    actual: str

    def path(self, out):
        return out / self.model / "directed" / (self.name + ".itf.json")

    def diagnostic(self, path):
        if self.model == "Interrupt":
            return f"{path} row={self.row} field={self.field} expected={self.expected} actual={self.actual}\n"
        return f"{path} row {self.row} field {self.field} expected {self.expected} actual {self.actual}\n"


@dataclass(frozen=True)
class Mutation:
    name: str
    source: str
    before: str
    after: str
    witness: Witness


MUTATIONS = (
    Mutation(
        "drop-prior-usage", POLICY,
        "measure(fold, policy.max_attempts, attempts, .Attempt_Budget, .Attempts) or_return",
        "measure(fold, policy.max_attempts, {known = attempts.known}, .Attempt_Budget, .Attempts) or_return",
        Witness("History", "prior_run-1", 2, "result.violations", "1", "0"),
    ),
    Mutation(
        "terminal-emptiness-at-start", POLICY,
        "if !converged || (len(history) == 0 && (phase != .Candidate || input.prior_count.value != 0)) {",
        "if !converged || len(history) == 0 {",
        Witness("History", "first_run-0", 2, "result.missing", "0", "1"),
    ),
    Mutation(
        "skip-convergence-only-rerun", POLICY,
        "fold_convergence(fold, policy, history[:], allocator) or_return",
        "if phase != .Candidate || policy.max_attempts.enabled {"
        "fold_convergence(fold, policy, history[:], allocator) or_return}",
        Witness("History", "solo_run-2", 4, "result.visitsG", "2", "0"),
    ),
    Mutation(
        "collapse-repeated-judgments", "odin/taskcommand/completion.odin",
        "if found && sound && declared_step_ok(input.task, gate) {",
        "if found && sound && declared_step_ok(input.task, gate) {\n"
        "\t\t\t\tif prior, seen := latest_record(&ledger, gate.gate); "
        "seen && prior.execution == gate.execution {continue}",
        Witness("History", "repeat_run-11", 4, "result.rows", "2", "1"),
    ),
    Mutation(
        "accept-late-output", WRITER,
        'record_in_tx :: proc(db: ^Db, owner: Run_Owner, record: Run_Record, now: tr.Instant, finalizing := false) -> string {\n'
        '\tif !run_guard_unlatched(db, owner) {return POLICY_EVIDENCE_UNVERIFIED}',
        'record_in_tx :: proc(db: ^Db, owner: Run_Owner, record: Run_Record, now: tr.Instant, finalizing := false) -> string {\n'
        '\tif record.payload == "" && !run_guard_unlatched(db, owner) {return POLICY_EVIDENCE_UNVERIFIED}',
        Witness("Interrupt", "late_run-8", 5, "reply.disposition", "Refused", "Checked"),
    ),
    Mutation(
        "escalation-selects-idle-action", WRITER,
        "\t\tdecision = tc.settle_live_guard(facts, assessment)",
        '\t\thuman, readable := one_integer(db, "SELECT json_extract(?1,\'$.director.humanEscalation.'
        "escalateOnGuardViolation\') IS 1\", {row.payload})\n"
        "\t\tif !readable {return {}, db_message(db)}\n"
        "\t\tif assessment.policy.action != .Warn {assessment.policy.action = .Ask_Director if human == 1 else .Fail}\n"
        "\t\tdecision = tc.settle_live_guard(facts, assessment)",
        Witness("Interrupt", "idle_fail_true_run-13", 6, "state.outcome.state", "failed", "needsDecision"),
    ),
    Mutation(
        "omit-prefix-charge", "odin/taskreconcile/local/task_run_successor_inputs_darwin.odin",
        "return len(prior.items) + 1, len(steps.items), true",
        "return len(prior.items), len(steps.items), true",
        Witness("Authority", "transfer_run-10", 2, "host.a.frozen.prefixVisits", "3", "2"),
    ),
    Mutation(
        "reverse-suffix-order", "odin/taskreconcile/local/task_run_successor_live_darwin.odin",
        "expected := steps.items[ordinal].text",
        "expected := steps.items[len(steps.items) - 1 - ordinal].text",
        Witness("Authority", "cursor_run-16", 7, "reply.disposition", "Entered", "Refused"),
    ),
    Mutation(
        "cross-authorities", "odin/taskcommand/run_successor.odin",
        "case !f.grant_verified: refusal = .Grant",
        "case !f.grant_verified: refusal = .None",
        Witness("Authority", "cross_reverse_run-22", 3, "reply.decision", "Grant", "None"),
    ),
)

# The observer currently has no delivery path to mutate. Keep the clean
# witness and the required first mismatch visible in the failed inventory.
RESEND = Witness("Authority", "lost_ack_run-19", 8, "host.sinks", "0", "1")
RESEND_BLOCKER = (
    "run_observe_successor has no result sink, and the replay observer has no native delivery "
    "observable for a resend. A reviewed production mutation and native sink observation are required."
)


def regular_file(path):
    require(stat.S_ISREG(path.lstat().st_mode), f"expected a regular file: {path}")
    return path


def digest(path):
    with path.open("rb") as source:
        result = sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def write_json(path, value):
    with path.open("x", encoding="utf-8") as output:
        json.dump(value, output, indent=2)
        output.write("\n")


def child_environment(scratch):
    home = scratch / "home"
    home.mkdir(mode=0o700)
    env = {key: os.environ[key] for key in ("PATH", "ODIN_ROOT", "SDKROOT", "DEVELOPER_DIR",
                                           "MACOSX_DEPLOYMENT_TARGET") if key in os.environ}
    env.update(HOME=str(home), TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), LC_ALL="C")
    return env


def cancel_child_run(number, _frame):
    raise SystemExit(128 + number)


def run_child(evidence, label, argv, mode, fixture, *, exit_status=0, diagnostic=None,
              build_output=None, fixture_sha=None, executable_sha=None):
    argv = [str(arg) for arg in argv]
    stdout = evidence / (label + ".stdout.log")
    stderr = evidence / (label + ".stderr.log")
    receipt = {
        "argv": argv, "cwd": str(ROOT), "mode": mode,
        "fixture": {"path": str(fixture), "sha256": digest(fixture)},
        "executable": {"path": argv[0], "sha256": digest(Path(argv[0]))},
        "expectedExitStatus": exit_status, "expectedStderr": diagnostic,
        "stdout": str(stdout), "stderr": str(stderr),
        "exitStatus": None, "timedOut": False, "logsClosed": False, "accepted": False,
    }
    try:
        require(fixture_sha is None or receipt["fixture"]["sha256"] == fixture_sha,
                f"{label}: witness changed after clean replay")
        require(executable_sha is None or receipt["executable"]["sha256"] == executable_sha,
                f"{label}: executable changed after build")
        with tempfile.TemporaryDirectory(prefix="taskproof-child-", dir=os.environ["TMPDIR"]) as private:
            with stdout.open("xb") as out_log, stderr.open("xb") as err_log:
                handlers = {}
                try:
                    for number in (signal.SIGTERM, signal.SIGHUP):
                        handlers[number] = signal.signal(number, cancel_child_run)
                    with subprocess.Popen(argv, cwd=ROOT, env=child_environment(Path(private)),
                                          stdin=subprocess.DEVNULL, stdout=out_log, stderr=err_log,
                                          process_group=0) as process:
                        try:
                            receipt["exitStatus"] = process.wait(timeout=CHILD_TIMEOUT)
                        except subprocess.TimeoutExpired:
                            receipt["timedOut"] = True
                        finally:
                            if process.returncode is None:
                                with suppress(ProcessLookupError):
                                    os.killpg(process.pid, signal.SIGKILL)
                                receipt["exitStatus"] = process.wait()
                finally:
                    for number, handler in handlers.items():
                        signal.signal(number, handler)
            receipt["logsClosed"] = True
    except (ControlError, OSError) as error:
        receipt["toolError"] = str(error)
    except (KeyboardInterrupt, SystemExit):
        receipt["toolError"] = "interrupted"
        write_json(evidence / (label + ".json"), receipt)
        raise

    try:
        require(receipt["logsClosed"] and "toolError" not in receipt and not receipt["timedOut"],
                f"{label}: could not complete child and logs (see {evidence})")
        require(receipt["exitStatus"] == exit_status,
                f"{label}: expected exit {exit_status}, got {receipt['exitStatus']} (see {evidence})")
        require(digest(fixture) == receipt["fixture"]["sha256"] and
                digest(Path(argv[0])) == receipt["executable"]["sha256"],
                f"{label}: fixture or executable changed during the command")
        if diagnostic is not None:
            require(stdout.stat().st_size == 0 and stderr.read_bytes() == diagnostic.encode("utf-8"),
                    f"{label}: expected exactly the pinned diagnostic (see {stderr})")
        elif build_output is None:
            require(stderr.stat().st_size == 0, f"{label}: unexpected stderr (see {stderr})")
        if build_output is not None:
            regular_file(build_output)
            require(os.access(build_output, os.X_OK), f"{label}: build did not produce an executable")
            receipt["outputBinary"] = {"path": str(build_output), "sha256": digest(build_output)}
        receipt["accepted"] = True
    finally:
        write_json(evidence / (label + ".json"), receipt)
    return receipt


def vector_copies(vectors, evidence):
    lines = vectors.read_bytes().splitlines(keepends=True)
    matches = [i for i, line in enumerate(lines) if json.loads(line)["id"] == VECTOR_ID]
    require(len(matches) == 1, f"expected one {VECTOR_ID} vector")
    index, = matches
    original = lines[index]
    needle = b'"output":["1","6","1","0"]'
    require(original.endswith(b"\n") and original.count(needle) == 1, f"unexpected {VECTOR_ID} wire bytes")
    changed_line = original.replace(needle, b'"output":["1","7","1","0"]')
    require(len(changed_line) == len(original) and
            sum(left != right for left, right in zip(original, changed_line)) == 1,
            "the changed vector must alter exactly one digit")
    changed, missing = evidence / "changed.jsonl", evidence / "missing.jsonl"
    for path, rows in ((changed, lines[:index] + [changed_line] + lines[index+1:]),
                       (missing, lines[:index] + lines[index+1:])):
        with path.open("xb") as copy:
            copy.writelines(rows)
    return changed, missing


def require_clean(bin_path, mode, out, evidence, witness):
    trace = regular_file(witness.path(out))
    metadata = json.loads(trace.read_bytes())["#meta"]
    require(metadata["status"] == "ok" and metadata["source"] == f"tests/taskproof/{witness.model}.qnt",
            f"{trace}: unexpected directed trace status or source")
    clean = run_child(evidence, "clean", [bin_path, "one", witness.model, trace], mode, trace)
    return trace, clean["fixture"]["sha256"]


def mutant_tree(tree, mutation, evidence):
    # Copy the Odin hierarchy so all relative imports resolve the mutant
    # consistently, even when another package imports the affected package.
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    shutil.copytree(ROOT / "tests/taskproof/replay", tree / "tests/taskproof/replay", symlinks=True)
    for relative in ("tests/task_command/schema.sql", "tests/task_reconcile/schema.sql"):
        source = regular_file(ROOT / relative)
        dest = tree / relative
        dest.parent.mkdir()
        shutil.copyfile(source, dest)
    for relative in ("vendor", "examples"):
        (tree / relative).symlink_to(ROOT / relative, target_is_directory=True)

    source = regular_file(ROOT / mutation.source)
    copy = regular_file(tree / mutation.source)
    require(copy.resolve() == copy and copy.stat().st_nlink == 1, f"mutation target is linked: {copy}")
    original = source.read_bytes()
    require(copy.read_bytes() == original, f"source copy diverged: {copy}")
    before, after = mutation.before.encode("utf-8"), mutation.after.encode("utf-8")
    require(before != after and original.count(before) == 1, f"{source}: expected a unique replacement")
    left, right = original.split(before)
    copy.write_bytes(left + after + right)
    changed = copy.read_bytes()
    require(changed == left + after + right and source.read_bytes() == original,
            f"{source}: mutation changed unexpected bytes")
    diff = "".join(unified_diff(original.decode().splitlines(keepends=True),
                                changed.decode().splitlines(keepends=True),
                                fromfile=mutation.source, tofile=mutation.source))
    require(bool(diff), f"{source}: missing mutation diff")
    with (evidence / "production.diff").open("x", encoding="utf-8") as output:
        output.write(diff)
    write_json(evidence / "production.json", {
        "source": mutation.source, "originalSha256": sha256(original).hexdigest(),
        "mutatedSha256": sha256(changed).hexdigest(),
    })


def run_mutation(mutation, bin_path, mode, out, evidence):
    witness = mutation.witness
    write_json(evidence / "prediction.json", asdict(mutation))
    trace, trace_sha = require_clean(bin_path, mode, out, evidence, witness)
    odin = shutil.which("odin")
    require(odin is not None, "odin unavailable on the coordinator PATH")
    with tempfile.TemporaryDirectory(prefix=f"tree-{mode}-{mutation.name}-", dir=out) as scratch:
        tree = Path(scratch)
        mutant_tree(tree, mutation, evidence)
        binary = tree / "mutant"
        build_argv = [Path(odin).absolute(), "build", tree / "tests/taskproof/replay",
                      *VET, f"-o:{mode}", f"-out:{binary}"]
        build = run_child(evidence, "build", build_argv, mode, trace,
                          build_output=binary, fixture_sha=trace_sha)
        run_child(evidence, "mutant", [binary, "one", witness.model, trace], mode, trace,
                  exit_status=1, diagnostic=witness.diagnostic(trace), fixture_sha=trace_sha,
                  executable_sha=build["outputBinary"]["sha256"])


def run_resend(bin_path, mode, out, evidence):
    write_json(evidence / "prediction.json", asdict(RESEND))
    require_clean(bin_path, mode, out, evidence, RESEND)
    raise ControlError(RESEND_BLOCKER)


def run_inventory(evidence, mode, cases):
    results = {}
    print(f"TaskProof controls evidence: {evidence}", flush=True)
    for name, action in cases:
        directory = evidence / name
        directory.mkdir()
        try:
            action(directory)
        except (ControlError, OSError, KeyError, ValueError) as error:
            results[name] = {"accepted": False, "error": str(error)}
            print(f"taskproof controls: {name}: {error}", file=sys.stderr)
        else:
            results[name] = {"accepted": True}
    accepted = all(result["accepted"] for result in results.values())
    write_json(evidence / "inventory.json", {"mode": mode, "accepted": accepted, "controls": results})
    return 0 if accepted else 1


def run_vectors(bin_path, vectors, mode):
    evidence = Path(tempfile.mkdtemp(prefix=f"controls-vectors-{mode}-", dir=vectors.parent))
    changed, missing = vector_copies(vectors, evidence)

    def vector_case(directory, path, exit_status, message):
        run_child(directory, "vectors", [bin_path, "vectors", path], mode, path,
                  exit_status=exit_status, diagnostic=message)

    return run_inventory(evidence, mode, (
        ("clean", lambda d: vector_case(d, vectors, 0, None)),
        ("changed-digit", lambda d: vector_case(d, changed, 1,
            f"taskproof accounting: {VECTOR_ID}: output[1] tokens.value: expected 7, actual 6\n")),
        ("missing-id", lambda d: vector_case(d, missing, 2,
            f"taskproof accounting: {VECTOR_ID}: line 0: missing vector id\n")),
    ))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    vectors = commands.add_parser("vectors")
    vectors.add_argument("binary", type=Path, help="reviewed replay-none or replay-speed binary")
    vectors.add_argument("vectors", type=Path)
    mutants = commands.add_parser("mutants")
    mutants.add_argument("mode")
    mutants.add_argument("binary", type=Path)
    mutants.add_argument("out", type=Path, help="approved Phase 1 trace product directory")
    args = parser.parse_args(argv)
    modes = check_modes.select(("none", "speed"))
    bins = {f"replay-{mode}": mode for mode in modes}
    mode = args.mode if args.command == "mutants" else bins.get(args.binary.name)
    if mode not in modes:
        parser.error(f"expected a replay in selected mode(s) {', '.join(modes)}")
    if args.binary.name != f"replay-{mode}":
        parser.error(f"expected replay-{mode} for mode {mode}")
    os.umask(0o077)
    try:
        temp = os.environ.get("TMPDIR")
        require(temp and Path(temp).is_absolute() and Path(temp).is_dir(),
                "TMPDIR must name the coordinator's private scratch directory")
        bin_path = regular_file(args.binary.absolute())
        require(os.access(bin_path, os.X_OK), f"replay is not executable: {bin_path}")
        if args.command == "vectors":
            return run_vectors(bin_path, regular_file(args.vectors.resolve(strict=True)), mode)
        out = args.out.resolve(strict=True)
        evidence = Path(tempfile.mkdtemp(prefix=f"controls-mutants-{mode}-", dir=out))
        cases = [(mutation.name, lambda d, m=mutation: run_mutation(m, bin_path, mode, out, d))
                 for mutation in MUTATIONS]
        cases.append(("resend-observed-receipt", lambda d: run_resend(bin_path, mode, out, d)))
        return run_inventory(evidence, mode, cases)
    except (ControlError, OSError, KeyError, ValueError) as error:
        print(f"taskproof controls: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
