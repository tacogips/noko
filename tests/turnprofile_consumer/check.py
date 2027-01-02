"""Build the public turnprofile consumer and require its differential line.

Usage: check.py OUT_DIR. Builds both optimization modes into OUT_DIR, which the
caller owns. Reads no network, environment secret or user file.
"""
from pathlib import Path
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
failed = []
for mode in check_modes.select(("none", "speed")):
    binary = out / f"turnprofile-consumer-{mode}"
    build = subprocess.run(
        ["odin", "build", "tests/turnprofile_consumer", "-vet", f"-o:{mode}", f"-out:{binary}"],
        capture_output=True, text=True, timeout=600)
    if build.returncode:
        failed.append(f"{mode} build failed: {build.stdout}{build.stderr}")
        continue
    run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60, env={})
    if run.returncode or run.stderr or not run.stdout.startswith("turnprofile consumer matched "):
        failed.append(f"{mode} run failed: exit={run.returncode} stdout={run.stdout!r} stderr={run.stderr!r}")
    else:
        print(f"{mode}: {run.stdout.strip()}")
if failed:
    sys.exit("\n".join(failed))
