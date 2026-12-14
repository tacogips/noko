"""Assert externally observable dispatch counts including failures and replay."""
from pathlib import Path
import subprocess
import sys
import tempfile

work = Path(tempfile.mkdtemp(dir=".raven", prefix="consumer.")).resolve()
child = work / "offline provider"
child.write_text(f"#!{sys.executable} -I\n" + Path(__file__).with_name("child.py").read_text())
child.chmod(0o700)
prompt = '--remote=本番 "承認"\n--help'
local = ["--", prompt]
cases = {
    "late": (local, "Timed_Out 1 1 1", 0),
    "clock": (local, "In_Flight Duplicate_Dispatch\nNone 1 1 1", 0),
    "reentrant": (local, "In_Flight Duplicate_Dispatch\nCancelled 0 0 0", 0),
    "help": (["--help", *local], "Help", 0),
    "conflict": (["--remote=dev", "--all-remotes", *local], "Reject", 0),
    "duplicate": (["--remote=dev", "--remote=dev", *local], "Reject", 0),
    "remote": (["--remote=dev", *local], "NotLocalPrompt", 0),
    "empty": (["--"], "NotLocalPrompt", 0),
    "blank": (["--", "  "], "Invalid_Prompt 0 0 0", 0),
    "tools": (local, "Tools_Unavailable 0 0 0", 0),
    "cancel": (local, "Cancelled 0 0 0", 0),
    "ok": (local, "None 1 1 1", 1),
    "unknown": (local, "Unverified 1 1 1", 1),
    "truncated": (local, "Truncated 1 1 1", 1),
}
failed = []
for name, (args, expected, count) in cases.items():
    cwd = work / name
    cwd.mkdir()
    result = subprocess.run(
        [sys.argv[1], name, child, cwd, *args], env={"NOKO_PARENT_ONLY": "canary"},
        capture_output=True, text=True, timeout=15,
    )
    calls = cwd / "calls"
    observed = calls.read_bytes() if calls.exists() else b""
    if (result.returncode or result.stderr or result.stdout.strip() != expected
            or observed != b"x" * count):
        failed.append(f"{name} failed: exit={result.returncode}, calls={len(observed)}, "
                 f"expected {expected!r}, stdout={result.stdout!r}, stderr={result.stderr!r}")
if failed:
    sys.exit("\n".join(failed))
print(f"Offline Noko consumer passed {len(cases)} cases")
