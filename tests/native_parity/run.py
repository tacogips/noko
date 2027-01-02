#!/usr/bin/env python3
"""Native parity driver. Unsupported journeys must never produce success evidence.

NOKO_PARITY_MODE selects debug (default) or speed. NOKO_PARITY_PAIR names a
prebuilt private directory with noko and runhost-driver. Without it the pair is
built privately. The release binaries are never read, written or required.
"""
import json
import os
from pathlib import Path
import re
import shutil
import sys

sys.dont_write_bytecode = True

import builds  # noqa: E402
import cli_cases  # noqa: E402
import harness  # noqa: E402
import http_cases  # noqa: E402
import store_cases  # noqa: E402
import verify  # noqa: E402
from contract import CONTRACT, MODES  # noqa: E402

JOURNEYS = {
    "Cli.workflow.run": cli_cases.workflow_run,
    "Cli.workflow.validate": cli_cases.workflow_validate,
    "Cli.session.status": store_cases.session_status,
    "Cli.workflow.inspect": cli_cases.workflow_inspect,
    "Cli.session.logs": store_cases.session_logs,
    "Cli.session.export": store_cases.session_export,
    "Cli.memory.save": cli_cases.memory_save,
    "Cli.serve.graphql": http_cases.serve_graphql,
    "GraphQl.session.status": http_cases.graphql_session_status,
    "GraphQl.session.stop": http_cases.graphql_session_stop,
    "GraphQl.workflow.list": http_cases.workflow_list,
}


def run_case(case, mode, scratch, pair, prelude, folder):
    log = list(prelude)
    journey = None
    try:
        journey = harness.Journey(case, scratch, *pair, log)
        JOURNEYS[case](journey)
        record = dict(case=case, backend=CONTRACT[case][0], mode=mode, passed=True,
                      actions=[name for name, _, _ in journey.actions],
                      expected=[want for _, want, _ in journey.actions],
                      observed=[got for _, _, got in journey.actions], exitCode=0)
        text = json.dumps(record) + "\n"
        verify.check_record(json.loads(text), case, mode, "".join(log))
        require_no_secret(journey, text + "".join(log))
        (folder / f"{case}.json").write_text(text)
        return True
    except Exception as error:  # every failure is reported and leaves no record
        message = f"{case}: failure: {type(error).__name__}: {error}"
        if journey:
            message = journey.redact(message)
        log.append(message + "\n")
        print(message, file=sys.stderr)
        return False
    finally:
        text = "".join(log)
        (folder / f"{case}.log").write_text(journey.redact(text) if journey else text)


def require_no_secret(journey, text):
    if any(secret in text for secret in journey.secrets):
        raise AssertionError("a bearer value reached the evidence")


def main(argv):
    if len(argv) < 2:
        print('usage: run.py OUTPUT_DIRECTORY CASE [CASE ...]', file=sys.stderr)
        return 2
    folder = Path(argv[0])
    if not folder.is_dir() or any(folder.iterdir()):
        print('output directory must exist and be empty', file=sys.stderr)
        return 2
    cases = argv[1:]
    if any(not re.fullmatch(r'[A-Za-z0-9_.-]+', case) or case in ('.', '..') for case in cases):
        print('invalid case ID', file=sys.stderr)
        return 2
    if len(set(cases)) != len(cases):
        print('duplicate case ID', file=sys.stderr)
        return 2
    mode = os.environ.get("NOKO_PARITY_MODE", "debug")
    if mode not in MODES:
        print('invalid NOKO_PARITY_MODE', file=sys.stderr)
        return 2
    folder = folder.resolve(strict=True)
    failed = False
    for case in cases:
        if case not in JOURNEYS:
            print(f'{case}: no native journey implemented', file=sys.stderr)
            failed = True
    supported = [case for case in cases if case in JOURNEYS]
    if not supported:
        return int(failed)

    os.umask(0o077)
    scratch = harness.owned_run()
    try:
        prelude = []
        try:
            supplied = os.environ.get("NOKO_PARITY_PAIR")
            pair = (builds.supplied_pair(Path(supplied)) if supplied
                    else builds.build_pair(mode, scratch / "pair", prelude))
        except (builds.BuildError, builds.DestinationError, OSError) as error:
            for case in supported:
                (folder / f"{case}.log").write_text("".join(prelude) + f"failure: {error}\n")
            print(f"build failure: {error}", file=sys.stderr)
            return 1
        for case in supported:
            if not run_case(case, mode, scratch, pair, prelude, folder):
                failed = True
    finally:
        try:
            shutil.rmtree(scratch)
        except OSError as error:
            print(f"cleanup failure: {error}", file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
