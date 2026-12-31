"""Consume the retained X submission ITF corpus and bind every trace to its run."""

import argparse
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys
from types import MappingProxyType
from typing import Mapping

from submission_itf_types import (
    Input, State, TraceError, check_row, choice, decode_input, decode_state, integer,
    items, members, read_json, require,
)

MODEL = "tests/socialproof/xlock/x_submission.qnt"
MODEL_SHA256 = "579ff9fb13d56b0bb446d62220c496de4549a25e278c88bf6cc5904d52165bb4"
SEED = 12345
MAX_STEPS = 60
SAMPLES = 1000
# Source order and state counts of the directed witnesses, including init.
DIRECTED = {
    "reversed_creator_holder_run": 46, "busy_run": 20, "nested_unknown_run": 23,
    "disappearance_run": 9, "symlink_refusal_run": 8, "unsafe_refusal_run": 10,
    "invalid_directory_run": 6, "exclusive_enoent_run": 7, "lookup_io_run": 8,
    "flock_io_run": 11, "busy_close_io_run": 18, "stale_missing_run": 50,
    "expiry_at_boundary_run": 12, "wall_rollback_run": 12, "tick_rollback_run": 30,
    "denied_run": 4, "status_right_lost_run": 44, "unused_status_run": 16,
    "consumed_overlap_run": 21, "action_overlap_run": 29, "held_post_run": 38,
    "receipt_while_held_run": 44, "settled_complete_run": 56, "crash_empty_lock_run": 18,
    "crash_claim_run": 36, "crash_after_send_run": 39, "partial_consumed_run": 17,
    "claim_sync_io_run": 36, "receipt_resync_run": 45, "release_io_run": 47,
    "lost_reply_run": 37, "before_receipt_cut_run": 33, "after_receipt_cut_run": 46,
}
DIRECTED_NAMES = tuple(f"named/{name}.itf.json" for name in DIRECTED)
SIMULATION_NAMES = tuple(f"sim/{i}.itf.json" for i in range(SAMPLES))
EXPECTED_NAMES = DIRECTED_NAMES + SIMULATION_NAMES
TRACE_BYTES = 128 * 1024
SUMMARY_BYTES = 256 * 1024


@dataclass(frozen=True)
class RetainedRun:
    input_key: str
    summary_sha256: str
    revision: str
    raven_revision: str
    model_sha256: str
    commands: tuple[tuple[str, ...], ...]
    outputs: Mapping[str, str]


@dataclass(frozen=True)
class TraceCommitment:
    input_key: str
    summary_sha256: str
    model_sha256: str
    name: str
    sha256: str
    seed: int
    max_post_states: int
    named_state_count: int | None


@dataclass(frozen=True)
class Row:
    index: int
    input: Input
    state: State


@dataclass(frozen=True)
class Trace:
    commitment: TraceCommitment
    rows: tuple[Row, ...]


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def _hex_digest(value, length, label):
    require(type(value) is str and re.fullmatch(rf"[0-9a-f]{{{length}}}", value), label)
    return value


def read_regular(path, limit, label):
    """Read one bounded regular file without following a leaf symlink."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit, label)
            data = stream.read(limit + 1)
            require(len(data) == info.st_size, label)
    except OSError:
        raise TraceError(label) from None
    return data


def _commands(rows):
    main = PurePosixPath(MODEL).stem
    prefixes = [
        ["raven", "quint", "check", MODEL],
        ["quint", "test", MODEL, "--main", main, "--match", "_run$", "--backend",
         "rust", f"--seed={SEED}", "--out-itf"],
        ["quint", "run", MODEL, "--main", main, "--init", "init", "--step", "step",
         "--invariant", "safe", f"--max-samples={SAMPLES}", f"--max-steps={MAX_STEPS}",
         "--backend", "rust", f"--seed={SEED}", "--verbosity=1", f"--n-traces={SAMPLES}",
         "--out-itf"],
    ]
    check, directed, simulator = items(rows, 3, "run command count")
    require(check == prefixes[0], "model check command")
    parents = []
    for actual, prefix, suffix in ((directed, prefixes[1], ("named", "{test}.itf.json")),
                                   (simulator, prefixes[2], ("sim", "{seq}.itf.json"))):
        require(type(actual) is list and len(actual) == len(prefix) + 1
                and actual[:-1] == prefix, "generation command or options")
        output = actual[-1]
        require(type(output) is str and "\0" not in output, "generation output template")
        path = PurePosixPath(output)
        require(path.is_absolute() and ".." not in path.parts and path.parts[-2:] == suffix,
                "generation output template")
        parents.append(path.parent.parent)
    require(parents[0] == parents[1], "different generation roots")
    return tuple(tuple(cmd) for cmd in rows)


def _steps(rows):
    for index, step in enumerate(items(rows, 3, "run step count")):
        row = members(step, "index exit duration log logSha256", "run step members")
        integer(row["index"], index, index, "run step index")
        integer(row["exit"], 0, 0, "run step exit")
        duration = row["duration"]
        require(type(duration) in (int, float) and 0 <= duration < math.inf, "run step duration")
        path = row["log"]
        require(type(path) is str and "\0" not in path and PurePosixPath(path).is_absolute(),
                "run log location")
        _hex_digest(row["logSha256"], 64, "run log digest")


def load_run(summary_path: Path, summary_sha256: str, model_path: Path) -> RetainedRun:
    """Use a summary digest obtained independently from the coordinator.

    The schema checks producer metadata. Log custody and formal verdicts
    remain the coordinator's responsibility.
    """
    data = read_regular(summary_path, SUMMARY_BYTES, "summary file")
    _hex_digest(summary_sha256, 64, "expected summary digest")
    require(sha256(data) == summary_sha256, "summary digest mismatch")
    row = members(read_json(data), "commit raven path inputs commands steps primary outputs",
                  "summary members")
    revision = _hex_digest(row["commit"], 40, "model run revision")
    raven = _hex_digest(row["raven"], 40, "Raven revision")
    choice(row["path"], (MODEL,), "run model path")
    inputs = members(row["inputs"], MODEL, "run model inputs")
    require(inputs[MODEL] == MODEL_SHA256, "unsupported model commitment")
    model = read_regular(model_path, TRACE_BYTES, "model file")
    require(sha256(model) == MODEL_SHA256, "model digest mismatch")
    commands = _commands(row["commands"])
    _steps(row["steps"])
    require(row["primary"] == list(DIRECTED), "named run list differs")
    outputs = row["outputs"]
    require(type(outputs) is dict and outputs.keys() == set(EXPECTED_NAMES),
            "trace manifest set differs")
    ordered = {name: _hex_digest(outputs[name], 64, "trace manifest digest")
               for name in EXPECTED_NAMES}
    require(len(set(ordered.values())) == len(ordered), "reused trace manifest digest")
    # Canonical key for this consumer's formal inputs. The separate raw
    # summary digest also binds the producing run, logs and trace digests.
    key_data = (revision, raven, inputs, commands, list(DIRECTED.items()), MAX_STEPS, SAMPLES)
    key = sha256(json.dumps(key_data, sort_keys=True, separators=(",", ":")).encode("ascii"))
    return RetainedRun(key, summary_sha256, revision, raven, MODEL_SHA256, commands,
                       MappingProxyType(ordered))


def decode_trace(run: RetainedRun, name: str, data: bytes) -> Trace:
    """Decode one exact manifest member, including every original post-state."""
    require(type(name) is str and name in run.outputs, "unknown committed trace name")
    require(type(data) is bytes and 0 < len(data) <= TRACE_BYTES, "trace byte bound")
    digest = run.outputs[name]
    require(sha256(data) == digest, "trace digest mismatch")
    envelope = members(read_json(data), "#meta vars states", "ITF envelope")
    require(envelope["vars"] == ["input", "state"], "ITF vars or order")
    meta = members(envelope["#meta"], "format format-description source status description timestamp",
                   "ITF metadata")
    choice(meta["format"], ("ITF",), "ITF format")
    choice(meta["format-description"], ("https://apalache-mc.org/docs/adr/015adr-trace.html",),
           "ITF format description")
    choice(meta["source"], (MODEL,), "ITF model source")
    choice(meta["status"], ("ok",), "ITF status")
    description = meta["description"]
    require(type(description) is str and description.startswith("Created by Quint on ")
            and 19 < len(description) <= 160 and description.isascii() and description.isprintable(),
            "ITF description")
    integer(meta["timestamp"], 1, (1 << 53) - 1, "ITF timestamp")

    directed_count = DIRECTED.get(PurePosixPath(name).name.removesuffix(".itf.json"))
    bound = MAX_STEPS if directed_count is None else directed_count - 1
    rows = envelope["states"]
    require(type(rows) is list and 1 <= len(rows) <= bound + 1, "ITF state bound")
    require(directed_count is None or len(rows) == directed_count, "directed state count")
    decoded = []
    previous = None
    for index, row in enumerate(rows):
        try:
            members(row, "#meta input state", "ITF row members")
            row_meta = members(row["#meta"], "index", "ITF row metadata")
            integer(row_meta["index"], index, index, "ITF row index or order")
            event = decode_input(row["input"])
            state = decode_state(row["state"])
            check_row(previous, event, state, index)
        except TraceError as error:
            raise TraceError(f"row {index}: {error}") from None
        decoded.append(Row(index, event, state))
        previous = state
    commitment = TraceCommitment(run.input_key, run.summary_sha256, run.model_sha256, name, digest,
                                 SEED, bound, directed_count)
    return Trace(commitment, tuple(decoded))


def load_trace(run: RetainedRun, name: str, path: Path) -> Trace:
    return decode_trace(run, name, read_regular(path, TRACE_BYTES, "trace file"))


def corpus(root: Path, *, named_only=False):
    """Enumerate the exact retained member names in model/sequence order."""
    names = DIRECTED_NAMES if named_only else EXPECTED_NAMES
    for group in (("named",) if named_only else ("named", "sim")):
        directory = root / group
        expected = {PurePosixPath(name).name for name in names if name.startswith(group + "/")}
        try:
            require(not directory.is_symlink() and {p.name for p in directory.iterdir()} == expected,
                    f"{group} trace inventory differs")
        except OSError:
            raise TraceError(f"{group} trace inventory unavailable") from None
    return names


def main(argv=None):
    from submission_itf_schedule import plan_trace

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--summary", type=Path, required=True)
    parser.add_argument("--summary-sha256", required=True)
    parser.add_argument("--model", type=Path, default=Path(MODEL))
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--root", type=Path, help="retained root containing named/ and sim/")
    source.add_argument("--trace-name", choices=EXPECTED_NAMES, metavar="MANIFEST_MEMBER")
    parser.add_argument("--trace-file", type=Path, help="transport copy of --trace-name")
    parser.add_argument("--named-only", action="store_true", help="only enumerate named/ under --root")
    args = parser.parse_args(argv)
    if (args.trace_name is None) != (args.trace_file is None) or (args.named_only and args.root is None):
        parser.error("use --trace-name with --trace-file, or --root with optional --named-only")
    try:
        run = load_run(args.summary, args.summary_sha256, args.model)
        names = corpus(args.root, named_only=args.named_only) if args.root else (args.trace_name,)
        post_states = 0
        for name in names:
            try:
                path = args.root / name if args.root else args.trace_file
                trace = load_trace(run, name, path)
                plan_trace(trace)
            except TraceError as error:
                raise TraceError(f"{name}: {error}") from None
            post_states += len(trace.rows) - 1
    except TraceError as error:
        print(f"submission ITF rejected: {error}", file=sys.stderr)
        return 1
    print(json.dumps({"status": "ingested", "input_key": run.input_key,
                      "summary_sha256": run.summary_sha256, "traces": len(names),
                      "named": sum(n.startswith("named/") for n in names),
                      "simulator": sum(n.startswith("sim/") for n in names),
                      "post_states": post_states}, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
