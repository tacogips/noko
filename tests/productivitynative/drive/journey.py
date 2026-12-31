"""Run the real saved Drive worker with private, loopback TLS fixtures.

Arguments are the shipping CLI, the cmd/noko test binary, the existing
Google Docs fixture driver, and an unused directory below an owned temp root.
The CLI handles catalog registration, show/export, help, review and status.
The test binary selects the same catalog host and worker with only transport
client configuration replaced. The peer records the wire independently.
"""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[3]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


direct = load("drive_direct_reads", "tests/google_docs/check.py")
sys.path.insert(0, str(ROOT / "tests/google_docs"))
sys.modules["check"] = direct
writes = load("drive_direct_writes", "tests/google_docs/write_check.py")
catalog = load("drive_catalog_fixture", "tests/catalog_durable/process_check.py")

HOSTS = direct.OAUTH, direct.DRIVE, direct.UPLOAD
READ_SCOPE = direct.P + "drive.readonly"
WRITE_SCOPE = direct.P + "drive.file"
ACCOUNT = "drive-fixture"
PATTERNS = {"changes start-token": "changes_start"}
FLAGS = {"page-all", "overwrite", "acknowledge-permanent-delete", "acknowledge-broad-access", "keep-forever", "publish"}


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def operation(words):
    return PATTERNS.get(words, words.replace("shared-drives", "drives").replace(" ", "_"))


def operands(options):
    result = {}
    options = iter(options)
    for key in options:
        require(key.startswith("--"), "direct option used in fixture row")
        name = key[2:]
        result[name] = True if name in FLAGS else next(options)
    return result


def source(name, op, fields):
    return json.dumps({
        "format": "noko-plan-2", "id": name, "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                  {"id": "native", "kind": "native", "native": {
                      "op": "drive." + op, "version": 1, "account": ACCOUNT, "operands": fields,
                  }}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "use", "nodeId": "native"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "use"}}],
    }, separators=(",", ":")).encode()


class Journey(direct.Case):
    def __init__(self, peers, tester, name):
        super().__init__(peers, name)
        self.job = None
        try:
            self.tester = tester
            self.job = catalog.Job(self.dir, "drive", str(peers.noko), str(tester), name)
            self.home = Path(self.job.env["HOME"])
            (self.home / ".noko").mkdir(mode=0o700)
            app = self.home / ".noko/nokoapp"
            app.mkdir(mode=0o700)
            self.store = app / "credentials"
            self.job.cat_ok("init")
        except BaseException:
            self.close()
            raise

    def close(self):
        try:
            super().close()
        finally:
            if self.job is not None:
                self.job.close()

    def cli(self, args, data=None, ok=True):
        result = subprocess.run([self.job.binary, *args], input=data, cwd=self.job.dir / "cwd",
                                pass_fds=self.job.fds, env=self.job.env, capture_output=True, timeout=30)
        require((result.returncode == 0) == ok, f"CLI {args[:3]} exit {result.returncode}")
        require(direct.CANARY not in result.stdout + result.stderr, "no credentials in CLI output")
        return result.stdout

    def put(self, scopes):
        self.finish(self.start("put", direct.SECRETS, account=ACCOUNT, scopes=" ".join(sorted(scopes)),
                               state="active", expires_at=int(time.time()) + 3600))

    def register(self, op, fields, name="saved-drive"):
        data = source(name, op, fields)
        reply = json.loads(self.cli(["workflow", "register", "-", "--output", "json"], data))
        require(reply["id"] == name, "actual registration returns fixture definition")
        shown = json.loads(self.cli(["workflow", "catalog", "show", name]))
        token = shown["snapshot"]
        exported = self.cli(["workflow", "catalog", "export", name, token])
        require(exported == data, "catalog exports exact source")
        return token

    def review(self, op, token, rights=(), ok=True, step="use"):
        out = self.cli(["connector", "drive", op, "--account", ACCOUNT, "--grant", op, "--plan",
                        "--snapshot", token, "--step", step, *rights], ok=ok)
        if not ok:
            return ()
        fields = dict(line.split(": ", 1) for line in out.decode().splitlines())
        require(fields["Operation"] == f"drive.{op}" and fields["Account"] == ACCOUNT, "typed review")
        require(re.fullmatch("[0-9a-f]{32}", fields["Apply"]), "canonical approval ID")
        require(re.fullmatch("[0-9a-f]{64}", fields["Confirm"]), "canonical confirmation")
        require(time.time() < int(fields["Expires"]) <= time.time() + 300, "bounded expiry")
        return ("--connector-apply", fields["Apply"], "--connector-confirm", fields["Confirm"])

    def status(self, op, approval, expected):
        out = self.cli(["connector", "drive", op, "--account", ACCOUNT, "--grant", op, "--status", approval[1]])
        require(out.strip() == expected, "review status")

    def request(self, op, rid, token=None, tail=(), account=ACCOUNT):
        args = ["run" if token else "resume", "--store", str(self.job.runs), "--run-id", str(rid)]
        if token:
            args += ["--catalog-snapshot", token]
        return [*args, "--authorize-launch", "--connector-grant", f"drive.{op}@{account}", *tail]

    def host(self, args, *, cut=False):
        env = dict(self.job.env, DRIVE_WORKFLOW_ARGS="\n".join(args), OTEL_SDK_DISABLED="true", NO_COLOR="1")
        if cut:
            env["DRIVE_CUT_AFTER_CLAIM"] = "1"
        for i, host in enumerate(HOSTS):
            env[f"DRIVE_PEER_{i}_PORT"] = str(self.servers[host].port)
            env[f"DRIVE_PEER_{i}_CA"] = str(self.run.pki[host].ca_pem)
        result = subprocess.run([str(self.tester), "-tests:main.drive_loopback_workflow"], env=env,
                                pass_fds=self.job.fds, cwd=self.job.dir / "cwd", stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=35)
        require(direct.CANARY not in result.stdout + result.stderr, "no credentials in worker output")
        if cut:
            require(result.returncode == 42, "the worker reached the postclaim, pre-write cut")
            return 42, {}
        code = re.search(rb"DRIVE_WORKFLOW_EXIT=(\d+)", result.stderr)
        require(result.returncode == 0 and code is not None, f"native harness exit {result.returncode}")
        report = {}
        for line in result.stdout.splitlines():
            if not line.startswith(b"{"):
                continue
            report = json.loads(line)
        return int(code[1]), report

    def trace(self):
        return [(host, r["method"], r["path"], r["body"]) for host in HOSTS for r in self.servers[host].requests]

    def assert_result(self, report, expected):
        require(report["terminal"]["cause"] == "succeeded", "host terminal success")
        expected_ref = {"size": str(len(expected)), "hash": hashlib.sha256(expected).hexdigest()}
        require(report["terminal"]["sink"] == expected_ref, "published result has exact byte length and digest")
        literal, effect = report["receipts"]
        require([row["key"][1] for row in (literal, effect)] == ["0", "1"] and
                all(row["disposition"] == "success" for row in (literal, effect)), "entry and effect each completed")
        require(literal["output"] == {"size": "5", "hash": hashlib.sha256(b"start").hexdigest()} and
                effect["output"] == expected_ref, "receipts distinguish literal text from the Drive result")
        return report["receipts"]

    def success(self, op, token, rights, expected, wire):
        require(self.trace() == [], "review or validation sent a provider request")
        denied, _ = self.host(self.request(op, 10, token, rights, account="other"))
        require(denied != 0 and self.trace() == [], "wrong account sends nothing")
        code, report = self.host(self.request(op, 11, token, rights))
        require(code == 0, f"host did not execute {op}")
        receipt = self.assert_result(report, expected)
        require(self.trace() == wire, f"exact independent wire of {op}")
        for host in (direct.DRIVE, direct.UPLOAD):
            for request in self.servers[host].requests:
                require(direct.header(request, "authorization") == [direct.BEARER0], "one exact bound login")
        bare, _ = self.host(["resume", "--store", str(self.job.runs), "--run-id", "11"])
        require(bare != 0 and self.trace() == wire, "missing terminal rights refuse without new traffic")
        again, recovered = self.host(self.request(op, 11, tail=rights))
        require(again == 0 and self.assert_result(recovered, expected) == receipt and self.trace() == wire,
                "fresh process recovers exactly the original committed result")


def read_route(c, words, opts, host, method, target):
    c.put([READ_SCOPE])
    op = operation(words)
    token = c.register(op, operands(opts))
    expect = b'{"ok":1}\n'
    if "page-all" in operands(opts):
        expect = b'{"nextPageToken":null,"pages":[{"ok":1}]}\n'
    elif words in direct.MEDIA:
        expect = b'{"ok":1}'
    c.success(op, token, (), expect, [(host, method, target, b"")])


def change_route(c, words, opts, host, method, target, body):
    c.put([WRITE_SCOPE])
    op = operation(words)
    token = c.register(op, operands(opts))
    c.review(op, token, ok=False, step="wrong-step")
    c.review(op, token, ok=False, step="start")
    approval = c.review(op, token)
    c.success(op, token, approval, b'{"ok":1}\n', [(host, method, target, body)])
    c.status(op, approval, b"Applied")
    second, _ = c.host(c.request(op, 12, token, approval))
    require(second != 0 and len(c.trace()) == 1, "one reviewed mutation cannot be launched twice")


def media(c, overwrite=False, alias=False):
    c.put([READ_SCOPE])
    path = c.dir / "document.pdf"
    previous = b"previous"
    if overwrite:
        path.write_bytes(previous)
        path.chmod(0o600)
    elif alias:
        original = c.dir / "protected"
        original.write_bytes(previous)
        path.symlink_to(original)
    fields = {"file-id": "f1", "mime-type": "application/pdf", "output": str(path)}
    rights = ("--connector-create-grant", str(path))
    if overwrite:
        fields["overwrite"] = True
        rights += ("--connector-overwrite-grant", str(path))
    op = "files_export"
    token = c.register(op, fields)
    denied, _ = c.host(c.request(op, 9, token))
    require(denied != 0 and not c.trace(), "source path grants no output authority")
    require(path.read_bytes() == previous if overwrite or alias else not path.exists(), "denied sink untouched")
    if alias:
        denied, _ = c.host(c.request(op, 10, token, rights))
        require(denied != 0 and path.is_symlink() and original.read_bytes() == previous and not c.trace(),
                "symlink substitution is refused before provider access")
        path.unlink()
    content = b"%PDF-1.7\0\xff\r\n"
    c.answer(direct.reply(body=content))
    expected = json.dumps({"bytes": len(content)}, separators=(",", ":")).encode() + b"\n"
    c.success(op, token, rights, expected, [(direct.DRIVE, "GET", "/drive/v3/files/f1/export?mimeType=application%2Fpdf", b"")])
    require(path.read_bytes() == content, "sink receives exact binary with no newline")
    if not overwrite:
        denied, _ = c.host(c.request(op, 12, token, rights))
        require(denied != 0 and len(c.trace()) == 1, "existing exclusive sink denied before GET")


def upload(c, hostile=False, replace=False, case="normal"):
    c.put([WRITE_SCOPE])
    path = c.dir / "payload"
    content = b"drive\x00payload\xff"
    if case in ("chunks", "before-final"):
        content = b"D" * writes.CHUNK + content
    path.write_bytes(content)
    fields = {"input": str(path), "inputSha256": hashlib.sha256(content).hexdigest(),
              "name": "Fixture", "parent-id": "root", "mime-type": "application/octet-stream"}
    op = "files_upload"
    token = c.register(op, fields)
    c.review(op, token, ok=False)
    rights = ("--connector-read-grant", str(path))
    approval = c.review(op, token, rights)
    rights += approval
    c.status(op, approval, b"Ready")
    endpoint = "https://" + (direct.UPLOAD if not hostile else "foreign.invalid") + "/upload/session"
    opened = direct.reply(headers=[("Location", endpoint)])
    done = direct.reply(body=b'{"id":"placed"}')
    if case == "chunks":
        c.answer(opened, direct.reply(308, headers=[("Range", f"bytes=0-{writes.CHUNK-1}")]), done)
    elif case == "stall":
        c.answer(opened, direct.reply(308))
    elif case == "full-308":
        c.answer(opened, direct.reply(308, headers=[("Range", f"bytes=0-{len(content)-1}")]))
    elif case in ("before-final", "after-final"):
        c.answer(opened, direct.reply(close=True))
    else:
        c.answer(opened, done)
    start = (direct.DRIVE, "POST", writes.UPLOAD_TARGET,
             b'{"mimeType":"application/octet-stream","name":"Fixture","parents":["root"]}')
    if replace:
        alias = c.dir / "payload.new"
        alias.write_bytes(content)
        os.replace(alias, path)
        result, _ = c.host(c.request(op, 11, token, rights))
        require(result != 0 and not c.trace(), "same bytes from a swapped inode cannot consume approval")
    elif hostile:
        result, report = c.host(c.request(op, 11, token, rights))
        require((result != 0 or report["terminal"]["cause"] != "succeeded") and c.trace() == [start],
                "hostile Location never receives credential or piece")
        require(c.servers[direct.UPLOAD].connections == 0, "hostile origin was refused")
    elif case == "chunks":
        c.success(op, token, rights, b'{"id":"placed"}\n', [
            start, (direct.UPLOAD, "PUT", "/upload/session", content[:writes.CHUNK]),
            (direct.UPLOAD, "PUT", "/upload/session", content[writes.CHUNK:]),
        ])
        parts = c.servers[direct.UPLOAD].requests
        ranges = [direct.header(p, "content-range") for p in parts]
        require(ranges == [[f"bytes 0-{writes.CHUNK-1}/{len(content)}"],
                           [f"bytes {writes.CHUNK}-{len(content)-1}/{len(content)}"]], "monotone resumed pieces")
    elif case != "normal":
        result, report = c.host(c.request(op, 11, token, rights))
        require(result != 0 or report.get("terminal", {}).get("cause") != "succeeded", "incomplete upload failed")
        requests = c.trace()
        require(sum(r[1] == "POST" for r in requests) == 1 and len(requests) <= 5, "one start and bounded continuations")
        if case == "before-final":
            require(all(r[3] != content[writes.CHUNK:] for r in requests[1:]), "no final piece without verified progress")
        if case in ("full-308", "after-final"):
            c.status(op, approval, b"Unknown")
        second, _ = c.host(c.request(op, 12, token, rights))
        require(second != 0 and c.trace() == requests, "upload has no automatic second submission")
    else:
        c.success(op, token, rights, b'{"id":"placed"}\n', [start, (direct.UPLOAD, "PUT", "/upload/session", content)])
        request = c.servers[direct.UPLOAD].requests[0]
        require(direct.header(request, "content-range") == [f"bytes 0-{len(content)-1}/{len(content)}"],
                "one finalized piece with the exact Content-Range")


def paging(c, cycle=False):
    c.put([READ_SCOPE])
    op = "changes_list"
    token = c.register(op, {"page-token": "seed", "page-all": True, "max-pages": "2"})
    one = b'{"nextPageToken":"next","n":1}'
    two = b'{"nextPageToken":"more","n":2}'
    first = (direct.DRIVE, "GET", "/drive/v3/changes?pageToken=seed", b"")
    second = (direct.DRIVE, "GET", "/drive/v3/changes?pageToken=next", b"")
    if cycle:
        c.answer(direct.reply(body=b'{"nextPageToken":"seed","n":1}'))
        _, report = c.host(c.request(op, 11, token))
        require(report["terminal"]["cause"] != "succeeded" and c.trace() == [first],
                "seeded cursor cycle refuses without partial publication")
    else:
        c.answer(direct.reply(body=one), direct.reply(body=two))
        c.success(op, token, (), b'{"nextPageToken":"more","pages":[' + one + b"," + two + b"]}\n", [first, second])


def unread_change(c):
    c.put([WRITE_SCOPE])
    op = "files_rename"
    token = c.register(op, {"file-id": "f1", "confirm-file-id": "f1", "name": "new"})
    approval = c.review(op, token)
    c.answer(direct.reply(body=b'{"id":"f1","extra":"' + b"x" * 65536 + b'"}'))
    code, report = c.host(c.request(op, 11, token, approval))
    require(code != 0 or report["terminal"]["cause"] != "succeeded", "oversize accepted response is never clipped")
    require(c.trace() == [(direct.DRIVE, "PATCH", "/drive/v3/files/f1?supportsAllDrives=true", b'{"name":"new"}')],
            "provider saw exactly one change")
    c.status(op, approval, b"Accepted_Unread")
    c.host(c.request(op, 11, tail=approval))
    require(len(c.trace()) == 1, "accepted unread result cannot be reconstructed or submitted again")


def single_claim(c, cut=False):
    c.put([WRITE_SCOPE])
    op = "files_trash"
    token = c.register(op, {"file-id": "f1", "confirm-file-id": "f1"})
    approval = c.review(op, token)
    if cut:
        exit_code, _ = c.host(c.request(op, 11, token, approval), cut=True)
        require(exit_code == 42, "process cut after the durable claim")
        c.status(op, approval, b"Unknown")
        c.host(c.request(op, 11, tail=approval))
        second, _ = c.host(c.request(op, 12, token, approval))
        require(second != 0 and not c.trace(), "uncertain approval never submits again")
    else:
        barrier = threading.Barrier(2)

        def contender(rid):
            barrier.wait(timeout=5)
            return c.host(c.request(op, rid, token, approval))

        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(contender, [11, 12]))
        winners = [r for code, r in results if code == 0 and r.get("terminal", {}).get("cause") == "succeeded"]
        require(len(winners) == 1 and len(c.trace()) == 1, "one durable winner and one provider mutation")
        c.status(op, approval, b"Applied")


def refusals(c):
    c.put([READ_SCOPE])
    for i, (op, fields) in enumerate([
        ("files_replace_content", {}),
        ("files_rename", {"file-id": "f1", "confirm-file-id": "f2", "name": "n"}),
        ("files_rename", {"file-id": "f1", "confirm-file-id": "f1", "name": "n", "expected-modified-time": "1"}),
        ("files_delete", {"file-id": "f1", "confirm-file-id": "f1"}),
        ("permissions_update", {"file-id": "f1", "permission-id": "p", "confirm-permission-id": "p",
                                "role": "reader", "expected-role": "reader"}),
        ("permissions_create", {"file-id": "f1", "type": "anyone", "role": "reader"}),
        ("permissions_create", {"file-id": "f1", "type": "user", "role": "owner", "email": "a@example.invalid"}),
        ("files_list", {"page-all": False}),
        ("files_list", {"page-size": "1001"}),
        ("files_list", {"max-pages": "2"}),
        ("files_list", {"inputSha256": ""}),
        ("files_get", {"file-id": {"param": "resource"}}),
        ("files_download", {"file-id": "f1", "output": "/private/../alternate"}),
    ]):
        c.cli(["workflow", "register", "-", "--output", "json"], source(f"refusal-{i}", op, fields), ok=False)
    duplicate = source("decoded-duplicate", "files_get", {"file-id": "f1"}).replace(
        b'"file-id":"f1"', b'"file-id":"f1","file-\\u0069d":"f2"')
    c.cli(["workflow", "register", "-", "--output", "json"], duplicate, ok=False)
    token = c.register("files_get", {"file-id": "f1"})
    c.put([WRITE_SCOPE])
    refused, _ = c.host(c.request("files_get", 10, token))
    require(refused != 0 and not c.trace(), "writer scope does not authorize a saved reader")
    c.put([READ_SCOPE])
    c.success("files_get", token, (), b'{"ok":1}\n',
              [(direct.DRIVE, "GET", "/drive/v3/files/f1?supportsAllDrives=true", b"")])
    c.put([READ_SCOPE])
    changed, _ = c.host(c.request("files_get", 11))
    require(changed != 0 and len(c.trace()) == 1, "same account relogin cannot reopen earlier authority")


def run(cli, tester, driver, root):
    peers = direct.Run(driver, cli, root)
    cli_help = None
    seen = set()
    for table, visit in ((direct.ROUTES, read_route), (writes.ROUTES, change_route)):
        for words, options, host, method, target, *body in table:
            if host != direct.DRIVE:
                continue
            op = operation(words)
            require(op not in seen, "unique crosswalk row")
            seen.add(op)
            case = Journey(peers, tester, op)
            try:
                if cli_help is None:
                    listing = case.cli(["connector", "drive", "--help", "--operations"]).decode()
                    cli_help = re.findall(r"^  noko\.connector\.drive\.(\S+)  ", listing, re.MULTILINE)
                help_text = case.cli(["connector", "drive", op, "--help", "--operation"])
                require(re.findall(rb"^  (noko\.\S+)  ", help_text, re.MULTILINE)
                        == [f"noko.connector.drive.{op}".encode()], "actual operation help uses exact ID")
                visit(case, words, options, host, method, target, *body)
            finally:
                case.close()
    require(len(seen) == 35 and len(cli_help) == 36 and set(cli_help) == seen | {"files_upload"},
            "all 36 saved operations exposed exactly once")
    for name, scenario, opts in [
        ("media", media, {}), ("overwrite", media, {"overwrite": True}), ("sink-link", media, {"alias": True}),
        ("upload", upload, {}), ("hostile-upload", upload, {"hostile": True}),
        ("upload-swap", upload, {"replace": True}), ("upload-chunks", upload, {"case": "chunks"}),
        ("upload-stalls", upload, {"case": "stall"}), ("upload-full-308", upload, {"case": "full-308"}),
        ("upload-before-final", upload, {"case": "before-final"}), ("upload-after-final", upload, {"case": "after-final"}),
        ("page-limit", paging, {}),
        ("page-cycle", paging, {"cycle": True}), ("claim-race", single_claim, {}),
        ("claim-cut", single_claim, {"cut": True}), ("accepted-unread", unread_change, {}), ("denials", refusals, {}),
    ]:
        case = Journey(peers, tester, name)
        try:
            scenario(case, **opts)
        finally:
            case.close()


if __name__ == "__main__":
    if len(sys.argv) != 5:
        raise SystemExit("usage: journey.py NOKO NOKO_TEST GDOCS_DRIVER NEW_PRIVATE_ROOT")
    run(*(Path(arg).resolve() for arg in sys.argv[1:]))
