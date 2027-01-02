"""Mutation controls for noko calendar: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import types

import check
import evidence

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "replay_unknown": {"lost_answer": "lost_answer/create/repeated"},
    "reader_writes": {"reader_never_writes": "reader_never_writes/create/sent"},
    "token_shown": {"token_echo": "token_echo/value/shown"},
    "renew_forever": {"renewed_once": "renewed_once/refused-twice/renews-on"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


class Reached(Exception):
    """A stubbed case got past the comparisons under test."""


def bearer_stub():
    """A wrong bearer after a renewal fails at its label and shows neither token.
    No process, file or socket is used."""
    class Stub:
        def __init__(self, sent):
            self.sent, self.apis = sent, 0
            self.tokens = types.SimpleNamespace(requests=[{"path": "/token"}])
            self.issued = 0

        def put(self):
            pass

        def api(self, *script):
            self.apis += 1
            if self.apis == 2:
                raise Reached
            return types.SimpleNamespace(requests=[{"body": b"{}"}] * 2, header_values=lambda name: self.sent)

        def noko(self, api, *args):
            return '{"id":"ok"}\n', ""

    right = [[check.BEARER], [check.BEARER1]]
    failed = evidence.run([check.renewed_once], lambda name: Stub(right), lambda *_, **__: None)
    if "Reached" not in failed["renewed_once"].trace:
        raise RuntimeError("bearer stub: the right bearers were refused")
    evidence.private_failure(check.renewed_once, lambda name: Stub([["Bearer canary-wrong"]] * 2), "new bearer",
                             ("canary",))


def lifecycle_stub():
    """Case.start and close against stubbed children and servers."""
    class Stub(check.Case):
        def __init__(self, servers):
            self.processes, self.servers = [], servers
            self.run = types.SimpleNamespace(driver="driver", pki={})
            self.tokens = types.SimpleNamespace(port=1)
            self.dir = self.store = evidence.NullDir()
            self.calls = 0

    evidence.lifecycle_stub(check, Stub, lambda c: c.start("put", {"access": "a"}))
    evidence.serialization_stub(check, Stub, lambda c, secrets: c.start("put", secrets), servers=2)


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:CALENDAR_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/calendar/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    bearer_stub()
    lifecycle_stub()
    if not fault_controls.wanted("verify:calendar", fault_controls.defines(
        "CALENDAR_MUTANT", MUTANTS, "odin/connectors/calendar")):
        return
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in MUTANTS.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


if __name__ == "__main__":
    main()
