"""Private compiler outputs. The release paths are only ever observed."""
import hashlib
import os
import shlex
import subprocess
import tomllib

from harness import ROOT

RELEASE_PATHS = (".raven/bin/noko", ".raven/bin/runhost-driver", "bin/runhost-driver")
MODE_FLAGS = {"debug": ["-debug", "-o:none"], "speed": ["-o:speed"]}


class BuildError(Exception):
    pass


class DestinationError(Exception):
    pass


def release_state():
    state = []
    for name in RELEASE_PATHS:
        path = ROOT / name
        try:
            info = path.lstat()
        except FileNotFoundError:
            state.append((name, None))
            continue
        state.append((name, (info.st_mode, info.st_ino, info.st_size, info.st_mtime_ns,
                             hashlib.sha256(path.read_bytes()).hexdigest())))
    return state


def vet_flags():
    """The full production vet flags, read from the build:noko task."""
    with (ROOT / "mise.toml").open("rb") as handle:
        script = tomllib.load(handle)["tasks"]["build:noko"]["run"]
    lines = [line for line in script.splitlines() if line.startswith("odin build odin/cmd/noko ")]
    if len(lines) != 1:
        raise BuildError("cannot find the production build line")
    flags = [word for word in shlex.split(lines[0]) if word == "-vet" or word.startswith("-vet-packages:")]
    if len(flags) != 2:
        raise BuildError("production vet flags are missing")
    return flags


def check_destinations(args, private):
    """Reject any compiler output outside the private directory before launch."""
    outputs = [arg for arg in args if arg.startswith("-out")]
    if len(outputs) != 1 or not outputs[0].startswith("-out:"):
        raise DestinationError("expected exactly one -out: argument")
    target = (ROOT / outputs[0][5:]).resolve()
    if target.parent != private.resolve(strict=True):
        raise DestinationError(f"output outside the private build directory: {target}")


def compile_private(args, private, log):
    """Run one odin build whose output stays in `private`, on success or failure."""
    check_destinations(args, private)
    before = release_state()
    env = dict(os.environ, TMPDIR=str(private), TMP=str(private), TEMP=str(private))
    result = subprocess.run(["mise", "exec", "--", "odin", "build", *args], cwd=ROOT, env=env,
                            capture_output=True, text=True, timeout=600)
    log.append(f"build {args!r} exit {result.returncode}\n{result.stdout}{result.stderr}")
    if release_state() != before:
        raise BuildError("a release path changed during a private build")
    if result.returncode:
        raise BuildError(f"build exit {result.returncode}\n{result.stdout}{result.stderr}")


def build_pair(mode, private, log):
    """A fresh private directory holding the normal CLI and the test driver."""
    private.mkdir(mode=0o700)
    binary, driver = private / "noko", private / "runhost-driver"
    compile_private(["odin/cmd/noko", *vet_flags(), *MODE_FLAGS[mode], f"-out:{binary}"], private, log)
    compile_private(["odin/runhost/tests/driver", "-vet", *MODE_FLAGS[mode], "-define:RUNHOST_DRIVER=true",
                     f"-out:{driver}"], private, log)
    return supplied_pair(private)


def supplied_pair(private):
    private = private.resolve(strict=True)
    if private in {(ROOT / name).resolve().parent for name in RELEASE_PATHS}:
        raise DestinationError("a release directory is not a private pair")
    binary, driver = private / "noko", private / "runhost-driver"
    for path in (binary, driver):
        if not path.is_file() or not os.access(path, os.X_OK):
            raise BuildError(f"missing executable {path}")
    return binary, driver
