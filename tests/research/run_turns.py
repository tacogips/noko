"""Offline consumer of a run-only research source through both transports."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time


def run_evidence(env, require):
    runs = env.root / "runs"
    runs.mkdir(mode=0o700)
    workflow = env.root / "only-run.json"
    workflow.write_text(json.dumps({
        "format": "noko-local-v1", "id": "onlyRun", "entryStepId": "first",
        "nodes": [{"id": "seed", "kind": "literal", "text": "private"},
                  {"id": "copy", "kind": "pass"}],
        "steps": [{"id": "first", "nodeId": "seed"}, {"id": "last", "nodeId": "copy"}],
        "transitions": [{"fromStepId": "first", "target": {"kind": "local", "toStepId": "last"}}],
    }))
    head = json.loads(env.ok("workflow", "run", "--store", str(runs), "--run-id", "7", str(workflow)).stdout)
    report = json.loads(env.ok("session", "export", "7", "--store", str(runs)).stdout)
    require(report["status"] == "completed" and report["workflowId"] == "onlyRun" and
            report["executions"] == [{"status": "completed", "stepId": step} for step in ("first", "last")],
            f"completed run positive control: {report}")
    ordinary = env.ask("research", "ordinary question")
    require(ordinary["citations"] == [] and len(env.launches()) == 1, "ordinary ask positive control")
    print("completed run and ordinary ask positive controls passed", flush=True)
    variables = bind_run(env, runs, 7, head)
    run_identity = runs.stat()
    revision, digest = head["revision"], head["digest"]
    projection = json.dumps({"runId": "7", "revision": revision, "workflowId": "onlyRun", "status": "completed",
                             "steps": report["executions"]}, separators=(",", ":"))
    fields = ("run:v1", "7", "topic:ops", str(run_identity.st_dev), str(run_identity.st_ino),
              "7", revision, digest, projection)
    framed = b"".join(len(value).to_bytes(8, "big") + value for value in (field.encode() for field in fields))
    key = f"run:v1:7:{revision}:{digest}:{hashlib.sha256(framed).hexdigest()}"
    env.answer("Both steps completed.", cited=[key])
    return variables, key, projection


def bind_run(env, runs, run_id, head, topic_revision=1):
    topic_identity = (env.root / "topics").stat()
    run_identity = runs.stat()
    grant = env.root / "run.grant"
    grant.write_text(f"read-run-v1 7 {topic_identity.st_dev} {topic_identity.st_ino} topic:ops {topic_revision} "
                     f"{run_identity.st_dev} {run_identity.st_ino} {run_id} {head['revision']} {head['digest']} 1\n",
                     encoding="ascii")
    grant.chmod(0o600)
    return dict(env.variables(), NOKO_RESEARCH_RUNS=str(runs), NOKO_RESEARCH_RUN_GRANT=str(grant))



def cited_run_turn(env, require, sent_request):
    variables, key, projection = run_evidence(env, require)
    result = env.ok("research", "ask", "which steps", "--run", "7", "--topic", "ops",
                    "--output", "json", env=variables)
    reply = json.loads(result.stdout)
    require(reply["citations"] == [key], "CLI citation differs")
    request = sent_request(env.launches()[-1]["stdin"])
    require(len(request["snippets"]) == 1 and projection in request["snippets"][0].values(), "run-only prompt")
    require(env.show(reply["thread_ref"])["turns"][-1]["cited_doc_keys"] == [key], "citation after reopen")
    require(key in env.ok("research", "show", reply["thread_ref"]).stdout.splitlines(), "text show lost citation")
    return variables, key, reply["thread_ref"]


def tool_run_turn(env, require, sent_request):
    variables, key, _ = run_evidence(env, require)
    request = {"operation": "askRun", "run": "7", "question": "which steps", "topic": "ops"}
    cli = json.loads(env.ok("research", "ask", "which steps", "--run", "7", "--topic", "ops",
                            "--output", "json", env=variables).stdout)
    request["thread"] = cli["thread_ref"]
    continued = json.loads(env.ok("research", "--tool", env=variables, stdin=json.dumps(request)).stdout)
    require(continued == cli and continued["citations"] == [key], "tool did not continue the CLI thread")
    require(env.show(cli["thread_ref"])["turns"][-1]["cited_doc_keys"] == [key], "tool citation after reopen")
    denied = dict(variables, NOKO_RESEARCH_WRITE="0")
    before = env.launches()
    error = env.refused("unavailable", "research", "--tool", env=denied, stdin=json.dumps(request))
    require(json.loads(error.stderr)["code"] == "unavailable" and env.launches() == before, "read-only tool launch")

    for bad in ('{"operation":"askRun","run":"7","\\u0072un":"7","question":"x"}',
                '{"operation":"askRun","run":"7","question":"x","grant":"allow"}',
                json.dumps(request) + " {}",
                '{"operation":"askRun","run":7,"question":"x"}'):
        error = env.refused("invalid_request", "research", "--tool", stdin=bad, env=variables, code=2)
        require(json.loads(error.stderr) == {"code": "invalid_request"}, "typed malformed input")
    error = env.refused("limit", "research", "--tool", stdin=" " * (512 * 1024 + 1), env=variables)
    require(json.loads(error.stderr) == {"code": "limit"} and env.launches() == before, "tool limit launched")


def wait_for_agent(env, process, key, require):
    marker = env.root / "agenthome" / f"launch-{key}"
    deadline = time.monotonic() + 30
    while not marker.exists():
        require(process.poll() is None and time.monotonic() < deadline, f"{key} did not launch")
        time.sleep(0.02)
    for _ in range(50):
        pid = marker.read_text().strip()
        if pid:
            return int(pid)
        time.sleep(0.02)
    raise AssertionError(f"{key} has no agent PID")


def release_agent(env, process, key):
    (env.root / "agenthome" / f"release-{key}").touch()
    try:
        return process.communicate(timeout=20)
    except subprocess.TimeoutExpired:
        process.terminate()
        return process.communicate(timeout=20)


def run_turn_denials(env, require, sent_request):
    variables, key, ref = cited_run_turn(env, require, sent_request)
    grant = Path(variables["NOKO_RESEARCH_RUN_GRANT"])
    saved = grant.read_bytes()
    args = ("research", "ask", "which steps", "--run", "7", "--topic", "ops", "--thread", ref, "--output", "json")
    before = env.launches()
    domain = env.domain()
    for edit in ({"NOKO_RESEARCH_MAINBOT": "8"}, {"NOKO_RESEARCH_WRITE": "0"},
                 {"NOKO_RESEARCH_RUN_GRANT": str(grant.with_suffix(".absent"))}):
        env.refused("research", *args, env=dict(variables, **edit))
    for topic in ("foreign", "general"):
        env.refused("run evidence is not available", "research", "ask", "question", "--run", "7",
                    "--topic", topic, env=variables)
    for index, wrong in ((1, b"8"), (5, b"2"), (8, b"8"), (9, b"1"), (10, b"0" * 64)):
        fields = saved.split()
        fields[index] = wrong
        grant.write_bytes(b" ".join(fields) + b"\n")
        env.refused("run evidence is not available", *args, env=variables)
    grant.write_bytes(saved)
    grant.chmod(0o644)
    env.refused("run evidence is not available", *args, env=variables)
    grant.chmod(0o600)
    require(env.launches() == before and env.domain() == domain, "denied run launched or changed history")

    for cited, drone in (([], False), ([key, key], False), (["note:00000000000000000001"], False),
                         ([], True), ([key[:-1] + ("1" if key.endswith("0") else "0")], False)):
        env.answer("not publishable", cited=cited, drone=drone)
        calls = len(env.launches())
        env.refused("research" if drone or not cited or cited == [key, key] else "outside retrieved sources",
                    *args, env=variables)
        require(len(env.launches()) == calls + 1 and env.domain() == domain, "invalid answer published or expanded")

    runs = Path(variables["NOKO_RESEARCH_RUNS"])
    alternate = env.root / "alternate"
    alternate.mkdir(mode=0o700)
    workflow = env.root / "only-run.json"
    replacement = json.loads(workflow.read_text())
    replacement["id"] = "changedRun"
    workflow.write_text(json.dumps(replacement))
    env.ok("workflow", "run", "--store", str(alternate), "--run-id", "7", str(workflow))
    before_root_change = env.launches()
    env.refused("run evidence is not available", *args, env=dict(variables, NOKO_RESEARCH_RUNS=str(alternate)))
    require(env.launches() == before_root_change and env.domain() == domain, "changing roots modified research history")

    for mode in ("revoke", "replace", "head"):
        gate = f"run-{mode}"
        env.script({"action": "gate", "key": gate, "text": json.dumps(
            {"answer_markdown": "too late", "cited_doc_keys": [key], "needs_research_drone": False,
             "research_plan": ""})})
        calls = len(env.launches())
        original = grant.with_suffix(".prior")
        prior_run = env.root / "prior-run"
        process = subprocess.Popen([env.binary, *args], env=variables, cwd=env.root / "home",
                                   text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            wait_for_agent(env, process, gate, require)
            if mode == "head":
                prior_run.mkdir(mode=0o700)
                for entry in list(runs.iterdir()):
                    entry.rename(prior_run / entry.name)
                for entry in list(alternate.iterdir()):
                    entry.rename(runs / entry.name)
                actual = json.loads(env.ok("session", "export", "7", "--store", str(runs)).stdout)
                require(actual["workflowId"] == "changedRun" and actual["status"] == "completed", "changed run fixture")
            else:
                grant.rename(original)
                if mode == "replace":
                    grant.write_bytes(saved)
                    grant.chmod(0o600)
            out, err = release_agent(env, process, gate)
            require(process.returncode == 1 and out == "" and "run evidence is not available" in err,
                    f"changed evidence produced output: {out!r} {err!r}")
            require(len(env.launches()) == calls + 1 and env.domain() == domain, "changed evidence published")
        finally:
            if process.poll() is None:
                release_agent(env, process, gate)
            if original.exists():
                original.replace(grant)
            if prior_run.exists():
                for entry in list(runs.iterdir()):
                    entry.rename(alternate / entry.name)
                for entry in list(prior_run.iterdir()):
                    entry.rename(runs / entry.name)



def run_input_limits(env, require, sent_request):
    variables, _, _ = run_evidence(env, require)
    grant = Path(variables["NOKO_RESEARCH_RUN_GRANT"])
    stored_grant = grant.read_bytes()
    runs = Path(variables["NOKO_RESEARCH_RUNS"])
    args = ("research", "ask", "which steps", "--run", "7", "--topic", "ops", "--output", "json")
    before = env.launches()
    head_file = runs / "h-0000000000000007" / "receipt"
    backup = head_file.with_suffix(".prior")
    head_file.rename(backup)
    try:
        env.refused("run evidence is not available", *args, env=variables)
        head_file.write_bytes(b"corrupt receipt")
        head_file.chmod(0o600)
        env.refused("run evidence is not available", *args, env=variables)
    finally:
        backup.replace(head_file)
    require(env.launches() == before, "missing or corrupt run launched")

    def topic_edit(action, revision):
        return env.ok("topic", action, "--store", str(env.root / "topics"), "--bot", "7", "--topic", "topic:ops",
                      "--profile", "local", "--target", "local", "--operation", f"noko.topic.{action}",
                      "--write", "--expected", str(revision))

    topic_edit("pause", 1)
    env.refused("research topic is not available", *args, env=variables)
    topic_edit("resume", 2)
    env.refused("run evidence is not available", *args, env=variables)
    require(env.launches() == before, "paused or changed topic launched")

    def synthetic_run(run_id, plan, *extra):
        wf = env.root / f"fixture-{run_id}.json"
        wf.write_text(json.dumps(plan))
        head = json.loads(env.ok("workflow", "run", "--store", str(runs), "--run-id", str(run_id),
                                 *extra, str(wf)).stdout)
        state = json.loads(env.ok("session", "export", str(run_id), "--store", str(runs)).stdout)
        return head, state

    redacted_id = "sk-RunTurnSynthetic"
    redacted_plan = json.loads((env.root / "only-run.json").read_text())
    redacted_plan["id"] = redacted_id
    redacted_plan["steps"][1]["id"] = redacted_id
    redacted_plan["transitions"][0]["target"]["toStepId"] = redacted_id
    head, state = synthetic_run(8, redacted_plan)
    require(state["workflowId"] == redacted_id, "fixture did not retain a redactable identifier")
    np = bind_run(env, runs, 8, head, 3)
    identity = runs.stat()
    projection = json.dumps({"runId": "8", "revision": head["revision"], "workflowId": "[REDACTED]",
                             "status": "completed", "steps": [
                                 {"status": "completed", "stepId": step} for step in ("first", "[REDACTED]")]},
                            separators=(",", ":"))
    fields = ("run:v1", "7", "topic:ops", str(identity.st_dev), str(identity.st_ino), "8",
              head["revision"], head["digest"], projection)
    framed = b"".join(len(part).to_bytes(8, "big") + part for part in (value.encode() for value in fields))
    key = f"run:v1:8:{head['revision']}:{head['digest']}:{hashlib.sha256(framed).hexdigest()}"
    env.answer("redacted", cited=[key])
    reply = env.ok("research", "ask", "evidence", "--topic", "ops", "--run", "8", "--output", "json", env=np)
    launch = env.launches()[-1]
    prompt = sent_request(launch["stdin"])
    require(prompt["snippets"] == [{"doc_key": key, "text": projection}] and redacted_id not in reply.stdout
            and "NOKO_RESEARCH_RUN_GRANT" not in launch["env"], "identifier or grant leaked to agent")

    def fanout_plan(groups, parked):
        start = "first"
        plan = {"format": "noko-local-v1", "id": "runBounds", "entryStepId": start,
                "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
                          {"id": "copy", "kind": "pass"},
                          {"id": "agent", "kind": "agent"}],
                "steps": [{"id": start, "nodeId": "seed"}], "transitions": []}
        for group in range(groups):
            worker, join = f"worker{group:02d}" + "w" * 119, f"join{group:02d}" + "j" * 121
            plan["steps"] += [{"id": worker, "nodeId": "agent" if parked else "copy"},
                              {"id": join, "nodeId": "copy"}]
            fanout = {"items": ["x"] * (2 if parked else 8), "concurrency": 1 if parked else 2}
            if parked:
                fanout["question"] = {"item": 1, "prompt": "Continue?", "response": "boolean"}
            plan["transitions"].append({"fromStepId": start, "target":
                                        {"kind": "fanout", "targetStepId": worker, "joinStepId": join,
                                         "fanoutDecl": fanout}})
            start = join
        if not parked:
            plan["nodes"].pop()
        return plan

    model_config = (env.root / "home" / ".noko" / "nokoapp" / "models.conf").read_text().splitlines()
    model = next(line.removeprefix("user=") for line in model_config if line.startswith("user="))
    launch = ("--authorize-launch", "--claude", str(env.agent), "--workdir", str(env.root / "cwd"),
              "--home", str(env.root / "agenthome"), "--model", model)
    head, state = synthetic_run(9, fanout_plan(1, True), *launch)
    require(state["status"] == "suspended", f"parked run positive control {state}")
    before = env.launches()
    nv = bind_run(env, runs, 9, head, 3)
    env.refused("run evidence is not available", "research", "ask", "which steps", "--run", "9", "--topic", "ops", env=nv)

    head, state = synthetic_run(10, fanout_plan(24, False), "--max-steps", "256")
    require(state["status"] == "completed" and len(json.dumps(state["executions"], separators=(",", ":"))) > 32768,
            "oversize report positive control")
    nv = bind_run(env, runs, 10, head, 3)
    env.refused("run evidence is not available", "research", "ask", "which steps", "--run", "10", "--topic", "ops", env=nv)
    require(env.launches() == before, "parked or oversize evidence launched")
    grant.write_bytes(stored_grant)



def conversation_cancel_late_reply(env, require):
    first = env.ask("research", "first")["thread_ref"]
    second = env.ask("research", "second")["thread_ref"]
    answer = json.dumps({"answer_markdown": "late", "cited_doc_keys": [],
                         "needs_research_drone": False, "research_plan": ""})
    children = []
    pids = []
    try:
        for thread, key in ((first, "first"), (second, "second")):
            env.script({"action": "gate", "key": key, "text": answer})
            process = subprocess.Popen([env.binary, "research", "held", "--thread", thread],
                                       env=env.variables(), cwd=env.root / "home", text=True,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            children.append(process)
            pids.append(wait_for_agent(env, process, key, require))
        print("two independent live answers positive control passed", flush=True)
        def outstanding(thread):
            value = json.loads(env.ok("research", "--pending", thread).stdout)
            require(len(value["attempts"]) == 1, f"one active attempt: {value}")
            return value["attempts"][0]
        one, two = outstanding(first), outstanding(second)
        require(one != two, "attempt IDs collided")
        env.refused("not found", "research", "--cancel", first, "--attempt", two)
        cancelled = env.ok("research", "--cancel", first, "--attempt", one).stdout
        out, err = children[0].communicate(timeout=10)
        require(children[0].returncode == 1 and out == "" and "cancelled" in err, f"cancelled process {out} {err}")
        try:
            os.kill(pids[0], 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("cancel did not reap its agent")
        require(children[1].poll() is None, "unrelated answer stopped")
        (env.root / "agenthome" / "release-second").write_text("")
        children[1].communicate(timeout=15)
        require(children[1].returncode == 0, "unrelated answer failed")
        require(env.ok("research", "--cancel", first, "--attempt", one).stdout == cancelled, "lost cancel receipt")
        require(len(env.show(first)["turns"]) == 2 and len(env.show(second)["turns"]) == 4, "publication after cancel")
    finally:
        for process, key in zip(children, ("first", "second")):
            if process.poll() is None:
                release_agent(env, process, key)


def conversation_remove_receipt(env, require):
    ref = env.ask("research", "archive this")["thread_ref"]
    neighbor = env.ask("research", "retain this")["thread_ref"]
    second = env.ask("research", "retain this too")["thread_ref"]
    env.ok("research", "close", ref)
    env.ok("research", "promote", ref, "--title", "retained link")
    pre_page = json.loads(env.ok("research", "--list", "--limit", "1").stdout)
    prior = env.receipts()
    history = env.domain()
    require(env.show(ref)["status"] == "Closed", "closed history positive control")
    print("closed history positive control passed", flush=True)
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        lost = subprocess.run([env.binary, "research", "--remove", ref], env=env.variables(),
                              cwd=env.root / "home", stdout=write_end, stderr=subprocess.PIPE, timeout=30)
    finally:
        os.close(write_end)
    require(lost.returncode == 1, "remove reported success after losing its reply")
    result = env.ok("research", "--remove", ref)
    require(env.ok("research", "--remove", ref).stdout == result.stdout, "remove did not replay its decision")
    env.refused("not found", "research", "show", ref)
    env.refused("research page changed", "research", "--list", "--limit", "1", "--cursor", pre_page["next_cursor"])
    first = json.loads(env.ok("research", "--list", "--limit", "1").stdout)
    last = json.loads(env.ok("research", "--list", "--limit", "1", "--cursor", first["next_cursor"]).stdout)
    visible = first["threads"] + last["threads"]
    require([row["thread_ref"] for row in visible] == sorted((neighbor, second))
            and last["next_cursor"] is None, "tombstone visible after reopen")
    require(env.receipts()[:-1] == prior and env.domain() == history, "removal discarded durable history")
    env.refused("not found", "research", "ask", "late", "--thread", ref)
    env.refused("not found", "research", "close", ref)
    env.refused("not found", "research", "promote", ref, "--title", "late")
    require(env.domain() == history, "hidden conversation changed")
