#!/usr/bin/env python3
"""Two source mutants that must compile and fail a native test.

    mutants.py WORKDIR

first_model_is_default: `decode` takes the first name when the source declares
no default. write_before_check: the store publishes before it looks at the
refusal reason. Each runs on a private copy of the packages it needs.
"""

from __future__ import annotations

import pathlib
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
PACKAGES = ("approot", "modelconfig", "modelfetch", "profilemodels")

MUTANTS = (
    (
        "first_model_is_default",
        "modelfetch",
        "odin/modelfetch/decode.odin",
        "return mc.Listing{declared = declared, models = names.list[:]}, .None",
        "return mc.Listing{declared = declared if declared != \"\" else names.list[0], models = names.list[:]}, .None",
        "no_default_from_order_dates_or_alias",
    ),
    (
        "write_before_check",
        "modelconfig/store",
        "odin/modelconfig/store/store.odin",
        "\tnext, why := change(ctx, &current)\n",
        "\tnext, why := change(ctx, &current)\n"
        "\tif early, bad := mc.render(&next, a); bad == .None {\n"
        "\t\t_ = publish(home, dir, lock, early)\n"
        "\t}\n",
        "test_a_user_set_between_fetch_and_commit_is_kept",
    ),
)


def run(args: list[str], cwd: pathlib.Path) -> subprocess.CompletedProcess:
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True, timeout=1800, check=False)


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print(__doc__, file=sys.stderr)
        return 2
    if not fault_controls.wanted("verify:model-discovery", [
        (label, target, old) for label, _, target, old, _, _ in MUTANTS
        ]):
        return 0
    work = pathlib.Path(argv[0]).resolve()
    work.mkdir(parents=True, exist_ok=False)
    for label, package, target, old, new, test in MUTANTS:
        tree = work / label
        for name in PACKAGES:
            shutil.copytree(ROOT / "odin" / name, tree / "odin" / name)
        (tree / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        command = [
            "odin", "test", str(tree / "odin" / package), *check_modes.plain(), "-vet",
            "-define:MODELCONFIG_FAULTS=true", "-define:ODIN_TEST_THREADS=1",
            f"-out:{tree / 'test'}",
        ]
        clean = run(command, tree)
        if clean.returncode != 0:
            print(clean.stdout + clean.stderr)
            raise SystemExit(f"{label}: the unmutated copy fails")
        source = (tree / target).read_text(encoding="utf-8")
        if source.count(old) != 1:
            raise SystemExit(f"{label}: the mutation site changed")
        (tree / target).write_text(source.replace(old, new), encoding="utf-8")
        built = run(["odin", "check", str(tree / "odin" / package), "-no-entry-point"], tree)
        if built.returncode != 0:
            print(built.stdout + built.stderr)
            raise SystemExit(f"{label}: the mutant does not compile")
        failed = run(command, tree)
        output = failed.stdout + failed.stderr
        if failed.returncode == 0 or test not in output:
            print(output)
            raise SystemExit(f"{label}: not caught by {test}")
        print(f"mutant {label}: caught by {test}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
