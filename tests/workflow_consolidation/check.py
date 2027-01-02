"""Workflow consolidation on real noko binaries with synthetic fixtures.

usage: check.py DEBUG_BINARY SPEED_BINARY PROBE_BINARY CONSUMER_BINARY

PROBE_BINARY is built with NOKO_CATALOG_DURABILITY_PROBE and is used only for
process interruption cuts. Every child is a bounded foreground process. Servers
are loopback children with a stdin token. All files live in a fresh private run
directory and only that directory is removed.
"""
import fcntl
import hashlib
import json
import os
import select
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "catalog_admission"))
from acceptance.harness import Fixture  # noqa: E402
from fixture_fds import fd_env  # noqa: E402
import check_link  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

CUTS = ("consolidate-before-begin-v1", "consolidate-after-replacement-v1", "consolidate-between-sources-v1",
        "consolidate-before-receipt-v1", "consolidate-after-receipt-v1", "consolidate-before-commit-v1",
        "consolidate-after-commit-v1")


def plan(workflow, text):
    return json.dumps({"format": "noko-local-v1", "id": workflow, "entryStepId": "s",
                       "nodes": [{"id": "n", "kind": "literal", "text": text}],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}, separators=(",", ":")).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def rows(fx, query):
    with sqlite3.connect((fx.store / "catalog.sqlite").as_uri() + "?mode=ro", uri=True, timeout=5) as db:
        return db.execute(query).fetchall()


def tables(state):
    return dict(state)


class World:
    """One private catalog seeded through the real catalog CLI."""

    def __init__(self, binary, job, names):
        self.fx = Fixture(str(binary), job)
        self.binary = str(binary)
        self.texts, self.heads = {}, {}
        self.fx.cli("init")
        for name in names:
            self.add(name, f"text of {name} {job.name}")

    def add(self, name, text):
        data = plan(name, text)
        self.fx.write(name + ".json", data)
        receipt = self.fx.change("import", name, name + ".json")
        self.texts[name], self.heads[name] = data, receipt["snapshots"][0]

    def replacement(self, name, text, file=None):
        data = plan(name, text)
        self.fx.write(file or name + ".json", data)
        return data

    def argv(self, sources, file, request, output="json"):
        out = ["consolidate"]
        for name in sources:
            out += ["--source", name, "--source-origin", f"{name}={self.heads.get(name, self.fake(name))}"]
        return out + ["--replacement", file, "--retire", "deactivate", "--request", request, "--output", output]

    def fake(self, name):
        authority = next(iter(self.heads.values())).split("/")[0]
        return f"{authority}/{name}/1"

    def consolidate(self, sources, file, request, output="json"):
        return self.fx.run(*self.argv(sources, file, request, output))

    def refused(self, args, code=1):
        before = self.fx.state()
        done = self.fx.run(*args)
        assert done.returncode == code and done.stdout == b"", (args, done.returncode, done.stdout, done.stderr)
        assert self.fx.state() == before, ("refusal changed the catalog", args)
        for data in self.texts.values():
            assert data not in done.stderr
        return done.stderr

    def close(self):
        self.fx.close()


def verify_commit(world, before, sources, replacement, new_id, active, consumer):
    """Independent comparison of the whole committed transition."""
    fx = world.fx
    old, new = tables(before), tables(fx.state())
    for name in ("history", "content", "receipts", "receipt_items"):
        assert set(old[name]) <= set(new[name]), ("prior rows changed", name)
    added = len(sources) + 1
    assert len(new["history"]) == len(old["history"]) + added
    assert len(new["content"]) == len(old["content"]) + added
    assert len(new["receipts"]) == len(old["receipts"]) + 1
    assert len(new["receipt_items"]) == len(old["receipt_items"]) + added
    # meta columns are singleton, authority, version and high water.
    high_before = old["meta"][0][3]
    assert rows(fx, "SELECT version, high_water FROM meta") == [(2, high_before + 1)]
    commit = high_before + 1
    assert rows(fx, f"SELECT count(DISTINCT commit_id), count(*) FROM history WHERE commit_id={commit}") == [(1, added)]
    touched = set(sources) | {new_id}
    assert {r for r in old["heads"] if r[0] not in touched} <= set(new["heads"]), "unrelated head changed"
    ordinals = dict(rows(fx, "SELECT id, ordinal FROM heads"))
    for row in old["heads"]:
        assert ordinals[row[0]] == row[2], "ordinal changed"
    assert ordinals[new_id] == max(r[2] for r in old["heads"]) + 1
    wanted = [f"{new_id}:1"]
    for name in sources:
        wanted += [f"{name}:1", f"{name}:2"]
    done = subprocess.run([str(consumer), str(fx.job / "config"), str(fx.store), *wanted],
                          env=fx.env, capture_output=True, timeout=30)
    assert done.returncode == 0, done.stderr
    facts = {f"{p[0]}:{p[1]}": p[2:] for p in (line.split() for line in done.stdout.decode().splitlines())}
    assert facts[f"{new_id}:1"] == [str(active).lower(), "Replacement", str(commit), sha(replacement)]
    for name in sources:
        assert facts[f"{name}:1"][:2] == ["true", "Ordinary"]
        assert facts[f"{name}:2"] == ["false", "Retired", str(commit), sha(world.texts[name])]
        assert fx.cli("export", name) == world.texts[name], "source content changed"
    assert fx.cli("export", new_id) == replacement
    return commit


def cli_cases(binary, job, consumer):
    world = World(binary, job, ["alpha", "bravo", "charlie"])
    fx = world.fx
    try:
        data = world.replacement("merged", f"merged {job.name}")
        request = fx.next_key()
        assert fx.cli("run", "alpha", "--expected", world.heads["alpha"]).strip() == f"text of alpha {job.name}".encode()
        base = world.argv(["bravo", "alpha"], "merged.json", request)
        # Usage errors exit 2 before any file or store is touched.
        for bad in (base + ["--retire", "delete"], base + ["--force", "x"], base[:-4], base + ["trailing"],
                    ["consolidate", "--source", "alpha"],
                    [a if a != "deactivate" else "delete" for a in base],
                    [a if a != "merged.json" else "-" for a in base]):
            world.refused(bad, code=2)
        # Operational refusals keep the complete prior state.
        current = dict(world.heads)
        world.heads["alpha"] = current["alpha"][:-1] + "2"
        assert b"Conflict" in world.refused(world.argv(["bravo", "alpha"], "merged.json", fx.next_key()))
        world.heads = current
        world.refused(world.argv(["alpha", "delta"], "merged.json", fx.next_key()))
        world.replacement("alpha", "overlap", "overlap.json")
        world.refused(world.argv(["alpha", "bravo"], "overlap.json", fx.next_key()))
        world.replacement("charlie", "reserved", "reserved.json")
        assert b"Reserved" in world.refused(world.argv(["alpha", "bravo"], "reserved.json", fx.next_key()))
        fx.write("bad.json", b"{")
        world.refused(world.argv(["alpha", "bravo"], "bad.json", fx.next_key()))
        world.refused(world.argv(["alpha", "bravo"], "absent.json", fx.next_key()))
        before = fx.state()
        done = fx.run(*base)
        assert done.returncode == 0, done.stderr
        result = json.loads(done.stdout)
        assert list(result) == sorted(result)
        assert result["id"] == result["workflow_id"] == "merged"
        assert result["retired"] == ["bravo", "alpha"] and result["retireMode"] == "deactivate"
        assert result["digest"] == sha(data) and result["revision"] == "1" and result["request"] == request
        authority = world.heads["alpha"].split("/")[0]
        assert result["snapshots"] == [f"{authority}/merged/1", f"{authority}/bravo/2", f"{authority}/alpha/2"]
        verify_commit(world, before, ["bravo", "alpha"], data, "merged", True, consumer)
        # Fresh selection is denied for retired heads and granted for the replacement.
        for name, snapshot in (("alpha", result["snapshots"][2]), ("bravo", result["snapshots"][1])):
            refused = fx.run("catalog", "run", name, "--expected", snapshot)
            assert refused.returncode != 0 and refused.stdout == b"", name
        assert fx.cli("run", "merged", "--expected", result["snapshots"][0]).strip() == f"merged {job.name}".encode()
        assert json.loads(fx.cli("receipt", request))["snapshots"] == result["snapshots"]
        # Exact retry after a later restore returns the original bytes.
        fx.change("restore", "alpha", world.heads["alpha"], "--expected", result["snapshots"][2])
        assert fx.cli("export", "alpha") == world.texts["alpha"]
        assert fx.run("catalog", "run", "alpha", "--expected", f"{authority}/alpha/3").returncode != 0
        settled = fx.state()
        again = fx.run(*base)
        assert again.returncode == 0 and again.stdout == done.stdout and fx.state() == settled
        world.replacement("merged", "changed payload", "changed.json")
        assert b"Request_Conflict" in world.refused([a if a != "merged.json" else "changed.json" for a in base])
    finally:
        world.close()


def target(world, name):
    return '{workflowId: "%s", scope: USER, originId: "%s"}' % (name, world.heads[name])


def mutation(world, sources, extra="", handle="bundle", mode="DEACTIVATE", request=None):
    return ('mutation { consolidateWorkflows(input: {sources: [%s], replacement: {kind: MANAGED_REFERENCE, value: "%s"}, '
            'retireMode: %s, request: "%s"%s}) { accepted overwritten workflow { workflowId originId activationState '
            'definitionRevision } retiredWorkflows { workflowId originId activationState definitionRevision } '
            'errors { code message } } }') % (", ".join(target(world, s) for s in sources), handle, mode,
                                              request or world.fx.next_key(), extra)


class Served:
    def __init__(self, world, mapping, grants=("--once", "--consolidate")):
        self.world = world
        self.flags = [*grants, "--replacement-bundle", "bundle=" + mapping]
        self.count = 0

    def post(self, query, variables=None, **kw):
        self.count += 1
        name = f"server-{self.world.fx.counter}-{self.count}-{os.urandom(4).hex()}"
        with self.world.fx.server(name, *self.flags) as server:
            status, body = self.world.fx.post(server, query, variables, **kw)
        for data in self.world.texts.values():
            assert data not in body
        assert self.world.fx.token.encode() not in body
        return status, body


def graphql_cases(binary, job, consumer):
    for activate, literal in ((True, True), (False, False), (None, True)):
        sub = job / f"graph-{activate}"
        sub.mkdir(mode=0o700)
        world = World(binary, sub, ["kilo", "lima", "mike"])
        fx = world.fx
        try:
            data = world.replacement("november", f"next {activate} {job.name}", "next.json")
            served = Served(world, "next.json")
            request = fx.next_key()
            before = fx.state()
            if literal:
                extra = "" if activate is None else f", activateReplacement: {str(activate).lower()}"
                query, variables = mutation(world, ["lima", "kilo"], extra, request=request), None
            else:
                query = ("mutation($in: ConsolidateWorkflowsInput!) { consolidateWorkflows(input: $in) { accepted overwritten "
                         "workflow { workflowId originId activationState definitionRevision } retiredWorkflows { workflowId "
                         "originId activationState definitionRevision } errors { code message } } }")
                variables = {"in": {"sources": [{"workflowId": s, "scope": "USER", "originId": world.heads[s]}
                                                 for s in ("lima", "kilo")],
                                    "replacement": {"kind": "MANAGED_REFERENCE", "value": "bundle"},
                                    "retireMode": "DEACTIVATE", "activateReplacement": activate, "request": request}}
            status, body = served.post(query, variables)
            assert status == 200, (status, body)
            document = json.loads(body)
            assert not document.get("errors"), document
            payload = document["data"]["consolidateWorkflows"]
            authority = world.heads["kilo"].split("/")[0]
            active = activate is not False
            assert payload["accepted"] is True and payload["overwritten"] is False and payload["errors"] == []
            assert payload["workflow"] == {"workflowId": "november", "originId": f"{authority}/november",
                                           "activationState": "ACTIVE" if active else "DEACTIVATED",
                                           "definitionRevision": f"{authority}/november/1"}
            assert payload["retiredWorkflows"] == [
                {"workflowId": s, "originId": f"{authority}/{s}", "activationState": "DEACTIVATED",
                 "definitionRevision": f"{authority}/{s}/2"} for s in ("lima", "kilo")]
            verify_commit(world, before, ["lima", "kilo"], data, "november", active, consumer)
            run = fx.run("catalog", "run", "november", "--expected", f"{authority}/november/1")
            assert (run.returncode == 0) == active
        finally:
            world.close()


def refusal_cases(binary, job):
    world = World(binary, job, ["oscar", "papa"])
    fx = world.fx
    try:
        world.replacement("quebec", "q", "q.json")
        served = Served(world, "q.json")
        before = fx.state()
        good = mutation(world, ["oscar", "papa"])
        for auth in ([], ["Bearer " + "0" * 64], ["Basic x"], ["Bearer " + fx.token] * 2):
            status, body = served.post(good, auth=auth)
            assert status != 200 or not json.loads(body).get("data"), (status, body)
        status, body = served.post(good, host="127.0.0.1:1")
        assert status != 200 or not json.loads(body).get("data")
        one = good[len("mutation { "):-len(" }")]
        for query in (f"mutation {{ a: {one} b: {one} }}", "{ catalogList { bytes } }",
                      "mutation { deleteMutableWorkflow { accepted } }", good.replace("accepted", "unknown"),
                      good.replace("retireMode: DEACTIVATE", 'retireMode: "DEACTIVATE"')):
            status, body = served.post(query)
            document = json.loads(body) if body else {}
            assert not document.get("data"), (query, body)
            assert fx.state() == before, query
        cases = (
            (mutation(world, ["oscar", "papa"], mode="DELETE"), "INVALID_RETIRE_MODE"),
            (mutation(world, ["oscar", "papa"], handle="other"), "UNSUPPORTED_BUNDLE_REFERENCE"),
            (mutation(world, ["oscar", "papa"]).replace("MANAGED_REFERENCE", "LOCAL_PATH"), "UNSUPPORTED_BUNDLE_REFERENCE"),
            (mutation(world, ["oscar", "papa"]).replace("scope: USER", "scope: PROJECT"), "INVALID_ORIGIN"),
            (mutation(world, ["oscar", "papa"]).replace("/papa/1", "/papa/7"), "REGISTRY_CONFLICT"),
            (mutation(world, ["oscar", "papa"]).replace("/papa/1", "/oscar/9"), "INVALID_ORIGIN"),
        )
        for query, code in cases:
            status, body = served.post(query)
            payload = json.loads(body)["data"]["consolidateWorkflows"]
            assert payload["accepted"] is False and payload["workflow"] is None and payload["retiredWorkflows"] == []
            assert [e["code"] for e in payload["errors"]] == [code], (code, payload)
            assert fx.state() == before, code
        # A missing bundle file is only discovered after authorization.
        absent = Served(world, "absent.json")
        status, body = absent.post(good)
        assert json.loads(body)["data"]["consolidateWorkflows"]["errors"][0]["code"] == "UNSUPPORTED_BUNDLE_REFERENCE"
        # Grants never imply each other and invalid serve argv exits 2.
        for flags in (("--once", "--consolidate"), ("--once", "--consolidate", "--author", "--replacement-bundle", "h=q.json"),
                      ("--consolidate", "--replacement-bundle", "h=q.json"),
                      ("--once", "--author", "--replacement-bundle", "h=q.json")):
            done = subprocess.run([fx.binary, "workflow", "serve", "--catalog", *flags], cwd=fx.cwd, env=fx.env,
                                  pass_fds=fx.fds, input=b"", capture_output=True, timeout=30)
            assert done.returncode == 2 and done.stdout == b"", (flags, done.returncode, done.stderr)
        for grant in ("--author", "--read"):
            with fx.server("other-" + grant[2:], "--once", grant) as server:
                status, body = fx.post(server, good)
                assert status != 200 or not json.loads(body).get("data"), body
        assert fx.state() == before
    finally:
        world.close()


def popen(world, args):
    fx = world.fx
    return subprocess.Popen([fx.binary, "workflow", *args], cwd=fx.cwd, env=fx.env, pass_fds=fx.fds,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def race(world, commands):
    """Start every writer together and retry only busy or unknown outcomes.

    A polling reader can make a commit report Unknown. The same request key
    then resolves it from the receipt.
    """
    children = [popen(world, args) for args in commands]
    while any(child.poll() is None for child in children):
        try:
            version, activations = rows(world.fx, "SELECT (SELECT version FROM meta), "
                                        "(SELECT count(*) FROM sqlite_master WHERE name='activation')")[0]
            assert activations == (1 if version == 2 else 0), "reader observed a partial upgrade"
        except sqlite3.OperationalError:
            pass
        time.sleep(0.01)
    results = []
    for args, child in zip(commands, children):
        out, err = child.communicate(timeout=60)
        code = child.returncode
        for _ in range(50):
            if code == 0 or (b"Busy" not in err and b"Unknown" not in err):
                break
            time.sleep(0.02)
            done = world.fx.run(*args)
            code, out, err = done.returncode, done.stdout, done.stderr
        results.append((code, out, err))
    return results


def race_cases(binary, job):
    for round_index in range(3):
        sub = job / f"race-{round_index}"
        sub.mkdir(mode=0o700)
        world = World(binary, sub, ["a1", "b1", "c1", "d1"])
        fx = world.fx
        try:
            world.replacement("r1", "one")
            world.replacement("r2", "two")
            first = world.argv(["a1", "b1"], "r1.json", fx.next_key())
            second = world.argv(["b1", "c1"], "r2.json", fx.next_key())
            results = race(world, [first, second])
            assert sorted(r[0] == 0 for r in results) == [False, True], results
            assert rows(fx, "SELECT count(*) FROM heads WHERE id IN ('r1','r2')") == [(1,)]
            assert rows(fx, "SELECT count(*) FROM activation WHERE role<>0") == [(3,)]
            winner = first if results[0][0] == 0 else second
            same = race(world, [winner, winner])
            assert [r[0] for r in same] == [0, 0] and same[0][1] == same[1][1]
        finally:
            world.close()
        sub = job / f"mixed-{round_index}"
        sub.mkdir(mode=0o700)
        world = World(binary, sub, ["a1", "b1", "c1", "d1"])
        fx = world.fx
        try:
            world.replacement("r1", "one")
            world.replacement("r2", "two")
            results = race(world, [world.argv(["a1", "b1"], "r1.json", fx.next_key()),
                                   world.argv(["c1", "d1"], "r2.json", fx.next_key())])
            assert [r[0] for r in results] == [0, 0], results
            assert rows(fx, "SELECT count(*) FROM activation WHERE role<>0") == [(6,)]
        finally:
            world.close()
        sub = job / f"update-{round_index}"
        sub.mkdir(mode=0o700)
        world = World(binary, sub, ["a1", "b1"])
        fx = world.fx
        try:
            world.replacement("r1", "one")
            world.fx.write("edit.json", plan("a1", "edited"))
            update = ["catalog", "update", "a1", "edit.json", "--expected", world.heads["a1"],
                      "--request", fx.next_key(), "--reason", "race"]
            results = race(world, [world.argv(["a1", "b1"], "r1.json", fx.next_key()), update])
            assert sorted(r[0] == 0 for r in results) == [False, True], results
            assert rows(fx, "SELECT seq FROM heads WHERE id='a1'") == [(2,)]
        finally:
            world.close()


def interrupted(world, probe, args, point):
    """Kill the writer at one cut and require all old or all new."""
    fx = world.fx
    sr, sw = os.pipe()
    cr, cw = os.pipe()
    safe = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 30) for fd in fx.fds)
    sw2, cr2 = (fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in (sw, cr))
    owned = [sr, sw, cr, cw, *safe, sw2, cr2]
    try:
        for fd in (*safe, sw2, cr2):
            os.set_inheritable(fd, True)
        env = dict(fx.env, NOKO_CATALOG_DURABILITY_TEST=point)
        fd_env(env, safe)

        def setup():
            os.dup2(sw2, 3)
            os.dup2(cr2, 4)

        child = subprocess.Popen([str(probe), "workflow", *args], cwd=fx.cwd, env=env, close_fds=False,
                                 preexec_fn=setup, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            os.write(cw, b"NOKODUR1")
            assert select.select([sr], [], [], 15)[0], (point, "cut timeout")
            assert os.read(sr, 2) == b"D\n", point
            child.kill()
            out, _ = child.communicate(timeout=30)
            assert child.returncode == -signal.SIGKILL and out == b""
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=15)
    finally:
        for fd in owned:
            os.close(fd)


def crash_cases(binary, probe, job, consumer):
    for point in CUTS:
        sub = job / point
        sub.mkdir(mode=0o700)
        world = World(binary, sub, ["x1", "y1", "z1"])
        fx = world.fx
        try:
            data = world.replacement("w1", point)
            args = world.argv(["x1", "y1"], "w1.json", fx.next_key())
            before = fx.state()
            interrupted(world, probe, args, point)
            fx.cli("list")
            observed = fx.state()
            if point == "consolidate-after-commit-v1":
                assert observed != before
            else:
                assert observed == before, point
            done = fx.run(*args)
            assert done.returncode == 0, (point, done.stderr)
            if point == "consolidate-after-commit-v1":
                assert fx.state() == observed
            verify_commit(world, before, ["x1", "y1"], data, "w1", True, consumer)
        finally:
            world.close()


def limit_cases(binary, job):
    names = [f"s{i}" for i in range(8)]
    world = World(binary, job, names)
    fx = world.fx
    try:
        world.replacement("seven", "seven")
        world.refused(world.argv(names, "seven.json", fx.next_key()), code=2)
        done = world.consolidate(names[:7], "seven.json", fx.next_key(), "text")
        assert done.returncode == 0 and done.stdout == b"seven\n", done.stderr
        assert rows(fx, "SELECT count(*) FROM receipt_items WHERE commit_id=(SELECT max(commit_id) FROM receipts)") == [(8,)]
    finally:
        world.close()


def main(argv):
    if not __debug__:
        raise RuntimeError("Assertions are required")
    if len(argv) != 5:
        raise SystemExit(__doc__)
    debug, speed, probe, consumer = (Path(a).resolve(strict=True) if a else "" for a in argv[1:])
    base = os.environ.get("RAVEN_RUN_DIR")
    if not base or not Path(base).is_dir():
        raise SystemExit("RAVEN_RUN_DIR is required: run inside `raven builds run`")
    run = Path(tempfile.mkdtemp(prefix="workflow-consolidation.", dir=base)).resolve()
    try:
        # Every built mode embeds the pinned Hako SQLite and no system SQLite.
        for binary in check_modes.given((debug, speed)):
            check_link.check(binary, ROOT)
        for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
            job = run / label
            job.mkdir(mode=0o700)
            for name, case in (("cli", lambda p: cli_cases(binary, p, consumer)),
                               ("graph", lambda p: graphql_cases(binary, p, consumer)),
                               ("refusal", lambda p: refusal_cases(binary, p)),
                               ("race", lambda p: race_cases(binary, p)),
                               ("limit", lambda p: limit_cases(binary, p))):
                sub = job / name
                sub.mkdir(mode=0o700)
                case(sub)
                print(f"workflow consolidation {label} {name}: passed", flush=True)
        crash = run / "crash"
        crash.mkdir(mode=0o700)
        crash_cases(debug, probe, crash, consumer)
        print("workflow consolidation interruption cuts: passed", flush=True)
    finally:
        shutil.rmtree(run, ignore_errors=True)


if __name__ == "__main__":
    main(sys.argv)
