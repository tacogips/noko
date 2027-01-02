"""Offline Claude protocol fixture. The harness prepends an isolated interpreter."""
import json
import os
from pathlib import Path
import sys

cwd = Path.cwd()
with (cwd / "calls").open("ab") as calls:
    calls.write(b"x")

assert os.environ["HOME"] == str(cwd)
assert os.environ["PATH"] == "/usr/bin:/bin"
assert "NOKO_PARENT_ONLY" not in os.environ
assert sys.argv[1:] == [
    "-p", "--input-format", "stream-json", "--output-format", "stream-json",
    "--verbose", "--include-partial-messages", "--tools", "",
    "--permission-mode", "dontAsk", "--disable-slash-commands",
    "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
    "--no-session-persistence",
]
assert json.load(sys.stdin) == {
    "type": "user",
    "message": {"role": "user", "content": [
        {"type": "text", "text": '--remote=本番 "承認"\n--help'}
    ]},
}

print(json.dumps({"type": "system", "subtype": "init", "session_id": "offline", "model": "local"}))
frame = {"type": "result", "subtype": "success", "session_id": "offline",
         "is_error": False, "result": "確認済み"}
if cwd.name != "unknown":
    frame["stop_reason"] = "max_tokens" if cwd.name == "truncated" else "end_turn"
print(json.dumps(frame, ensure_ascii=False))
