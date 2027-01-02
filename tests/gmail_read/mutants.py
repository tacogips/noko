"""Mutation controls for Gmail reads with a sign-in: each seeded defect builds
and makes exactly its named cases fail; a clean run comes before and after.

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
    "renew_never": {
        "budget": "budget/refused-detail/renewal",
        "lease_moves_in_check": "lease_moves_in_check/refused-list/renewal",
        "rejected_token": "rejected_token/profile/renewal",
        "rejected_twice": "rejected_twice/profile/requests",
        "renewal_during_list": "renewal_during_list/refused-list/renewal",
    },
    "renew_forbidden": {"forbidden_kinds": "forbidden_kinds/accessNotConfigured/requests"},
    "mailbox_unbound": {
        "mailbox_changes_in_page": "mailbox_changes_in_page/second-page/stored",
        "other_mailbox": "other_mailbox/next-run/mail-read",
    },
    "short_attachment_id": {"long_ids": "long_ids/long-attachment-id/refused"},
    "save_replaces": {"save_file": "save_file/existing-target/replaced"},
    "lease_unchecked": {"lease_moves_in_check": "lease_moves_in_check/unproved-page/used"},
    "echo_passed": {
        "echoed_token": "echoed_token/plain-snippet/printed",
        "folded_mailbox_echo": "folded_mailbox_echo/address/stored",
        "folded_mime_echo": "folded_mime_echo/type/stored",
    },
    "depth_masked": {"mime_depth": "mime_depth/seven-levels/shortened"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


@fault_controls.rehearsal
def long_ids_stub():
    """long_ids against stubbed runs: only the refusal of the long id credits
    short_attachment_id. No process, file or socket."""
    paths = [check.PROFILE_TARGET, check.list_target(check.QUERY), check.detail_target("m1")]

    class Stub:
        def __init__(self, status, code, asked):
            self.ran, self.asked, self.mail = (code, check.status_line(status), ""), asked, check.Mail()

        def put(self):
            pass

        def observe(self, *args):
            return self.ran

        def paths(self):
            return self.asked

    def observed(status, code=5, asked=paths):
        return evidence.run([check.long_ids], lambda name: Stub(status, code, asked), lambda *_, **__: None)

    evidence.expect("short_attachment_id", observed("bad_response"), MUTANTS["short_attachment_id"])
    for what, status, code, asked in (
            ("a lost detail", "transport", 5, paths), ("a slow detail", "timeout", 5, paths),
            ("another exit", "bad_response", 3, paths), ("no detail request", "bad_response", 5, paths[:2]),
            ("a further request", "bad_response", 5, paths + [check.PROFILE_TARGET]),
            ("another order", "bad_response", 5, paths[::-1])):
        got = {name: (f.phase, f.observation) for name, f in observed(status, code, asked).items()}
        if got != {"long_ids": ("case", None)}:
            raise RuntimeError(f"long id stub: {what} gave {got}")


class Anything:
    """Equal to every value: a stubbed answer for what a case does not judge
    before the comparison under test."""

    def __eq__(self, other):
        return True

    __hash__ = None


def request(token, path=None, body=b""):
    path = Anything() if path is None else path
    return {"method": "GET", "path": path, "body": body,
            "headers": [("Authorization", f"Bearer {token}"), ("Host", check.GMAIL)]}


class Wire:
    """A stubbed signed-in case: the requests Gmail and Google saw and the
    answers of the runs are what the test gives."""

    refusal = check.Case.refusal

    def __init__(self, tokens=(), answers=(), ran=(0, "", ""), form=None):
        self.gmail = types.SimpleNamespace(requests=[])
        self.google = types.SimpleNamespace(requests=[])
        self.mail = check.Mail()
        self.folder = types.SimpleNamespace(exists=lambda: False)
        self.tokens, self.answers, self.ran = iter(tokens), iter(answers), ran
        self.seen_paths, self.form = [], form

    def put(self, *args, **values):
        pass

    def set_clock(self, value):
        pass

    def paths(self, since=0):
        return self.seen_paths[since:]

    def arrive(self, paths):
        self.seen_paths = list(paths)
        self.gmail.requests = [request(token, path) for token, path in zip(self.tokens, paths)]
        if self.form is not None:
            body = self.form if isinstance(self.form, bytes) else urlencode(self.form).encode()
            self.google.requests = [{"method": "POST", "path": "/token", "body": body}]


def secrecy_stub():
    """Real cases whose bearers or refresh form differ fail uncredited with the
    label alone; neither the trace nor the report shows either value. Equal
    values pass. No process, file or socket is used."""
    hidden = ("canary", "Bearer")

    def fails(case, label, make):
        evidence.private_failure(case, lambda name: make(), label, hidden)

    def passes(case, make):
        evidence.expect("equal values", evidence.run([case], lambda name: make(), lambda *_, **__: None), {})

    class Default(Wire):
        def ok(self, *args):
            self.arrive([check.PROFILE_TARGET])

    fails(check.default_account, "the default account", lambda: Default(["canary-access-z"]))
    passes(check.default_account, lambda: Default(["canary-access-0"]))

    class Rejected(Wire):
        def observe(self, *args):
            self.arrive([check.PROFILE_TARGET] * 2)
            return 0, "", ""

        def answered(self, ran):
            return {"messagesTotal": 1, "threadsTotal": 1}

    good = ["canary-access-0", "canary-access-1"]
    other = [(key, "canary-refresh-z" if key == "refresh_token" else value) for key, value in check.REFRESH_FORM]
    fails(check.rejected_token, "bearers",
          lambda: Rejected(["canary-access-0", "canary-access-z"], form=check.REFRESH_FORM))
    fails(check.rejected_token, "refresh form", lambda: Rejected(good, form=other))
    passes(check.rejected_token, lambda: Rejected(good, form=check.REFRESH_FORM))
    # Raw bodies that a dictionary or a lenient parser would take for the form.
    for body in evidence.form_bodies(check.REFRESH_FORM):
        fails(check.rejected_token, "refresh form", lambda body=body: Rejected(good, form=body))

    class Reads(Wire):
        def ok(self, *args):
            sent = request("canary-access-z")
            sent["method"] = "GET"
            self.gmail.requests.append(sent)
            return Anything()

    fails(check.reads, "bearer", Reads)

    class Expiry(Wire):
        def collect(self):
            self.arrive(check.FIRST_RUN[:4] + [check.PROFILE_TARGET] + check.FIRST_RUN[4:])
            self.google.requests = [{}]
            return {"pages": 2, "messages": 3, "complete": True}

    fails(check.expiry_in_collection, "bearers", lambda: Expiry(["canary-access-z"] * 7))

    class Moves(Wire):
        def observe(self, *args):
            target = check.list_target(check.QUERY)
            self.arrive([check.PROFILE_TARGET, target, target, check.PROFILE_TARGET, check.PROFILE_TARGET])
            return 5, check.status_line("stale"), ""

    fails(check.lease_moves_in_check, "bearers", lambda: Moves(["canary-access-z"] * 5))


def lifecycle_stub():
    """Case.start and close against stubbed children and servers."""
    class Stub(check.Case):
        def __init__(self, servers):
            self.processes, self.servers = [], list(servers)
            self.run = types.SimpleNamespace(driver="driver", pki={})
            self.google = self.gmail = types.SimpleNamespace(port=1)
            self.dir = self.store = self.folder = self.clock = evidence.NullDir()
            self.calls = 0

    evidence.lifecycle_stub(check, Stub, lambda c: c.start("gmail", {"access": "a"}))
    evidence.serialization_stub(check, Stub, lambda c, secrets: c.start("gmail", secrets), servers=2)


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GMAIL_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/gmail_read/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    long_ids_stub()
    secrecy_stub()
    lifecycle_stub()
    if not fault_controls.wanted("verify:gmail-read", fault_controls.defines(
        "GMAIL_MUTANT", MUTANTS, "odin/connectors/gmail")):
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
