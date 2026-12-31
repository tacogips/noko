"""Check the public CLI refuses forged selectors without touching a store."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import odin_paths

from speech_fixture import write


def main(binary, log_path):
    root = odin_paths.build_dir(ROOT)
    with tempfile.TemporaryDirectory(prefix="run.", dir=root) as scratch, Path(log_path).open("w") as log:
        home = Path(scratch) / "home"
        home.mkdir(mode=0o700)
        write(home)
        env = dict(os.environ, HOME=str(home), TMPDIR=scratch, TMP=scratch, TEMP=scratch, XDG_CONFIG_HOME="")
        for key in ("NOKO_OTEL_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT"):
            env.pop(key, None)
        store = home / "runs"
        plan = home / "plan.json"
        args = ["--store", str(store), "--run-id", "1"]
        scenarios = (
            ["run", *args, str(plan)],
            ["run", *args, "--media-grant", "../fixture", str(plan)],
            ["run", *args, "--media-grant", "fixture", "--media-grant", "fixture", str(plan)],
            ["run", *args, "--media-grant", "fixture", "--pause-uncertain", str(plan)],
            ["run", *args, "--media-grant", "absent", str(plan)],
            ["status", *args, "--media-grant", "fixture"],
        )
        status = 0
        for scenario in scenarios:
            cmd = [binary, "workflow", *scenario]
            print(*cmd, file=log, flush=True)
            result = subprocess.run(cmd, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode}", file=log, flush=True)
            if result.returncode not in (1, 2) or (store / "h-0000000000000001").exists():
                print("expected refusal before host directory creation", file=log, flush=True)
                status = 1
        print(f"overall exit {status}", file=log)
    return status


if __name__ == "__main__":
    raise SystemExit(main(*sys.argv[1:]))
