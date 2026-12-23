#!/usr/bin/env python3
"""Acceptance for `noko session export`, `logs` and `monitor`.

    .raven/raven builds run -- python -B tests/session_reports/check.py BINARY READER [BINARY READER ...]

BINARY is a freshly built `noko` and READER the independent public consumer
built the same way. Every run is created by the real executable in a private
store below RAVEN_RUN_DIR. Agent runs use the synthetic local provider. The
expected bytes are serialized here from the pinned Rust snapshot shape
restricted to the fields the native journal persists. Every read must leave
the store inventory, contents and metadata unchanged. Stdlib only.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

SENTINEL = "CANARY-REPORT-PROMPT-51c2"
RECENT = 20  # backend events kept for one attempt
PROVIDER = (ROOT / "tests" / "run_progress" / "provider.py").read_text()
USAGE = {
    "export": "usage: noko session export ID --store ROOT [--output json]\n",
    "logs": "usage: noko session logs ID --store ROOT [--output json]\n",
    "monitor": "usage: noko session monitor --store ROOT [--workflow ID] [--max-output-age-seconds S] [--timeout-seconds T] [--output json|text]\n",
}
INSPECT_UNSUPPORTED = ["--message-json", "--message-file", "--prompt-variant", "--continue-session", "--resume-step-exec", "--follow"]
MONITOR_UNSUPPORTED = ["--scope", "--working-dir", "--scheduler-max-silence-seconds", "--event-source", "--require-app", "--app-profile"]

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="session-reports.", dir=run_dir(ROOT))))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME), "XDG_DATA_HOME": str(HOME),
       "XDG_STATE_HOME": str(HOME), "XDG_CACHE_HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
CHECKED = [0]
FAILURES = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def cli(binary, args, timeout=90):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_mode, st.st_ino, st.st_mtime_ns)
            else:
                seen[rel] = ("file", st.st_mode, st.st_ino, st.st_mtime_ns, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def read(binary, store, args):
    """One report read. The store must not change and no private text may leak."""
    before = tree(store) if store.is_dir() else None
    code, out, err = cli(binary, ["session", *args, "--store", store])
    check((tree(store) if store.is_dir() else None) == before, f"{args}: the store changed")
    check(SENTINEL not in out + err and str(RUN) not in out + err, f"{args}: private text leaked")
    return code, out, err


def line(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n"


def snapshot(sid, workflow, status, executions):
    return {"sessionId": str(sid), "rootSessionId": str(sid), "parentSessionId": None, "workflowId": workflow,
            "status": status, "executions": [{"stepId": s, "status": v} for s, v in executions]}


def entry(snap, stale):
    progress = {"sessionId": snap["sessionId"], "parentSessionId": None, "workflowId": snap["workflowId"],
                "status": snap["status"], "newExecutionCount": len(snap["executions"]), "latestBackendEventAgeMs": None}
    return {"sessionId": snap["sessionId"], "workflowId": snap["workflowId"], "stale": stale, "progress": progress}


def kinds(*names):
    return [{"kind": name} for name in names]


def literal_workflow(name, first, second):
    return {"format": "noko-local-v1", "id": name, "entryStepId": first,
            "nodes": [{"id": "seed", "kind": "literal", "text": SENTINEL}, {"id": "copy", "kind": "pass"}],
            "steps": [{"id": first, "nodeId": "seed"}, {"id": second, "nodeId": "copy"}],
            "transitions": [{"fromStepId": first, "target": {"kind": "local", "toStepId": second}}]}


def fail_workflow(name):
    wf = literal_workflow(name, "a", "b")
    wf["nodes"][1] = {"id": "copy", "kind": "fail"}
    return wf


def agent_workflow(name):
    wf = literal_workflow(name, "start", "ask")
    wf["nodes"][1] = {"id": "copy", "kind": "agent"}
    return wf


def question_workflow(name):
    decl = {"items": ["left", "right"], "concurrency": 1,
            "question": {"item": 1, "prompt": SENTINEL, "response": "boolean"}}
    return {"format": "noko-local-v1", "id": name, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each",
                                                              "joinStepId": "end", "fanoutDecl": decl}}]}


class Suite:
    def __init__(self, binary, reader):
        self.binary, self.reader = binary, reader
        self.dir = Path(tempfile.mkdtemp(prefix=f"suite-{binary.parent.name}.", dir=RUN))

    def private(self, name):
        path = self.dir / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def workflow(self, name, body):
        path = self.dir / f"{name}.json"
        path.write_text(json.dumps(body))
        return path

    def run(self, store, sid, body, extra=(), expect=0):
        wf = self.workflow(f"wf-{sid}-{store.name}", body)
        code, _, err = cli(self.binary, ["workflow", "run", "--store", store, "--run-id", sid, *extra, wf])
        check(code == expect, f"run {sid}: exit {code} {err!r}")

    def grant(self, name, plan):
        rec, wd, home, bindir = (self.private(f"{name}-{n}") for n in ("record", "wd", "home", "bin"))
        exe = bindir / "claude"
        exe.write_text(f"#!{sys.executable}\n" + PROVIDER.replace("__RECORD__", str(rec)))
        exe.chmod(0o755)
        (rec / "plan-default").write_text(plan)
        return rec, ["--authorize-launch", "--claude", exe, "--workdir", wd, "--home", home, "--model", "m-1"]

    def expect_session(self, store, snap, logs=()):
        sid = snap["sessionId"]
        code, out, err = read(self.binary, store, ["export", sid])
        check((code, out, err) == (0, line(snap), ""), f"export {sid}: {code} {out!r} {err!r} want {line(snap)!r}")
        self.expect_logs(store, sid, logs)

    def expect_logs(self, store, sid, rows):
        want = line({"logs": list(rows)})
        for extra in ([], ["--output", "json"]):
            code, out, err = read(self.binary, store, ["logs", sid, *extra])
            check((code, out, err) == (0, want, ""), f"logs {sid} {extra}: {code} {out!r} {err!r} want {want!r}")

    def expect_monitor(self, store, snaps, extra=(), stale=False):
        entries = [entry(s, stale) for s in snaps]
        code, out, err = read(self.binary, store, ["monitor", *extra])
        check((code, out, err) == (0, line({"sessions": entries}), ""), f"monitor {extra}: {code} {out!r} {err!r}")
        code, out, err = read(self.binary, store, ["monitor", "--output=text", *extra])
        check((code, out, err) == (0, "".join(map(line, entries)), ""), f"monitor text {extra}: {code} {out!r} {err!r}")

    def refused(self, store, args, reason):
        code, out, err = read(self.binary, store, args)
        check((code, out, err) == (1, "", f"noko session: error: {reason}\n"), f"{args}: want {reason}, got {code} {out!r} {err!r}")

    def grammar(self):
        store = self.private("grammar")
        self.expect_monitor(store, [])
        for action, options in (("export", INSPECT_UNSUPPORTED), ("logs", INSPECT_UNSUPPORTED), ("monitor", MONITOR_UNSUPPORTED)):
            code, out, err = cli(self.binary, ["session", action, "--help"])
            want = USAGE[action] + "unsupported: " + " ".join(options) + "\n"
            check((code, out, err) == (0, want, ""), f"help {action}: {code} {out!r} {err!r}")
            head = [action] if action == "monitor" else [action, "7"]
            for option in options:
                code, out, err = read(self.binary, store, [*head, option])
                check((code, out, err) == (2, "", "noko session: error: unsupported option\n" + USAGE[action]),
                      f"{action} {option}: {code} {out!r} {err!r}")
        for args in (["export"], ["export", "07"], ["logs", "7", "8"], ["monitor", "7"],
                     ["monitor", "--event-root", "x"], ["monitor", "--session-store", "x"],
                     ["monitor", "--timeout-seconds", "0"], ["monitor", "--timeout-seconds", "301"],
                     ["monitor", "--max-output-age-seconds", "9223372036854775808"], ["monitor", "--workflow="]):
            code, out, err = read(self.binary, store, args)
            check((code, out, err) == (2, "", USAGE[args[0]]), f"usage {args}: {code} {out!r} {err!r}")
        # read() appends --store, so these also cover option collisions and a second store.
        for args in (["export", "7", "--store", store], ["export", "7", "--bogus"], ["export", "7", "--workflow", "w"],
                     ["export", "7", "--output", "text"], ["logs", "18446744073709551616"],
                     ["monitor", "--workflow"], ["monitor", "--output"]):
            code, out, err = read(self.binary, store, args)
            check((code, out, err) == (2, "", USAGE[args[0]]), f"usage {args}: {code} {out!r} {err!r}")
        code, out, err = cli(self.binary, ["session", "monitor", "-h"])
        check(code == 0 and out.startswith(USAGE["monitor"]) and err == "", f"short help: {code} {out!r} {err!r}")
        for timeout in ("1", "300"):
            code, out, _ = read(self.binary, store, ["monitor", "--timeout-seconds", timeout])
            check((code, out) == (0, '{"sessions":[]}\n'), f"timeout {timeout}")
        self.refused(self.dir / "absent", ["monitor"], "evidence missing")
        check(not (self.dir / "absent").exists(), "an absent root was created")
        self.refused(store, ["export", "7"], "evidence missing")

    def multiple(self):
        store = self.private("multi")
        self.run(store, 10, literal_workflow("alpha", "one", "two"))
        only = snapshot(10, "alpha", "completed", [("one", "completed"), ("two", "completed")])
        self.expect_session(store, only)
        self.expect_monitor(store, [only])
        self.run(store, 2, fail_workflow("beta"), expect=1)
        failed = snapshot(2, "beta", "failed", [("a", "completed"), ("b", "failed")])
        self.expect_session(store, failed)
        self.expect_session(store, only)
        (store / "notes.txt").write_text("not a session")
        os.mkdir(store / "h-backup", 0o700)
        for _ in range(2):
            self.expect_monitor(store, [failed, only])
        self.expect_monitor(store, [only], ["--workflow", "alpha"])
        self.expect_monitor(store, [failed], ["--workflow=beta"])
        self.expect_monitor(store, [], ["--workflow", "alph"])
        self.expect_monitor(store, [failed, only], ["--max-output-age-seconds", "0"], stale=True)
        self.expect_monitor(store, [failed, only], ["--max-output-age-seconds", "9223372036854775807"], stale=True)

        code, out, _ = cli(self.reader, [store])
        check((code, out) == (0, line({"sessions": [entry(failed, False), entry(only, False)]})), f"public reader: {code} {out!r}")
        code, out, _ = cli(self.binary, ["session", "status", "10", "--store", store])
        check(code == 0 and out.startswith("sessionId: 10\n"), "session status is retained")

        r, w = os.pipe()
        os.close(r)
        p = subprocess.run([str(self.binary), "session", "export", "10", "--store", str(store)], stdin=subprocess.DEVNULL,
                           stdout=w, stderr=subprocess.PIPE, env=ENV, cwd=RUN, timeout=60)
        os.close(w)
        check((p.returncode, p.stderr) == (1, b"noko session: error: write failed\n"), f"broken output: {p.returncode} {p.stderr!r}")
        self.damage(store, only, failed)

    def damage(self, store, only, failed):
        """Damage one fixture file at a time, require refusal, restore, require the report."""
        host = store / "h-000000000000000a"
        journal = store / "000000000000000a"
        receipt, source = host / "receipt", host / "source"

        def refuse_all(label):
            for args in (["export", "10"], ["logs", "10"], ["monitor"], ["monitor", "--workflow", "beta"]):
                code, out, err = read(self.binary, store, args)
                check(code == 1 and out == "" and err.startswith("noko session: error: "), f"{label} {args}: {code} {out!r} {err!r}")

        def restored():
            self.expect_session(store, only)
            self.expect_monitor(store, [failed, only])

        os.chmod(receipt, 0o640)
        self.refused(store, ["export", "10"], "store policy refused")
        refuse_all("receipt mode")
        os.chmod(receipt, 0o600)
        restored()
        for path in (receipt, source, host / "binding"):
            original = path.read_bytes()
            for label, data in (("truncated", original[:-1]), ("changed", original[:-1] + bytes([original[-1] ^ 1]))):
                path.write_bytes(data)
                refuse_all(f"{path.name} {label}")
                path.write_bytes(original)
                restored()
        kept = self.dir / "kept-receipt"
        os.rename(receipt, kept)
        os.symlink(kept, receipt)
        refuse_all("receipt link")
        os.unlink(receipt)
        refuse_all("receipt missing")
        os.rename(kept, receipt)
        restored()
        os.rename(journal, self.dir / "kept-journal")
        refuse_all("journal missing")
        os.rename(self.dir / "kept-journal", journal)
        restored()
        os.rename(host, self.dir / "kept-host")
        refuse_all("orphan journal")
        os.rename(self.dir / "kept-host", host)
        restored()

    def agents(self):
        store = self.private("agents")
        _, grant = self.grant("done", "result ok\n")
        self.run(store, 3, agent_workflow("solo"), grant)
        done = snapshot(3, "solo", "completed", [("start", "completed"), ("ask", "completed")])
        self.expect_session(store, done)

        _, grant = self.grant("watched", "delta ok\neffect\nresult ok\n")
        self.run(store, 4, agent_workflow("watched"), ["--max-steps", 4, "--deadline-ms", 60000, *grant,
                                                       "--stall-seconds", 3, "--max-replacements", 1])
        watched = snapshot(4, "watched", "completed", [("start", "completed"), ("ask", "completed")])
        # The monitored run recorded its backend events. The literal step has none.
        self.expect_session(store, watched, [kinds("output", "usage", "snapshot")])

        _, grant = self.grant("asked", "result ok\n")
        self.run(store, 5, question_workflow("asked"), grant)
        parked = snapshot(5, "asked", "suspended", [("start", "completed"), ("each", "completed")])
        self.expect_session(store, parked)

        # A killed host leaves a dispatched attempt on a nonterminal head.
        record, grant = self.grant("cut", "hang 8\n")
        wf = self.workflow("cut", agent_workflow("cut"))
        host = subprocess.Popen([str(self.binary), "workflow", "run", "--store", str(store), "--run-id", "6",
                                 *map(str, grant), str(wf)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=ENV, cwd=RUN)
        limit = time.monotonic() + 30
        while not (record / "launches.log").exists() and time.monotonic() < limit and host.poll() is None:
            time.sleep(0.05)
        launched = (record / "launches.log").exists()
        host.kill()
        host.wait()
        check(launched, "the interrupted run never launched")
        cut = snapshot(6, "cut", "running", [("start", "completed"), ("ask", "running")])
        self.expect_session(store, cut)
        self.expect_monitor(store, [done, watched, parked, cut])

        # Grant-free recovery freezes the dispatched attempt as uncertain. The
        # session fails and the execution keeps its last recorded state.
        orphan = json.loads((record / "launches.log").read_text().splitlines()[0])["pid"] if launched else None
        limit = time.monotonic() + 30
        while orphan is not None and time.monotonic() < limit:
            try:
                os.kill(orphan, 0)
            except ProcessLookupError:
                orphan = None
            else:
                time.sleep(0.05)
        check(orphan is None, "the orphaned synthetic provider did not exit")
        cli(self.binary, ["workflow", "resume", "--store", store, "--run-id", 6])
        uncertain = snapshot(6, "cut", "failed", [("start", "completed"), ("ask", "running")])
        self.expect_session(store, uncertain)
        self.expect_monitor(store, [done, watched, parked, uncertain])
        check(len((record / "launches.log").read_text().splitlines()) == 1, "recovery launched again")

        cli(self.binary, ["workflow", "cancel", "--store", store, "--run-id", 5])
        cancelled = snapshot(5, "asked", "cancelled", [("start", "completed"), ("each", "completed")])
        self.expect_session(store, cancelled)

    def monitored(self, name, sid, plans, stall=30):
        """A fresh private store, the synthetic provider plans and the command of one monitored run."""
        store = self.private(name)
        record, grant = self.grant(name, "result ok\n")
        for n, plan in enumerate(plans, 1):
            (record / f"plan-{n}").write_text("".join(step + "\n" for step in plan))
        wf = self.workflow(name, agent_workflow(name))
        command = [str(self.binary), "workflow", "run", "--store", str(store), "--run-id", str(sid),
                   "--max-steps", "4", "--deadline-ms", "60000", *map(str, grant),
                   "--stall-seconds", str(stall), "--max-replacements", "1", str(wf)]
        return store, record, command

    def recorded(self, name, sid, plans, rows, stall=30, launches=1):
        """Record through the production run path, then read with fresh processes."""
        store, record, command = self.monitored(name, sid, plans, stall)
        code, _, err = cli(self.binary, command[1:])
        check(code == 0, f"monitored run {name}: exit {code} {err!r}")
        self.expect_logs(store, sid, rows)
        count = len((record / "launches.log").read_text().splitlines())
        check(count == launches, f"{name}: {count} launches, want {launches}")
        host = store / ("h-%016x" % sid)
        stored = b"".join(p.read_bytes() for p in host.glob("l-*"))
        check(bool(stored) and SENTINEL.encode() not in stored, f"{name}: companions missing or hold private text")
        return store, host

    def events(self):
        self.recorded("classes", 21, [[f"delta {SENTINEL}", "think", "result ok"]],
                      [kinds("output", "other", "usage", "snapshot")])

        # Think, the deltas, usage and the snapshot. Only the last 20 remain.
        for total in (19, 20, 21):
            sent = ["other", *["output"] * (total - 3), "usage", "snapshot"]
            self.recorded(f"limit{total}", 20 + total, [["think", *["delta x"] * (total - 3), "result ok"]],
                          [kinds(*sent[-RECENT:])])

        # A replaced attempt and its successor stay distinct rows.
        self.recorded("replaced", 50, [["think", "sleep 3.0", "result drained"], ["delta ok", "result ok"]],
                      [kinds("other"), kinds("output", "usage", "snapshot")], stall=2, launches=2)

        # A progress record commits the first batch. The second one evicts it.
        sent = [*["output"] * 10, "other", *["output"] * 18, "usage", "snapshot"]
        rows = [kinds(*sent[-RECENT:])]
        store, host = self.recorded(
            "spanning", 51, [[*["delta a"] * 10, "sleep 7", "think", *["delta b"] * 18, "result ok"]], rows, stall=5)
        self.damaged_events(store, host, 51, rows)
        self.open_events()

    def damaged_events(self, store, host, sid, rows):
        companions = sorted(host.glob("l-*"))
        counts = {int.from_bytes(p.read_bytes()[196:200], "little"): p for p in companions}
        if not check(sorted(counts) == [10, RECENT] and len(companions) == 2, f"batches {sorted(counts)}"):
            return
        monitor = read(self.binary, store, ["monitor"])
        export = read(self.binary, store, ["export", sid])
        check(monitor[0] == 0 and export[0] == 0, "reports before damage")

        def refused(reason, what):
            code, out, err = read(self.binary, store, ["logs", sid])
            check((code, out, err) == (1, "", f"noko session: error: {reason}\n"), f"{what}: {code} {out!r} {err!r}")
            # No other report reads a companion.
            check(read(self.binary, store, ["export", sid]) == export, f"{what}: export changed")
            code, _, err = read(self.binary, store, ["monitor"])
            check((code, err) == (0, ""), f"{what}: monitor {code} {err!r}")

        def resealed(data, at, value):
            body = bytearray(data[:-32])
            body[at] = value
            return bytes(body) + hashlib.sha256(body).digest()

        for count, path in counts.items():  # the batch of 10 is entirely evicted
            original = path.read_bytes()
            path.unlink()
            refused("evidence missing", f"removed batch {count}")
            for label, data in (("truncated", original[:-1]), ("extended", original + b"\0"),
                                ("flipped", original[:200] + bytes([original[200] ^ 1]) + original[201:])):
                path.write_bytes(data)
                os.chmod(path, 0o600)
                refused("evidence corrupt", f"{label} batch {count}")
            path.write_bytes(original)
            self.expect_logs(store, sid, rows)

        path = counts[10]
        original = path.read_bytes()
        identity = [(at, original[at] ^ 1, "evidence mixed", what) for at, what in (
            (12, "revision"), (20, "journal"), (52, "commitment"), (84, "run"), (164, "ticket"), (180, "attempt"))]
        grammar = [(8, 2, "version"), (188, 0, "short sequence"), (189, 1, "gapped sequence"), (200, 0, "empty tag"),
                   (200, 6, "unknown tag"), (219, 1, "padding")]
        for at, value, reason, what in [*identity, *((a, v, "evidence corrupt", w) for a, v, w in grammar)]:
            path.write_bytes(resealed(original, at, value))
            refused(reason, f"resealed {what}")
        path.write_bytes(counts[RECENT].read_bytes())
        refused("evidence mixed", "swapped batch")
        path.write_bytes(original)
        self.expect_logs(store, sid, rows)

        r, w = os.pipe()
        os.close(r)
        p = subprocess.run([str(self.binary), "session", "logs", str(sid), "--store", str(store)],
                           stdin=subprocess.DEVNULL, stdout=w, stderr=subprocess.PIPE, env=ENV, cwd=RUN, timeout=60)
        os.close(w)
        check((p.returncode, p.stderr) == (1, b"noko session: error: write failed\n"), f"broken logs output: {p.returncode}")

    def open_events(self):
        """A host killed after its progress record leaves an open attempt with stored events."""
        store, record, command = self.monitored("open", 52, [["delta a", "sleep 12"]], stall=5)
        rows = [kinds("output")]
        host = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=ENV, cwd=RUN)
        seen = False
        limit = time.monotonic() + 30
        while not seen and time.monotonic() < limit and host.poll() is None:
            time.sleep(0.1)
            code, out, _ = cli(self.binary, ["session", "logs", "52", "--store", store])
            seen = code == 0 and out == line({"logs": rows})
        host.kill()
        host.wait()
        check(seen, "the open attempt never showed its events")
        launches = record / "launches.log"
        if launches.exists():
            orphan = json.loads(launches.read_text().splitlines()[0])["pid"]
            limit = time.monotonic() + 30
            while time.monotonic() < limit:
                try:
                    os.kill(orphan, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
        self.expect_session(store, snapshot(52, "open", "running", [("start", "completed"), ("ask", "running")]), rows)

    def related(self):
        """Family runs have no checked report reader and refuse the whole scan."""
        store = self.private("family")
        self.run(store, 1, literal_workflow("plain", "one", "two"))
        parent = self.workflow("parent", {
            "format": "noko-local-v1", "id": "parent", "entryStepId": "a",
            "nodes": [{"id": "lit", "kind": "literal", "text": "seed"}, {"id": "p", "kind": "pass"}],
            "steps": [{"id": "a", "nodeId": "lit"}, {"id": "b", "nodeId": "p"}, {"id": "c", "nodeId": "p"}],
            "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}},
                            {"fromStepId": "b", "target": {"kind": "local", "toStepId": "c"}}]})
        child = self.workflow("child", {
            "format": "noko-local-v1", "id": "child", "entryStepId": "a",
            "nodes": [{"id": "p", "kind": "pass"}, {"id": "lit", "kind": "literal", "text": "child-sink"}],
            "steps": [{"id": "a", "nodeId": "p"}, {"id": "b", "nodeId": "lit"}],
            "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}]})
        code, _, err = cli(self.binary, ["workflow", "run-child", "--store", store, "--run-id", 8, "--max-steps", 6, parent, child])
        check(code == 0, f"family run: {code} {err!r}")
        self.refused(store, ["export", "8"], "evidence unsupported")
        self.refused(store, ["monitor"], "evidence unsupported")
        self.refused(store, ["monitor", "--workflow", "plain"], "evidence unsupported")
        self.expect_session(store, snapshot(1, "plain", "completed", [("one", "completed"), ("two", "completed")]))


def main():
    pairs = [Path(p).resolve() for p in sys.argv[1:]]
    if not pairs or len(pairs) % 2:
        sys.exit("usage: check.py BINARY READER [BINARY READER ...]")
    for binary, reader in zip(pairs[::2], pairs[1::2]):
        suite = Suite(binary, reader)
        suite.grammar()
        suite.multiple()
        suite.agents()
        suite.events()
        suite.related()
    if FAILURES:
        sys.exit(f"{len(FAILURES)} of {CHECKED[0]} session report checks failed")
    print(f"session reports: {CHECKED[0]} checks passed")


if __name__ == "__main__":
    main()
