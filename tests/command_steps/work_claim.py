#!/usr/bin/env python3
"""The ten mutation drivers must only create their work directory.

Each driver's main runs with no controls, so nothing is staged or compiled.
Tree removal and subprocesses are replaced by recorders: any call to them is a
failure. Sentinels that exist before a claim must be unchanged after it."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import mutation_work  # noqa: E402
import odin_paths  # noqa: E402

DRIVERS = ["command_steps", "container_steps", "data_steps", "dynamic_fanout", "git_steps", "otlp_traces",
           "plugin_steps", "state_steps", "step_combinations", "workflow_calls"]


def load(name):
    spec = importlib.util.spec_from_file_location("claim_" + name, ROOT / "tests" / name / "mutations.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.CONTROLS = []
    return module


def run(module, argument):
    """The exit value of one driver run. 0 and None both mean success."""
    sys.argv = ["mutations.py", str(argument)]
    try:
        module.main()
    except SystemExit as stopped:
        return stopped.code
    return None


def snapshot(path):
    """Every entry below path without following links, with file bytes."""
    found = {}
    for folder, dirs, files in os.walk(path):
        for name in dirs + files:
            entry = Path(folder) / name
            if entry.is_symlink():
                found[str(entry)] = ("link", os.readlink(entry))
            elif entry.is_file():
                found[str(entry)] = ("file", entry.read_bytes())
            else:
                found[str(entry)] = ("dir", b"")
    return found


def main():
    base = Path(tempfile.mkdtemp()).resolve()
    saved_root = os.environ.get("ODIN_BUILD_ROOT")
    saved = (shutil.rmtree, subprocess.run, sys.argv)
    destructive = []
    failures = []

    def forbidden(*args, **kwargs):
        destructive.append(args[0] if args else kwargs)

    def check(ok, text):
        if not ok:
            failures.append(text)

    try:
        os.environ["ODIN_BUILD_ROOT"] = str(base / "build-root")
        private = odin_paths.build_dir(ROOT) / "run.claim"
        private.mkdir()
        outside = base / "outside"
        outside.mkdir()
        (outside / "sentinel").write_text("outside")
        (private / "existing").mkdir()
        (private / "existing" / "sentinel").write_text("existing")
        (private / "file").write_text("file")
        (private / "link").symlink_to(outside)
        (private / "dangling").symlink_to(base / "nowhere")
        refused = [private / "existing", private / "file", private / "link", private / "dangling",
                   private / "link" / "new", private / "file" / "new", private / "missing" / "new",
                   private / ".." / ".." / "escaped", outside / "new", odin_paths.build_dir(ROOT)]
        shutil.rmtree = forbidden
        subprocess.run = forbidden
        modules = [(name, load(name)) for name in DRIVERS]
        check(len(modules) == 10, "not ten drivers")
        for name, module in modules:
            before = snapshot(base)
            for argument in refused:
                code = run(module, argument)
                check(code not in (0, None), "%s accepted %s" % (name, argument))
            check(snapshot(base) == before, "%s changed the sentinels" % name)
            fresh = private / ("fresh-" + name)
            check(run(module, fresh) in (0, None) and fresh.is_dir() and not fresh.is_symlink(),
                  "%s refused a fresh path" % name)
            check(run(module, fresh) not in (0, None), "%s claimed one path twice" % name)

        def claim(path):
            try:
                mutation_work.claim_work(path)
                return True
            except SystemExit:
                return False

        for turn in range(16):
            path = private / ("race-%d" % turn)
            with ThreadPoolExecutor(2) as pool:
                won = list(pool.map(claim, [path, path]))
            check(sorted(won) == [False, True], "race %d had winners %r" % (turn, won))
        check(not destructive, "destructive or compiling calls: %r" % destructive)
    finally:
        shutil.rmtree, subprocess.run, sys.argv = saved
        if saved_root is None:
            os.environ.pop("ODIN_BUILD_ROOT", None)
        else:
            os.environ["ODIN_BUILD_ROOT"] = saved_root
    for failure in failures:
        print("FAIL " + failure)
    print("work claim: %d drivers, %d failures" % (len(DRIVERS), len(failures)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
