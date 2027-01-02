"""Synthetic stores for the historical profile read checks.

Importing this module imports check.py, so argv[1] must be an absolute path.
Writers are scratch copies of the production sources. The legacy writer selects
the pre-plan binding before the policy is derived. Nothing patches a binding.
"""
import subprocess

import check
import sources

OLD, CUR = sources.EARLIER, sources.CURRENT
LEGACY_EDIT = ("odin/runhost/execute.odin",
               "legacy := s.qplan != nil || req.progress.enabled", "legacy := true")
QUESTION_WF = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {
        "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
        "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                       "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}}}],
}


def legacy_writer(work):
    tree = sources.scratch_tree(work / "writer-legacy", sources.writer_edits(OLD, OLD) + [LEGACY_EDIT])
    return sources.build(tree / "odin/cmd/noko", tree / "noko", "-define:RUNHOST_DRIVER=true")


def plan_writer():
    return check.writer(OLD, OLD)


def invoke(binary, args, crash=None, extra=None):
    env = dict(check.ENV, **(extra or {}))
    if crash:
        env["RH_CRASH_POINT"] = crash
    return subprocess.run([str(binary), *args], capture_output=True, text=True, timeout=60, env=env)


def host(c, rid):
    return c.store / f"h-{rid:016x}"


def status_args(c, rid):
    return ["workflow", "status", *c.base(rid)]


def resume_args(c, rid, grant=True):
    return ["workflow", "resume", *c.base(rid), *(c.grant(models={}) if grant else [])]


def cancel_args(c, rid):
    return ["workflow", "cancel", *c.base(rid)]


def live_run(writer, rid, sealed=OLD):
    """Cut after step a's receipt with agy selected for step b."""
    c = check.interrupted_mixed_run(writer, rid, sealed, default="claude", selected="agy")
    if c is None:
        raise SystemExit("no live fixture could be built")
    return c


def terminal_run(writer, rid, sealed=OLD):
    """A finished run with one selection. Returns the case and its earlier receipt."""
    c = live_run(writer, rid, sealed)
    earlier = (host(c, rid) / "receipt").read_bytes()
    done = invoke(writer, resume_args(c, rid))
    check.check(done.returncode == 0, f"the writer completes its run: {done.returncode} {done.stderr!r}")
    return c, earlier
