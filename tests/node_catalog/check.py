"""Both exact `noko node` owners, side by side, on a synthetic private tree.

Usage: check.py WORK NOKO. WORK is private scratch that does not yet exist.
Every process gets a cleared environment with HOME and temporary paths below
WORK. No node is executed. Near misses reach the agent fallback, so they are
checked in the dispatch source and never by running them.
"""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
NODE_HELP = ("Usage: noko node run [arguments]\nOptions: --variables --mock-scenario --config --env --sandbox "
             "--sandbox-options --sandbox-allow-plugin-bin --sandbox-deny-plugin-bin --sandbox-plugin-max-tier "
             "--output\n")
RRUN_USAGE = ("Usage: noko rrun <node-id> [options]\nOptions: --variables JSON|@FILE --mock-scenario FILE "
              "--config JSON --env JSON --sandbox MODE --sandbox-options JSON --sandbox-allow-plugin-bin EXE "
              "--sandbox-deny-plugin-bin EXE --sandbox-plugin-max-tier read|write|admin --output json|text\n")
SYNTHETIC = ["synthetic-one", "synthetic-two"]
QUERY_GUARD = 'if len(args) >= 3 && args[1] == "node" && (args[2] == "list" || args[2] == "search") {'
RUN_GUARD = 'if len(args) >= 3 && args[1] == "node" && args[2] == "run" {'
INSTALL_GUARD = 'if len(args) >= 3 && args[1] == "node" && args[2] == "install" {'


def require(ok, detail):
    if not ok:
        raise SystemExit("FAIL: " + str(detail))


def snapshot(root):
    return {str(p.relative_to(root)): (p.lstat().st_mode, p.read_bytes() if p.is_file() else None)
            for p in sorted(root.rglob("*"))}


def grouping():
    main = (ROOT / "odin/cmd/noko/main.odin").read_text().splitlines()
    guards = [line.strip() for line in main if line.strip().startswith("if ")]
    require([g for g in guards if 'args[1] == "node"' in g] == [QUERY_GUARD, RUN_GUARD, INSTALL_GUARD], "exact node guards")
    require(guards.index(INSTALL_GUARD) == guards.index(RUN_GUARD) + 1 == guards.index(QUERY_GUARD) + 2, "the node family is one group")


def registry_refresh(fixture, origin, path, grant, reply):
    for action in ("list", "search"):
        command = ("node", action, "new", "--registry", "main", "--output", "json")
        before = fixture.cache.read_bytes()
        fixture.expect([], *command, "--refresh", code=1, production=True)
        fixture.expect([], *command, "--refresh", code=1)
        require(fixture.cache.read_bytes() == before, "offline node query touched the index")
        body = fixture.body(fixture.record("new"))
        fixture.responses[origin, path] = reply(200, body)
        out, err = fixture.expect([(origin, path)], *command, "--refresh", grant)
        require(json.loads(out) == {"nodes": ["new"]} and not err, (action, out, err))
        require(fixture.cache.read_bytes() == body, "node query did not publish its index")
        out, err = fixture.expect([], *command, production=True)
        require(json.loads(out) == {"nodes": ["new"]} and not err, (action, out, err))
        out, err = fixture.expect([], "node", "run", "new", code=2, production=True)
        require(out == "" and "unsupported execution request" in err, (out, err))
        excessive = b"x" * (1024 * 1024 + 1)
        for frame in (reply(200, excessive), reply(200, excessive, chunked=True)):
            fixture.responses[origin, path] = frame
            fixture.expect([(origin, path)], *command, "--refresh", grant, code=1)
            require(fixture.cache.read_bytes() == body, "oversized node index replaced cache")


def main():
    work, noko = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    grouping()
    home, project, tmp = work / "home", work / "project", work / "tmp"
    for path in (home, project, tmp):
        path.mkdir(parents=True)
    declaration = home / ".noko/workflows/synthetic/workflow.json"
    declaration.parent.mkdir(parents=True)
    declaration.write_text(json.dumps({"workflowId": "synthetic", "nodes": [{"id": i} for i in SYNTHETIC]}))
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp)}

    def exact(args, code=0, out="", err=""):
        before = snapshot(work)
        result = subprocess.run([str(noko), *args], cwd=project, env=env, capture_output=True, timeout=120)
        got = (result.returncode, result.stdout, result.stderr)
        require(got == (code, out.encode(), err.encode()), (args, got))
        require(snapshot(work) == before, (args, "changed the tree"))

    ids = sorted(["agent", "fail", "literal", "pass", *SYNTHETIC])
    for action in ("list", "search"):
        exact(["node", action, "--scope", "user", "--output", "json"],
              out=json.dumps({"nodes": ids}, separators=(",", ":")) + "\n")
        exact(["node", action, "synthetic", "--scope", "user", "--output", "json"],
              out=json.dumps({"nodes": SYNTHETIC}, separators=(",", ":")) + "\n")

    # `node run` honors help anywhere. The alias honors only a sole help word.
    exact(["node", "run", "--help"], out=NODE_HELP)
    exact(["node", "run", SYNTHETIC[0], "--help"], out=NODE_HELP)
    exact(["rrun", "--help"], out=RRUN_USAGE)
    exact(["rrun", SYNTHETIC[0], "--help"], code=2, err="missing value for --help\n")
    for owner in (["node", "run"], ["rrun"]):
        exact(owner, code=2, err=RRUN_USAGE)
        exact([*owner, SYNTHETIC[0], "--output", "table"], code=2, err="invalid option --output\n")
    print("node family passed")


if __name__ == "__main__":
    main()
