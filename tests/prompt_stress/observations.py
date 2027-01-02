"""Require named and complete evidence for the eight prompt-stress observations."""

from collections import Counter
import json
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import native_tests
from check import MANIFEST

EXISTING = (
    "prompt_stress_late_marker_beats_reserve_dispatch_and_retry",
    "prompt_stress_late_check_without_marker_commits",
    "prompt_stress_session_allocation_failures",
)
ITEMS = (
    (1, (), ("cut-host-image", "cut-host-pending", "cut-host-renamed", "cut-host-directory", "cut-host-volume",
             "cut-host-result", "cut-host-lost-ack", "cut-reopen", "fault-sync")),
    (2, ("substituted_authority_is_refused", "late_callbacks_are_stale", "both_turns_use_the_remaining_time"), ()),
    (3, ("only_a_clean_joined_refusal_parks",), ()),
    (4, ("clock_edges",), ()),
    (5, ("repair_bounds",), ()),
    (6, ("run_and_repair_allocation_failures", "cancellation_sweep"), ()),
    (7, (), ("receipt-walk", "sealed-route")),
    (8, (), ("scan-sinks", "typed-zero-open")),
)
NATIVE = tuple("runhost." + test for test in EXISTING) + tuple(
    "runhost.prompt_observation_" + name for _, names, _ in ITEMS for name in names
)
CLI = Counter([*MANIFEST, "scan-sinks"])


def logs(path):
    data = path.read_bytes()
    if not data.endswith(b"\n"):
        raise ValueError(f"incomplete log {path}")
    return data.decode("utf-8", errors="replace")


def covers(inventory, native, cli):
    if tuple(item for item, *_ in inventory) != tuple(range(1, 9)):
        return False
    required_native = Counter("runhost.prompt_observation_" + name for _, names, _ in inventory for name in names)
    required_cli = Counter(name for _, _, names in inventory for name in names)
    return (native == Counter(NATIVE) and cli == CLI and sum(required_native.values()) == 8
            and all(amount == 1 for amount in required_native.values())
            and all(amount == 1 and cli[name] == 1 for name, amount in required_cli.items())
            and required_native <= native)


def verify(root, mode):
    native = logs(root / f"stress-native-{mode}.log")
    cli = logs(root / f"stress-cli-{mode}.log")
    native_tests.clean(NATIVE, 0, native)
    names = Counter(name for name, state in native_tests.results(native)[1] if state == "Successful")
    cases = Counter(re.findall(r"^case ([a-z0-9-]+)$", cli, re.M))
    if not covers(ITEMS, names, cases):
        raise ValueError(f"{mode}: missing, duplicate or unknown observation")
    ordinals = {}
    for verb in ("run", "resume"):
        rows = re.findall(rf"\bordinal {verb} (\d+) (injected|clean)$", native, re.M)
        expected = [(str(i), "injected") for i in range(len(rows) - 1)] + [(str(len(rows) - 1), "clean")]
        if len(rows) < 2 or rows != expected:
            raise ValueError(f"{mode}: incomplete {verb} allocation sweep")
        ordinals[verb] = [{"ordinal": int(ordinal), "outcome": status} for ordinal, status in rows]
    if len(re.findall(r"^prompt stress: cases=\d+ checked=\d+ failures=0 ", cli, re.M)) != 1:
        raise ValueError(f"{mode}: missing clean CLI summary")
    if len(re.findall(r"^prompt stress logs clean: 3$", cli, re.M)) != 1:
        raise ValueError(f"{mode}: missing build, native and CLI log scan")
    if (covers(ITEMS[:-1], names, cases)
            or covers(ITEMS, names - Counter(NATIVE[-1:]), cases)
            or covers(ITEMS, names, cases - Counter(["typed-zero-open"]))):
        raise ValueError("the inventory accepted a missing item or name")
    evidence_root = Path(__file__).resolve().parents[2] / ".raven"
    evidence = Path(tempfile.mkdtemp(prefix=f"prompt-stress-{mode}.", dir=evidence_root))
    path = evidence / "allocations.json"
    path.write_text(json.dumps(ordinals, indent=2) + "\n")
    print(f"{mode}: all eight prompt-stress observations recorded, allocation manifest {path.resolve()}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--native"]:
        print(",".join(NATIVE))
    elif len(sys.argv) >= 3:
        for mode in sys.argv[2:]:
            verify(Path(sys.argv[1]), mode)
    else:
        sys.exit("usage: observations.py WORK MODE...")
