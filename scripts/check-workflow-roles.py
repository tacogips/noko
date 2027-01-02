"""Reject a Noko workflow that bypasses independent review or proof checking.

Expectations here are deliberately independent of the generator: they are the
operator policy for every checked-in bundle and every generated migration job.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CODEX = ("codex-agent", "gpt-6.3-astra", "codexAdditionalArgs")
NEON = ("antigravity-agent", "gemini-4-neon", "antigravityAdditionalArgs")
SOL = ("codex-agent", "gpt-6.2-sol", "codexAdditionalArgs")
PROFILES = {
    "design": CODEX,
    "design-review": NEON,
    "review": NEON,
    # An editor, not an approval step: a separate review still judges its work.
    "design-revision": NEON,
    "implement": SOL,
    "test": SOL,
}
# Include inactive providers so their argument keys are still rejected.
ARG_KEYS = {"codexAdditionalArgs", "claudeAdditionalArgs", "antigravityAdditionalArgs"}
# Speed, effort or fallback controls must never be carried by a node.
FOREIGN_KEYS = {"speed", "speedMode", "serviceTier", "fast", "fastMode",
                "reasoningEffort", "modelReasoningEffort", "fallbackModel",
                "fallbackBackend", "fallback"}
REVIEWERS = ("design-review", "review")
STALE_REVIEW = re.compile(r"\b(?:Opus|Sonnet|claude-code-agent)\b", re.I)
STALE_TEXT = re.compile(
    STALE_REVIEW.pattern + r"|\bTerra\b|gpt-6\.1-|terra-6", re.I)
CHECKED_IN = ("adapter", "aicli", "cliargs", "flowapi", "flowgraph", "flowrun", "pdfcli")
LINEAR = ("adapter", "cliargs", "aicli", "pdfcli", "flowgraph")
BRANCHING = ("flowapi", "flowrun")
GENERATED = ("runstate", "runstore", "runhost", "flowplan", "planhost", "catalog",
             "agentquota", "agentpolicy", "codexturn", "agentusage")
BRANCH_STEPS = {
    "design": [{"toStepId": "design-review"}],
    "design-review": [{"toStepId": "proof-gate", "label": "approved"},
                      {"toStepId": "design-revision", "label": "!(approved)"}],
    "design-revision": [{"toStepId": "design-review"}],
    "proof-gate": [{"toStepId": "implement", "label": "passed"},
                   {"toStepId": "proof-handoff", "label": "restartRevision"},
                   {"toStepId": "design-revision", "label": "!(passed) && !(restartRevision)"}],
    "implement": [{"toStepId": "test"}],
    "test": [{"toStepId": "proof-recheck"}],
    "proof-recheck": [{"toStepId": "verify", "label": "passed"},
                      {"toStepId": "proof-handoff", "label": "!(passed)"}],
    "verify": [{"toStepId": "review", "label": "passed"},
               {"toStepId": "implement", "label": "packageFailed"},
               {"toStepId": "proof-handoff", "label": "proofFailed"}],
    "review": [{"toStepId": "accepted", "label": "approved"},
               {"toStepId": "implement", "label": "!(approved)"}],
    "accepted": [],
    "proof-handoff": [],
}


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def load(base):
    graph = json.loads((base / "workflow.json").read_text())
    nodes = {n["id"]: json.loads((base / n["nodeFile"]).read_text())
             for n in graph["nodes"]}
    return graph, nodes, {s["id"]: s for s in graph["steps"]}


def check_profile(label, role, node):
    backend, model, key = PROFILES[role]
    require(node.get("nodeType") != "command", f"{label} {role} must be an agent")
    require(node.get("executionBackend") == backend and node.get("model") == model,
            f"{label} {role} must use {backend}/{model}, found "
            f"{node.get('executionBackend')}/{node.get('model')}")
    require(node.get("effort") == "medium", f"{label} {role} expected medium effort")
    require(key in node and node[key] == [],
            f"{label} {role} requires an empty {key} and no foreign flags")
    extra = (ARG_KEYS - {key}) & set(node)
    require(not extra, f"{label} {role} carries foreign argument key {sorted(extra)}")
    banned = FOREIGN_KEYS & set(node)
    require(not banned, f"{label} {role} carries override {sorted(banned)}")
    misplaced = (ARG_KEYS | FOREIGN_KEYS) & set(node.get("variables") or {})
    require(not misplaced, f"{label} {role} carries arguments or overrides in variables {sorted(misplaced)}")


def check_profiles(label, base, review_sandbox="workspace-write"):
    """Resolve each step through its node and compare with the role table.

    Reviewers of tracked and queued jobs write their report. Feature gates
    pass review_sandbox="read-only" because their reviewers write nothing.
    """
    graph, nodes, steps = load(base)
    seen = set()
    for step_id, step in steps.items():
        node = nodes[step["nodeId"]]
        if node.get("nodeType") == "command":
            stray = ({"executionBackend", "model", "effort"} | ARG_KEYS) & set(node)
            stray |= ARG_KEYS & set(node.get("variables") or {})
            require(not stray, f"{label} command {step_id} carries agent keys")
            continue
        require(step_id in PROFILES and node.get("id") == step_id,
                f"{label} unexpected agent step {step_id}")
        check_profile(label, step_id, node)
        if step_id == "design-revision" or step_id in REVIEWERS:
            sandbox = review_sandbox if step_id in REVIEWERS else "workspace-write"
            require(node.get("agentSandbox") == sandbox,
                    f"{label} {step_id} requires the {sandbox} sandbox")
        seen.add(step_id)
    require(seen == set(PROFILES), f"{label} missing agent roles {sorted(set(PROFILES) - seen)}")
    return graph, nodes, steps


def check_prompts(label, base, nodes, steps):
    from_policy = None
    for role in PROFILES:
        prompt = (base / nodes[steps[role]["nodeId"]]["promptTemplateFile"]).read_text()
        require(not STALE_TEXT.search(prompt), f"{label} {role} prompt names a stale role or model")
        if role in REVIEWERS:
            require("P0/P1" in prompt and "Review only" in prompt,
                    f"{label} {role} prompt lacks the P0/P1 review-only policy")
            first = prompt.partition("\n\n")[0]
            from_policy = from_policy or first
            require(first.startswith("Review only critical or high-impact issues (P0/P1)"),
                    f"{label} {role} prompt does not start with the review policy")
    readme = base / "README.md"
    if readme.is_file():
        require(not STALE_TEXT.search(readme.read_text()), f"{label} README names a stale role or model")


def check_branching(label, base, review_sandbox="workspace-write"):
    graph, nodes, steps = check_profiles(label, base, review_sandbox)
    require(set(steps) == set(BRANCH_STEPS), f"{label} unexpected steps")
    for step_id, edges in BRANCH_STEPS.items():
        require(steps[step_id].get("transitions", []) == edges, f"{label} invalid routing at {step_id}")
    for step_id in ("accepted", "proof-handoff", "verify", "proof-gate", "proof-recheck"):
        require(nodes[steps[step_id]["nodeId"]].get("nodeType") == "command",
                f"{label} {step_id} must stay a command node")
    check_prompts(label, base, nodes, steps)
    print(f"{label} branching workflow roles verified")


def generated_jobs():
    sys.path.insert(0, str(ROOT / "scripts/migration"))
    import durable
    jobs = {}
    for lane in durable.LANES.values():
        jobs.update(lane)
    require(set(jobs) == set(GENERATED), f"unexpected generated jobs {sorted(jobs)}")
    return durable, jobs


def check_generated(scratch=None):
    """Materialize every job of every lane, whichever lane is selected."""
    durable, jobs = generated_jobs()
    selected = durable.JOBS
    durable.JOBS = jobs
    try:
        out = Path(scratch) if scratch else ROOT / ".raven/roles-check"
        out.mkdir(parents=True, exist_ok=True)
        for pkg in GENERATED:
            durable.materialize(pkg, out, "evidence")
            check_branching(pkg, out / f"noko-{pkg}")
    finally:
        durable.JOBS = selected


def check(pkg, workflows=Path(".riela/workflows")):
    base = workflows / f"noko-{pkg}"
    graph, nodes, steps = check_profiles(pkg, base)
    require(set(steps) == {"design", "design-review", "design-revision", "implement", "test", "review", *( ["verify-design", "verify-proof"] if pkg == "cliargs" else ["proof-gate", "proof-recheck"] )}, f"{pkg} unexpected steps")
    revision = steps["design-revision"]
    require(revision.get("transitions") == [{"toStepId": "design-review"}],
            f"{pkg} invalid design-revision entry")
    record_step = "verify-design" if pkg == "cliargs" else "proof-gate"
    require(steps["design-review"].get("transitions") ==
            [{"toStepId": record_step, "label": "approved"},
             {"toStepId": "design-revision", "label": "!(approved)"}],
            f"{pkg} invalid approved review path")
    review_prompt = (base / nodes[steps["review"]["nodeId"]]["promptTemplateFile"]).read_text()
    require("payload.accepted" in review_prompt and "payload.verdict" in review_prompt,
            f"{pkg} missing final review contract")
    obligations = {
        "adapter": ("terminal evidence", "cancellation", "close failure", "overflow-safe"),
        "aicli": ("unauthorized", "help", "invalid input", "at most one dispatch", "no output on noncompletion", "preservation of cancellation"),
        "pdfcli": ("successful complete read", "range", "overflow", "no file effects on help or denied requests", "cleanup authorization", "at most one publication"),
        "cliargs": ("selection and terminator behavior", "including invalid input"),
        "flowgraph": ("must not use native_decide",),
    }
    for role in ("design", "design-revision", "design-review"):
        prompt = (base / nodes[steps[role]["nodeId"]]["promptTemplateFile"]).read_text().lower()
        for obligation in obligations.get(pkg, ()):
            require(obligation in prompt, f"{pkg} {role} missing proof obligation: {obligation}")
        if role == "design-review" and pkg in ("adapter", "aicli", "pdfcli"):
            require("write request changes alone on the first line" in prompt,
                    f"{pkg} missing rejection heading")
    check_prompts(pkg, base, nodes, steps)
    recheck = "verify-proof" if pkg == "cliargs" else "proof-recheck"
    routes = {"design": [{"toStepId": "design-review"}],
              record_step: [{"toStepId": "implement", "label": "passed"}],
              "implement": [{"toStepId": "test"}],
              "test": [{"toStepId": recheck}],
              recheck: [{"toStepId": "review", "label": "passed"}],
              "review": []}
    for step_id, expected_edges in routes.items():
        require(steps[step_id].get("transitions", []) == expected_edges,
                f"{pkg} invalid routing at {step_id}")
    seen = set()
    path = []
    current = graph["entryStepId"]
    while current:
        require(current not in seen, f"{pkg} cycle at {current}")
        seen.add(current)
        step = steps[current]
        node = nodes[step["nodeId"]]
        if node.get("nodeType") == "command":
            cmd = node["command"]
            mode = "recheck" if "record" in path else "record"
            invocation = f"mise exec -- sh scripts/verify-design.sh {pkg} {mode} >&2"
            require(cmd["executable"] == "/bin/sh" and
                    cmd["arguments"] == ["-ec",
                        f'exec python3 -B scripts/migration/proof_gate.py {pkg} {mode} "$1"',
                        "noko-proof-gate", invocation],
                    f"{pkg} missing blocking audit at {current}")
            path.append(mode)
        else:
            path.append((current, node["executionBackend"], node["model"]))
        edges = step.get("transitions", [])
        require(len(edges) <= 1 or current == "design-review", f"{pkg} extra path at {current}")
        if node.get("nodeType") == "command":
            require(len(edges) == 1 and edges[0].get("label") == "passed",
                    f"{pkg} invalid gate successor at {current}")
        current = edges[0]["toStepId"] if edges else None
    agents = [(step, *PROFILES[step][:2]) for step in ("design", "design-review", "implement", "test", "review")]
    expected = agents[:2] + ["record"] + agents[2:4] + ["recheck", agents[-1]]
    require(path == expected,
            f"{pkg} invalid model or gate order {path}")
    print(f"{pkg} workflow roles and audit order verified")


COMPLETION_CODEX_ARGS = ["--disable", "fast_mode", "--disable", "ultrafast_mode"]
COMPLETION = {
    "noko-completion-plan": {"plan": "gpt-6.3-astra"},
    "noko-completion-slice": {"design": "gpt-6.3-astra", "design-review": NEON[1],
                              "implement": "gpt-6.2-sol", "implementation-review": NEON[1]},
}
COMPLETION_ROUTES = {
    "noko-completion-plan": {"plan": [("plan-check", None)], "plan-check": [("plan", "!(passed)")]},
    "noko-completion-slice": {
        "design": [("design-seal", None)], "design-seal": [("design-review", None)],
        "design-review": [("implement", "approved"), ("design", "!(approved)")],
        "implement": [("verify", None)],
        "verify": [("implementation-review", "reviewable"), ("implement", "!(reviewable)")],
        "implementation-review": [("accept", "approved"), ("design", "!(approved) && needsDesign"),
                                  ("implement", "!(approved) && !(needsDesign)")],
        "accept": [("verify", "!(accepted)")]},
}


def check_completion(label, workflows):
    """The two bundles that finish the migration, with the roles the owner set for them."""
    _, nodes, steps = load(workflows / label)
    routes = {name: [(e["toStepId"], e.get("label")) for e in step.get("transitions", [])]
              for name, step in steps.items()}
    require(routes == COMPLETION_ROUTES[label], f"{label} invalid routing")
    require(all(step["nodeId"] == name and nodes[name]["id"] == name for name, step in steps.items()),
            f"{label} invalid step bindings")
    agents = {n: node for n, node in nodes.items() if node.get("nodeType") != "command"}
    require({n: node["model"] for n, node in agents.items()} == COMPLETION[label], f"{label} invalid models")
    for name, node in agents.items():
        codex = node["model"].startswith("gpt-")
        backend, _, key = CODEX if codex else NEON
        require(node["executionBackend"] == backend, f"{label} {name} backend")
        variables = node.get("variables", {})
        expected = COMPLETION_CODEX_ARGS if codex else []
        require(node["effort"] == "medium" and variables.get(key) == expected,
                f"{label} {name} effort or arguments")
        require(not (FOREIGN_KEYS | ARG_KEYS) & set(node), f"{label} {name} misplaced arguments")
        require(not (FOREIGN_KEYS | (ARG_KEYS - {key})) & set(variables), f"{label} {name} carries an override")
        if name.endswith("review"):
            prompt = (workflows / label / node["promptTemplateFile"]).read_text()
            require("Review only." in prompt and "P0/P1" in prompt, f"{label} {name} lacks the review policy")
            require(not STALE_REVIEW.search(prompt), f"{label} {name} prompt names a stale role or model")
    print(f"{label} roles and routing verified")


def main():
    workflows = ROOT / ".riela/workflows"
    for label in COMPLETION:
        check_completion(label, workflows)
    for package in CHECKED_IN:
        if package in LINEAR:
            check(package, workflows)
        else:
            check_branching(package, workflows / f"noko-{package}")
    check_generated()


if __name__ == "__main__":
    main()
