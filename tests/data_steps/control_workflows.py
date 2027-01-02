"""Stored control action workflows. The harness is tests/data_steps/check.py."""
import subprocess

import control_vectors as cv

MARKER = "data-control-evaluated\n"
OBSERVE = {"RH_OBSERVE_CONTROL_EVAL": "1"}


def assert_success(harness, home, done, steps, outputs):
    cs = harness.cs
    status = cs.view(done)
    rows = status.get("receipts", [])
    keys = [[str(i), str(step), "0", "0", str(i)] for i, step in enumerate(steps, 1)]
    cs.expect(done.returncode == 0 and cs.cause(done) == "succeeded" and [r["key"] for r in rows] == keys,
              "control workflow publishes ordered receipts " + cs.describe(done))
    saved = cs.results(home)
    for row, value in outputs.items():
        text = harness.canonical(value).encode()
        cs.expect(row < len(rows) and rows[row]["output"] == harness.gather_output(text) and text in saved,
                  f"step {steps[row]} publishes exact control bytes {text[:180]!r}")


def project(harness, identity, field):
    return harness.data(identity, "noko/json-compose", {"payload": {"answer": "{{" + field + "}}"}})


def replay(harness, binary, scratch):
    cs = harness.cs
    point = "after_receipt_commit:2"
    for op, config, inputs, want in cv.BASELINE:
        label = op.split("/")[1]
        cases = [harness.literal("seed", harness.canonical(inputs)), harness.data("action", op, config),
                 project(harness, "after", "payload")]
        expected = {1: want, 2: {"answer": want["payload"]}}
        fresh = cs.Home(binary, scratch, label + "-fresh")
        done = harness.run_plan(fresh, harness.write_plan(fresh, cases), env=OBSERVE)
        cs.expect(done.stderr == MARKER, label + " evaluates exactly once " + cs.describe(done))
        assert_success(harness, fresh, done, [0, 1, 2], expected)

        h = cs.Home(binary, scratch, label + "-replay")
        cut = harness.run_plan(h, harness.write_plan(h, cases), env=dict(OBSERVE, RH_CRASH_POINT=point))
        cs.expect(cut.returncode == 42 and cut.stderr == MARKER and not cut.stdout,
                  label + " cuts after its only evaluation " + cs.describe(cut))
        problem = cs.cut_problem(h, point, None)
        cs.expect(problem is None, f"{label} sealed journal: {problem}")
        if cut.returncode != 42 or problem is not None:
            continue
        before = h.snapshot()
        looked = h.call("status", env=OBSERVE)
        status = cs.view(looked)
        action = harness.canonical(want).encode()
        accepted = status.get("receipts", [])
        cs.expect(looked.returncode == 0 and not looked.stderr and h.snapshot() == before and len(accepted) == 2
                  and accepted[-1]["output"] == harness.gather_output(action),
                  label + " accepted receipt remains visible before resume")
        resumed = h.call("resume", env=OBSERVE)
        cs.expect(not resumed.stderr, label + " resumes without evaluating the accepted action")
        assert_success(harness, h, resumed, [0, 1, 2], expected)
        after = h.snapshot()
        prior_blobs = {k: v for k, v in before.items() if "/r-" in k}
        cs.expect(list(prior_blobs.values()) == [action] and all(after.get(k) == v for k, v in prior_blobs.items())
                  and cs.view(resumed).get("receipts", [])[:2] == accepted,
                  label + " replay preserves the action blob and receipt")
        for verb in ("status", "resume"):
            reopened = h.call(verb, env=OBSERVE)
            cs.expect(reopened.returncode == 0 and not reopened.stderr and reopened.stdout == resumed.stdout
                      and h.snapshot() == after, label + " terminal " + verb + " adds no attempt")


def manifest_chains(harness, binary, scratch):
    cs, data, literal = harness.cs, harness.data, harness.literal
    a, b = cv.entry("a"), cv.entry("b", {"v": "new"})
    body = cv.body(b, {"value": "retained"})
    h = cs.Home(binary, scratch, "partition-admit")
    nodes = [literal("seed", harness.canonical({"rows": [a, b]})),
             data("partition", cv.MANIFEST, {"action": "partition", "value": {"entries": "{{rows}}", "availableKeys": ["a"]}}),
             data("admit", cv.MANIFEST, {"action": "admit", "value": {"entries": "{{payload.pending}}", "available": [body]}}),
             project(harness, "after", "payload.records")]
    result = cv.envelope(dict(admitted=[b], records=[body["payload"]], deferred=[], handled=[],
                              unavailableKeys=[], oversizedKeys=[]))
    assert_success(harness, h, harness.run_plan(h, harness.write_plan(h, nodes)), [0, 1, 2, 3],
                   {1: cv.envelope(cv.partition([a], pending=[b])), 2: result, 3: {"answer": [body["payload"]]}})

    h = cs.Home(binary, scratch, "merge-recover")
    context = {"cursor": [3, 1]}
    recovery = dict(entries="{{payload.entries}}", requestedKeys=["a"], returnedKeys=["a"], pendingKeys=[],
                    availableKeys=["a"], unavailableAcknowledgedKeys=["b"], acknowledged=[cv.ack(b)],
                    context=context, expectedContext=context, attemptedKeys=["a"], deferredKeys=[])
    nodes = [literal("seed", harness.canonical({"rows": [a, b]})),
             data("merge", cv.MANIFEST, {"action": "merge", "value": {"entries": "{{rows}}", "current": [a], "retainKeys": ["b"]}}),
             data("recover", cv.MANIFEST, {"action": "recover", "value": recovery}),
             project(harness, "after", "payload.coveredKeys")]
    expected = cv.envelope(dict(retainedPending=[], retainedAcknowledged=[b], coveredKeys=["a"], pendingKeys=[],
                                hasProgress=True))
    assert_success(harness, h, harness.run_plan(h, harness.write_plan(h, nodes)), [0, 1, 2, 3],
                   {1: cv.envelope(dict(entries=[a, b], retainedKeys=["b"])), 2: expected, 3: {"answer": ["a"]}})


def tracker_chains(harness, binary, scratch):
    cases = [
        ("identity-sweep", {"event": {"identity": "one", "token": "t", "accepted": True, "advanced": True}},
         {"event": {"idle": True, "accepted": True}},
         cv.identity(1, known=["one"], excluded=["one"], eligible=["one"], tokens={"one": ["t"]}),
         cv.identity(2, known=["one"], tokens={"one": ["t"]})),
        ("decreasing-counters", {"baseline": {"x": 3}, "event": {"counts": {"x": 2}, "accepted": True}},
         {"event": {"counts": {"x": 1}, "accepted": True}},
         cv.counter(1, {"x": 2}, True), cv.counter(2, {"x": 1}, True)),
        ("round-robin", {"items": [{"id": "one", "eligible": False}, {"id": "two", "eligible": True}]},
         {"items": [{"id": "one", "eligible": False}, {"id": "two", "eligible": True}]},
         cv.robin(1, ["one", "two"], 1, "one", True, "selected"),
         cv.robin(2, ["one", "two"], 0, "two", True, "selected")),
    ]
    for mode, initial, next_config, first, after in cases:
        h = harness.cs.Home(binary, scratch, mode)
        nodes = [harness.literal("seed", "{}"), harness.data("first", cv.TRACKER, dict(mode=mode, **initial)),
                 harness.data("next", cv.TRACKER, dict(mode=mode, state="{{payload.state}}", **next_config)),
                 project(harness, "after", "payload.count")]
        assert_success(harness, h, harness.run_plan(h, harness.write_plan(h, nodes)), [0, 1, 2, 3],
                       {1: first, 2: after, 3: {"answer": 2}})


def branches(harness, binary, scratch):
    for yes in (True, False):
        word = "hey, go!" if yes else "go"
        expected = (cv.utterance(word, "heygo", "go", "go", "hey", required=True) if yes else
                    cv.utterance(word, "go", "", "", required=True))
        cases = [(cv.UTTERANCE, {"options": {"text": "{{word}}", "wakePhrases": ["hey"]}}, {"word": word},
                  "when.freeform", expected)]
        scheduled = "2026-01-01T00:00:00Z" if yes else "2026-01-01T00:01:00Z"
        local_end = "00:00" if yes else "00:01"
        cases.append((cv.TIME, {}, dict(cv.SCHEDULED, scheduledAt=scheduled), "payload.shouldAnnounce",
                      cv.time_signal(scheduled[:-1] + ".000Z", "UTC", "2026-01-01 " + local_end, 5, yes)))
        for op, config, inputs, field, want in cases:
            h = harness.cs.Home(binary, scratch, "control-branch")
            data = harness.data
            nodes = [harness.literal("seed", harness.canonical(inputs)), data("action", op, config),
                     project(harness, "project", field), data("yes", "noko/json-compose", {"payload": {"selected": "yes"}}),
                     data("no", "noko/json-compose", {"payload": {"selected": "no"}})]
            transitions = harness.chain(nodes[:3]) + [
                {"fromStepId": "project", "target": {"kind": "local", "toStepId": "yes", "equals": '{"answer":true}'}},
                {"fromStepId": "project", "target": {"kind": "local", "toStepId": "no", "otherwise": True}},
            ]
            answer = {"selected": "yes" if yes else "no"}
            done = harness.run_plan(h, harness.write_plan(h, nodes, transitions))
            assert_success(harness, h, done, [0, 1, 2, 3 if yes else 4], {1: want, 2: {"answer": yes}, 3: answer})


def control_failures(harness, binary, scratch):
    cs = harness.cs
    bad_value = dict(entries=[cv.entry("a"), cv.entry("a", version="v2")], availableKeys=[])
    cfg = dict(action="partition", value=bad_value)
    cases = [
        (cv.MANIFEST, cfg), (cv.UTTERANCE, {"options": {"text": "{{secret}}", "wakePhrases": 1}}),
        (cv.TRACKER, {"mode": "round-robin", "items": "{{items}}", "maximumTurns": 0}),
        (cv.TIME, {"intervalMinutes": "{{secret}}"}), ("noko/unknown-control", {}),
    ]
    for op, config in cases:
        h = cs.Home(binary, scratch, "invalid-config")
        before = h.snapshot()
        done = harness.run_plan(h, harness.write_plan(h, [harness.literal("s", "{}"), harness.data("bad", op, config)]))
        cs.expect(done.returncode != 0 and h.snapshot() == before, f"{op} refuses invalid literal before store " + cs.describe(done))
    for op, config, inputs, reason in (
            (cv.MANIFEST, {"action": "partition", "value": "{{input}}"}, bad_value, "identity"),
            (cv.UTTERANCE, {"options": "{{input}}"}, {"text": harness.MARKER}, "config"),
            (cv.TRACKER, {"mode": "round-robin", "items": "{{items}}"}, {"items": harness.MARKER}, "shape"),
            (cv.TIME, {}, dict(cv.SCHEDULED, timezone=harness.MARKER), "input")):
        h = cs.Home(binary, scratch, "invalid-runtime")
        nodes = [harness.literal("s", harness.canonical(inputs)), harness.data("bad", op, config)]
        done = harness.run_plan(h, harness.write_plan(h, nodes))
        fixed = {"status": "failed", "op": op, "reason": reason}
        status = cs.view(done)
        failure = (status.get("stepFailures") or [{}])[0].get("result")
        cs.expect(done.returncode == 1 and cs.cause(done) == "failed" and failure == fixed
                  and harness.MARKER not in done.stdout + done.stderr,
                  f"{op} refuses rendered input with fixed evidence " + cs.describe(done))


def host_limits(harness, binary, scratch):
    cs = harness.cs
    for bound in (4096, 65536):
        wave = bound == 4096
        def output(text):
            if wave:
                return cv.utterance("x", "x", "x", "x", context=text)
            return cv.envelope(cv.partition([cv.entry("a", text)]))

        overhead = len(harness.canonical(output("")).encode())
        for extra in (0, 1):
            h = cs.Home(binary, scratch, "control-output-bound")
            text = "v" * (bound + extra - overhead)
            seed = harness.literal("seed", "{}")
            if wave:
                op = cv.UTTERANCE
                cfg = {"options": {"text": "x", "requireWakePhrase": False}, "context": text}
            else:
                op = cv.MANIFEST
                cfg = {"action": "partition", "value": {"entries": [cv.entry("a", text)], "availableKeys": ["a"]}}
            worker = harness.data("action", op, cfg)
            nodes = [seed, worker]
            transitions = None
            if wave:
                nodes.append({"id": "join", "kind": "pass"})
                transitions = [{"fromStepId": "seed", "target": {"kind": "fanout", "targetStepId": "action",
                                "joinStepId": "join", "fanoutDecl": {"items": ["{}"], "concurrency": 1}}}]
            done = harness.run_plan(h, harness.write_plan(h, nodes, transitions))
            raw = harness.canonical(output(text)).encode()
            cs.expect(len(raw) == bound + extra, "control boundary fixture has the requested byte count")
            rows = cs.view(done).get("receipts", [])
            if extra:
                failures = cs.view(done).get("stepFailures") or [{}]
                cs.expect(done.returncode == 1 and cs.cause(done) == "failed" and raw not in cs.results(h) and
                          failures[0].get("result") == {"status": "failed", "op": op, "reason": "limit"},
                          f"host rejects {bound + extra} control output bytes " + cs.describe(done))
            else:
                cs.expect(done.returncode == 0 and cs.cause(done) == "succeeded" and len(rows) == (3 if wave else 2)
                          and rows[1]["output"] == harness.gather_output(raw) and raw in cs.results(h),
                          f"host stores the receipt for exactly {bound} control output bytes " + cs.describe(done))


def validate(harness, h):
    cs, data = harness.cs, harness.data
    def call(*args):
        return subprocess.run([h.binary, "workflow", *args], env=h.env(None), cwd=h.root, capture_output=True,
                              text=True, timeout=harness.TIMEOUT, stdin=subprocess.DEVNULL)

    for op, config, inputs, _ in cv.BASELINE:
        plan = harness.write_plan(h, [harness.literal("seed", harness.canonical(inputs)), data("action", op, config)])
        response = call("validate", "--check-agent", "--file", plan)
        cs.expect(response.returncode == 0 and cs.view(response).get("stepKinds") ==
                  [{"node": "action", "kind": "data", "op": op}], f"workflow validate registers {op} " + cs.describe(response))
        response = call("run", "--file", plan)
        cs.expect(response.returncode != 0 and "Admission Denied Kind" in response.stderr and not h.snapshot(),
                  f"no-store workflow refuses {op} " + cs.describe(response))
