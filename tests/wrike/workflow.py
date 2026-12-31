"""Exercise saved Wrike operations through the public CLI and private run journal."""

from concurrent.futures import ThreadPoolExecutor
import base64
import contextlib
import json
import os
import signal
import subprocess
import sys
import threading

from peer import DROP, HOST, TOKEN, entry, fixture, private, row

CREATE = {"folderId": "F", "title": "reviewed workflow task"}
DONE = {"state": "completed", "id": "NEW"}
NOW = 1_820_000_000
TICK = {"NOKO_WRIKE_TEST_NOW": str(NOW)}


@contextlib.contextmanager
def catalog(cli):
    descriptors = []
    env = {}
    try:
        for name in ("config", "store", "project"):
            directory = cli.home / name
            directory.mkdir(mode=0o700)
            fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            descriptors.append(fd)
            env[f"NOKO_CATALOG_{name.upper()}_FD"] = str(fd)
        yield env, tuple(descriptors)
    finally:
        for fd in descriptors:
            os.close(fd)


class Journey:
    def __init__(self, cli, env, fds):
        self.cli = cli
        self.env = env | TICK
        self.fds = fds
        self.runs = cli.home / "runs"
        self.runs.mkdir(mode=0o700)
        cli.call("workflow", "catalog", "init", env=self.env, pass_fds=fds, result=False)

    def register(self, name, operation, account, operands, *, replace=False, expected=0, raw=None, version=1):
        plan = {"format": "noko-plan-2", "id": name, "entryStepId": "start",
                "nodes": [{"id": "literal", "kind": "literal", "text": "ready"},
                          {"id": "native-node", "kind": "native",
                           "native": {"op": "wrike." + operation, "version": version,
                                      "account": account, "operands": operands}}],
                "steps": [{"id": "start", "nodeId": "literal"}, {"id": "invoke", "nodeId": "native-node"}],
                "transitions": [{"fromStepId": "start",
                                 "target": {"kind": "local", "toStepId": "invoke"}}]}
        data = raw(plan) if raw else (json.dumps(plan, separators=(",", ":")) + "\n").encode()
        source = private(self.cli.home / "project" / (name + ".json"), data)
        args = ["--overwrite"] if replace else []
        registered = self.cli.call("workflow", "register", source.name, "--output", "json", *args,
                                   expected=expected, result=expected == 0, env=self.env, pass_fds=self.fds)
        if expected:
            return None
        assert registered["id"] == name and registered["revision"] >= 1
        detail = self.cli.call("workflow", "catalog", "show", name, env=self.env, pass_fds=self.fds)
        exported = self.cli.call("workflow", "catalog", "export", name,
                                 result=False, env=self.env, pass_fds=self.fds)
        assert exported == data
        return detail["snapshot"]

    def preview(self, operation, account, snapshot, *rights, step="invoke", expected=0, env=None):
        return self.cli.op(operation, account, "--snapshot", snapshot, "--step", step, "--plan", *rights,
                           expected=expected, result=expected == 0,
                           env=self.env | (env or {}), pass_fds=self.fds)

    def status(self, operation, account, approval, *rights, expected=0):
        return self.cli.op(operation, account, "--status", approval["id"], *rights, expected=expected, env=TICK)

    def workflow(self, verb, rid, *rights, snapshot=None, expected=0, env=None, result=False):
        select = ["--catalog-snapshot", snapshot] if snapshot is not None else []
        return self.cli.call("workflow", verb, "--store", self.runs, "--run-id", rid, *select, *rights,
                             expected=expected, result=result, env=self.env | (env or {}),
                             pass_fds=self.fds if snapshot is not None else ())

    def results(self, rid):
        return [json.loads(data) for item in (self.runs / f"h-{rid:016x}").glob("r-*")
                if (data := item.read_bytes()).startswith(b"{")]

    def used(self, approval, suffix=".used"):
        return self.cli.root / "wrike-intents-v1" / (approval["id"] + suffix)

    def assert_private_evidence(self):
        token = TOKEN.encode()
        canaries = [token, token.hex().encode(), base64.b64encode(token)]
        for root in (self.runs, self.cli.root / "wrike-intents-v1"):
            for path in root.rglob("*"):
                if path.is_file():
                    content = path.read_bytes()
                    assert all(secret not in content for secret in canaries), path


def grant(operation, account, approval=None):
    base = ["--authorize-launch", "--connector-grant", f"wrike.{operation}@{account}"]
    if approval is not None:
        base += ["--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
    return base


def authorize_wire(call):
    verb, path, query, form, bearer, host = call
    assert bearer == "Bearer " + TOKEN and host == HOST
    return verb, path, query, form


def saved_reads_and_writes(binary):
    data = b"\x00private-attachment\xff"
    replies = {
        "/api/v4/tasks/T": {"data": [row("T", title="stored read", description="protected detail")]},
        "/api/v4/folders/F/tasks": {"data": [row("T", title="stored read", parentIds=["F"])]},
        "/api/v4/folders/F": {"data": [row("F", title="folder")]},
        "/api/v4/folders/F/folders": {"data": [row("CHILD", title="child", parentIds=["F"])]},
        "/api/v4/tasks/T/attachments": {"data": [row("A", name="asset", taskId="T")]},
        "/api/v4/attachments/A": {"data": [row("A", name="asset", size=len(data))]},
    }

    def response(call):
        verb, path, query, form = authorize_wire(call)
        if verb == "GET":
            if path == "/api/v4/attachments/A/download":
                assert not query and not form
                return 200, ("application/octet-stream", data)
            assert path in replies and not form
            assert query == ({"pageSize": ["2"], "nextPageToken": ["page"]} if path.endswith("/tasks") else {})
            return 200, replies[path]
        assert not query
        if (verb, path) == ("DELETE", "/api/v4/groups/G"):
            assert not form
            return 200, {"data": [row("G")]}
        if (verb, path) == ("POST", "/api/v4/folders/F/tasks"):
            assert form == {"title": [CREATE["title"]]}
            return 200, {"data": [row("NEW", parentIds=["F"])]}
        changes = {
            ("PUT", "/api/v4/tasks/T"): ("T", {"status": ["Completed"]}, {}),
            ("POST", "/api/v4/folders/F/folders"): ("NF", {"title": ["New folder"]}, {"parentIds": ["F"]}),
            ("PUT", "/api/v4/folders/F"): ("F", {"title": ["Renamed"]}, {}),
        }
        identifier, exact, parents = changes[verb, path]
        assert form == exact
        return 200, {"data": [row(identifier, **parents)]}

    with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
        index = cli.wrike("--help", "--operations", result=False)
        assert index.count(b"noko.connector.wrike.") == 12
        detail = cli.wrike("tasks.get", "--help", "--operation", result=False)
        assert b"noko.connector.wrike.tasks.get" in detail and b"--grant tasks.get" in detail
        cli.wrike("TASKS.GET", "--help", "--operation", expected=2, result=False)
        assert not (cli.root / "credentials").exists()
        destination = cli.root / "download.dat"
        cli.login("read", "reader", [
            entry("tasks.get", "task", "T"), entry("tasks.list", "folder", "F"),
            entry("folders.get", "folder", "F"), entry("folders.list", "folder", "F"),
            entry("attachments.list", "task", "T"), entry("attachments.get", "attachment", "A"),
            entry("attachments.download", "attachment", "A", sink=destination),
        ])
        cli.login("edit", "writer", [
            entry("tasks.create", "folder", "F"), entry("tasks.update", "task", "T"),
            entry("folders.create", "folder", "F"), entry("folders.update", "folder", "F"),
        ])
        cli.login("admin", "admin", [entry("groups.delete", "group", "G")])
        j = Journey(cli, env, fds)

        read = j.register("wrike-read", "tasks.get", "read", {"id": "T", "select": "id title"})
        write = j.register("wrike-write", "tasks.create", "edit", CREATE)
        foreign = j.register("wrike-foreign", "tasks.create", "edit", {"folderId": "OTHER", "title": "foreign"})
        j.preview("tasks.create", "edit", write, step="native-node", expected=(1, 3))
        j.preview("tasks.create", "edit", write, step="start", expected=(1, 3))
        j.preview("tasks.create", "admin", write, expected=3)
        j.preview("tasks.create", "edit", write, "--folder-id", "F", expected=2)
        j.preview("tasks.create", "edit", foreign, expected=3)
        approval = j.preview("tasks.create", "edit", write)
        assert approval["target"] == "F" and approval["title"] == CREATE["title"]
        assert approval["role"] == "writer" and approval["expires"] == NOW + 300
        assert peer.count() == 0

        read_right = grant("tasks.get", "read")
        write_right = grant("tasks.create", "edit", approval)
        j.workflow("run", 3, *write_right, snapshot=foreign, expected=1)
        j.workflow("run", 4, *grant("folders.get", "read"), snapshot=read, expected=1)
        j.workflow("run", 5, *write_right[:-1], "0" * 64, snapshot=write, expected=1)
        j.workflow("run", 6, *write_right, "--connector-create-grant", destination, snapshot=write, expected=(1, 2))
        j.workflow("run", 7, *read_right, "--connector-version", "v1beta3", snapshot=read, expected=(1, 2))
        old = cli.op("tasks.create", "edit", "--folder-id", "F", "--title", CREATE["title"], "--plan", env=TICK)
        j.workflow("run", 8, *grant("tasks.create", "edit", old), snapshot=write, expected=1)
        direct = cli.op("tasks.create", "edit", "--folder-id", "F", "--title", CREATE["title"],
                        "--apply", approval["id"], "--confirm", approval["confirmation"], env=TICK, expected=3)
        assert direct == {"state": "refused"} and peer.count() == 0

        j.workflow("run", 1, *read_right, snapshot=read)
        j.workflow("resume", 1, expected=1)
        j.workflow("resume", 1, *read_right)
        assert peer.count() == 1
        assert j.results(1) == [{"data": {"task": {"id": "T", "title": "stored read"}}}]
        j.workflow("run", 2, *write_right, snapshot=write)
        j.workflow("resume", 2, expected=1)
        j.workflow("resume", 2, *write_right)
        assert peer.count() == 2 and j.results(2) == [DONE]
        assert j.status("tasks.create", "edit", approval) == DONE

        reads = [
            ("tasks.list", {"folderId": "F", "pageSize": "2", "cursor": "page"}, "tasks", "T"),
            ("folders.get", {"id": "F"}, "folder", "F"),
            ("folders.list", {"folderId": "F"}, "folders", "CHILD"),
            ("attachments.list", {"taskId": "T"}, "attachments", "A"),
            ("attachments.get", {"id": "A"}, "attachment", "A"),
        ]
        for rid, (operation, operands, field, identifier) in enumerate(reads, 10):
            selected = j.register(f"read-{rid}", operation, "read", operands)
            before = peer.count()
            right = grant(operation, "read")
            j.workflow("run", rid, *right, snapshot=selected)
            j.workflow("resume", rid, *right)
            actual = j.results(rid)[0]["data"][field]
            if operation == "tasks.list":
                actual = actual["nodes"]
            assert (actual[0] if isinstance(actual, list) else actual)["id"] == identifier
            assert peer.count() == before + 1

        selected = j.register("download", "attachments.download", "read",
                              {"id": "A", "destination": str(destination), "sinkGrant": str(destination)})
        before = peer.count()
        right = grant("attachments.download", "read")
        j.workflow("run", 20, *right, snapshot=selected, expected=(1, 2))
        j.workflow("run", 21, *right, "--connector-create-grant", destination.with_name("other"),
                   snapshot=selected, expected=1)
        assert not destination.exists() and peer.count() == before
        right += ["--connector-create-grant", destination]
        j.workflow("run", 22, *right, snapshot=selected)
        j.workflow("resume", 22, *right)
        assert destination.read_bytes() == data and peer.count() == before + 1
        assert list(j.results(22)[0]["data"].values()) == [
            {"path": str(destination), "byteCount": len(data), "contentType": "application/octet-stream"}]

        mutations = [
            ("tasks.update", "edit", {"taskId": "T", "status": "Completed"}, "T"),
            ("folders.create", "edit", {"parentFolderId": "F", "title": "New folder"}, "NF"),
            ("folders.update", "edit", {"folderId": "F", "title": "Renamed"}, "F"),
            ("groups.delete", "admin", {"groupId": "G", "confirmGroupId": "G"}, "G"),
        ]
        for rid, (operation, account, operands, identifier) in enumerate(mutations, 30):
            selected = j.register(f"write-{rid}", operation, account, operands)
            before = peer.count()
            approved = j.preview(operation, account, selected)
            assert peer.count() == before
            right = grant(operation, account, approved)
            j.workflow("run", rid, *right, snapshot=selected)
            j.workflow("resume", rid, *right)
            expected = {"state": "completed", "id": identifier}
            assert j.status(operation, account, approved) == expected
            assert j.results(rid) == [expected] and peer.count() == before + 1
        j.assert_private_evidence()


def malformed_source(binary):
    with fixture(binary, lambda call: (_ for _ in ()).throw(AssertionError(call))) as (cli, peer), catalog(cli) as (env, fds):
        j = Journey(cli, env, fds)
        invalid = [
            ("tasks.get", "Upper", {"id": "T"}),
            ("tasks.get", "read", {"id": "../T"}),
            ("tasks.get", "read", {"id": "T", "select": "id } other: task(id: \"X\") { id"}),
            ("tasks.list", "read", {"folderId": "F", "spaceId": "S"}),
            ("tasks.list", "read", {"folderId": "F", "pageSize": "1001"}),
            ("folders.list", "read", {"folderId": "F", "pageSize": "1"}),
            ("attachments.download", "read", {"id": "A", "destination": "/one/a", "sinkGrant": "/two/a"}),
            ("tasks.create", "edit", {"folderId": "F", "title": " "}),
            ("tasks.update", "edit", {"taskId": "T", "title": "same", "status": "Unsupported"}),
            ("tasks.update", "edit", {"taskId": "T", "status": "Active", "customStatusId": "C"}),
            ("tasks.update", "edit", {"taskId": "T", "addResponsibleIds": "A,B", "removeResponsibleIds": "B"}),
            ("tasks.create", "edit", CREATE | {"responsibleIds": "A,A"}),
            ("tasks.create", "edit", CREATE | {"description": "[noko-correlation:injected]"}),
            ("tasks.create", "edit", CREATE | {"correlation": "x" * 65}),
            ("tasks.create", "edit", CREATE | {"correlation": "x", "readerAccount": "read", "readerGrant": "tasks.get"}),
            ("groups.delete", "admin", {"groupId": "G", "confirmGroupId": "OTHER"}),
        ]
        for i, (op, account, operands) in enumerate(invalid):
            j.register(f"bad-{i}", op, account, operands, expected=(1, 2, 3))
        j.register("wrong-version", "tasks.get", "read", {"id": "T"}, version=2, expected=(1, 2, 3))
        j.register("operand-cap", "tasks.create", "edit", CREATE | {"description": "x" * 4096})
        j.register("operand-over", "tasks.create", "edit", CREATE | {"description": "x" * 4097}, expected=(1, 2, 3))
        j.register("duplicate", "tasks.get", "read", {"id": "T"}, expected=(1, 2, 3),
                   raw=lambda plan: json.dumps(plan).replace('"id": "T"', '"id": "T", "\\u0069d": "T"').encode())
        assert not (cli.root / "credentials").exists() and peer.count() == 0


def correlated_loss(binary):
    stored = []

    def response(call):
        verb, path, query, form = authorize_wire(call)
        assert path == "/api/v4/folders/F/tasks"
        if verb == "POST":
            assert not query and form == {"title": [CREATE["title"]],
                                          "description": ["reviewed body\n[noko-correlation:unique]"]}
            stored.append(row("NEW", parentIds=["F"], title=CREATE["title"], description=form["description"][0]))
            return DROP
        assert verb == "GET" and not form and query["pageSize"] == ["100"]
        if not stored:
            return 200, {"data": []}
        if query.get("nextPageToken") == ["last"]:
            return 200, {"data": stored}
        return 200, {"data": [row("OTHER", parentIds=["F"])], "nextPageToken": "last"}

    with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
        cli.login("edit", "writer", [entry("tasks.create", "folder", "F")])
        for name in ("read", "replacement"):
            cli.login(name, "reader", [entry("tasks.list", "folder", "F")])
        j = Journey(cli, env, fds)
        operands = CREATE | {"description": "reviewed body", "correlation": "unique",
                             "readerAccount": "read", "readerGrant": "tasks.list"}
        selected = j.register("correlate", "tasks.create", "edit", operands)
        reader = ["--reader-account", "read", "--reader-grant", "tasks.list"]
        run_reader = ["--connector-reader-account", "read", "--connector-reader-grant", "tasks.list"]
        j.preview("tasks.create", "edit", selected, expected=3)
        j.preview("tasks.create", "edit", selected, "--reader-account", "replacement",
                  "--reader-grant", "tasks.list", expected=3)
        j.preview("tasks.create", "edit", selected, *reader, expected=(1, 3),
                  env={"RH_FAIL_PROBE": "release_fail"})
        assert peer.count() == 0
        revoked = j.preview("tasks.create", "edit", selected, *reader)
        cli.wrike("auth", "logout", "--account", "read")
        j.workflow("run", 1, *grant("tasks.create", "edit", revoked), *run_reader, snapshot=selected, expected=1)
        assert peer.count() == 1
        cli.login("read", "reader", [entry("tasks.list", "folder", "F")])
        j.workflow("run", 2, *grant("tasks.create", "edit", revoked), *run_reader, snapshot=selected, expected=1)
        assert peer.count() == 1
        approval = j.preview("tasks.create", "edit", selected, *reader)
        right = grant("tasks.create", "edit", approval)
        j.workflow("run", 3, *right, snapshot=selected, expected=(1, 2))
        j.workflow("run", 4, *right, *run_reader[:-1], "tasks.get", snapshot=selected, expected=(1, 2))
        assert peer.count() == 2 and not j.used(approval).exists()
        j.workflow("run", 5, *right, *run_reader, snapshot=selected, expected=1)
        j.workflow("resume", 5, *right, *run_reader, expected=1)
        assert j.results(5) == [] and len(stored) == 1
        assert j.status("tasks.create", "edit", approval, expected=4) == {"state": "outcome_unknown"}
        assert j.status("tasks.create", "edit", approval, *reader) == DONE
        j.workflow("resume", 5, *right, *run_reader, expected=1)
        assert j.results(5) == [] and len(stored) == 1
        assert [call[0] for call in peer.calls] == ["GET", "GET", "GET", "POST", "GET", "GET"]
        j.assert_private_evidence()


def interruptions(binary):
    # The literal commits a receipt but stages no blob. The native result
    # reaches the first result sync and the second receipt commit.
    cases = (
        ("before-launch", {"RH_CRASH_POINT": "after_receipt_commit:1"}, "planned", 0),
        ("after-claim", {"NOKO_WRIKE_TEST_CUT": "after_claim"}, "outcome_unknown", 0),
        ("after-receipt", {"NOKO_WRIKE_TEST_CUT": "after_receipt"}, "completed", 1),
        ("before-host-commit", {"RH_CRASH_POINT": "after_result_sync"}, "completed", 1),
        ("after-host-commit", {"RH_CRASH_POINT": "after_receipt_commit:2"}, "completed", 1),
    )

    def response(call):
        assert authorize_wire(call) == ("POST", "/api/v4/folders/F/tasks", {}, {"title": [CREATE["title"]]})
        return 200, {"data": [row("NEW", parentIds=["F"])]}

    for name, cut, state, sends in cases:
        with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
            cli.login("edit", "writer", [entry("tasks.create", "folder", "F")])
            j = Journey(cli, env, fds)
            snapshot = j.register("interrupt", "tasks.create", "edit", CREATE)
            approval = j.preview("tasks.create", "edit", snapshot)
            right = grant("tasks.create", "edit", approval)
            j.workflow("run", 1, *right, snapshot=snapshot, expected=42, env=cut)
            assert peer.count() == sends
            assert j.used(approval).exists() == (name != "before-launch")
            saved = j.status("tasks.create", "edit", approval, expected=4 if state == "outcome_unknown" else 0)
            assert saved["state"] == state
            if name in ("before-host-commit", "after-host-commit"):
                at_cut = j.workflow("status", 1, result=True)
                assert j.results(1) == [DONE]
                if name == "before-host-commit":
                    assert at_cut["terminal"] is None
                    active, = at_cut["active"]
                    assert active["phase"] == "dispatched" and active["key"][1] == "1"
                    assert [(r["key"][1], r["disposition"]) for r in at_cut["receipts"]] == [("0", "success")]
                else:
                    assert at_cut["active"] == [] and at_cut["terminal"]["cause"] == "succeeded"
                    literal, native = at_cut["receipts"]
                    assert literal["key"][1] == "0" and native["key"][1] == "1"
                    assert native["disposition"] == "success" and native["output"] is not None
                    assert at_cut["terminal"]["decisive"] == native["key"]
            j.workflow("resume", 1, expected=1)
            if name == "before-launch":
                replacement = j.register("interrupt", "tasks.create", "edit", CREATE | {"title": "replacement"},
                                         replace=True)
                assert replacement != snapshot
                j.workflow("run", 2, *right, snapshot=replacement, expected=1)
                resumed = j.workflow("resume", 1, *right, result=True)
                assert resumed["snapshot"] == snapshot and resumed["terminal"]["cause"] == "succeeded"
                assert peer.count() == 1 and j.results(1) == [DONE]
            elif name == "after-host-commit":
                resumed = j.workflow("resume", 1, *right, result=True)
                assert resumed["terminal"]["cause"] == "succeeded" and j.results(1) == [DONE]
                assert resumed["terminal"] == at_cut["terminal"] and resumed["receipts"] == at_cut["receipts"]
                assert peer.count() == sends
            else:
                j.workflow("resume", 1, *right, expected=1)
                outcome = j.workflow("status", 1, result=True)
                assert outcome["terminal"]["cause"] == "ambiguous" and len(outcome["terminal"]["uncertain"]) == 1
                if name == "before-host-commit":
                    assert outcome["terminal"]["uncertain"] == [active["key"]]
                    assert outcome["terminal"]["sink"] is None
                    uncertain, = (r for r in outcome["receipts"] if r["key"] == active["key"])
                    assert uncertain["disposition"] == "uncertain" and uncertain["output"] is None
                else:
                    assert j.results(1) == []
                assert peer.count() == sends
            j.workflow("run", 3, *right, snapshot=snapshot, expected=1)
            assert peer.count() == max(sends, int(name == "before-launch"))
            j.assert_private_evidence()


def race_expiry_and_corruption(binary):
    scenario = {"pending": False}

    def response(call):
        assert authorize_wire(call) == ("POST", "/api/v4/folders/F/tasks", {}, {"title": [CREATE["title"]]})
        if scenario["pending"]:
            return 202, {}
        return 200, {"data": [row("NEW", parentIds=["F"])]}

    with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
        cli.login("edit", "writer", [entry("tasks.create", "folder", "F")])
        j = Journey(cli, env, fds)
        snapshot = j.register("race", "tasks.create", "edit", CREATE)
        approval = j.preview("tasks.create", "edit", snapshot)
        right = grant("tasks.create", "edit", approval)
        for rid, now in [(1, NOW - 1), (2, NOW + 300)]:
            j.workflow("run", rid, *right, snapshot=snapshot, expected=1, env={"NOKO_WRIKE_TEST_NOW": str(now)})
        assert peer.count() == 0 and not j.used(approval).exists()

        def compete(rid):
            j.workflow("run", rid, *right, snapshot=snapshot, expected=(0, 1),
                       env={"NOKO_WRIKE_TEST_NOW": str(NOW + 299)})

        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(compete, (3, 4)))
        assert peer.count() == 1 and j.results(3) + j.results(4) == [DONE]
        assert j.status("tasks.create", "edit", approval) == DONE
        used = j.used(approval)
        data = used.read_bytes()
        private(used, data[:-1] + bytes([data[-1] ^ 1]))
        assert j.status("tasks.create", "edit", approval, expected=4) == {"state": "outcome_unknown"}
        j.workflow("resume", 3 if j.results(3) else 4, *right, expected=1)
        assert peer.count() == 1

        unverifiable = j.preview("tasks.create", "edit", snapshot)
        # Force the synced receipt's exclusive create to fail after one submission.
        private(j.used(unverifiable, ".receipt"), b"incomplete fixture receipt")
        missing = grant("tasks.create", "edit", unverifiable)
        j.workflow("run", 5, *missing, snapshot=snapshot, expected=1)
        j.workflow("resume", 5, *missing, expected=1)
        assert j.status("tasks.create", "edit", unverifiable, expected=4) == {"state": "outcome_unknown"}
        assert not j.results(5) and peer.count() == 2

        scenario["pending"] = True
        pending = j.preview("tasks.create", "edit", snapshot)
        pending_right = grant("tasks.create", "edit", pending)
        j.workflow("run", 6, *pending_right, snapshot=snapshot)
        j.workflow("resume", 6, *pending_right)
        accept = {"state": "accepted_pending"}
        assert j.status("tasks.create", "edit", pending) == accept
        assert j.results(6) == [accept] and peer.count() == 3
        j.assert_private_evidence()


def cancel_after_submission(binary):
    arrived = threading.Event()
    release = threading.Event()

    def response(call):
        assert authorize_wire(call) == ("POST", "/api/v4/folders/F/tasks", {}, {"title": [CREATE["title"]]})
        arrived.set()
        assert release.wait(25), "run failed to stop while the peer held its reply"
        return DROP

    with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
        cli.login("edit", "writer", [entry("tasks.create", "folder", "F")])
        j = Journey(cli, env, fds)
        snapshot = j.register("cancel", "tasks.create", "edit", CREATE)
        approval = j.preview("tasks.create", "edit", snapshot)
        right = grant("tasks.create", "edit", approval)
        args = [cli.binary, "workflow", "run", "--store", str(j.runs), "--run-id", "1",
                "--catalog-snapshot", snapshot, *right]
        with subprocess.Popen(args, cwd=cli.work, env=cli.env | j.env, pass_fds=fds,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                assert arrived.wait(15), "the reviewed submission never reached the local peer"
                child.send_signal(signal.SIGINT)
                stdout, stderr = child.communicate(timeout=15)
                assert child.returncode in (1, 130), (child.returncode, stdout, stderr)
                assert TOKEN.encode() not in stdout + stderr
            finally:
                release.set()
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=10)
        assert j.used(approval).exists() and peer.count() == 1
        assert j.status("tasks.create", "edit", approval, expected=4) == {"state": "outcome_unknown"}
        j.workflow("resume", 1, *right, expected=(1, 130))
        assert not j.results(1) and peer.count() == 1


def result_bounds(binary):
    empty = b'{"data":{"task":{"description":""}}}'
    text = "x" * (65536 - len(empty))
    replies = {"T": text, "TOO_BIG": text + "x"}

    def response(call):
        verb, path, query, form = authorize_wire(call)
        name = path.rsplit("/", 1)[1]
        assert verb == "GET" and path == f"/api/v4/tasks/{name}" and not query and not form
        return 200, {"data": [row(name, description=replies[name])]}

    with fixture(binary, response) as (cli, peer), catalog(cli) as (env, fds):
        cli.login("read", "reader", [entry("tasks.get", "task", name) for name in replies])
        j = Journey(cli, env, fds)
        right = grant("tasks.get", "read")
        exact = j.register("cap", "tasks.get", "read", {"id": "T", "select": "description"})
        over = j.register("cap-plus-one", "tasks.get", "read", {"id": "TOO_BIG", "select": "description"})
        j.workflow("run", 1, *right, snapshot=exact)
        j.workflow("run", 2, *right, snapshot=over, expected=1)
        assert j.results(1) == [{"data": {"task": {"description": text}}}]
        # A failed step stores the shared failure marker, never a prefix of
        # the oversized body or a receipt pointing at a successful payload.
        assert j.results(2) == [{"reason": "service_workflow_failed"}] and peer.count() == 2
        status = j.workflow("status", 2, result=True)
        literal, failed = status["receipts"]
        assert literal["disposition"] == "success" and failed["disposition"] == "failure"
        assert failed["failure"] == "failed" and failed["output"] is None
        assert status["terminal"]["cause"] == "failed"


def main(binary):
    malformed_source(binary)
    saved_reads_and_writes(binary)
    correlated_loss(binary)
    interruptions(binary)
    race_expiry_and_corruption(binary)
    result_bounds(binary)
    cancel_after_submission(binary)


if __name__ == "__main__":
    main(sys.argv[1])
