"""Stored-process journey for the shared catalog registration gate."""

from fixture import *


def test(f):
    from contextlib import ExitStack

    operation = BASE + "process"
    path = private_file(f.root / "workflow.pdf", b"%PDF-workflow-fixture")
    f.login("writer", "writer", {operation: limit()},
            target(processor="scanner", file=str(path), mimeType="application/pdf"))
    dirs = {name: f.root / name.lower() for name in ("CONFIG", "STORE", "PROJECT", "RUNS")}
    for directory in dirs.values():
        directory.mkdir(mode=0o700)
    definition = {
        "format": "noko-plan-2", "id": "document-ocr", "entryStepId": "start",
        "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                  {"id": "target", "kind": "native", "native": {
                      "op": FAMILY + "." + operation, "account": "writer", "version": "v1",
                      "project": "demo", "location": "us", "processor": "scanner", "file": str(path),
                      "mimeType": "application/pdf", "allowInputRead": True, "allowPaid": True}}],
        "steps": [{"id": "start", "nodeId": "start"}, {"id": "effect", "nodeId": "target"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }
    private_file(dirs["PROJECT"] / "ocr.json", compact(definition) + "\n")
    with ExitStack() as stack:
        fds = {}
        for name in ("CONFIG", "STORE", "PROJECT"):
            fd = os.open(dirs[name], os.O_RDONLY | os.O_DIRECTORY)
            stack.callback(os.close, fd)
            fds[f"NOKO_CATALOG_{name}_FD"] = str(fd)
        env = f.env | fds
        def call(*args, expected=(0,)):
            with subprocess.Popen([f.binary, *args], env=env, cwd=f.root, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, pass_fds=tuple(map(int, fds.values()))) as proc:
                return f.output(proc, expected, first_line=args[:2] in (("workflow", "run"), ("workflow", "resume")))

        call("workflow", "catalog", "init")
        call("workflow", "register", "ocr.json")
        snapshot = call("workflow", "catalog", "show", "document-ocr")["snapshot"]
        op = ("connector", FAMILY, operation, "--account", "writer", "--grant", operation)
        call(*op, "--allow-paid", "--plan", "--snapshot", snapshot, "--step", "start", expected=(3,))
        plan = call(*op, "--allow-paid", "--plan", "--snapshot", snapshot, "--step", "effect")
        premature = f.command(operation, "writer", *argv("--processor", "scanner", "--file", str(path),
                              "--mime-type", "application/pdf", "--allow-input-read", "--allow-paid"),
                              *confirmation(plan), expected=(3,))
        assert premature is None and f.api.requests == []

        f.api_action = lambda _: answer({"document": {"text": "text", "pages": [
            {"pageNumber": 1, "layout": {"textAnchor": {"textSegments": [{"endIndex": "4"}]}}}]}})
        run = ("workflow", "run", "--store", str(dirs["RUNS"]), "--run-id", "1",
               "--catalog-snapshot", snapshot, "--authorize-launch",
               "--connector-grant", f"{FAMILY}.{operation}@writer",
               "--connector-apply", plan["id"], "--connector-confirm", plan["confirm"], "--allow-paid")
        call(*run)
        assert [req["method"] for req in f.api.requests] == ["POST"]
        assert call(*op, "--status", plan["id"])["state"] == "succeeded"
        # Reopen the same durable run without another dispatch.
        call("workflow", "resume", "--store", str(dirs["RUNS"]), "--run-id", "1",
             "--authorize-launch", "--connector-grant", f"{FAMILY}.{operation}@writer",
             "--connector-apply", plan["id"], "--connector-confirm", plan["confirm"], "--allow-paid")
        assert len(f.api.requests) == 1


if __name__ == "__main__":
    main(test)
