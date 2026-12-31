"""Stored workflow integration for the coordinator's merged native routing."""

import contextlib
import json
import os
import sys

from peer import HOST, TOKEN, entry, fixture, private, row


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


def main(binary):
    def response(call):
        verb, path, _, form, bearer, host = call
        assert bearer == "Bearer " + TOKEN and host == HOST
        if verb == "GET":
            assert path == "/api/v4/tasks/T"
            return 200, {"data": [row("T", title="stored read", description="protected detail")]}
        assert (verb, path) == ("POST", "/api/v4/folders/F/tasks")
        assert form == {"title": ["reviewed workflow task"]}
        return 200, {"data": [row("NEW", parentIds=["F"])]}

    with fixture(binary, response) as (cli, peer):
        cli.login("read", "reader", [entry("tasks.get", "task", "T")])
        cli.login("edit", "writer", [entry("tasks.create", "folder", "F")])
        run_store = cli.home / "runs"
        run_store.mkdir(mode=0o700)
        with catalog(cli) as (env, fds):
            options = {"env": env, "pass_fds": fds}
            cli.call("workflow", "catalog", "init", result=False, **options)

            def register(name, operation, account, operands):
                plan = {"format": "noko-plan-2", "id": name, "entryStepId": "start",
                        "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                                  {"id": "invoke", "kind": "native",
                                   "native": {"op": "wrike." + operation, "version": 1,
                                              "account": account, "operands": operands}}],
                        "steps": [{"id": "start", "nodeId": "start"}, {"id": "invoke", "nodeId": "invoke"}],
                        "transitions": [{"fromStepId": "start",
                                         "target": {"kind": "local", "toStepId": "invoke"}}]}
                source = private(cli.home / "project" / (name + ".json"),
                                 (json.dumps(plan, separators=(",", ":")) + "\n").encode())
                cli.call("workflow", "register", source.name, result=False, **options)
                return cli.call("workflow", "catalog", "show", name, **options)["snapshot"]

            read = register("wrike-read", "tasks.get", "read", {"id": "T", "select": "id title"})
            write = register("wrike-write", "tasks.create", "edit", {"folderId": "F", "title": "reviewed workflow task"})
            foreign = register("wrike-foreign", "tasks.create", "edit", {"folderId": "OTHER", "title": "foreign"})
            approval = cli.op("tasks.create", "edit", "--snapshot", write, "--step", "invoke", "--plan", **options)
            assert approval["target"] == "F" and approval["title"] == "reviewed workflow task"
            assert peer.count() == 0
            read_grant = ["--authorize-launch", "--connector-grant", "wrike.tasks.get@read"]
            write_grant = ["--authorize-launch", "--connector-grant", "wrike.tasks.create@edit",
                           "--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
            read_run = ["--store", str(run_store), "--run-id", "1"]
            write_run = ["--store", str(run_store), "--run-id", "2"]
            cli.call("workflow", "run", *read_run, "--catalog-snapshot", read, *read_grant, result=False, **options)
            cli.call("workflow", "resume", *read_run, *read_grant, result=False, **options)
            assert peer.count() == 1
            cli.call("workflow", "run", "--store", run_store, "--run-id", "3", "--catalog-snapshot", foreign,
                     *write_grant, expected=1, result=False, **options)
            assert peer.count() == 1
            cli.call("workflow", "run", *write_run, "--catalog-snapshot", write, *write_grant, result=False, **options)
            cli.call("workflow", "resume", *write_run, *write_grant, result=False, **options)
            assert peer.count() == 2
            assert cli.op("tasks.create", "edit", "--status", approval["id"]) == {"state": "completed", "id": "NEW"}
            for run_id, expected in [
                (1, {"data": {"task": {"id": "T", "title": "stored read"}}}),
                (2, {"state": "completed", "id": "NEW"}),
            ]:
                folder = run_store / f"h-{run_id:016x}"
                values = [json.loads(data) for item in folder.glob("r-*")
                          if (data := item.read_bytes()).startswith(b"{")]
                assert expected in values, (run_id, values)


if __name__ == "__main__":
    main(sys.argv[1])
