"""Run the seven immutable Noko refusal fixtures and retain redacted evidence.

Pass explicit, already built production runners. The standalone gate attempts
all seven cases, even when a runner, fixture, or verdict fails.
"""
import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import stat
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
TIMEOUT = 20
MARKERS = ("SYNTHETIC-CLI-MARKER", "SYNTHETIC-PDF-MARKER", "SYNTHETIC-FLOWGRAPH-MARKER")
RUNTIME_FAULT = re.compile(
    r"(?i)\b(?:panic|segmentation fault|assertion failed|addresssanitizer|"
    r"memory failure|(?:bad free|leaks?)[ :=]+[1-9]\d*|bad memory|double free)\b"
)
HEADER = re.compile(r".+ step (\d+) action (\S+) kind ([A-Z_]+)")
FAULT_HEADER = re.compile(r".+ step \d+ action \S+ kind [A-Z_]+")
SUCCESS = re.compile(r"^Replayed \d+ traces\b")
Decode = "DECODE"
Mismatch = "STATE_MISMATCH"


@dataclass(frozen=True)
class Refusal:
    package: str
    relative: str
    digest: str
    step: int
    operation: str
    kind: str
    details: tuple[str, ...] = ()
    fields: tuple[str, ...] = ()
    printed_action: str | None = None

    @property
    def diagnostic_action(self):
        return self.printed_action or self.operation

    @property
    def key(self):
        return f"odin/{self.package}/tests/{self.relative}.itf.json"

    @property
    def id(self):
        return f"{self.package}-{Path(self.relative).name}"


REFUSALS = (
    Refusal("aicli", "invalid/marker", "0a664afe206b8883519d208cbf59dfa9a8fb568bfcf86515cba2142b87d9b53f",
            0, "init", Decode, ("state: Type_Mismatch: unknown expected phase",), printed_action="Init"),
    Refusal("pdfcli", "invalid/marker", "d1883fa115217b664816ae59b304730561ff9e7cf62d4368c9b9af265891a968",
            0, "init", Decode, ("state: Type_Mismatch: unknown expected phase",), printed_action="Init"),
    Refusal("flowgraph", "invalid/marker", "fff19a2390b890f421da4ecf303791a22dae2ec621a8644c9da5510793827eaf",
            0, "init", Decode, ("state: Type_Mismatch: unknown phase",)),
    Refusal("cliargs", "invalid/marker", "4ded9817c308b20743dd9a5b031bda7ac20d013a1ee6919881172591d7c30cc9",
            1, "push", Decode, ("action: Type_Mismatch: push argument is outside the model alphabet",),
            printed_action="?"),
    Refusal("cliargs", "invalid/argv", "e661a99bad0966c62282fd992457f61107353c379ec2f25ca08fa3caa22483f9",
            0, "init", Mismatch, fields=("argv_len: expected 1 actual 0", "argv_equal: expected true actual false")),
    Refusal("flowgraph", "invalid/edges", "d4046ccc459529821b3a71a0d361ac802e1e5367294e6d90f89f51cbacb2f7c6",
            1, "load", Mismatch, fields=("edges: expected [] actual [Edge{from = 0, to = 0}]",)),
    Refusal("planhost", "read_dispatch", "f9d40d5e03efad8e6a797b5997a5d58b43e477fb40d87dd281349aa906f8ac79",
            2, "run", "ACTION_REJECTED"),
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fixture(case, path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("fixture must be regular")
    data = path.read_bytes()
    if digest(data) != case.digest:
        raise ValueError("fixture digest changed")
    row = json.loads(data)["states"][case.step]
    if row.get("inp", row)["op"] != case.operation:
        raise ValueError("input operation changed")
    if case.package == "planhost" and row["surf"] != "inspect":
        raise ValueError("inspect input changed")
    return data


def verdict(case, path, status, output):
    """Require the first (and only) fault and associate its detail/fields with it."""
    lines = output.splitlines()
    faults = [line for line in lines if FAULT_HEADER.fullmatch(line)]
    if (status != 1 or not lines or faults != [lines[0]]
            or any(marker in output for marker in MARKERS) or RUNTIME_FAULT.search(output)
            or any(SUCCESS.match(line) for line in lines)):
        return None
    match = HEADER.fullmatch(faults[0])
    step, action, kind = match.groups()
    if (step != str(case.step) or action != case.diagnostic_action or kind != case.kind
            or faults[0] != f"{path} step {step} action {action} kind {kind}"):
        return None
    details = [line.strip()[len("detail: "):] for line in lines[1:] if line.strip().startswith("detail: ")]
    if case.details:
        if len(details) != 1:
            return None
        if details[0].removesuffix(" (offset 0)") not in case.details:
            return None
    fields = [line.strip()[len("field "):] for line in lines[1:] if line.strip().startswith("field ")]
    if fields != list(case.fields):
        return None
    return {"step": case.step, "action": case.operation, "reportedAction": action, "kind": kind,
            "details": list(case.details), "fields": fields}


def stream_text(value):
    return value.decode("utf-8", "replace") if value is not None else ""


def safe_stream(case, path, output):
    # The runner can fail outside its normal reporting path. Keep every line
    # position, but retain only known-safe lines and never write raw operands.
    allowed = {f"{path} step {case.step} action {case.diagnostic_action} kind {case.kind}"}
    allowed.update(f"field {field}" for field in case.fields)
    for detail in case.details:
        allowed.update((f"detail: {detail}", f"detail: {detail} (offset 0)"))
    return "\n".join(line if not line.strip() or line.strip() in allowed else "[redacted]"
                     for line in output.splitlines())


def capture(case, runner, evidence, *, label=None, env=None, positive=None):
    path = ROOT / case.key
    label = label or case.id
    log = evidence / f"{label}.log"
    record = evidence / f"{label}.json"
    started = time.monotonic()
    status, stdout, stderr = None, "", ""
    trace_digest, binary_digest, positive_digest, fault, error = None, None, None, None, None
    try:
        trace_digest = digest(fixture(case, path))
        binary_digest = digest(runner.read_bytes())
        batch = [path]
        if positive is not None:
            if positive == path or not stat.S_ISREG(positive.lstat().st_mode):
                raise ValueError("positive companion must be a different regular trace")
            positive_digest = digest(positive.read_bytes())
            batch = [positive, path, positive]
        done = subprocess.run([str(runner), *map(str, batch)], cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=TIMEOUT)
        status = done.returncode
        stdout, stderr = stream_text(done.stdout), stream_text(done.stderr)
        fault = verdict(case, path, status, stdout + stderr)
        if fault is None:
            error = "incorrect first refusal, status, or transcript"
        if digest(fixture(case, path)) != trace_digest or digest(runner.read_bytes()) != binary_digest:
            raise ValueError("replay input changed during capture")
        if positive is not None and digest(positive.read_bytes()) != positive_digest:
            raise ValueError("positive companion changed during capture")
    except subprocess.TimeoutExpired as exc:
        # subprocess.run has killed and reaped the process before raising.
        status = 124
        stdout, stderr = stream_text(exc.stdout), stream_text(exc.stderr)
        error = "timeout"
    except (OSError, ValueError, IndexError, KeyError, TypeError) as exc:
        error = f"capture failed ({type(exc).__name__})"
    elapsed = time.monotonic() - started
    log.write_text(f"stdout:\n{safe_stream(case, path, stdout)}\n"
                   f"stderr:\n{safe_stream(case, path, stderr)}\n"
                   f"exit status: {status}\nelapsed seconds: {elapsed:.6f}\n"
                   f"verdict: {error or 'required refusal'}\n")
    record.write_text(json.dumps({
        "path": case.key, "digest": trace_digest, "runner": str(runner), "runnerDigest": binary_digest,
        "elapsedSeconds": elapsed, "status": status, "fault": fault, "error": error,
        "log": str(log.resolve()), "logDigest": digest(log.read_bytes()),
        "positiveCompanion": str(positive) if positive is not None else None,
        "positiveDigest": positive_digest,
    }, indent=2) + "\n")
    if error is None:
        print(f"Replay rejected {path.name}", flush=True)
    else:
        print(f"Refusal failed for {case.key} ({log})", flush=True)
    return error is None


def reconcile(config, evidence, cases, runners):
    """Require one intact evidence record for each exact positive-inventory exclusion."""
    excluded = config["skip"]
    keys = {case.key for case in cases}
    if any(not isinstance(excluded.get(key), str) or not excluded[key].strip() for key in keys):
        raise ValueError("missing exact exclusion or reason")
    if set(excluded) != keys:
        raise ValueError("extra exclusion in trace-contract mapping")
    for trace in config.get("traces", {}):
        if any(Path(key).is_relative_to(trace) for key in keys):
            raise ValueError("a required refusal is also routed as a positive trace")
    for case in cases:
        record = json.loads((evidence / f"{case.id}.json").read_text())
        runner = runners[case.package]
        log = (evidence / f"{case.id}.log").resolve()
        fault = record["fault"]
        if (record["path"] != case.key or record["digest"] != case.digest or record["status"] != 1
                or record["error"] is not None or record["runner"] != str(runner)
                or record["runnerDigest"] != digest(runner.read_bytes()) or record["log"] != str(log)
                or record["logDigest"] != digest(log.read_bytes()) or fault is None
                or (fault["step"], fault["action"], fault["kind"]) != (case.step, case.operation, case.kind)
                or fault["details"] != list(case.details) or fault["fields"] != list(case.fields)):
            raise ValueError(f"missing or stale refusal evidence for {case.key}")
        fixture(case, ROOT / case.key)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--runner", action="append", required=True, metavar="PACKAGE=EXECUTABLE")
    parser.add_argument("--config", type=Path, help="exact trace-contract mapping for standalone reconciliation")
    parser.add_argument("--positive", action="append", default=[], metavar="PACKAGE=TRACE",
                        help="also check mixed batches using one established passing trace per selected package")
    args = parser.parse_args()
    runners = {}
    for spec in args.runner:
        name, sep, executable = spec.partition("=")
        if not sep or not executable or name in runners or name not in {case.package for case in REFUSALS}:
            parser.error("each runner must be a unique package=executable")
        runners[name] = Path(executable).absolute()
    packages = {case.package for case in REFUSALS}
    if set(runners) != packages and (args.config or len(runners) != 1):
        parser.error("provide all five runners for the aggregate, or one package for its local gate")
    companions = {}
    for spec in args.positive:
        name, sep, trace = spec.partition("=")
        if not sep or not trace or name not in runners or name in companions:
            parser.error("each positive companion must be a unique package=trace for a selected runner")
        companions[name] = Path(trace).absolute()
    if companions and companions.keys() != runners.keys():
        parser.error("mixed batches require a positive companion for every selected runner")
    args.evidence.mkdir(parents=True, exist_ok=True)
    cases = [case for case in REFUSALS if case.package in runners]
    results = [capture(case, runners[case.package], args.evidence) for case in cases]
    if companions:
        results.extend([
            capture(case, runners[case.package], args.evidence, label=f"{case.id}-mixed",
                    positive=companions[case.package])
            for case in cases
        ])
    if args.config and all(results):
        try:
            reconcile(json.loads(args.config.read_text()), args.evidence, cases, runners)
        except (ValueError, OSError, KeyError, TypeError) as exc:
            print(f"Cannot reconcile refusal evidence: {exc}")
            return 1
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
