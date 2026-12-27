#!/usr/bin/env python3
"""Exercise the pinned selector in registered task graphs using private stores."""

import hashlib
import json
from pathlib import Path
import sys

import process as p


ROWS = [{"s": state, "n": name, "id": ident} for state, name, ident in (
    ("open", "b", 1), ("done", "a", 2), ("open", "a", 3), ("open", "a", 4)
)]
CONFIG = {"items": "{{rows}}", "whereAll": [{"path": "/s", "equals": "open"}],
          "sortBy": [{"path": "/n"}], "limit": 2}
SELECTED = {"inputCount": 4, "items": ROWS[2:], "matchedCount": 3}
AFTER = {"picked": ROWS[2:], "seen": 4, "matched": 3, "task": "task-1", "note": "line\nbreak"}
SEED = {"input": {"rows": "stale", "items": "stale", "inputCount": 0, "matchedCount": 0,
                  "taskId": "stale", "instruction": "stale"}}


def selector(node="select", **overrides):
    return {"id": node, "kind": "plugin", "pluginId": "noko/array-select", "version": "1",
            "config": CONFIG, **overrides}


def first(rows=ROWS):
    return p.compose("first", {"rows": rows})


def after():
    return p.compose("after", {"picked": "{{items}}", "seen": "{{inputCount}}", "matched": "{{matchedCount}}",
                               "task": "{{taskId}}", "note": "{{instruction}}"})


def direct(rows=ROWS):
    return p.chain("root", first(rows), selector(), after())


def nested():
    root, child = p.caller(first())
    root["nodes"][-1] = after()
    child["nodes"] = [{"id": "work", "nodeFile": "nodes/select.json"}]
    return root, child


def payload(store, body, key="nodes/select.json", flow="callee"):
    store.sql("UPDATE workflows SET payloads_json=? WHERE id=?", (p.compact({key: body}), flow))


def assert_executions(store, session, status, steps, outputs):
    p.check_session(store, session, status, outputs)
    _, rows = p.session_rows(store, session)
    for (_, _, contents), name, output in zip(rows, steps, outputs, strict=True):
        obj = json.loads(bytes(contents))
        expected = hashlib.sha256(p.canonical(output).encode()).hexdigest()
        p.need((obj["executionId"], obj["stepId"], obj["backend"], obj["outputDigest"]) ==
               (f"{session}:{name}", name, "local", expected), f"execution identity or digest {obj}")


def refused(home, store, reason="task is not runnable"):
    rows = p.run_rows(store)
    files = home.files()
    p.refused(home, store, ("run", "task-1"), reason)
    p.need(p.run_rows(store) == rows and home.files() == files, f"{home.path.name}: preflight changed store")
    p.need(store.sql("SELECT count(*) FROM work_attempts") == [(0,)], f"{home.path.name}: preflight created an attempt")


def repeat(home, store):
    rows = p.run_rows(store)
    p.refused(home, store, ("run", "task-1"), "task is not runnable")
    p.ok(home, ("reconcile", "--expired-leases"), "[]\n")
    p.need(p.run_rows(store) == rows, "repeated command changed settled rows")


def success(binary):
    home, store = p.run_store("inline", binary, [direct()], plan={**SEED, "scope": "user"})
    expected = json.loads(store.sql("SELECT payload_json FROM work_tasks")[0][0])
    # The historical typed projection contains only the workflow reference.
    expected["plan"]["workflow"] = {"name": "root", "scope": "user"}
    rows, files = p.run_rows(store), home.files()
    code, stdout, stderr = home.run("run", "task-1", "--dry-run")
    p.need(code == 0 and stderr == "" and json.loads(stdout) == expected, "selector dry-run projection")
    p.need(p.run_rows(store) == rows and home.files() == files, "selector dry-run wrote")
    got = p.receipt(home, 0)
    root = p.check_committed_run(store, "completed", "succeeded", got=got)
    assert_executions(store, root, "completed", ("first", "select", "after"), [{"rows": ROWS}, SELECTED, AFTER])
    repeat(home, store)

    home, store = p.run_store("nested", binary, nested(), plan={**SEED, "scope": "auto"})
    payload(store, selector("work"))
    store.sql("UPDATE workflows SET source_kind='package',source_scope='project' WHERE id='callee'")
    got = p.receipt(home, 0)
    root = p.check_committed_run(store, "completed", "succeeded", got=got)
    child = root + ".call"
    assert_executions(store, root, "completed", ("first", "call", "after"),
                      [{"rows": ROWS}, {"from": "caller"}, AFTER])
    assert_executions(store, child, "completed", ("work",), [SELECTED])
    p.need(store.sql("SELECT parent_session_id,root_session_id FROM workflow_runtime_snapshots WHERE session_id=?",
                     (child,)) == [(root, root)], "selector child link")
    p.need(store.sql("SELECT invocation_key,root_session_id,role FROM workflow_nested_invocation_refs") ==
           [(child, root, "caller")], "selector nested ref")
    repeat(home, store)

    home, store = p.run_store("project", binary, [direct()], plan={**SEED, "scope": "project"})
    store.sql("UPDATE workflows SET source_kind='package',source_scope='project'")
    p.check_committed_run(store, "completed", "succeeded", got=p.receipt(home, 0))


def loops(binary):
    for target, code in ((3, 0), (99, 3)):
        flow = direct()
        flow["loops"] = [{"fromStepId": "select", "maxIterations": 2,
                          "until": {"variable": "matchedCount", "equals": target}}]
        home, store = p.run_store(f"loop-{target}", binary, [flow], plan=SEED)
        got = p.receipt(home, code)
        if code == 0:
            root = p.check_committed_run(store, "completed", "succeeded", got=got)
            assert_executions(store, root, "completed", ("first", "select", "after"), [{"rows": ROWS}, SELECTED, AFTER])
        else:
            root = p.check_committed_run(store, "failed", "failed", "loopNotConverging", got)
            p.check_session(store, root, "failed", [{"rows": ROWS}, SELECTED, SELECTED])
            _, rows = p.session_rows(store, root)
            last = json.loads(bytes(rows[-1][2]))
            p.need((last["executionId"], last["stepId"], last["status"], last["failureKind"]) ==
                   (root + ":select.2", "select", "failed", "loopNotConverging"), f"exhausted selector {last}")
        repeat(home, store)


def cached_depth():
    def call(name):
        return {"toWorkflowId": name, "toStepId": "s"}

    def single(name, next_name, node=None):
        return p.workflow(name, [node or p.compose("s", {})], [p.step("s", call(next_name))])

    short = p.step("s", call("shared"))
    long = p.step("long", call("d1"))  # unused entry must still be checked
    root = p.workflow("depth", [p.compose("s", {}), p.compose("long", {})], [short, long])
    chain = [single(f"d{i}", f"d{i+1}" if i < 6 else "shared") for i in range(1, 7)]
    shared = single("shared", "leaf")
    leaf = p.chain("leaf", selector("s", config={"items": []}))
    return [root, shared, leaf, *chain]


def refusals(binary):
    for name, overrides in (
        ("version", {"version": "2"}), ("numeric-version", {"version": 1}),
        ("other-plugin", {"pluginId": "noko/array-batch"}), ("agent", {"kind": "agent"}),
        ("command", {"kind": "command"}), ("source-override", {"source": "external"}),
        ("bad-config", {"config": {"itmes": []}}),
    ):
        flow = direct()
        flow["nodes"][1] = selector(**overrides)
        home, store = p.run_store(name, binary, [flow], plan=SEED)
        refused(home, store)

    flow = direct()
    flow["nodes"].append(selector("unused", config={"items": False}))
    home, store = p.run_store("unused", binary, [flow], plan=SEED)
    refused(home, store)

    for name, sql, scope in (
        ("inactive", "UPDATE workflows SET active=0 WHERE id='callee'", "auto"),
        ("wrong-scope", "UPDATE workflows SET source_kind='package',source_scope='project' WHERE id='callee'", "user"),
        ("unknown-callee", "UPDATE workflows SET source_kind='unknown' WHERE id='callee'", "auto"),
        ("unknown-ancestor", "UPDATE workflows SET source_kind='unknown' WHERE id='fixture'", "auto"),
    ):
        home, store = p.run_store(name, binary, nested(), plan={**SEED, "scope": scope})
        payload(store, selector("work"))
        store.sql(sql)
        refused(home, store)

    for name, body in (
        ("body-id", selector("wrong")), ("body-invalid", selector("work", config={"items": False})),
        ("body-plugin", selector("work", pluginId="noko/other")),
        ("node-name-shadow", selector("noko/array-select", pluginId="noko/other")),
    ):
        root, child = nested()
        if name == "node-name-shadow":
            child["nodes"][0]["id"] = child["steps"][0]["nodeId"] = "noko/array-select"
        home, store = p.run_store(name, binary, [root, child], plan=SEED)
        payload(store, body)
        refused(home, store)

    root, child = nested()
    child["nodes"][0]["pluginId"] = "noko/array-select"
    home, store = p.run_store("mixed-shadow", binary, [root, child], plan=SEED)
    payload(store, selector("work"))
    refused(home, store)

    home, store = p.run_store("foreign-payload", binary, nested(), plan=SEED)
    payload(store, selector("work"), flow="fixture")
    refused(home, store)

    home, store = p.run_store("nonlocal", binary, [direct()], plan=SEED, placement={"kind": "remote"})
    refused(home, store, "unsupported task placement")

    home, store = p.run_store("cached-depth", binary, cached_depth())
    refused(home, store)


def failures(binary):
    args = ("run", "task-1")
    home, store = p.run_store("shape", binary, [direct(7)], plan=SEED)
    p.fails(home, args, "task execution failed")
    p.check_abandoned(store)
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    assert_executions(store, root, "failed", ("first",), [{"rows": 7}])
    p.need(p.task_row(store) == ("needsDecision", 3, 2), "runtime shape settlement")
    repeat(home, store)

    for name, ordinal in (("loss-before", 0), ("loss-after", 1)):
        home, store = p.run_store(name, binary, [direct()], plan=SEED)
        store.sql("CREATE TRIGGER lose AFTER INSERT ON workflow_runtime_executions "
                  f"WHEN NEW.ordinal={ordinal} BEGIN UPDATE work_leases SET fence=fence+1; END")
        p.fails(home, args, "task lease lost")
        attempt = p.run_attempt(store, "running", "started", None)
        assert_executions(store, attempt["sessionId"], "running", ("first", "select")[:ordinal+1],
                          [{"rows": ROWS}, SELECTED][:ordinal+1])
        p.need(p.task_row(store) == ("running", 2, 1) and attempt["outcome"] is None, "stale owner closed")
        p.run_evidence(store, attempt["id"], "placement", "workflow")

    home, store = p.run_store("cancel-before", binary, [direct()], plan=SEED)
    store.sql("CREATE TRIGGER cancel AFTER INSERT ON workflow_runtime_executions WHEN NEW.ordinal=0 "
              "BEGIN INSERT OR IGNORE INTO work_cancellations "
              "SELECT session_id,1,0,'cancel' FROM work_leases; END")
    p.fails(home, args, "task run cancelled")
    p.check_cancelled(store)
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    assert_executions(store, root, "cancelled", ("first",), [{"rows": ROWS}])
    repeat(home, store)

    home, store = p.run_store("record-refused", binary, [direct()], plan=SEED)
    store.sql("CREATE TRIGGER reject BEFORE INSERT ON workflow_runtime_executions WHEN NEW.ordinal=1 "
              "BEGIN SELECT RAISE(ABORT,'selector record refused'); END")
    p.fails(home, args, "task execution failed")
    p.check_abandoned(store)
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    assert_executions(store, root, "failed", ("first",), [{"rows": ROWS}])
    repeat(home, store)

    home, store = p.run_store("rollback", binary, [direct()], plan=SEED)
    p.abort_settlement(store, "succeeded")
    p.fails(home, args, "report failed")
    p.check_settlement_rollback(home, store, [{"rows": ROWS}, SELECTED, AFTER])


def main():
    base = Path(sys.argv[1]).resolve()
    base.mkdir(mode=0o700)
    for path in sys.argv[2:]:
        binary = Path(path).resolve()
        p.BASE = base / binary.name
        p.BASE.mkdir(mode=0o700)
        success(binary)
        loops(binary)
        refusals(binary)
        failures(binary)
        print(f"selector task process passed for {binary.name}", flush=True)


if __name__ == "__main__":
    main()
