"""Run the media unit consumers with an isolated HOME and complete logs."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import odin_paths


def main(output, packages):
    output = Path(output).absolute()
    stem = odin_paths.build_dir(ROOT)
    status = 0
    for package in packages:
        with tempfile.TemporaryDirectory(prefix="run.", dir=stem) as scratch:
            home = Path(scratch) / "home"
            home.mkdir(mode=0o700)
            env = dict(os.environ, HOME=str(home), TMPDIR=scratch, TMP=scratch, TEMP=scratch)
            vet = [
                f"-vet-packages:{package}", "-vet-nil-deref", "-vet-uninitialized",
                "-vet-atomic-access",
            ]
            argv = [
                "odin", "test", str(ROOT / "odin" / package), check_modes.tool(), *vet,
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{output / package}",
            ]
            path = output / f"{package}.log"
            with path.open("w") as evidence:
                print(*argv, file=evidence, flush=True)
                result = subprocess.run(argv, cwd=ROOT, env=env, stdout=evidence, stderr=subprocess.STDOUT)
                print(f"exit {result.returncode}", file=evidence)
            print(f"{path} exit {result.returncode}", flush=True)
            if result.returncode:
                print(path.read_text(), flush=True)
                status = 1
    return status


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1], sys.argv[2:]))
