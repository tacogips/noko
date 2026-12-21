"""Prepare the offline Claude fixture for the durable worker consumer test.

Usage: python prepare.py ABSOLUTE_EMPTY_OR_NEW_DIR

Writes DIR/claude (the fixture with an absolute interpreter shebang) and
DIR/home/script.json. The fixture reads no credential and uses no network.
Standard library only.
"""
import json
import os
import sys
from pathlib import Path

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]):
    sys.exit("usage: prepare.py ABSOLUTE_DIR")
ROOT = Path(__file__).resolve().parents[2]
out = Path(sys.argv[1])
(out / "home").mkdir(parents=True, exist_ok=True)
exe = out / "claude"
exe.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
exe.chmod(0o755)
rules = [{"prompt": p, "action": "reply", "text": "r-" + p} for p in ("one", "two", "three")]
(out / "home" / "script.json").write_text(json.dumps({"rules": rules, "default": {"action": "exit", "code": 93}}))
