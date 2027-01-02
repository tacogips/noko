#!/usr/bin/env python3
"""Exercise pinned local data steps in registered task graphs using private stores."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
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
    visits = {}
    for (_, _, contents), name, output in zip(rows, steps, outputs, strict=True):
        visits[name] = visits.get(name, 0) + 1
        execution = f"{session}:{name}" + (f".{visits[name]}" if visits[name] > 1 else "")
        obj = json.loads(bytes(contents))
        expected = hashlib.sha256(p.canonical(output).encode()).hexdigest()
        p.need((obj["executionId"], obj["stepId"], obj["backend"], obj["outputDigest"]) ==
               (execution, name, "local", expected), f"execution identity or digest {obj}")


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


def dry_run(home, store, workflow, scope):
    expected = json.loads(store.sql("SELECT payload_json FROM work_tasks")[0][0])
    # The historical typed projection contains only the workflow reference.
    expected["plan"]["workflow"] = {"name": workflow, "scope": scope}
    rows, files = p.run_rows(store), home.files()
    code, stdout, stderr = home.run("run", "task-1", "--dry-run")
    p.need(code == 0 and stderr == "" and json.loads(stdout) == expected, "data dry-run projection")
    p.need(p.run_rows(store) == rows and home.files() == files, "data dry-run wrote")


def success(binary):
    home, store = p.run_store("inline", binary, [direct()], plan={**SEED, "scope": "user"})
    dry_run(home, store, "root", "user")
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

    record_failures(binary, "", direct(), ("first", "select", "after"), [{"rows": ROWS}, SELECTED, AFTER], SEED)


def record_failures(binary, label, flow, steps, outputs, plan):
    args = ("run", "task-1")
    for name, ordinal in (("loss-before", 0), ("loss-after", 1)):
        home, store = p.run_store(label + name, binary, [flow], plan=plan)
        store.sql("CREATE TRIGGER lose AFTER INSERT ON workflow_runtime_executions "
                  f"WHEN NEW.ordinal={ordinal} BEGIN UPDATE work_leases SET fence=fence+1; END")
        p.fails(home, args, "task lease lost")
        attempt = p.run_attempt(store, "running", "started", None)
        assert_executions(store, attempt["sessionId"], "running", steps[:ordinal + 1], outputs[:ordinal + 1])
        p.need(p.task_row(store) == ("running", 2, 1) and attempt["outcome"] is None, "stale owner closed")
        p.run_evidence(store, attempt["id"], "placement", "workflow")

    home, store = p.run_store(label + "cancel-before", binary, [flow], plan=plan)
    store.sql("CREATE TRIGGER cancel AFTER INSERT ON workflow_runtime_executions WHEN NEW.ordinal=0 "
              "BEGIN INSERT OR IGNORE INTO work_cancellations "
              "SELECT session_id,1,0,'cancel' FROM work_leases; END")
    p.fails(home, args, "task run cancelled")
    p.check_cancelled(store)
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    assert_executions(store, root, "cancelled", steps[:1], outputs[:1])
    repeat(home, store)

    home, store = p.run_store(label + "record-refused", binary, [flow], plan=plan)
    store.sql("CREATE TRIGGER reject BEFORE INSERT ON workflow_runtime_executions WHEN NEW.ordinal=1 "
              "BEGIN SELECT RAISE(ABORT,'data record refused'); END")
    p.fails(home, args, "task execution failed")
    p.check_abandoned(store)
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    assert_executions(store, root, "failed", steps[:1], outputs[:1])
    repeat(home, store)

    home, store = p.run_store(label + "rollback", binary, [flow], plan=plan)
    p.abort_settlement(store, "succeeded")
    p.fails(home, args, "report failed")
    p.check_settlement_rollback(home, store, outputs)


BATCH = "noko/array-batch"
TRANSFORM = "noko/json-transform"
DATA_CASES = (
    (BATCH, {"items": "{{rows}}", "size": 2}, {"batchCount": 2, "itemCount": 3, "items": [[1, 2], [3]]}),
    (TRANSFORM, {"input": "{{rows}}", "steps": [{"take": 2}]}, {"value": [1, 2]}),
)
DATA_SEED = {"input": {"rows": "stale", "items": "stale", "batchCount": -1, "itemCount": -1,
                       "context": "stale", "receipt": "stale", "value": "stale", "untouched": "keep"}}


def operator(plugin, config, node="op"):
    return {"id": node, "kind": "plugin", "pluginId": plugin, "version": "1", "config": config}


def consume(output, node="after"):
    return p.compose(node, {**{key: "{{" + key + "}}" for key in output}, "rows": "{{rows}}",
                            "keep": "{{untouched}}", "task": "{{taskId}}", "note": "{{instruction}}"})


def ordinary(binary, label, plugin, config, variables, output):
    home = p.Home(binary, p.BASE / ("ordinary-" + label))
    state = home.path / "state"
    state.mkdir(mode=0o700)
    command = [str(binary), "node", "run", plugin, "--config", p.compact(config),
               "--variables", p.compact(variables), "--output", "json"]
    done = subprocess.run(command, env={**home.env, "NOKO_STATE_DIR": str(state)}, cwd=home.path,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    p.need(done.returncode == 0 and not done.stderr, f"ordinary {label}: {done.stderr}")
    got = json.loads(done.stdout)
    p.need(got["status"] == "completed" and got["output"] == output, f"ordinary {label}: {got}")


def data_committed(home, store, flow):
    got = p.receipt(home, 0)
    root = p.check_committed_run(store, "completed", "succeeded", got=got)
    header, _ = p.session_rows(store, root)
    evidence = p.run_evidence(store, got["attemptId"], "placement", "workflow", "sessionOutcome")
    p.need(header["workflowId"] == flow and evidence["workflow"]["workflowName"] == flow and
           evidence["placement"]["placement"] == "local", "registered workflow witness")
    return root


def operator_success(binary):
    values = [1, 2, 3]
    context = {"note": 'line\n"quoted"', "task": "{{taskId}}"}
    receipts = [[{"id": "a"}, {"id": "z"}], [{"id": "b"}]]
    want_receipt = {"batchDigests": [hashlib.sha256(p.canonical(batch).encode()).hexdigest() for batch in receipts],
                    "context": {**context, "task": "task-1"}, "identityKey": "id", "version": 1}
    cases = [
        ("batch", *DATA_CASES[0], values),
        ("transform", *DATA_CASES[1], values),
        ("context", BATCH, {"items": "{{rows}}", "size": 2, "context": context},
         {**DATA_CASES[0][2], "context": want_receipt["context"]}, values),
        ("receipt", BATCH, {"items": "{{rows}}", "size": 2, "context": context, "bindItems": True, "uniqueBy": "id"},
         {"items": receipts, "batchCount": 2, "itemCount": 3, "receipt": want_receipt}, receipts[0] + receipts[1]),
        ("null", TRANSFORM, {"input": "{{rows}}", "steps": []}, {"value": None}, None),
    ]
    for name, plugin, config, output, rows in cases:
        variables = {**DATA_SEED["input"], "rows": rows, "taskId": "task-1", "instruction": "line\nbreak"}
        ordinary(binary, name, plugin, config, variables, output)
        flow = p.chain("root", first(rows), operator(plugin, config), consume(output))
        home, store = p.run_store(name, binary, [flow], plan={**DATA_SEED, "scope": "user"})
        dry_run(home, store, "root", "user")
        expected = {**output, "rows": rows, "keep": "keep", "task": "task-1", "note": "line\nbreak"}
        root = data_committed(home, store, "root")
        assert_executions(store, root, "completed", ("first", "op", "after"), [{"rows": rows}, output, expected])
        repeat(home, store)

        if name in ("batch", "transform"):
            root_flow, child_flow = p.caller(first(rows))
            root_flow["nodes"][-1] = consume(output)
            child_flow["nodes"] = [{"id": "work", "nodeFile": "nodes/select.json"}]
            home, store = p.run_store(name + "-nested", binary, [root_flow, child_flow],
                                      plan={**DATA_SEED, "scope": "auto"})
            payload(store, operator(plugin, config, "work"))
            store.sql("UPDATE workflows SET source_kind='package',source_scope='project' WHERE id='callee'")
            dry_run(home, store, "fixture", "auto")
            root = data_committed(home, store, "fixture")
            child = root + ".call"
            assert_executions(store, root, "completed", ("first", "call", "after"),
                              [{"rows": rows}, {"from": "caller"}, expected])
            assert_executions(store, child, "completed", ("work",), [output])
            p.need(store.sql("SELECT parent_session_id,root_session_id FROM workflow_runtime_snapshots WHERE session_id=?",
                             (child,)) == [(root, root)], "data child link")
            p.need(store.sql("SELECT invocation_key,root_session_id,role FROM workflow_nested_invocation_refs") ==
                   [(child, root, "caller")], "data nested reference")
            repeat(home, store)

    # The batch result must reach the called transform, then the resumed caller.
    config = {"input": "{{items}}", "steps": [{"take": 1}]}
    batch = DATA_CASES[0][2]
    transformed = {"value": [[1, 2]]}
    ordinary(binary, "chained", TRANSFORM, config,
             {**DATA_SEED["input"], **batch, "rows": values, "taskId": "task-1", "instruction": "line\nbreak"},
             transformed)
    call = {"toWorkflowId": "callee", "toStepId": "work", "resumeStepId": "after"}
    root_flow = p.workflow("root", [first(values), operator(BATCH, DATA_CASES[0][1]), consume(batch | transformed)],
                           [p.step("first", {"toStepId": "op"}), p.step("op", call), p.step("after")])
    child_flow = p.chain("callee", operator(TRANSFORM, config, "work"))
    home, store = p.run_store("chained", binary, [root_flow, child_flow], plan={**DATA_SEED, "scope": "auto"})
    dry_run(home, store, "root", "auto")
    root = data_committed(home, store, "root")
    assert_executions(store, root, "completed", ("first", "op", "after"),
                      [{"rows": values}, batch, {**batch, **transformed, "rows": values,
                                                 "keep": "keep", "task": "task-1", "note": "line\nbreak"}])
    assert_executions(store, root + ".op", "completed", ("work",), [transformed])
    p.need(store.sql("SELECT invocation_key,root_session_id,role FROM workflow_nested_invocation_refs") ==
           [(root + ".op", root, "caller")], "operator call reference")
    repeat(home, store)

    for plugin, config, output in DATA_CASES:
        flow = p.chain("root", first(values), operator(plugin, config))
        home, store = p.run_store(plugin.split("/")[1] + "-terminal", binary, [flow],
                                  plan={**DATA_SEED, "scope": "auto"})
        dry_run(home, store, "root", "auto")
        root = data_committed(home, store, "root")
        assert_executions(store, root, "completed", ("first", "op"), [{"rows": values}, output])
        repeat(home, store)


def operator_refusals(binary):
    batch, transform = (operator(plugin, config) for plugin, config, _ in DATA_CASES)
    missing = {key: value for key, value in batch.items() if key != "version"}
    for name, node in (
        ("missing-version", missing),
        ("numeric-version", {**batch, "version": 1}),
        ("wrong-version", {**transform, "version": "2"}),
        ("zero-size", {**batch, "config": {"items": [], "size": 0}}),
        ("unknown-key", {**transform, "config": {"input": [], "steps": [], "itmes": []}}),
        ("bad-steps", {**transform, "config": {"input": [], "steps": [{"take": -1}]}}),
        ("bad-schema", {**batch, "config": {"items": [], "jsonSchema": {"type": "typo"}}}),
        ("unknown-plugin", {**batch, "pluginId": "noko/other"}),
        ("effectful-plugin", operator("noko/git-commit", {"allowCommit": True, "commitMessageTemplate": "test",
                                                        "committedFilesTemplate": ["sample.txt"]})),
        ("gather-plugin", operator("noko/array-gather", {"groupId": "g"})),
        ("command", {**batch, "kind": "command"}),
        ("agent", {**transform, "kind": "agent"}),
    ):
        home, store = p.run_store("data-refuse-" + name, binary, [p.chain("root", first(), node)])
        refused(home, store)

    root_flow = p.chain("root", first(), batch)
    root_flow["nodes"].append({**transform, "id": "unused", "config": {"input": 1}})
    home, store = p.run_store("data-refuse-unused", binary, [root_flow])
    refused(home, store)
    for name in ("bad-callee", "mixed", "inactive", "foreign-source", "foreign-payload"):
        root_flow, child = nested()
        child["nodes"] = [{"id": "work", "nodeFile": "nodes/select.json"}]
        if name == "mixed":
            child["nodes"][0]["pluginId"] = BATCH
        home, store = p.run_store("data-refuse-" + name, binary, [root_flow, child])
        body = {**transform, "id": "work"}
        if name == "bad-callee":
            body["config"] = {"input": None, "steps": "bad"}
        payload(store, body, flow="fixture" if name == "foreign-payload" else "callee")
        if name == "inactive":
            store.sql("UPDATE workflows SET active=0 WHERE id='callee'")
        if name == "foreign-source":
            store.sql("UPDATE workflows SET source_kind='unknown' WHERE id='callee'")
        refused(home, store)

    home, store = p.run_store("data-refuse-placement", binary, [p.chain("root", transform)], placement={"kind": "remote"})
    refused(home, store, "unsupported task placement")


def operator_pin_drift(binary):
    for name, field, path, replacement in (
        ("root-config", "definition_json", "$.nodes[1].config.size", 1),
        ("node-version", "payloads_json", '$."nodes/select.json".version', "2"),
        ("callee-config", "payloads_json", '$."nodes/select.json".config.steps[0].take', 1),
        ("callee-source", "source_kind", "", "unknown"),
    ):
        root, child = p.caller(first([1, 2, 3]))
        root["nodes"][1] = operator(BATCH, DATA_CASES[0][1], "call")
        child["nodes"] = [{"id": "work", "nodeFile": "nodes/select.json"}]
        home, store = p.run_store("data-pin-" + name, binary, [root, child], plan=DATA_SEED)
        payload(store, operator(TRANSFORM, DATA_CASES[1][1], "work"))
        workflow = "fixture" if name == "root-config" else "callee"
        original = store.sql(f"SELECT {field} FROM workflows WHERE id=?", (workflow,))[0][0]
        lock_path = store.path.parent / "owner.lock"
        with os.fdopen(os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600), "wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            before = p.run_rows(store)
            with p.held_work(binary, home.env, "work-writer-busy", ["task", "run", "task-1"]) as (child_process, control):
                # The busy boundary comes after the host has prepared the whole tree.
                if path:
                    store.sql(f"UPDATE workflows SET {field}=json_set({field},?,?) WHERE id=?",
                              (path, replacement, workflow))
                else:
                    store.sql(f"UPDATE workflows SET {field}=? WHERE id=?", (replacement, workflow))
                actual = store.sql(f"SELECT {field} FROM workflows WHERE id=?", (workflow,))[0][0]
                p.need(actual != original, name + ": registration did not drift")
                fcntl.flock(lock, fcntl.LOCK_UN)
                os.write(control, b"R")
                p.need(p.finished(child_process) == (1, "", "task is not runnable\n"), name + ": accepted stale pin")
            p.need(p.run_rows(store) == before, name + ": stale pin changed task or run rows")
            p.need(store.sql("SELECT count(*) FROM workflow_session_claims") == [(0,)], name + ": stale pin took custody")
        store.sql(f"UPDATE workflows SET {field}=? WHERE id=?", (original, workflow))
        session = data_committed(home, store, "fixture")
        assert_executions(store, session + ".call", "completed", ("work",), [DATA_CASES[1][2]])


def operator_runtime(binary):
    cases = (
        ("missing-batch", BATCH, {"items": "{{missing}}"}, [1, 2, 3]),
        ("shape-batch", BATCH, {"items": "{{rows}}"}, 7),
        ("missing-transform", TRANSFORM, {"input": "{{missing}}", "steps": []}, [1, 2, 3]),
        ("oversized-batch", BATCH, {"items": ["{{rows}}"] * 196, "size": 2}, "x" * 41_000),
        ("oversized-transform", TRANSFORM, {"input": ["{{rows}}"] * 196, "steps": []}, "x" * 41_000),
    )
    for name, plugin, config, rows in cases:
        call = {"toWorkflowId": "callee", "toStepId": "work", "resumeStepId": "after"}
        root_flow = p.workflow("root", [first(rows), operator(plugin, config), p.compose("after", {"bad": True})],
                               [p.step("first", {"toStepId": "op"}), p.step("op", call), p.step("after")])
        child_flow = p.chain("callee", p.compose("work", {"bad": True}))
        home, store = p.run_store(name, binary, [root_flow, child_flow], plan={**DATA_SEED, "scope": "auto"})
        dry_run(home, store, "root", "auto")
        p.fails(home, ("run", "task-1"), "task execution failed")
        p.check_abandoned(store)
        root = store.sql("SELECT session_id FROM work_attempts")[0][0]
        assert_executions(store, root, "failed", ("first",), [{"rows": rows}])
        p.need(p.task_row(store) == ("needsDecision", 3, 2), "data failure settlement")
        p.need(store.sql("SELECT session_id FROM workflow_runtime_snapshots") == [(root,)] and
               store.sql("SELECT count(*) FROM workflow_nested_invocation_refs") == [(0,)], "data failure called child")
        repeat(home, store)

    for plugin, config, output in DATA_CASES:
        label = plugin.split("/")[1]
        flow = p.chain("root", first([1, 2, 3]), operator(plugin, config), consume(output))
        after_output = {**output, "rows": [1, 2, 3], "keep": "keep", "task": "task-1", "note": "line\nbreak"}
        record_failures(binary, label + "-", flow, ("first", "op", "after"),
                        [{"rows": [1, 2, 3]}, output, after_output], DATA_SEED)

        terminal = p.chain("root", first([1, 2, 3]), operator(plugin, config))
        home, store = p.run_store(label + "-terminal-rollback", binary, [terminal], plan=DATA_SEED)
        p.abort_settlement(store, "succeeded")
        p.fails(home, ("run", "task-1"), "report failed")
        p.check_settlement_rollback(home, store, [{"rows": [1, 2, 3]}, output])
        for target, code in ((output["items" if plugin == BATCH else "value"], 0), ("never", 3)):
            flow = p.chain("root", first([1, 2, 3]), operator(plugin, config), consume(output))
            flow["loops"] = [{"fromStepId": "op", "maxIterations": 2,
                              "until": {"variable": "items" if plugin == BATCH else "value", "equals": target}}]
            home, store = p.run_store(f"{label}-loop-{code}", binary, [flow], plan=DATA_SEED)
            got = p.receipt(home, code)
            if code == 0:
                root = p.check_committed_run(store, "completed", "succeeded", got=got)
                assert_executions(store, root, "completed", ("first", "op", "after"),
                                  [{"rows": [1, 2, 3]}, output, {**output, "rows": [1, 2, 3],
                                                               "keep": "keep", "task": "task-1", "note": "line\nbreak"}])
            else:
                root = p.check_committed_run(store, "failed", "failed", "loopNotConverging", got)
                assert_executions(store, root, "failed", ("first", "op", "op"),
                                  [{"rows": [1, 2, 3]}, output, output])
            repeat(home, store)


def main():
    base = Path(sys.argv[1]).resolve()
    base.mkdir(mode=0o700)
    if sys.argv[2] == "--pin-probe":
        p.BASE = base
        operator_pin_drift(Path(sys.argv[3]).resolve())
        print("registered data pin drift checks passed", flush=True)
        return
    for path in sys.argv[2:]:
        binary = Path(path).resolve()
        p.BASE = base / binary.name
        p.BASE.mkdir(mode=0o700)
        success(binary)
        loops(binary)
        refusals(binary)
        failures(binary)
        operator_success(binary)
        operator_refusals(binary)
        operator_runtime(binary)
        print(f"registered data task process passed for {binary.name}", flush=True)


if __name__ == "__main__":
    main()
