"""Real `noko loop diff|promote|recover|start` processes over private synthetic stores.

    python -B tests/loop_ops/cli_cases.py NOKO_DEBUG NOKO_SPEED

Review runs are made offline by `workflow review-run --store` with the
synthetic controller of odin/planhost/tests. Durable runs use literal and pass
nodes, so no agent starts. Both binaries must answer with the same bytes.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin/planhost/tests"))
from review_persist_fixture import plan  # noqa: E402
from review_persist_prod import FINDING, Prod  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

PLAN_LIMIT = 60
REVIEWED, CLEAN, OTHER_CONTRACT = 701, 702, 703

READY_LOOP = {
    "evidence": {"required": True, "artifactRootPolicy": "runtime-owned"},
    "gates": [{"id": "review", "stepId": "mid"}],
    "implementationPlan": {"required": True, "pathPattern": "plans/*.md"},
    "policies": {
        "mutation": {"allowedWriteRoots": ["src"], "scratchRoot": "tmp", "commit": "deny", "push": "deny"},
        "process": {"nestedNoko": "deny", "nestedCodex": "deny", "allowedBackends": ["miko"]},
    },
}
INCOMPLETE_PATHS = [
    "workflow.loop.evidence.required", "workflow.loop.evidence.artifactRootPolicy", "workflow.loop.gates",
    "workflow.loop.implementationPlan.required", "workflow.loop.implementationPlan.pathPattern",
    "workflow.loop.policies.mutation", "workflow.loop.policies.process",
]


class Cli:
    def __init__(self, noko, work):
        self.noko, self.work = noko, work
        home = work / "home"
        home.mkdir()
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "XDG_CONFIG_HOME": str(home),
                    "XDG_DATA_HOME": str(home), "XDG_STATE_HOME": str(home)}
        self.seen = []

    def raw(self, words):
        done = subprocess.run([str(self.noko), *map(str, words)], env=self.env, capture_output=True, timeout=90,
                              stdin=subprocess.DEVNULL)
        return done.returncode, done.stdout, done.stderr

    def loop(self, words, code=0, err=None, out=None):
        got = self.raw(["loop", *words])
        assert got[0] == code, (words, got)
        if out is not None:
            assert got[1] == out, (words, got)
        if err is not None:
            assert err.encode() in got[2], (words, err, got)
        self.seen.append((got[0], got[1]))
        return got

    def refused(self, words, err, code=1):
        return self.loop(words, code, err, b"")

    def file(self, name, value):
        path = self.work / name
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path


def compact(value):
    return (json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n").encode()


def promote(cli):
    ready = cli.file("ready.json", {"loop": {**READY_LOOP, "required": False}})
    cli.loop(["promote", ready], out=compact({"issues": [], "ready": True, "warnings": []}))
    cli.loop(["promote", ready, "--scope", "user"])
    channels = {**READY_LOOP, "notifications": {"channels": [{"type": "webhook"}, {"type": "command"}]}}
    out = cli.loop(["promote", cli.file("warned.json", {"loop": channels})])[1]
    report = json.loads(out)
    assert report["ready"] and out == compact(report), out
    assert [w["path"] for w in report["warnings"]] == ["workflow.loop.notifications.channels[1]"], out
    out = cli.loop(["promote", cli.file("empty.json", {"loop": {"required": False}})], 1)[1]
    report = json.loads(out)
    assert not report["ready"] and [i["path"] for i in report["issues"]] == INCOMPLETE_PATHS, out
    cli.refused(["promote", cli.file("none.json", {"id": "w"})], "workflow defines no loop")
    cli.refused(["promote", cli.file("typed.json", {"loop": {"required": "yes"}})], "invalid workflow field type")
    cli.refused(["promote", cli.file("broken.json", "{")], "invalid workflow JSON")
    link = cli.work / "link.json"
    link.symlink_to(ready)
    cli.refused(["promote", link], "unavailable")
    cli.refused(["promote", cli.work], "unavailable")
    cli.refused(["promote", cli.file("large.json", " " * ((1 << 20) + 1))], "unavailable")
    cli.refused(["promote"], "missing workflow")
    cli.refused(["promote", ready, "--scope", "global"], "invalid scope")
    cli.refused(["promote", ready, "--scope"], "usage", 2)
    cli.refused(["promote", ready, "--registry", "x"], "usage", 2)


def help_without_io(cli):
    """Help answers on stdout and never looks at the named paths."""
    absent = cli.work / "absent"
    for words in (["diff", "--help"], ["promote", absent, "--help"], ["recover", "-h"],
                  ["recover", "5", "--store", absent, "--help"]):
        out = cli.loop(words)[1]
        assert out.startswith(("usage: noko loop %s " % words[0]).encode()), (words, out)
    assert not absent.exists()


def durable_workflow(cli):
    def edge(a, b):
        return {"fromStepId": a, "target": {"kind": "local", "toStepId": b}}

    return cli.file("linear.json", {
        "format": "noko-local-v1", "id": "t", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "cp", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "mid", "nodeId": "cp"}, {"id": "end", "nodeId": "cp"}],
        "transitions": [edge("start", "mid"), edge("mid", "end")],
    })


def private_store(cli, name):
    store = cli.work / name
    store.mkdir(mode=0o700)
    return store


def recover_and_start(cli):
    store = private_store(cli, "durable")
    workflow = durable_workflow(cli)
    # loop start: the standalone and durable host paths.
    standalone = cli.raw(["workflow", "run", workflow])
    assert standalone[0] == 0 and standalone[1], standalone
    assert cli.loop(["start", workflow])[1], "the standalone start printed no report"
    for flag in (["--endpoint", "http://127.0.0.1:1"], ["--endpoint=http://127.0.0.1:1"]):
        cli.refused(["start", "--store", store, "--run-id", "5", *flag, workflow], "not supported", 2)
    assert not any(store.iterdir()), "a refused endpoint must not touch the store"
    cli.refused(["start", workflow, "--store", store], "must lead", 2)
    cli.refused(["start"], "usage", 2)
    cli.loop(["start", "--help"])
    cli.loop(["start", "--store", store, "--run-id", "5", workflow])

    policy = cli.file("policy.json", {"loop": {"gates": [{"id": "review", "stepId": "start"},
                                                         {"id": "late", "stepId": "mid"},
                                                         {"id": "ghost", "stepId": "absent"}]}})
    base = ["recover", "5", "--store", store]
    for child, selector in (("6", ["--from-step", "start"]), ("7", ["--from-gate", "review", "--policy", policy])):
        cli.loop([*base, "--run-id", child, *selector])
        code, out, err = cli.raw(["session", "lineage", child, "--store", store, "--output", "json"])
        assert code == 0, (out, err)
        lineage = json.loads(out)["lineage"]
        assert (lineage["parent"], lineage["child"], lineage["form"], lineage["step"]) == ("5", child, "empty", "0"), lineage

    def refused(selector, err, code=1):
        cli.refused([*base, "--run-id", "8", *selector], err, code)
        assert cli.raw(["session", "lineage", "8", "--store", store])[0] != 0, selector

    refused(["--from-step", "mid"], "rerun_unsupported_carry")
    refused(["--from-gate", "late", "--policy", policy], "rerun_unsupported_carry")
    refused(["--from-step", "mid", "--from-gate", "review", "--policy", policy], "choose either")
    refused([], "specify --from-step or --from-gate")
    refused(["--from-gate", "review"], "usage", 2)
    refused(["--from-step", "mid", "--policy", policy], "usage", 2)
    refused(["--from-step", "mid", "--bogus"], "usage", 2)
    refused(["--from-gate", "review", "--policy", cli.file("nogates.json", {"loop": {"gates": []}})],
            "workflow defines no gates")
    refused(["--from-gate", "review", "--policy", cli.file("noloop.json", {})], "workflow defines no gates")
    refused(["--from-gate", "other", "--policy", policy], "gate not found")
    linked = cli.work / "policy-link.json"
    linked.symlink_to(policy)
    refused(["--from-gate", "review", "--policy", linked], "policy file is unavailable")
    refused(["--from-gate", "ghost", "--policy", policy], "rerun_unknown_step")
    cli.refused(["recover", "--store", store], "missing session id")


def review(cli, case, run_id, reviews):
    """One production review run of the shared synthetic controller."""
    case.script({"reviews": reviews})
    case.plan_file.write_text(json.dumps(plan(PLAN_LIMIT)))
    done = subprocess.run([str(a) for a in case.argv(cli.noko, run_id)],
                          env={"PATH": "/usr/bin:/bin", "HOME": str(case.home)}, capture_output=True, timeout=90)
    report = json.loads(done.stdout)
    assert done.returncode == 0 and report["accepted"], (done, report)
    return report["revision"]


def diff(cli):
    case = Prod(cli.work, "review")
    store = case.store
    # loop start reaches the durable review host.
    case.script({"reviews": [FINDING]})
    argv = [str(a) for a in case.argv(cli.noko, REVIEWED)]
    assert argv[1:3] == ["workflow", "review-run"], argv
    env = {"PATH": "/usr/bin:/bin", "HOME": str(case.home)}
    done = subprocess.run([argv[0], "loop", "start", *argv[3:]], env=env, capture_output=True, timeout=90)
    report = json.loads(done.stdout)
    assert done.returncode == 0 and report["accepted"], (done, report)
    revision = {REVIEWED: report["revision"], CLEAN: review(cli, case, CLEAN, [])}
    case.write_contract([str(case.check)], pin=False)
    revision[OTHER_CONTRACT] = review(cli, case, OTHER_CONTRACT, [])
    definition = hashlib.sha256((store / ("h-%016x" % REVIEWED) / "source").read_bytes()).hexdigest()
    scope = ["--root", store, "--definition", definition]

    def grants(*runs):
        return [word for run in runs for word in ("--grant", f"{run}@{revision[run]}")]

    cli.refused(["diff", str(REVIEWED), *scope, *grants(REVIEWED)], "missing baseline session")
    out = cli.loop(["diff", str(REVIEWED), *scope, *grants(REVIEWED, CLEAN), "--baseline", str(CLEAN)])[1]
    changes = json.loads(out)
    assert out == compact(changes), out
    by_path = {c["path"]: c for c in changes}
    assert by_path["/0/decision"] == {"after": "rejected", "before": "passed", "path": "/0/decision"}, out
    assert by_path["/2"]["before"] is None and by_path["/2"]["after"]["decision"] == "accepted", out
    cli.loop(["diff", str(CLEAN), *scope, *grants(CLEAN), "--baseline", str(CLEAN)], out=b"[]\n")
    cli.refused(["diff", *scope], "missing candidate session id")
    cli.refused(["diff", str(REVIEWED), *scope, *grants(CLEAN), "--baseline", str(CLEAN)], "has no grant")
    cli.refused(["diff", str(CLEAN), *scope, *grants(CLEAN, REVIEWED), "--baseline", str(CLEAN)], "does not use")
    cli.refused(["diff", str(OTHER_CONTRACT), *scope, *grants(CLEAN, OTHER_CONTRACT), "--baseline", str(CLEAN)],
                "do not share one review contract")
    cli.refused(["diff", str(REVIEWED), *scope, "--latest", "x"], "usage", 2)

    code, _, err = cli.raw(["loop", "baseline", "set", "--session", str(CLEAN), *scope, *grants(CLEAN)])
    assert code == 0, err
    stored = cli.loop(["diff", str(REVIEWED), *scope, *grants(REVIEWED, CLEAN)])[1]
    assert stored == out, (stored, out)
    # An explicit baseline wins over the stored row, which still names CLEAN.
    explicit = cli.loop(["diff", str(CLEAN), *scope, *grants(REVIEWED, CLEAN), "--baseline", str(REVIEWED)])[1]
    swapped = {c["path"]: c for c in json.loads(explicit)}
    assert swapped["/0/decision"] == {"after": "passed", "before": "rejected", "path": "/0/decision"}, explicit
    # A review journal is outside the ordinary rerun lineage.
    cli.refused(["recover", str(REVIEWED), "--store", store, "--run-id", "900", "--from-step", "judge"], "rerun")
    assert not (store / ("h-%016x" % 900)).exists()


def main():
    binaries = [Path(a).resolve() for a in sys.argv[1:]]
    assert len(binaries) in (1, 2), "usage: cli_cases.py NOKO_DEBUG [NOKO_SPEED]"
    answers = []
    for noko in binaries:
        with tempfile.TemporaryDirectory(prefix="loop-ops.") as tmp:
            work = Path(os.path.realpath(tmp))
            cli = Cli(noko, work)
            help_without_io(cli)
            promote(cli)
            diff(cli)
            pure = list(cli.seen)
            # Durable run reports may carry per-run values, so only the pure
            # and diff answers are compared between the builds.
            recover_and_start(cli)
            answers.append(pure)
    if len(answers) > 1:
        assert answers[0] == answers[1], "debug and speed answers differ"
    print("loop ops cli ok")


if __name__ == "__main__":
    main()
