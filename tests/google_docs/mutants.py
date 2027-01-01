"""Mutation controls for `noko gdocs`: each seeded defect builds and makes exactly
its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import types
from urllib.parse import urlencode

import check
import evidence

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "raw_segment": {"routes": "routes/values-get-slash/path"},
    "retry_twice": {"renewed": "renewed/always-refused/requests"},
    "cursor_lost": {"pages": "pages/page-limit/cursor", "big_pages": "big_pages/page-limit/cursor"},
    "raw_token_only": {"echo": "echo/escaped-value/printed"},
    "binary_shown": {"show": "show/binary/printed"},
    "always_replace": {"save": "save/existing-target/replaced"},
}


class Reached(Exception):
    """A stubbed case got past the comparisons under test."""


def quiet(*_, **__):
    pass


def passes(case, make):
    """case gets past its comparisons with what make() holds."""
    failed = evidence.run([case], make, quiet)
    if "Reached" not in failed[case.__name__].trace:
        raise RuntimeError(f"stub: {case.__name__} failed early\n{failed[case.__name__].trace}")


def read_stub():
    """The refresh grant of a renewal and the bearers of the reads are compared
    whole, and a difference tells only its label. No process, file or socket is
    used."""
    bearers = [[check.BEARER0], [check.BEARER1]]
    good = check.REFRESH_FORM
    exact = urlencode(good)

    class Stub:
        def __init__(self, body=exact.encode(), sent=bearers):
            self.answers = 0
            token = [{"method": "POST", "path": "/token", "body": body}]
            self.servers = {check.OAUTH: types.SimpleNamespace(requests=token),
                            check.DRIVE: types.SimpleNamespace(header_values=lambda name: sent)}

        def put(self, **values):
            pass

        def answer(self, *actions):
            self.answers += 1
            if self.answers == 2:
                raise Reached

        def gdocs(self, *args):
            return b'{"ok":1}\n', b""

    passes(check.renewed, lambda name: Stub())
    # Shadowed, missing, extra and empty fields, then another order and text
    # that is no strict form.
    bad = [f"refresh_token=canary-shadowed&{exact}", urlencode(good[:-1]), f"{exact}&extra=canary-extra",
           urlencode([(k, "" if k == "refresh_token" else v) for k, v in good])]
    for body in [x.encode() for x in bad] + evidence.form_bodies(good):
        evidence.private_failure(check.renewed, lambda name: Stub(body), "grant", ("canary",))
    evidence.private_failure(check.renewed, lambda name: Stub(sent=[["Bearer canary-wrong"]] * 2),
                             "the renewed token", ("canary",))

    class Due(Stub):
        def answer(self, *actions):
            pass

    evidence.expect("due", evidence.run([check.due], lambda name: Due(sent=[[check.BEARER1]]), quiet), {})
    evidence.private_failure(check.due, lambda name: Due(sent=[["Bearer canary-wrong"]]),
                             "renewed before the first request", ("canary",))


def lifecycle_stub():
    """Case.start and close against stubbed children and servers."""
    class Stub(check.Case):
        def __init__(self, servers):
            for server in servers:
                server.port = 1
            self.processes, self.servers = [], dict(enumerate(servers))
            self.run = types.SimpleNamespace(driver="driver", pki={})
            self.dir = self.store = evidence.NullDir()
            self.calls = 0

    evidence.lifecycle_stub(check, Stub, lambda c: c.start("put", {"access": "a"}))
    evidence.serialization_stub(check, Stub, lambda c, secrets: c.start("put", secrets), servers=2)


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GDOCS_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_docs/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def control(directory, table, cases):
    """A clean run, each mutant of table observed exactly as it states, a clean run."""
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *table]
    chosen = [f.__name__ for f in cases if f.__name__ != "shipped"]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, chosen, cases)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in table.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


def main():
    read_stub()
    lifecycle_stub()
    evidence.self_test()
    if fault_controls.wanted("verify:gdocs-read", fault_controls.defines(
            "GDOCS_MUTANT", MUTANTS, "odin/connectors/googledocs")):
        control(Path(sys.argv[1]).resolve(), MUTANTS, check.CASES)


if __name__ == "__main__":
    main()
