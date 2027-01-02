"""Offline CLI consumer for service discovery and catalog registration."""
import argparse
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds

OCR = "google-document-ocr"
PROCESSORS = "projects.locations.processors."
OCR_OPERATION = "projects.locations.operations.get"
REVISIONS = '[{"unmanagedDocId":{"docId":"demo"},"revisionRef":{"revisionId":"9"}}]'
NO_NETWORK = "(version 1) (allow default) (deny network*)"
HELP_ID = re.compile(rb"^  (noko\.\S+)  ", re.MULTILINE)


def private_file(path, content):
    with open(path, "xb", opener=private_open) as file:
        file.write(content)
    return path


def private_open(path, flags):
    return os.open(path, flags, 0o600)


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=True, separators=(",", ":")) + "\n").encode()


def native_cases(home):
    # The names, order, and fields are handwritten from the saved-workflow
    # grammar. Provider discovery and CLI help are never used to derive input.
    wrike = [
        ("tasks.list", "reader", {"projectId": "P", "pageSize": "1000", "cursor": "next"}),
        ("tasks.get", "reader", {"id": "T", "select": "id title"}),
        ("folders.list", "reader", {"spaceId": "S"}),
        ("folders.get", "reader", {"id": "F"}),
        ("attachments.list", "reader", {"taskId": "T"}),
        ("attachments.get", "reader", {"id": "A"}),
        ("attachments.download", "reader", {
            "id": "A", "destination": str(home / "wrike.bin"), "sinkGrant": str(home / "wrike.bin"),
        }),
        ("tasks.create", "writer", {"folderId": "F", "title": "Reviewed task", "importance": "High"}),
        ("tasks.update", "writer", {"taskId": "T", "description": ""}),
        ("folders.create", "writer", {"parentFolderId": "F", "title": "Reviewed folder"}),
        ("folders.update", "writer", {"folderId": "F", "title": "Updated folder"}),
        ("groups.delete", "admin", {"groupId": "G", "confirmGroupId": "G"}),
    ]

    def input_fields(name, body):
        raw = json_bytes(body)
        path = private_file(home / f"{name}.json", raw)
        return {"input": str(path), "inputSha256": hashlib.sha256(raw).hexdigest()}

    email = {"from": "sender@example.invalid", "to": ["reader@example.invalid"],
             "subject": "Fixture", "text": "Synthetic mail"}
    headers = b"svix-id: fixture\n"
    body = b'{"type":"email.sent"}\n'
    resend = [
        ("domains.list", "reader", {"limit": 1, "before": "previous"}),
        ("domains.get", "reader", {"id": "domain"}),
        ("emails.list", "reader", {"limit": 100, "after": "next"}),
        ("emails.get", "reader", {"id": "sent"}),
        ("receiving.list", "reader", {}),
        ("receiving.get", "reader", {"id": "received"}),
        ("emails.attachments.list", "reader", {"id": "sent", "limit": 10}),
        ("emails.attachments.get", "reader", {"id": "sent", "attachmentId": "file"}),
        ("emails.attachments.download", "reader", {
            "id": "sent", "attachmentId": "file", "output": str(home / "sent.bin"),
        }),
        ("receiving.attachments.list", "reader", {"id": "received"}),
        ("receiving.attachments.get", "reader", {"id": "received", "attachmentId": "file"}),
        ("receiving.attachments.download", "reader", {
            "id": "received", "attachmentId": "file", "output": str(home / "received.bin"),
        }),
        ("emails.send", "writer", input_fields("send", email)),
        ("emails.batch", "writer", input_fields("batch", [email])),
        ("emails.update", "writer", {
            "id": "scheduled", **input_fields("update", {"scheduled_at": "2030-01-01T00:00:00Z"}),
        }),
        ("webhooks.verify", "verifier", {
            "headers": str(private_file(home / "headers.txt", headers)),
            "headersSha256": hashlib.sha256(headers).hexdigest(),
            "body": str(private_file(home / "event.json", body)),
            "bodySha256": hashlib.sha256(body).hexdigest(),
        }),
    ]

    process = {
        "processor": "scanner", "file": str(private_file(home / "input.pdf", b"%PDF-fixture\n")),
        "mimeType": "application/pdf", "allowInputRead": True, "allowPaid": True,
    }
    batch = {
        "processor": "scanner", "gcsInput": "gs://input-bucket/source.pdf", "inputGeneration": "123",
        "gcsOutput": "gs://output-bucket/demo/", "storageAccount": "storage",
        "readerAccount": "reader", "allowPaid": True,
    }
    ocr = [
        (PROCESSORS + "list", "reader", "v1", {"pageSize": "100", "allPages": True, "pageLimit": "2"}),
        (PROCESSORS + "dataset.listDocuments", "reader", "v1beta3", {
            "processor": "scanner", "body": '{"pageSize":2}',
        }),
        (OCR_OPERATION, "reader", "v1", {"operationId": "known-operation"}),
        (PROCESSORS + "process", "writer", "v1", process),
        (PROCESSORS + "processorVersions.process", "writer", "v1beta3", {
            **process, "processorVersion": "stable",
        }),
        (PROCESSORS + "batchProcess", "writer", "v1", batch),
        (PROCESSORS + "processorVersions.batchProcess", "writer", "v1", {
            **batch, "processorVersion": "stable",
        }),
        (PROCESSORS + "dataset.batchDeleteDocuments", "deleter", "v1beta3", {
            "processor": "scanner", "documents": REVISIONS, "readerAccount": "reader",
        }),
    ]
    return {
        "wrike": [(op, {"op": f"wrike.{op}", "account": account, "version": 1, "operands": operands})
                  for op, account, operands in wrike],
        "resend": [(op, {"op": f"resend.{op}", "account": account, "version": 1, **fields})
                   for op, account, fields in resend],
        OCR: [(op, {"op": f"{OCR}.{op}", "account": account, "version": version,
                    "project": "demo", "location": "us", **fields})
              for op, account, version, fields in ocr],
    }


def command(binary, home, args, *, env=None, fds=(), exit_status=0):
    clean_env = {"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    if env is not None:
        clean_env.update(env)
    proc = subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", NO_NETWORK, binary, *args],
        cwd=home, env=clean_env, pass_fds=fds, capture_output=True, timeout=30, check=False,
    )
    assert proc.returncode == exit_status, (args, proc.returncode, proc.stdout, proc.stderr)
    if exit_status == 0:
        assert not proc.stderr, (args, proc.stderr)
    else:
        assert not proc.stdout and proc.stderr, (args, proc.stdout, proc.stderr)
    return proc.stdout


def check_help(binary, home, expected):
    def call(*args, **kwargs):
        return command(binary, home, args, **kwargs)

    root = HELP_ID.findall(call("--help"))
    assert len(root) == len(set(root)) == 181
    assert all(line.startswith(b"noko.connector.google-service.") for line in root[159:])
    extension = set()
    for family, cases in expected.items():
        ids = [f"noko.connector.{family}.{operation}".encode() for operation, _ in cases]
        listing = call("connector", family, "--help", "--operations")
        assert HELP_ID.findall(listing) == ids
        assert not extension.intersection(ids) and not set(root).intersection(ids)
        extension.update(ids)

        legacy = call("connector", family, "--help")
        assert not HELP_ID.findall(legacy)
        rendered = []
        for (operation, _), qualified in zip(cases, ids):
            block = call("connector", family, operation, "--help", "--operation")
            assert HELP_ID.findall(block) == [qualified]
            assert block.count(b"    syntax:  ") == block.count(b"    example: ") == 1
            for label in ("syntax", "example"):
                line, = [row for row in block.decode().splitlines() if row.startswith(f"    {label}: ")]
                # A synopsis may include shell metacharacters for choices. Only
                # the example is tokenized as shell argv.
                tail = line.split(": ", 1)[1].strip()
                argv = shlex.split(tail) if label == "example" else tail.split()
                assert argv[:4] == ["noko", "connector", family, operation], (operation, line)
                assert argv[argv.index("--grant") + 1] == operation
            assert b"    effect:  " in block and b"    auth:    " in block
            rendered.append(block)
        assert listing == b"".join(rendered)
        operation = cases[0][0]
        legacy_op = call("connector", family, operation, "--help")
        assert not HELP_ID.findall(legacy_op)
        aliases = [operation.upper(), f"{family}.{operation}", "auth", "discovery", "not-a-row"]
        aliases.extend({"wrike": ["query", "operation"], "resend": ["domains list"],
                        OCR: [f"documentai.{operation}", "objects.get"]}[family])
        for alias in aliases:
            call("connector", family, alias, "--help", "--operation", exit_status=2)
        call("connector", family, "--help", "--operations", "--operations", exit_status=2)
        call("connector", family, operation, "--help", "--operation", "--account", "reader", exit_status=2)
    assert len(extension) == 36
    assert not (home / ".noko").exists()


def definition(name, native):
    return {
        "format": "noko-plan-2", "id": name, "entryStepId": "start",
        "nodes": [{"id": "literal", "kind": "literal", "text": "ready"},
                  {"id": "native", "kind": "native", "native": native}],
        "steps": [{"id": "start", "nodeId": "literal"}, {"id": "effect", "nodeId": "native"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }


def second_native(plan, operands, used):
    plan["nodes"].append({"id": "extra-native", "kind": "native", "native": operands})
    if used:
        plan["steps"].append({"id": "extra", "nodeId": "extra-native"})
        plan["transitions"].append({"fromStepId": "effect", "target": {"kind": "local", "toStepId": "extra"}})


def check_registration(binary, home, expected):
    for name in ("config", "store", "project"):
        (home / name).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        env = {}
        fd_env(env, fds)

        def call(*args, **kwargs):
            return command(binary, home, args, env=env, fds=fds, **kwargs)

        def register(plan, status=0, *, overwrite=False, encode=json_bytes):
            data = encode(plan)
            name = f"{plan['id']}{'-overwrite' if overwrite else ''}.json"
            private_file(home / "project" / name, data)
            flags = ["--overwrite"] if overwrite else []
            response = call("workflow", "register", name, "--output", "json", *flags, exit_status=status)
            return (json.loads(response), data) if status == 0 else (None, data)

        def refuse(plan, **kwargs):
            register(plan, 1, **kwargs)
            if not kwargs.get("overwrite", False):
                call("workflow", "catalog", "show", plan["id"], exit_status=1)

        call("workflow", "catalog", "init")
        for family, entries in expected.items():
            for i, (operation, native) in enumerate(entries):
                name = f"{family}-{i}"
                plan = definition(name, native)
                result, source = register(plan)
                assert result["id"] == result["workflow_id"] == name
                assert isinstance(result["revision"], int) and result["revision"] > 0
                show = json.loads(call("workflow", "catalog", "show", name))
                snapshot = show["snapshot"]
                authority, selected, revision = snapshot.split("/")
                assert re.fullmatch(r"[0-9a-f]{32}", authority) and int(authority, 16)
                assert show["id"] == selected == name and int(revision) == result["revision"]
                assert show["revision"] == result["digest"] and re.fullmatch(r"[0-9a-f]{64}", show["revision"])
                assert show["graph"]["node_steps"] == [1, 1] and show["graph"]["step_node"] == [0, 1]
                assert show["graph"]["entry"] == 0 and show["graph"]["edges"] == [[0, 1]]
                assert call("workflow", "catalog", "export", name, snapshot) == source

                # Smuggle a real operand from a different row in the same family.
                bad = deepcopy(plan)
                wrong = bad["nodes"][1]["native"]
                if family == "wrike":
                    wrong["operands"].update({"destination": str(home / "other")} if operation == "groups.delete"
                                             else {"confirmGroupId": "G"})
                elif family == "resend":
                    wrong.update({"attachmentId": "A"} if operation == "webhooks.verify"
                                 else {"headers": str(home / "headers.txt")})
                else:
                    wrong.update({"operationId": "foreign"} if operation != OCR_OPERATION
                                 else {"file": str(home / "input.pdf")})
                refuse(bad, overwrite=True)
                assert json.loads(call("workflow", "catalog", "show", name))["snapshot"] == snapshot
                assert call("workflow", "catalog", "export", name, snapshot) == source

        wrike = expected["wrike"][1][1]
        resend = expected["resend"][1][1]
        ocr = expected[OCR][0][1]
        foreign = [
            ("wrike-again", wrike), ("resend", resend), ("ocr", ocr),
            ("public", {"op": "public.page", "url": "https://example.invalid/"}),
            ("home", {"op": "homeassistant.state", "entityId": "light.desk"}),
            ("gmail", {"op": "gmail.collect", "account": "reader", "q": "in:inbox"}),
            ("google-service", {"op": "google-service.projects.list", "account": "reader"}),
        ]
        for label, other in foreign:
            plan = definition(f"mixed-{label}", wrike)
            second_native(plan, other, used=True)
            refuse(plan)
        # The extra native is declared but unreachable, so counting uses alone
        # would miss it. Reusing the same native in a third step also refuses.
        unused = definition("unused-native", wrike)
        second_native(unused, resend, used=False)
        refuse(unused)
        reused = definition("reused-native", wrike)
        reused["steps"].append({"id": "extra", "nodeId": "native"})
        reused["transitions"].append({"fromStepId": "effect", "target": {"kind": "local", "toStepId": "extra"}})
        refuse(reused)
        beta = expected[OCR][1][1]
        refuse(definition("wrong-api-version", {**beta, "version": "v1"}))
        refuse(definition("wrong-wrike-version", {**wrike, "version": 2}))
        refuse(definition("wrong-resend-version", {**resend, "version": 2}))
        refuse(definition("duplicate-operand", wrike),
               encode=lambda plan: json_bytes(plan).replace(b'"id":"T"', b'"id":"T","id":"OTHER"'))
    for file in ("wrike.bin", "sent.bin", "received.bin"):
        assert not (home / file).exists()
    assert not (home / ".noko").exists()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=lambda name: Path(name).resolve(strict=True))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="service-discovery-") as scratch:
        home = Path(scratch).resolve()
        cases = native_cases(home)
        check_help(args.cli, home, cases)
        check_registration(args.cli, home, cases)
    print("Service discovery and catalog registration covered all 36 operations.")


if __name__ == "__main__":
    main()
