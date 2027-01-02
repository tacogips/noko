"""Acceptance 3. Authorized offline review-run through the existing synthetic NRW1 controller.

The controller is the one the planhost review gate ships. It records every request
under the private control directory, so the effect log is the issue count. Each run
binds the gate parameter and permissions on the command line. Denied runs must leave
the log empty.
"""
import json
import shlex
import subprocess
import sys

from . import plans
from .harness import ROOT, flags

CONTROLLER = ROOT / "odin" / "planhost" / "tests" / "review_cli.py"
PAYLOAD = ("checked", None, "fixed", "accepted")


class Review:
    def __init__(self, fx):
        self.fx = fx
        self.dir = fx.job / "review"
        self.dir.mkdir(mode=0o700)
        self.work, self.home = self.dir / "work", self.dir / "control"
        self.work.mkdir(mode=0o700)
        self.home.mkdir(mode=0o700)
        self.driver = self.dir / "controller"
        self.driver.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, "-IB", str(CONTROLLER), "--fixture"]) + "\n")
        self.driver.chmod(0o700)
        self.graph, self.log = self.dir / "plan.json", self.home / "effects"
        self.env = {k: v for k, v in fx.env.items() if not k.startswith("NOKO_CATALOG_")}
        self.assigned = [x for role, step in zip(plans.ROLES, plans.IDS, strict=True) for x in ("--" + role, step)]
        self.grant = ["--authorize-launch", "--review-driver", str(self.driver), "--workdir", str(self.work), "--home", str(self.home)]

    def invoke(self, mode, source, params, deps, *, cap=12, assigned=None, grant=None, extra=()):
        (self.home / "mode").write_text(mode)
        self.graph.write_bytes(source)
        self.log.write_text("")
        argv = [self.fx.binary, "workflow", "review-run", *(self.assigned if assigned is None else assigned),
                *(self.grant if grant is None else grant), *flags(params, deps), *extra,
                "--max-steps", str(cap), "--deadline-ms", "15000", str(self.graph)]
        done = subprocess.run(argv, env=self.env, capture_output=True, timeout=60)
        self.work.chmod(0o700)
        return done, [json.loads(line) for line in self.log.read_text().splitlines()]

    def denied(self, label, source, params, deps, **kwargs):
        done, effects = self.invoke("pass", source, params, deps, **kwargs)
        assert not effects and not done.stdout and done.returncode in (1, 2), (label, done.returncode, len(done.stdout))
        self.fx.clean(done.stderr, label)
        self.fx.no_launch(label)

    def completed(self, mode, source, params, deps, route, *, cap=12, limit=12):
        done, effects = self.invoke(mode, source, params, deps, cap=cap)
        detail = (mode, cap, done.returncode, len(done.stdout), len(effects))
        assert done.stdout.startswith(b"{") and done.returncode in (0, 1), detail
        self.fx.clean(done.stdout, detail)
        self.fx.clean(done.stderr, detail)
        report = json.loads(done.stdout)
        assert report["used"] == report["charges"] == len(effects) and report["runId"] > 0, detail
        assert report["accepted"] is (done.returncode == 0) and len(effects) <= min(cap, limit), detail
        assert [e[0] for e in effects] == route[:len(effects)], (detail, [e[0] for e in effects])
        # The first prompt carries the bound topic. Every later one carries the prior payload.
        prior = dict(params)["topic"]
        steps = {}
        for index, (role, serial, step, revision, prompt, _, attempt) in enumerate(effects):
            assert attempt == report["runId"] and serial == index + 1 and revision == index // 3, detail
            assert prompt == plans.IDS[role] + ":" + prior, (detail, index)
            steps.setdefault(role, step)
            assert steps[role] == step and len(set(steps.values())) == len(steps), detail
            rejected = mode == "reject" or (mode == "once" and revision == 0)
            prior = PAYLOAD[role] or ("approved" if rejected else "declined")
        return report, effects


def exercise(review, label, source, params, deps, ident):
    fx = review.fx
    topic = dict(params)["topic"]
    # Acceptance, rejection with repair, fresh verification, and the budget stop.
    report, _ = review.completed("pass", source, params, deps, [0, 1, 3])
    assert report == {**report, "accepted": True, "cause": "succeeded", "used": 3, "revision": 0, "pending": None}, (label, report)
    report, _ = review.completed("once", source, params, deps, [0, 1, 2, 0, 1, 3])
    assert report["accepted"] and report["cause"] == "succeeded" and report["used"] == 6 and report["revision"] == 1, (label, report)
    report, _ = review.completed("reject", source, params, deps, [0, 1, 2, 0, 1, 2], cap=6)
    assert not report["accepted"] and report["cause"] == "step_limit" and report["pending"] == "verify", (label, report)
    for mode, route in (("bad-verdict", [0, 1]), ("invalid-accept", [0, 1, 3]), ("wrong-role", [0, 1]), ("text-only", [0, 1]),
                        ("wrong-ticket", [0, 1]), ("stale", [0, 1])):
        report, _ = review.completed(mode, source, params, deps, route)
        assert not report["accepted"] and report["cause"] == "failed", (label, mode, report)

    # Denials never reach the controller.
    review.denied(label + " no launch grant", source, params, deps, grant=["--review-driver", str(review.driver), "--workdir", str(review.work), "--home", str(review.home)])
    review.denied(label + " no topic", source, [], deps)
    review.denied(label + " wrong name", source, [("subject", topic)], deps)
    review.denied(label + " duplicate", source, [*params, *params], deps)
    review.denied(label + " blank", source, [("topic", " ")], deps)
    review.denied(label + " no permissions", source, params, [])
    review.denied(label + " missing permission", source, params, deps[:-1])
    review.denied(label + " surplus", source, params, [*deps, "unused"])
    review.denied(label + " duplicate permission", source, params, [*deps, deps[0]])
    review.denied(label + " empty permission", source, params, [*deps, ""])
    review.denied(label + " roles", source, params, deps, assigned=review.assigned[:2] + ["--review", "check"] + review.assigned[4:])
    review.denied(label + " unknown step", source, params, deps, assigned=review.assigned[:3] + ["missing"] + review.assigned[4:])
    # Ordinary Reviewer execution is denied, and no process starts for it.
    fx.refused("run", ident, *flags(params, deps))
    fx.no_launch(label)


def shape_denials(review, params, deps):
    """Gate shapes the review profile refuses, each beside the accepted original."""
    source, _ = plans.gate("gate", 12, False)
    document = json.loads(source)
    bypass = json.loads(source)
    bypass["transitions"][1]["target"]["toStepId"] = "finish"
    implicit = json.loads(source)
    del implicit["maxIssues"]
    for label, bad in (("bypass", bypass), ("implicit budget", implicit)):
        review.denied(label, plans.dumps(bad), params, deps)
    review.completed("pass", plans.dumps(document), params, deps, [0, 1, 3])


def run(fx, flows):
    review = Review(fx)
    for inherited, (ident, deps, snapshots) in zip((False, True), flows, strict=True):
        params = next(iter(snapshots.values()))[1]
        source, needed = plans.gate("gate", 12, inherited)
        assert needed == deps
        exercise(review, "inherited" if inherited else "plain", source, params, deps, ident)
    params, deps = flows[0][2][next(iter(flows[0][2]))][1], flows[0][1]
    # The existing Assistant gate shape stays valid.
    source, _ = plans.gate("gate", 12, False, reviewer=False)
    review.completed("once", source, params, deps, [0, 1, 2, 0, 1, 3])
    shape_denials(review, params, deps)
    fx.no_launch("acceptance 3")
