"""Prepare, capture and verify one fresh offline X primitive lock projection."""

import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import re
import signal
import sys

from submission_itf import MODEL, load_run, load_trace, sha256
from submission_itf_types import TraceError, read_json, require
from submission_primitive_evidence import (
    Capture, encode, hex_bytes, private_directory, private_read, retain, retained,
    seal_file, verify_capture,
)
from submission_primitive_projection import compare, declaration, observe
from submission_witness import load_builds
from submission_witness_io import Darwin
from submission_witness_reader import AuditError


PROFILE = "darwin-lockprobe-candidate-audit-v1"


def child_name(value):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}", value):
        raise argparse.ArgumentTypeError("expected a single private directory entry name")
    return value


def plan_for(args, trace, build, build_sha, image, hook):
    hex_bytes(args.revision, 20)
    require(build["revision"] == args.revision, "primitive checked consumer revision")
    projection = declaration(trace)
    return {"version": 1, "profile": PROFILE, "sample": args.sample, "output": args.trial,
            "consumerRevision": args.revision, "buildSha256": build_sha,
            "binarySha256": image.digest.hex(), "hookSha256": hook.digest.hex(),
            **projection}


def execute(args):
    require(sys.platform == "darwin" and sys.byteorder == "little",
            "requires native little-endian Darwin")
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    os.umask(0o077)
    require(1 <= args.sample <= 2**31 - 1, "primitive sample range")
    darwin = Darwin()
    root = args.private.absolute()
    output = root / args.trial
    run = load_run(args.summary, args.summary_sha256, Path(MODEL))
    trace = load_trace(run, args.name, args.itf)
    with ExitStack() as stack:
        directory = private_directory(stack, root, darwin)
        build_data = private_read(directory, args.build, 65536)
        hex_bytes(args.build_sha256, 32)
        require(sha256(build_data) == args.build_sha256, "primitive build record digest")
        build = read_json(build_data)
        images, hook = load_builds(stack, build, root, directory)
        image = images[2, True]
        plan = plan_for(args, trace, build, args.build_sha256, image, hook)
        plan_digest = sha256(encode(plan))
        if args.action == "prepare":
            require(args.trial not in os.listdir(directory), "primitive output already exists")
            digest = seal_file(directory, args.plan, plan)
            print(f"plan_sha256={digest}", flush=True)
            return 0

        hex_bytes(args.plan_sha256, 32)
        require(args.plan_sha256 == plan_digest and
                private_read(directory, args.plan, 32768) == encode(plan),
                "primitive predeclared plan digest or content")
        if args.action == "capture":
            require(args.trial not in os.listdir(directory), "primitive output already exists")
            capture = Capture(output, images, hook, darwin, tuple(plan["trial"]),
                              plan_digest, plan["roles"])
            record = capture.execute()
            require(capture.evidence_pin is not None, "primitive capture directory unavailable")
            trial_fd = private_directory(stack, output, darwin)
            info = os.fstat(trial_fd)
            require((info.st_dev, info.st_ino) == capture.evidence_pin,
                    "primitive capture directory replaced")
            seal = retain(trial_fd, capture, record)
            print(f"evidence_sha256={seal}", flush=True)
            return 0 if record["passed"] else 1

        trial_fd = private_directory(stack, output, darwin)
        blobs = retained(trial_fd, plan_digest, args.binding_sha256, args.evidence_sha256)
        ledgers, protocol, calls = verify_capture(
            blobs, plan, plan_digest, args.binding_sha256, image, hook, output)
        facts, teardown = observe(ledgers, protocol, calls, plan["trial"], plan["roles"])
        result = compare(trace, plan, facts, args.evidence_sha256, teardown)
        result.update(trace=plan["trace"], profile=PROFILE, plan=plan_digest,
                      binding=args.binding_sha256)
        print(encode(result).decode("ascii"), end="", flush=True)
        return int(result["firstDivergence"] is not None)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--private", required=True, type=Path)
    parser.add_argument("--build", required=True, type=child_name)
    parser.add_argument("--build-sha256", required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--summary", required=True, type=Path)
    parser.add_argument("--summary-sha256", required=True)
    parser.add_argument("--itf", required=True, type=Path)
    parser.add_argument("--name", required=True)
    parser.add_argument("--sample", required=True, type=int)
    parser.add_argument("--plan", required=True, type=child_name)
    parser.add_argument("--trial", required=True, type=child_name)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("prepare")
    actions.add_parser("capture").add_argument("--plan-sha256", required=True)
    verify = actions.add_parser("verify")
    for kind in ("plan", "binding", "evidence"):
        verify.add_argument(f"--{kind}-sha256", required=True)
    args = parser.parse_args(argv)
    try:
        require(len({args.plan, args.trial, args.build}) == 3, "primitive private names must differ")
        return execute(args)
    except (TraceError, AuditError) as error:
        reason = str(error)
    except (OSError, KeyError, ValueError, TypeError, IndexError, AttributeError, OverflowError):
        reason = "missing or malformed primitive inputs or retained evidence"
    print(encode({"status": "invalid", "accepted": False, "firstDivergence": None,
                  "missing": [{"reason": reason}]}).decode("ascii"), end="", flush=True)
    return 1


if __name__ == "__main__":
    sys.exit(main())
