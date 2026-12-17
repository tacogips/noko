"""Check logical and resolved paths at the offline app-server boundary."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir

SERVER = ROOT / "odin/agentpolicy/worker/integration/fixture/codex.py"


def check(directory, home, codex, thread, accepted):
    handshake = [
        dict(id=1, method="initialize", params=dict(clientInfo=dict(name="miko"))),
        dict(method="initialized", params={}),
        dict(id=2, method="thread/start", params=dict(
            cwd=str(thread), model="gpt-test-1", sandbox="read-only",
            approvalPolicy="never", config=dict(web_search="disabled", mcp_servers={}))),
    ]
    result = subprocess.run([SERVER, "app-server"], cwd=directory,
                            env=dict(HOME=str(home), CODEX_HOME=str(codex)),
                            input="".join(json.dumps(x) + "\n" for x in handshake),
                            capture_output=True, text=True, timeout=10)
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    if accepted:
        if result.returncode or result.stderr or replies != [
            {"id": 1, "result": {"codexHome": str(codex)}},
            {"id": 2, "result": {"thread": {"id": "thr-1"}}},
        ]:
            raise ValueError((result.returncode, replies, result.stderr))
    elif (result.returncode != 1 or not result.stderr.rstrip().endswith("AssertionError")
          or any(row["id"] == 2 for row in replies)):
        raise ValueError("wrong directory was accepted or failed for the wrong reason")


with tempfile.TemporaryDirectory(dir=build_dir(ROOT), prefix="run.") as tmp:
    root = Path(tmp)
    real = root / "build volume" / "codex"
    other = root / "other" / "codex"
    for path in (real, other):
        for name in ("home", "codex-home"):
            (path / name).mkdir(parents=True)
    (root / ".raven").symlink_to(real.parent, target_is_directory=True)
    logical = root / ".raven" / "codex"
    for cwd in (real, logical):
        check(cwd, cwd / "home", cwd / "codex-home", cwd, True)
    check(logical, other / "home", other / "codex-home", other, False)
    check(logical, logical / "home", other / "codex-home", logical, False)
    check(logical, logical / "home", logical / "codex-home", other, False)
    check(logical, logical / "home", logical / "codex-home", real, False)
print("Agent policy fixture paths passed for real and linked directories and four invalid combinations")
