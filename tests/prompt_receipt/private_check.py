#!/usr/bin/env python3
"""Compile probes that the private seams of the new mode stay private.

    python -B tests/prompt_receipt/private_check.py SCRATCH_DIRECTORY

Each probe imports a scratch copy of one package. The public control must pass
and each private name must be refused by name.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PROBES = {
    "runstore": ("prompt_charge_ok",
                 ["append_prompt_internal", "create_prompt_internal", "prompt_walk", "native_select"]),
    "runhost": ("prompt_measure",
                ["prompt_pair", "prompt_intent", "build_binding_v5", "prompt_snapshot_verify"]),
}


def check(mirror, package, names):
    probe = mirror / "odin" / ("probe_" + package)
    probe.mkdir(exist_ok=True)
    # Odin names the import alias in its refusal, so alias with the package name.
    body = "".join(f"\t_ = {package}.{name}\n" for name in names)
    (probe / "main.odin").write_text(
        f'package main\n\nimport {package} "../{package}"\n\nmain :: proc() {{\n{body}}}\n')
    result = subprocess.run(["odin", "check", str(probe), "-thread-count:1"], cwd=mirror, timeout=300,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return result.returncode, result.stdout.decode(errors="replace")


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: private_check.py SCRATCH_DIRECTORY")
    mirror = Path(tempfile.mkdtemp(prefix="private.", dir=Path(sys.argv[1]).resolve(strict=True)))
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", mirror / "vendor")
    for package, (public, private) in PROBES.items():
        code, output = check(mirror, package, [public])
        if code != 0:
            raise ValueError(f"public control of {package} failed: {output[-2000:]}")
        code, output = check(mirror, package, private)
        (mirror / (package + ".log")).write_text(output)
        missing = [n for n in private if f"'{n}' is not exported by '{package}'" not in output]
        if code == 0 or missing:
            raise ValueError(f"{package} private access not denied for {missing}: {output[-2000:]}")
        print(f"private access denied for {len(private)} names of {package}")


if __name__ == "__main__":
    main()
