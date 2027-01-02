"""Verify both Flowproof corpora against the native consumers."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
INVENTORY = {
    "selection": "scope secondary ticket storage".split(),
    "publication": "claim receipt pending staged committed partial stale draft created".split(),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    item = {}
    for name, value in pairs:
        require(name not in item, f"duplicate manifest key: {name}")
        item[name] = value
    return item


def contents(directory, expected):
    info = directory.lstat()
    require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700,
            f"expected private directory: {directory}")
    require({path.name for path in directory.iterdir()} == set(expected), f"unexpected inventory: {directory}")


def read_product(path, limit):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and stat.S_IMODE(info.st_mode) == 0o600
            and 0 < info.st_size <= limit, f"invalid product: {path}")
    data = path.read_bytes()
    require(len(data) == info.st_size, f"size changed: {path}")
    return data


def check_inventory(scope):
    contents(scope, INVENTORY)
    for name, runs in INVENTORY.items():
        directory = scope / name
        contents(directory, ("manifest.json", "named", "random"))
        raw = read_product(directory / "manifest.json", 1024 * 1024)
        manifest = json.loads(raw, object_pairs_hook=unique)
        require(set(manifest) == {"schema", "module", "model", "named", "random"}
                and type(manifest["schema"]) is int and manifest["schema"] == 1
                and manifest["module"] == name and manifest["model"] == f"tests/flowproof/{name}.qnt",
                f"wrong manifest identity: {name}")
        budget = 128 * 1024 * 1024
        for kind, ids in (("named", [run + "_run" for run in runs]), ("random", range(100))):
            filenames = [f"{value}.itf.json" for value in ids]
            contents(directory / kind, filenames)
            entries = manifest[kind]
            require(type(entries) is list and len(entries) == len(filenames), f"wrong {name} {kind} count")
            for filename, entry in zip(filenames, entries, strict=True):
                path = directory / kind / filename
                data = read_product(path, budget)
                budget -= len(data)
                require(entry == {"path": f"{kind}/{filename}", "bytes": len(data),
                                  "sha256": hashlib.sha256(data).hexdigest()}, f"product mismatch: {path}")
        print(f"flowproof {name}: {len(runs)} witnesses + 100 random, manifest {hashlib.sha256(raw).hexdigest()}")


def collect(execute_group):
    output = os.environ.get("RAVEN_OUTPUT_DIR") or subprocess.check_output(
        ["bin/raven", "home"], cwd=ROOT, text=True).strip()
    require(output and Path(output).is_absolute(), "missing Raven output directory")
    root = Path(output).resolve(strict=True)
    base = root / "flowproof"
    base.mkdir(mode=0o700, exist_ok=True)
    require(stat.S_ISDIR(base.lstat().st_mode), f"invalid corpus base: {base}")
    scope = Path(tempfile.mkdtemp(prefix="group-", dir=base))
    print(f"flowproof scope: {scope}", flush=True)
    env = dict(os.environ, RAVEN_OUTPUT_DIR=str(root), FLOWPROOF_CORPUS_DIR=str(scope))
    log = scope.with_suffix(".log")
    execute_group([sys.executable, "-B", "scripts/migration/formal.py", "group", "verify:flowproof"],
                  log, cwd=ROOT, env=env, check=True)
    check_inventory(scope)
    return scope, log


def main(argv=None):
    from runtime import CommandFailed, corpus_sources, require_source_pin, run_logged, verify_native

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--replay", type=Path, metavar="VERIFIED_ABSOLUTE_DIRECTORY",
                        help="run native checks on the independently verified retained pair")
    parser.add_argument("--focus", choices=("selection", "publication"),
                        help="troubleshoot one native lane with --replay; never a full verdict")
    args = parser.parse_args(argv)
    if args.focus and args.replay is None:
        parser.error("--focus requires --replay")
    try:
        sources = corpus_sources(INVENTORY)
        if args.replay is None:
            scope, group_log = collect(run_logged)
        else:
            require_source_pin(args.replay, sources)
            scope, group_log = args.replay, None
            check_inventory(scope)
        require(corpus_sources(INVENTORY) == sources, "Flowproof model inputs changed during collection")
        return verify_native(scope, INVENTORY, sources, group_log, args.focus)
    except (CommandFailed, OSError, ValueError) as error:
        print(f"flowproof: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
