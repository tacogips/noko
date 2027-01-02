"""Mutation controls for the changes of `noko gdocs` (noko-gdocs-write.md,
section 9): each seeded defect builds and makes exactly its named case fail; a
clean run comes before and after.

usage: write_mutants.py <dir>
"""
from pathlib import Path
import json
import re
import sys
import types

import check
import evidence
import mutants
import fault_controls  # noqa: E402
import write_check
from source import altered, calls, code, procedure_lines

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


def one_document_walk(reply_text, body_text):
    """A document that is to be sent is tokenized once, in scan: document_body
    calls nothing else that could read it, the walk that builds its shape takes
    tokens and makes none, and scan has one tokenizer and one token loop."""
    body = procedure_lines(body_text, "document_body")
    allowed = {"delete", "transmute", "read_input", "bad_body", "walk_open", "scan", "walk_close", "strings.trim",
               "string", "emit", "len", "if"}  # "if (" is a keyword, not a call
    scan = calls(procedure_lines(reply_text, "scan"))
    return (set(calls(body)) <= allowed and calls(body).count("scan") == 1
            and re.search(r"\bjson\.(make_tokenizer|get_token|parse\w*|unmarshal\w*|is_valid)\b", code(body_text)) is None
            and [scan.count(name) for name in ("json.is_valid", "json.make_tokenizer", "json.get_token")] == [1, 1, 1])


def walk_control():
    """The production walk is accepted and each copy with a second one refused,
    also one that keeps a single call of scan. Sources are only read."""
    package = check.ROOT / "odin/connectors/googledocs"
    reply_text, body_text = (package / "reply.odin").read_text(), (package / "body.odin").read_text()
    if not one_document_walk(reply_text, body_text):
        raise RuntimeError("a document that is to be sent is not walked exactly once")
    inspect = ("inspect :: proc(data: []u8, batch: Batch) -> Shape {\n\tw := walk_open(data, batch)\n"
               "\tt := json.make_tokenizer(string(data), .JSON)\n\tfor {\n\t\tk, err := json.get_token(&t)\n"
               "\t\tif k.kind == .EOF || err != .None {break}\n\t\twalk_step(&w, k)\n\t}\n"
               "\treturn walk_close(&w)\n}\n\n")
    second = altered(body_text, "\tshape := walk_close(&walk)\n", "\tshape := inspect(data, c.batch)\n")
    elsewhere = second
    tokenizing = altered(body_text, "\ts := w.shape\n",
                         "\ts := w.shape\n\tt := json.make_tokenizer(w.text, .JSON)\n")
    for what, changed in (("a separate inspect tokenizer", inspect + second),
                          ("an inspect defined in another file", elsewhere),
                          ("a tokenizer in the shape finalization", tokenizing)):
        if changed == body_text or one_document_walk(reply_text, changed):
            raise RuntimeError("one walk: accepted " + what)


if __name__ == "__main__":
    walk_control()
    bearer_stub()
    upload_path_stub()
    echoed_address_stub()
    mutants.evidence.self_test()
    if fault_controls.wanted("verify:gdocs-write", fault_controls.defines(
            "GDOCS_MUTANT", MUTANTS, "odin/connectors/googledocs")):
        mutants.control(Path(sys.argv[1]).resolve(), MUTANTS, write_check.CASES)
