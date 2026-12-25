"""Mutation controls for the changes of `noko gdocs` (noko-gdocs-write.md,
section 9): each seeded defect builds and makes exactly its named case fail; a
clean run comes before and after.

usage: write_mutants.py <dir>
"""
from pathlib import Path
import json
import sys
import types

import check
import evidence
import mutants
import write_check

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "confirm_ignored": {"guards": "guards/wrong-confirmation/sent"},
    "names_unchecked": {"bodies": "bodies/unknown-name/sent"},
    "retry_write": {"outcomes": "outcomes/POST-503/requests"},
    "unknown_as_failed": {"outcomes": "outcomes/POST-302/code"},
    "early_done": {"upload_refused": "upload_refused/early-2xx/done"},
    "stall_more": {"upload_refused": "upload_refused/fourth-stall/requests"},
    "last_as_part": {"upload_refused": "upload_refused/last-500/code"},
}


class Writes(check.Case):
    """A stubbed case of the write gate: what was sent is what the stub holds."""

    def __init__(self, sent=(), printed=None):
        self.printed, self.answers, self.sent = printed, 0, list(sent)
        self.dir = evidence.NullDir()
        self.servers = {host: types.SimpleNamespace(requests=[]) for host in (check.OAUTH, *check.APIS)}

    def put(self, scopes):
        pass

    def scan(self):
        pass

    def close(self):
        pass

    def answer(self, *actions):
        self.answers += 1
        if self.answers == 2 and self.printed is None:
            raise mutants.Reached


def bearer_stub():
    """A wrong bearer of a change fails at its label and shows neither token. No
    process, file or socket is used."""
    class Stub(Writes):
        def __init__(self, sent):
            super().__init__()
            self.servers[check.DRIVE] = types.SimpleNamespace(
                requests=[{"body": write_check.FOLDER}] * 2, header_values=lambda name: sent)
            self.servers[check.OAUTH].requests.append({})

        def gdocs(self, *args):
            return write_check.OK + b"\n", b""

    mutants.passes(write_check.renewed, lambda name: Stub([[check.BEARER0], [check.BEARER1]]))
    evidence.private_failure(write_check.renewed, lambda name: Stub([["Bearer canary-wrong"]] * 2),
                             "the renewed token", ("canary",))


def upload_path_stub():
    """A part sent to another address fails at its label and shows neither the
    address nor the bearer. No process, file or socket is used."""
    class Stub(Writes):
        def __init__(self, path):
            super().__init__()
            self.path = path

        def gdocs(self, *args):
            # The data that the case made is what its input file received.
            data = self.data
            total, chunk = len(data), write_check.CHUNK

            def request(time, method, path, headers, body):
                return {"time": time, "method": method, "path": path, "headers": headers, "body": body}

            start = [("x-upload-content-length", str(total)), ("x-upload-content-type", "application/octet-stream"),
                     ("content-type", "application/json; charset=UTF-8")]
            body = b'{"mimeType":"application/pdf","name":"r.pdf","parents":["root"]}'
            self.servers[check.UPLOAD].requests = [request(0, "POST", write_check.UPLOAD_TARGET, start, body)]
            for part, first in enumerate(range(0, total, chunk)):
                last = min(first + chunk, total) - 1
                headers = [("content-range", f"bytes {first}-{last}/{total}"), ("authorization", check.BEARER0)]
                self.servers[check.DRIVE].requests.append(
                    request(part + 1, "PUT", self.path, headers, data[first:last + 1]))
            return b'{"id":"new"}\n', b""

    def make(path):
        def build(name):
            stub = Stub(path)
            stub.dir = Keeps(stub)
            return stub
        return build

    class Keeps(evidence.NullDir):
        def __init__(self, stub):
            self.stub = stub

        def write_bytes(self, data):
            self.stub.data = data

    mutants.passes(write_check.upload, make(write_check.SESSION_PATH))
    evidence.private_failure(write_check.upload, make("/upload/session?id=canary-session-9"), "part", ("canary",))


def echoed_address_stub():
    """A refusal whose message holds the session address, with or without the
    expected words, fails at a fixed label without the address. No process, file
    or socket is used."""
    address = write_check.session(check.DRIVE)
    words = "Google made the change."

    class Stub(Writes):
        def observe(self, *args):
            sent = self.servers[check.DRIVE].requests
            sent += [{"method": method} for method in ("POST", "PUT", "PUT")]
            line = json.dumps({"error": {"code": "REDACTION_FAILURE", "message": self.printed}})
            return 2, b"", line.encode() + b"\n"

        def gdocs(self, *args):
            return b'{"id":"r"}\n', b""

    case = write_check.upload_address_echo
    evidence.expect("a clean refusal", evidence.run([case], lambda name: Stub(printed=words), mutants.quiet), {})
    for printed, label in ((f"{words} {address}", "the session address was printed"), (address, "error message")):
        evidence.private_failure(case, lambda name: Stub(printed=printed), label, ("canary",))


if __name__ == "__main__":
    bearer_stub()
    upload_path_stub()
    echoed_address_stub()
    mutants.control(Path(sys.argv[1]).resolve(), MUTANTS, write_check.CASES)
