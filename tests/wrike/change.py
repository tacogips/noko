"""W2 intent preview, confirmed effects and complete bounded reconciliation."""

from concurrent.futures import ThreadPoolExecutor
import json
import sys

from peer import DROP, HOST, TOKEN, entry, fixture, row


CASES = [
    ("tasks.create", "TasksFolder", "TaskNew", "folder", "--folder-id", "tasks.list", "POST",
     "/api/v4/folders/TasksFolder/tasks"),
    ("tasks.update", "TaskExisting", "TaskExisting", "task", "--task-id", "tasks.get", "PUT",
     "/api/v4/tasks/TaskExisting"),
    ("folders.create", "FoldersFolder", "FolderNew", "folder", "--parent-folder-id", "folders.list", "POST",
     "/api/v4/folders/FoldersFolder/folders"),
    ("folders.update", "FolderExisting", "FolderExisting", "folder", "--folder-id", "folders.get", "PUT",
     "/api/v4/folders/FolderExisting"),
]


def exercise(binary, case):
    op, target, effect_id, kind, flag, read, verb, route = case
    state = {"scenario": "clean", "row": None}
    rename_path = route if verb == "PUT" else None

    def response(call):
        method, path, query, body, auth, host = call
        assert host == HOST and auth == "Bearer " + TOKEN
        if method == "GET":
            assert path == route
            if rename_path:
                data = [state["row"] or row(target, title="old", description="original")]
                return 200, {"data": data}
            if state["row"] is None:
                return 200, {"data": []}
            root = {"parentIds": [target]}
            if query.get("nextPageToken") == ["scan-last"]:
                variant = state["scenario"]
                if variant == "conflict":
                    other = dict(state["row"], id="competing-id", title="different")
                    return 200, {"data": [state["row"], other]}
                if variant == "cycle":
                    return 200, {"data": [state["row"]], "nextPageToken": "scan-last"}
                return 200, {"data": [state["row"]]}
            return 200, {"data": [row("unrelated", title="different", **root)], "nextPageToken": "scan-last"}
        assert method == verb and path == route and query == {}
        assert body["title"] == ["changed & reviewed"]
        description = body["description"][0]
        assert description.startswith("reviewed body\n[noko-correlation:") and description.endswith("]")
        parent = {"parentIds": [target]} if method == "POST" else {}
        expected = row(effect_id, title=body["title"][0], description=description, **parent)
        if op.startswith("tasks."):
            assert body["status"] == ["Completed"]
            expected["status"] = "Completed"
            if verb == "POST":
                assert json.loads(body["responsibles"][0]) == ["person-one"]
                expected["responsibleIds"] = ["person-one"]
            else:
                assert json.loads(body["addResponsibles"][0]) == ["person-two"]
                assert json.loads(body["removeResponsibles"][0]) == ["person-one"]
                expected["responsibleIds"] = ["unrelated-person", "person-two"]
        else:
            name = "shareds" if verb == "POST" else "addShareds"
            assert json.loads(body[name][0]) == ["team-one"]
            expected["sharedIds"] = ["team-one"]
        state["row"] = expected
        variant = state["scenario"]
        if variant == "clean":
            return 200, {"data": [expected]}
        if variant == "wrong-receipt":
            return 200, {"data": [row("wrong-id", parentIds=["elsewhere"])]}
        if variant == "absent":
            state["row"] = dict(expected, description="missing marker")
        if variant == "conflict" and verb == "PUT":
            state["row"] = dict(expected, title="unexpected")
        if variant == "pending":
            return 202, {}
        return DROP

    with fixture(binary, response) as (cli, peer):
        cli.login("edit", "writer", [entry(op, kind, target)])
        cli.login("read", "reader", [entry(read, kind, target)])

        def write_count():
            return sum(call[0] == verb for call in peer.calls)

        common = [flag, target, "--title", "changed & reviewed", "--description", "reviewed body"]
        if op.startswith("tasks"):
            common += ["--task-status", "Completed"]
            common += ["--responsible-ids", "person-one"] if verb == "POST" else [
                "--add-responsible-ids", "person-two", "--remove-responsible-ids", "person-one"]
        else:
            common += ["--share-ids" if verb == "POST" else "--add-share-ids", "team-one"]
        read_args = ["--reader-account", "read", "--reader-grant", read]
        scenarios = [("clean", "completed"), ("unique", "completed"), ("absent", "outcome_unknown"),
                     ("conflict", "outcome_unknown"), ("wrong-receipt", "completed"), ("pending", "completed")]
        if verb == "POST":
            scenarios.append(("cycle", "outcome_unknown"))
        for scenario, result in scenarios:
            state.update({"scenario": scenario, "row": None})
            before = write_count()
            fields = [*common, "--correlation", "intent-" + scenario, *read_args]
            plan = cli.op(op, "edit", *fields, "--plan")
            assert plan["operation"] == op and plan["target"] == target and plan["role"] == "writer"
            assert plan["title"] == "changed & reviewed" and plan["effects"] == 1
            assert plan["description"] == "reviewed body" and plan["correlation"] == "intent-" + scenario
            assert write_count() == before
            apply = ["--apply", plan["id"], "--confirm", plan["confirmation"]]
            changed = [*fields]
            changed[changed.index("--title") + 1] = "unreviewed"
            assert cli.op(op, "edit", *changed, *apply, expected=3)["state"] == "refused"
            assert write_count() == before
            codes = 0 if scenario in ("clean", "pending") else 4
            receipt = cli.op(op, "edit", *fields, *apply, expected=codes)
            assert receipt["state"] == ({"clean": "completed", "pending": "accepted_pending"}.get(scenario, "outcome_unknown"))
            assert write_count() == before + 1
            if codes == 4:
                assert cli.op(op, "edit", "--status", plan["id"], expected=4)["state"] == "outcome_unknown"
            # Each subprocess reopens the private intent and current bindings.
            settled = cli.op(op, "edit", "--status", plan["id"], *read_args,
                             expected=0 if result == "completed" else 4)
            assert settled["state"] == result, (scenario, settled)
            if result == "completed":
                assert settled["id"] == effect_id
                assert cli.op(op, "edit", "--status", plan["id"])["id"] == effect_id
            assert cli.op(op, "edit", *fields, *apply, expected=3)["state"] == "already_consumed"
            assert write_count() == before + 1
            if result == "completed":
                for saved in (cli.root / "wrike-intents-v1").glob(plan["id"] + ".*"):
                    payload = saved.read_bytes()
                    assert b"reviewed body" not in payload and TOKEN.encode() not in payload

        state.update({"scenario": "clean", "row": None})
        if verb == "POST":
            # Same approval, two caller processes. Only one reaches the peer.
            fields = [*common, "--correlation", "intent-race"]
            plan = cli.op(op, "edit", *fields, "--plan")
            before = write_count()
            apply = ["--apply", plan["id"], "--confirm", plan["confirmation"]]

            def contender():
                return cli.op(op, "edit", *fields, *apply, expected=(0, 3, 4))["state"]

            with ThreadPoolExecutor(max_workers=2) as pool:
                observed = list(pool.map(lambda _: contender(), range(2)))
            assert "completed" in observed and write_count() == before + 1
        if verb == "POST":
            state.update({"scenario": "clean", "row": None})
            fields = [*common, "--correlation", "intent-clock"]
            issued = 1_820_000_000
            plan = cli.op(op, "edit", *fields, "--plan", env={"NOKO_WRIKE_TEST_NOW": str(issued)})
            assert plan["expires"] == issued + 300
            apply = ["--apply", plan["id"], "--confirm", plan["confirmation"]]
            before_clock = write_count()
            for now in (issued - 1, issued + 300):
                result = cli.op(op, "edit", *fields, *apply, expected=3, env={"NOKO_WRIKE_TEST_NOW": str(now)})
                assert result["state"] == "expired" and write_count() == before_clock
            result = cli.op(op, "edit", *fields, *apply, env={"NOKO_WRIKE_TEST_NOW": str(issued + 299)})
            assert result["state"] == "completed" and write_count() == before_clock + 1

        before = write_count()
        state.update({"scenario": "clean", "row": None})
        fields = [*common, "--correlation", "swap-login"]
        plan = cli.op(op, "edit", *fields, "--plan")
        assert cli.login("edit", "writer", [entry(op, kind, target)])["generation"] == 2
        assert cli.op(op, "edit", *fields, "--apply", plan["id"], "--confirm", plan["confirmation"],
                      expected=3)["state"] == "refused"
        assert write_count() == before


if __name__ == "__main__":
    for case in CASES:
        exercise(sys.argv[1], case)
