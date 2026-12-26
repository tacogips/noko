#!/usr/bin/env python3
"""Builds the fixture programs of tests/cli_package/check.py.

Argument: an existing directory. Each variant gets its own directory that holds
the program as both noko and noko-storage.
"""
import concurrent.futures
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
# name: (version define or None, mode)
VARIANTS = {
    "0.1.0": ("0.1.0", 0),
    "0.2.0": ("0.2.0", 0),
    "dev": (None, 0),
    "hang": ("0.1.0", 1),
    "fail": ("0.1.0", 2),
    "chatty": ("0.1.0", 3),
    "sibling": ("0.1.0", 4),
}
TIMEOUT = 1800


def build(out, name):
    version, mode = VARIANTS[name]
    directory = out / name
    directory.mkdir()
    program = directory / "noko"
    flags = [f"-define:FIXTURE_MODE={mode}"]
    if version:
        flags.append(f"-define:FIXTURE_VERSION={version}")
    subprocess.run(["odin", "build", "tests/cli_package/fixture", "-vet", check_modes.tool(), "-minimum-os-version:26.0", *flags,
                    f"-out:{program}"], cwd=ROOT, check=True, timeout=TIMEOUT)
    shutil.copy2(program, directory / "noko-storage")


def main():
    out = Path(sys.argv[1]).resolve()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        for job in [pool.submit(build, out, name) for name in VARIANTS]:
            job.result()
    print(f"cli_package fixtures: {len(VARIANTS)} built")


main()
