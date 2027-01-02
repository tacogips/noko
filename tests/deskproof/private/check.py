"""Exercise private Darwin observation points without modifying the original packages."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]
import check_modes
import native_tests

FIXTURES = {
    "appservice": ("appservice", "appservice.deskproof_owner_generation_max", 2),
    "instances": ("appscreens/instances", "instances_screen.deskproof_instance_review_authorization", 33),
    "desktopdelivery/local": ("desktopdelivery/local", "deliverylocal.deskproof_deliverylocal_custody", 27),
    "desktopjobs": ("desktopjobs", "desktopjobs.deskproof_private_desktopjobs_handoff", 31),
}
VET = ["-vet", "-custom-attribute:raven_checked,raven_wrap"]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def production(tree):
    result = {}
    for directory, dirs, files in os.walk(tree):
        dirs[:] = sorted(set(dirs) - {".raven", "proofs", "__pycache__"})
        for name in sorted(files):
            if name.endswith(("_test.odin", ".bin", ".pyc")):
                continue
            path = Path(directory) / name
            result[str(path.relative_to(tree))] = digest(path)
    return result


def invocation(args, env, log):
    with log.open("xb") as stream:
        result = subprocess.run(list(map(str, args)), stdin=subprocess.DEVNULL, stdout=stream,
                                stderr=subprocess.STDOUT, env=env, cwd=ROOT, timeout=300)
    return result.returncode, log.read_text(errors="replace")


def observe(owner, fixture, work, out, mode, cases):
    target, test, count = FIXTURES[owner]
    tree = work / "odin"
    label = owner.replace("/", "-") + "-" + mode
    directory = out / label
    directory.mkdir(mode=0o700)
    scratch = Path(tempfile.mkdtemp(dir=work))
    home = scratch / "home"
    home.mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), HOME=str(home),
               XDG_CONFIG_HOME=str(home / ".config"), XDG_STATE_HOME=str(home / ".local/state"),
               XDG_CACHE_HOME=str(home / ".cache"), NO_COLOR="1", OTEL_SDK_DISABLED="true")
    copy = tree / target / fixture.name
    shutil.copyfile(fixture, copy)
    try:
        flags = [*VET, "-o:" + mode]
        if owner == "desktopjobs":
            child = tree / "deskproof_child"
            child.mkdir(exist_ok=True)
            child_source = fixture.parent / "child/main_darwin.odin"
            shutil.copyfile(child_source, child / child_source.name)
            if invocation(["odin", "build", child, *flags, "-out:" + str(directory / "noko")], env,
                          directory / "worker.log")[0]:
                raise RuntimeError("worker build failed")
        args = ["odin", "test", copy.parent, *flags, "-out:" + str(directory / "witness"),
                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", native_tests.STATE_LOG]
        code, output = invocation(args, env, directory / "test.log")
        if digest(copy) != digest(fixture):
            raise RuntimeError("fixture changed in flight")
        native_tests.exact([test], code, output)
        if owner == "desktopjobs":
            observed = re.findall(r"(?m)^deskproof desktopjobs (\w+)$", output)
        else:
            prefix = re.escape(str(fixture.relative_to(ROOT)))
            observed = re.findall(r"(?m)^" + prefix + r"/(\S+) observed through step=\d+$", output)
        if len(observed) != count or sorted(observed) != sorted(cases):
            raise RuntimeError(f"expected {count} case markers, got {observed}")
        print(label, "passed", count, flush=True)
    finally:
        copy.unlink()


def main(args):
    selected = args or list(FIXTURES)
    if not set(selected) <= FIXTURES.keys() or len(selected) != len(set(selected)):
        raise ValueError("unknown or duplicate fixture")
    os.umask(0o077)
    root = Path(subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip())
    output = os.environ.get("RAVEN_OUTPUT_DIR") or subprocess.check_output(
        ["bin/raven", "home"], cwd=ROOT, text=True).strip()
    if not root.is_absolute() or not Path(output).is_absolute():
        raise ValueError("expected absolute build roots")
    out = Path(tempfile.mkdtemp(prefix="deskproof-private.", dir=Path(output).resolve(strict=True)))
    print(out, flush=True)
    manifest = json.loads((HERE / "cases.json").read_bytes())
    sources = production(ROOT / "odin")
    fixtures = {str(p.relative_to(ROOT)): digest(p) for p in sorted(HERE.rglob("*.odin"))}
    plist = Path("packaging/desktop/stage-info.plist.in")
    fixtures[str(plist)] = digest(ROOT / plist)
    (out / "inputs.json").write_text(json.dumps({"production": sources, "fixtures": fixtures,
                                                 "cases": manifest}, sort_keys=True))
    failures = []
    with tempfile.TemporaryDirectory(prefix="run.", dir=root) as tmp:
        work = Path(tmp)
        tree = work / "odin"
        shutil.copytree(ROOT / "odin", tree, symlinks=True, ignore=shutil.ignore_patterns(
            ".raven", "*.bin", "proofs", "*_test.odin", "*.pyc", "__pycache__"))
        for shared in ("vendor", "examples", "tests"):
            (work / shared).symlink_to(ROOT / shared)
        (work / plist).parent.mkdir(parents=True)
        shutil.copyfile(ROOT / plist, work / plist)
        if production(tree) != sources:
            raise RuntimeError("staged sources differ")
        for mode in check_modes.select(("none", "speed")):
            for owner in selected:
                fixture, = (HERE / owner).glob("*_darwin_test.odin")
                try:
                    observe(owner, fixture, work, out, mode, manifest[owner])
                except (RuntimeError, OSError, subprocess.TimeoutExpired, native_tests.Rejected) as error:
                    failures.append((owner, mode))
                    print(owner, mode, str(error)[:240], file=sys.stderr, flush=True)
        if (tree / "deskproof_child").exists():
            shutil.rmtree(tree / "deskproof_child")
        if digest(work / plist) != fixtures[str(plist)] or production(tree) != sources or production(ROOT / "odin") != sources or any(
                digest(ROOT / key) != value for key, value in fixtures.items()):
            raise RuntimeError("production or fixture source drift")
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
