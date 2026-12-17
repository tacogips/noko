"""Reject a Noko workflow that bypasses independent review or proof checking."""
import json
from pathlib import Path


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def check(pkg):
    base = Path(".riela/workflows") / f"noko-{pkg}"
    graph = json.loads((base / "workflow.json").read_text())
    nodes = {n["id"]: json.loads((base / n["nodeFile"]).read_text())
             for n in graph["nodes"]}
    steps = {s["id"]: s for s in graph["steps"]}
    agents = [
        ("design", "claude-code-agent", "claude-fable-5-2"),
        ("design-review", "claude-code-agent", "claude-opus-5-5"),
        ("implement", "muse-agent", "muse-ember-1.1"),
        ("test", "muse-agent", "muse-ember-1.1"),
        ("review", "antigravity-agent", "gemini-4-neon"),
    ]
    if pkg == "flowgraph":
        agents[:2] = [
            ("design", "codex-agent", "gpt-6.3-astra"),
            ("design-review", "antigravity-agent", "gemini-4-neon"),
        ]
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
                    cmd["arguments"][-1].startswith(invocation) and
                    ("-ec" in cmd["arguments"] or invocation + " &&" in cmd["arguments"][-1]),
                    f"{pkg} missing blocking audit at {current}")
            path.append(mode)
        else:
            if current in ("implement", "test"):
                require(node.get("effort") == "high", f"{pkg} missing high effort at {current}")
            path.append((current, node["executionBackend"], node["model"]))
        edges = step.get("transitions", [])
        require(len(edges) <= 1, f"{pkg} extra path at {current}")
        current = edges[0]["toStepId"] if edges else None
    expected = agents[:2] + ["record"] + agents[2:4] + ["recheck", agents[-1]]
    require(path == expected,
            f"{pkg} invalid model or gate order {path}")
    print(f"{pkg} workflow roles and audit order verified")


for package in ("adapter", "cliargs", "aicli", "pdfcli", "flowgraph"):
    check(package)
