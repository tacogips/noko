"""Run the Apple companion suites with the attested offline CPython mirror."""

import argparse
from contextlib import ExitStack, contextmanager
import ctypes
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PIN = "3.13.18"
ARCHIVE = "cpython-3.13.18-20261215-arm64.tar.gz"
SHA256 = "d48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8"
ARCHIVE_OVERRIDE = "NOKO_APPLE_TEST_PYTHON_ARCHIVE"
ALIASES = set("""
bin/idle3 bin/pydoc3 bin/python bin/python3 bin/python3-config
lib/pkgconfig/python3-embed.pc lib/pkgconfig/python3.pc
share/man/man1/python.1 share/man/man1/python3.1
""".split())
PYTHON = "bin/python3.13"
LIBPYTHON = "lib/libpython3.13.dylib"
STDLIB = "lib/python3.13"
REDIRECTS = """
pyvenv.cfg bin/pyvenv.cfg bin/python3._pth bin/python3.13._pth
lib/libpython3.13._pth lib/libpython3.13.dylib._pth pybuilddir.txt bin/pybuilddir.txt
Modules/Setup.local bin/Modules/Setup.local
""".split()
SYSTEM = (Path("/usr/lib"), Path("/System/Library"))
SYSTEM_ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
READ_ONLY = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
RECORDS = {"bootstrap.json", "attempts.jsonl", "handoff.json", "strict.jsonl", "calls.jsonl",
           "boundaries.log", "build.log", "commands.log"}
INSTALL_EVIDENCE = {"bootstrap/bootstrap.json", "bootstrap/attempts.jsonl", "bootstrap/handoff.json"}
INSTALLED_EVIDENCE = {"build.log", "previous/bootstrap.json", "previous/attempts.jsonl",
                      "previous/strict.jsonl", "upgrade/attempts.jsonl", "upgrade/strict.jsonl",
                      "lost-acknowledgement/attempts.jsonl", "recovered/commands.log",
                      "recovered/home/fixture/events", "notifications/home/fixture/events",
                      "audio/home/fixture/events", "rollback/commands.log"}


class Refusal(Exception):
    pass


class ChildExit(Refusal):
    def __init__(self, phase, status):
        super().__init__(f"{phase} exited with status {status}")
        self.status = status if status > 0 else 128 - status


def require(condition, message):
    if not condition:
        raise Refusal(message)


def absolute(raw):
    path = Path(raw)
    require(path.is_absolute() and raw == str(path) and not raw.startswith("//")
            and ".." not in path.parts and not any(c in raw for c in "\r\n\0"),
            f"expected a literal absolute path, got {raw!r}")
    return path


def one_line(output):
    lines = output.splitlines()
    require(len(lines) == 1, f"expected one output line, got {output!r}")
    return lines[0]


def live_directory(raw, private=False):
    path = absolute(os.fspath(raw))
    uid = os.getuid()
    for component in (*reversed(path.parents), path):
        info = component.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid in (0, uid) and not info.st_mode & 0o6022,
                f"unsafe live directory {component}")
    if private:
        require(info.st_uid == uid and stat.S_IMODE(info.st_mode) == 0o700,
                f"expected a UID-owned 0700 directory at {path}")
    return info


def receipt(log, event, **data):
    line = (json.dumps(dict(event=event, **data), default=str) + "\n").encode()
    require(log.write(line) == len(line), "short transcript write")
    log.flush()


def inspect_command(log, phase, argv, env):
    receipt(log, "command", phase=phase, argv=argv)
    try:
        result = subprocess.run(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=60, text=True, errors="backslashreplace")
    except subprocess.TimeoutExpired as error:
        receipt(log, "timeout", phase=phase, stdout=os.fsdecode(error.stdout or b""),
                stderr=os.fsdecode(error.stderr or b""))
        raise
    receipt(log, "result", phase=phase, status=result.returncode,
            stdout=result.stdout, stderr=result.stderr)
    if result.returncode:
        raise ChildExit(phase, result.returncode)
    return result.stdout


def evidence_directory(raw):
    assigned = absolute(os.environ.get("RAVEN_RUN_DIR", "")).resolve(strict=True)
    requested = absolute(raw)
    parent = requested.parent.resolve(strict=True)
    require(requested.name and parent.is_relative_to(assigned), f"evidence outside RAVEN_RUN_DIR: {requested}")
    directory = parent / requested.name
    directory.mkdir(mode=0o700)
    info = directory.lstat()
    require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o700,
            f"expected a private evidence directory: {directory}")
    return directory, assigned


def native_inputs(options, assigned):
    fixture = absolute(options.fixture_bin)
    shipped = absolute(options.shipped)
    bundle = fixture / "NokoAppleNotifier.app"
    for directory in (fixture, bundle, bundle / "Contents", bundle / "Contents/MacOS"):
        require(stat.S_ISDIR(directory.lstat().st_mode), f"expected fixture directory: {directory}")
    require(fixture.resolve(strict=True).is_relative_to(assigned), f"fixture is outside the assigned run: {fixture}")
    for path in (fixture / "noko", bundle / "Contents/MacOS/NokoAppleNotifier", shipped):
        require(stat.S_ISREG(path.lstat().st_mode) and os.access(path, os.X_OK),
                f"expected a regular executable: {path}")
    return fixture, shipped


def check_identity(path, identity):
    require(os.path.samestat(live_directory(path, private=True), identity),
            f"private directory was replaced: {path}")


def cleanup(path, identity, ancestors, recursive, log):
    try:
        for ancestor, original in ancestors:
            check_identity(ancestor, original)
        check_identity(path, identity)
        if recursive:
            require(shutil.rmtree.avoids_symlink_attacks, "physical recursive cleanup is unavailable")
            shutil.rmtree(path)
        else:
            path.rmdir()
    except (OSError, Refusal) as error:
        receipt(log, "cleanup", path=path, status="failed", reason=str(error))
        raise
    receipt(log, "cleanup", path=path, status="removed")


def own_directory(stack, path, log, ancestors=(), recursive=False):
    identity = path.lstat()
    stack.callback(cleanup, path, identity, ancestors, recursive, log)
    check_identity(path, identity)
    receipt(log, "private directory", path=path, device=identity.st_dev, inode=identity.st_ino)
    return (path, identity)


def live_run(stack, log, outer_env):
    home = pwd.getpwuid(os.getuid()).pw_dir
    live_directory(home)
    temporary = Path(tempfile.mkdtemp(prefix=".noko-apple-check.", dir=home))
    top = own_directory(stack, temporary, log)
    # A macOS account directory can propagate ACLs despite umask 077.
    inspect_command(log, "clear inherited ACL", ["/bin/chmod", "-N", temporary], SYSTEM_ENV)
    check_identity(*top)
    checkout = absolute(one_line(inspect_command(
        log, "checkout scratch", [sys.executable, "-B", ROOT / "scripts/odin_paths.py"],
        dict(outer_env, ODIN_BUILD_ROOT=str(temporary)))))
    require(checkout.parent == temporary, f"checkout scratch is outside private root: {checkout}")
    check_identity(*top)
    checkout_identity = own_directory(stack, checkout, log, (top,))
    run = Path(tempfile.mkdtemp(prefix="run.", dir=checkout))
    own_directory(stack, run, log, (top, checkout_identity), recursive=True)
    return run


def private_environment(run):
    env = dict(SYSTEM_ENV, TMPDIR=str(run), TMP=str(run), TEMP=str(run))
    for name, leaf in (("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
                       ("XDG_STATE_HOME", "state"), ("XDG_CACHE_HOME", "cache"),
                       ("XDG_RUNTIME_DIR", "runtime"), ("CFFIXED_USER_HOME", "profile")):
        path = run / leaf
        path.mkdir(mode=0o700)
        env[name] = str(path)
    return env


def select_archive(log, outer_env):
    if ARCHIVE_OVERRIDE in os.environ:
        return os.environ[ARCHIVE_OVERRIDE]
    output = os.environ.get("RAVEN_OUTPUT_DIR")
    if output is None:
        output = one_line(inspect_command(log, "Raven output", [ROOT / ".raven/raven", "home"], outer_env))
    return str(absolute(output) / "apple-tests" / ARCHIVE)


def copy_digest(source, target):
    digest = hashlib.sha256()
    length = 0
    while chunk := source.read(1024 * 1024):
        if target is not None:
            require(target.write(chunk) == len(chunk), "short write while copying evidence or interpreter")
        digest.update(chunk)
        length += len(chunk)
    return length, digest.hexdigest()


def archive_snapshot(log, selected, snapshot):
    path = absolute(selected)
    directory = os.open(path.parent, READ_ONLY | os.O_DIRECTORY)
    try:
        parent = os.fstat(directory)
        require(parent.st_uid == os.getuid() and stat.S_IMODE(parent.st_mode) == 0o700,
                f"archive parent must be UID-owned and mode 0700: {path.parent}")
        with os.fdopen(os.open(path.name, READ_ONLY, dir_fd=directory), "rb") as source:
            info = os.fstat(source.fileno())
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
                    and stat.S_IMODE(info.st_mode) == 0o600, f"expected a private regular 0600 archive: {path}")
            with snapshot.open("xb") as target:
                length, measured = copy_digest(source, target)
    finally:
        os.close(directory)
    receipt(log, "archive digest", archive=path, bytes=length, sha256=measured, expected=SHA256)
    require(length == info.st_size and measured == SHA256, f"archive size or SHA-256 mismatch: {path}")


def unpack(snapshot, prefix):
    inventory = {".": (0o700, None)}
    seen = set()
    omitted = set()
    prefix.mkdir(mode=0o700, parents=True)
    with tarfile.open(snapshot, "r|gz") as archive:
        for member in archive:
            parts = member.name.split("/")
            require(parts[0] == "python" and all(part not in ("", ".", "..") for part in parts),
                    f"unsafe archive member: {member.name!r}")
            require(member.name not in seen, f"duplicate archive member: {member.name}")
            seen.add(member.name)
            name = "/".join(parts[1:]) or "."
            if name == ".":
                require(member.isdir(), "archive python root must be a directory")
                continue
            if name in ALIASES:
                require(member.issym(), f"expected a symbolic alias: {name}")
                omitted.add(name)
                continue
            require(member.isdir() or member.isreg(), f"unsupported archive member: {name}")
            destination = prefix / name
            # Record implicit parents as well as explicitly listed directories.
            for parent in reversed(destination.relative_to(prefix).parents):
                key = parent.as_posix()
                if key not in inventory:
                    (prefix / parent).mkdir(mode=0o700)
                    inventory[key] = (0o700, None)
                require(inventory[key][1] is None, f"archive parent is not a directory: {parent}")
            if member.isdir():
                if name not in inventory:
                    destination.mkdir(mode=0o700)
                    inventory[name] = (0o700, None)
                require(inventory[name][1] is None, f"archive directory collides with file: {name}")
                continue
            require(0 <= member.size <= 256 * 1024 * 1024, f"oversized archive member: {name}")
            mode = 0o700 if member.mode & 0o111 else 0o600
            with archive.extractfile(member) as source, destination.open("xb") as target:
                os.fchmod(target.fileno(), mode)
                length, digest = copy_digest(source, target)
            require(length == member.size, f"short archive member: {name}")
            inventory[name] = (mode, digest)
    require(omitted == ALIASES and all(name not in inventory for name in ALIASES),
            f"unexpected alias inventory (omitted {sorted(omitted)})")
    return inventory, omitted


def walk_error(error):
    raise error


def verify_mirror(prefix, inventory):
    live_directory(prefix, private=True)
    # Check this before os.walk can descend into a foreign path.
    observed = {"."}
    for directory, folders, files in os.walk(prefix, followlinks=False, onerror=walk_error):
        for leaf in (*folders, *files):
            path = Path(directory) / leaf
            name = path.relative_to(prefix).as_posix()
            require(name in inventory, f"unlisted mirror entry: {path}")
            mode, digest = inventory[name]
            info = path.lstat()
            require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == mode,
                    f"unexpected mirror ownership or mode: {path}")
            if digest is None:
                require(stat.S_ISDIR(info.st_mode), f"expected mirror directory: {path}")
            else:
                require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"unsafe mirror file: {path}")
                with os.fdopen(os.open(path, READ_ONLY), "rb") as source:
                    require(copy_digest(source, None) == (info.st_size, digest), f"mirror file changed: {path}")
            observed.add(name)
    require(observed == inventory.keys(), f"missing mirror entries: {sorted(inventory.keys() - observed)}")
    require(inventory.get(PYTHON, (0, None))[0] == 0o700 and (prefix / PYTHON).is_file()
            and os.access(prefix / PYTHON, os.X_OK), "missing executable mirror interpreter")
    require((prefix / LIBPYTHON).is_file() and (prefix / STDLIB).is_dir(), "missing mirror library or stdlib")
    if "lib/python313.zip" in inventory:
        require((prefix / "lib/python313.zip").is_file(), "invalid mirror stdlib zip")
    for redirect in REDIRECTS:
        require(redirect not in inventory, f"unexpected Python startup redirect: {redirect}")


LOADS = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB",
         "LC_LAZY_LOAD_DYLIB", "LC_LOAD_UPWARD_DYLIB", "LC_LOAD_DYLINKER"}
MACHO = {bytes.fromhex(magic) for magic in (
    "feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}


def load_commands(output, image):
    loads, rpaths = [], []
    commands = re.split(r"^Load command \d+\s*$", output, flags=re.M)[1:]
    require(commands, f"otool did not report arm64 load commands for {image}")
    for block in commands:
        command = re.search(r"^\s*cmd (LC_\w+)\s*$", block, flags=re.M)
        require(command, f"unreadable Mach-O load command in {image}")
        kind = command[1]
        require(kind != "LC_DYLD_ENVIRONMENT", f"loader environment command in {image}")
        if kind not in LOADS | {"LC_RPATH"}:
            continue
        field = "path" if kind == "LC_RPATH" else "name"
        value = re.search(rf"^[ \t]*{field} (.+) \(offset \d+\)$", block, flags=re.M)
        require(value, f"missing {field} for {kind} in {image}")
        (rpaths if kind == "LC_RPATH" else loads).append(value[1])
    return loads, rpaths


def loader_path(value, owner, executable):
    for token, base in (("@loader_path", owner.parent), ("@executable_path", executable.parent)):
        if value == token:
            return base
        if value.startswith(token + "/"):
            suffix = value[len(token) + 1:]
            require(suffix and not suffix.startswith("/"), f"invalid Mach-O loader path: {value!r}")
            return base / suffix
    return absolute(value)


@cache
def system_library(path):
    if path.is_file():
        require(any(root in path.resolve(strict=True).parents for root in SYSTEM),
                f"system library link escapes system library directories: {path}")
        return True
    # System dylibs can exist solely in the running OS's shared cache.
    contains = ctypes.CDLL(None)._dyld_shared_cache_contains_path
    contains.argtypes = [ctypes.c_char_p]
    contains.restype = ctypes.c_bool
    return contains(os.fsencode(path))


def loader_target(path, prefix):
    normalized = Path(os.path.normpath(path))
    require(normalized.is_relative_to(prefix) or any(normalized.is_relative_to(root) for root in SYSTEM),
            f"escaping Mach-O loader path: {path}")
    return normalized


def verify_loads(prefix, images, log):
    executable = prefix / PYTHON

    def rpaths(image):
        paths = []
        for value in images[image][1]:
            path = loader_path(value, image, executable)
            loader_target(path, prefix)
            paths.append(path)
        return paths

    def resolve(value, image, paths):
        if value.startswith("@rpath/"):
            suffix = value.removeprefix("@rpath/")
            require(suffix and not suffix.startswith("/"), f"invalid rpath load {value!r} in {image}")
            candidates = (path / suffix for path in paths)
        else:
            candidates = (loader_path(value, image, executable),)
        for candidate in candidates:
            target = loader_target(candidate, prefix)
            if target.is_relative_to(prefix):
                if target in images and candidate.resolve(strict=False) == target and candidate.is_file():
                    return target
            elif any(root in target.parents for root in SYSTEM) and system_library(candidate):
                return target
        raise Refusal(f"unresolved Mach-O load {value!r} in {image}")

    # Extensions can be loaded by CPython independently. Carry the parent
    # rpaths in dyld search order across each edge of the dependency walk.
    base_paths = tuple(rpaths(executable))
    work = [(image, base_paths) for image in sorted(images) if image == executable or image.suffix == ".so"]
    inspected = set()
    unvisited = set(images)
    while work or unvisited:
        if not work:
            work.append((min(unvisited), base_paths))
        image, inherited = work.pop()
        paths = tuple(dict.fromkeys([*rpaths(image), *inherited]))
        if (image, paths) in inspected:
            continue
        inspected.add((image, paths))
        unvisited.discard(image)
        for value in images[image][0]:
            target = resolve(value, image, paths)
            receipt(log, "dependency", image=image, load=value, resolved=target)
            if target in images:
                work.append((target, paths))


def inspect_dependencies(prefix, inventory, log, env):
    images = {}
    for name, (_, digest) in sorted(inventory.items()):
        if digest is None:
            continue
        path = prefix / name
        with path.open("rb") as source:
            magic = source.read(4)
        if magic in MACHO or name in (PYTHON, LIBPYTHON) or path.suffix in (".dylib", ".so"):
            output = inspect_command(log, "Mach-O load commands", ["/usr/bin/otool", "-arch", "arm64", "-l", path], env)
            images[path] = load_commands(output, path)
    verify_loads(prefix, images, log)
    receipt(log, "dependencies verified", images=len(images))


def copy_records(live, destination, required, log):
    records = set()
    if os.path.lexists(live):
        live_directory(live, private=True)
        for directory, folders, files in os.walk(live, followlinks=False, onerror=walk_error):
            parent = Path(directory)
            folders[:] = sorted(leaf for leaf in folders if not (parent / leaf).is_symlink())
            for leaf in sorted(files):
                source = parent / leaf
                relative = source.relative_to(live)
                event = leaf == "events" and relative.parts[-3:] == ("home", "fixture", "events")
                if leaf not in RECORDS and not event:
                    continue
                info = source.lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                    receipt(log, "evidence omitted", path=relative, reason="not an independent regular file")
                    continue
                target = destination / relative
                target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                with os.fdopen(os.open(source, READ_ONLY), "rb") as file:
                    require(os.path.samestat(os.fstat(file.fileno()), info), f"evidence was replaced: {source}")
                    with target.open("xb") as copy:
                        length, digest = copy_digest(file, copy)
                require(length == info.st_size, f"short evidence copy: {source}")
                with target.open("rb") as copy:
                    require(copy_digest(copy, None) == (length, digest), f"evidence copy changed: {target}")
                if length:
                    records.add(relative.as_posix())
    missing = sorted(required - records)
    receipt(log, "suite evidence", suite=live.name, directory=destination, records=sorted(records), missing=missing)
    return missing


def signal_group(child, signum):
    try:
        os.killpg(child.pid, signum)
    except ProcessLookupError:
        pass


def suite(log, evidence, python, env, path, script, required, *inputs):
    require(not os.path.lexists(path), f"suite root already exists: {path}")
    live_directory(python.parent, private=True)
    interpreter = python.lstat()
    require(stat.S_ISREG(interpreter.st_mode) and interpreter.st_uid == os.getuid() and interpreter.st_nlink == 1
            and stat.S_IMODE(interpreter.st_mode) == 0o700, f"unsafe suite interpreter: {python}")
    argv = [python, "-B", "-S", HERE / script, path, *inputs]
    receipt(log, "command", phase=script, argv=argv)
    child = None
    status = None
    missing = []
    try:
        # A private process group permits foreground cancellation and never
        # makes the suite an independently managed or detached job.
        with subprocess.Popen(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                              stdout=log, stderr=subprocess.STDOUT, process_group=0) as child:
            try:
                status = child.wait()
            except BaseException:
                # The installer handles TERM and reaps its separate tool group.
                # Keep the suite leader unreaped while signaling its group.
                signal_group(child, signal.SIGTERM)
                time.sleep(1)
                signal_group(child, signal.SIGKILL)
                child.wait()
                raise
    finally:
        receipt(log, "suite exit", suite=script, status=None if child is None else child.returncode)
        try:
            missing = copy_records(path, evidence / path.name, required, log)
        except (OSError, Refusal) as error:
            receipt(log, "suite evidence failed", suite=script, reason=str(error))
            if status == 0:
                raise
    if status:
        raise ChildExit(script, status)
    require(not missing, f"missing {script} evidence: {missing}")


class Interrupted(Refusal):
    def __init__(self, signum):
        super().__init__(f"interrupted by {signal.Signals(signum).name}")
        self.status = 128 + signum


@contextmanager
def interruptible():
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

    def interrupt(signum, _frame):
        for sig in signals:
            signal.signal(sig, signal.SIG_IGN)
        raise Interrupted(signum)

    with ExitStack() as stack:
        for signum in signals:
            stack.callback(signal.signal, signum, signal.signal(signum, interrupt))
        yield


def execute(options, evidence, assigned, log):
    phase = "platform"
    try:
        system = platform.uname()
        receipt(log, "platform", system=system.system, machine=system.machine, release=system.release)
        require(system.system == "Darwin" and system.machine == "arm64" and os.getuid() == os.geteuid(),
                "the companion suites require native arm64 Darwin and the invoking account UID")
        outer_env = dict(SYSTEM_ENV)
        if "HOME" in os.environ:
            outer_env["HOME"] = os.environ["HOME"]
        phase = "revision"
        revision = one_line(inspect_command(log, phase, ["/usr/bin/git", "rev-parse", "--verify", "HEAD"], outer_env))
        receipt(log, "revision", commit=revision)
        phase = "native inputs"
        receipt(log, "native inputs", fixture_bin=options.fixture_bin, shipped=options.shipped)
        fixture, shipped = native_inputs(options, assigned)
        phase = "archive selection"
        provision = (f"Provision the attested astral-sh/python-build-standalone 20261215 CPython {PIN} "
                     f"arm64 macOS archive as a 0600 file in a UID-owned 0700 directory. Expected SHA-256: {SHA256}. "
                     f"Set {ARCHIVE_OVERRIDE} to the absolute path or place it at $RAVEN_OUTPUT_DIR/apple-tests/{ARCHIVE}.")
        try:
            selected = select_archive(log, outer_env)
        except (OSError, Refusal, subprocess.SubprocessError) as error:
            raise Refusal(f"cannot select archive: {error}. {provision}") from error
        receipt(log, "selected archive", path=selected, expected=SHA256)
        phase = "private bootstrap"
        with ExitStack() as scratch:
            run = live_run(scratch, log, outer_env)
            env = private_environment(run)
            phase = "archive verification"
            snapshot = run / "archive.tar.gz"
            try:
                archive_snapshot(log, selected, snapshot)
            except (OSError, Refusal) as error:
                raise Refusal(f"cannot use archive {selected!r}: {error}. {provision}") from error
            phase = "fixture seals"
            for image in (fixture / "noko", fixture / "NokoAppleNotifier.app"):
                inspect_command(log, phase, ["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", image], env)
            phase = "mirror inventory"
            prefix = run / "offline mirror" / PIN
            inventory, omitted = unpack(snapshot, prefix)
            verify_mirror(prefix, inventory)
            receipt(log, "verified mirror", prefix=prefix, inventory=inventory, omitted=sorted(omitted))
            phase = "native dependencies"
            inspect_dependencies(prefix, inventory, log, env)
            phase = "interpreter version"
            python = prefix / PYTHON
            probe = ("import os, sys; print(sys.executable); print(sys.version); "
                     "raise SystemExit(not (sys.version_info[:3] == (3, 13, 18) and "
                     "sys.implementation.name == 'cpython' and os.uname().machine == 'arm64' and __debug__))")
            version = inspect_command(log, phase, [python, "-B", "-S", "-c", probe], env)
            require(version.splitlines()[0:1] == [str(python)], f"interpreter changed its literal path: {version!r}")
            phase = "install suite"
            suite(log, evidence, python, env, run / "install", "install_cases.py", INSTALL_EVIDENCE)
            phase = "installed suite"
            suite(log, evidence, python, env, run / "installed", "installed_cases.py", INSTALLED_EVIDENCE,
                  "--fixture-bin", fixture, "--shipped", shipped)
            phase = "cleanup"
    except (Refusal, OSError, KeyError, EOFError, tarfile.TarError, subprocess.SubprocessError) as error:
        receipt(log, "failure", phase=phase, reason=str(error))
        print(f"Apple companion {phase}: {error}", file=sys.stderr)
        return getattr(error, "status", 1)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory")
    parser.add_argument("--fixture-bin", required=True)
    parser.add_argument("--shipped", required=True)
    options = parser.parse_args()
    os.umask(0o077)
    log_path = None
    status = 1
    try:
        evidence, assigned = evidence_directory(options.directory)
        log_path = evidence / "companion.log"
        # Open unbuffered so ledger entries and inherited child output share
        # the same file offset without reordering or decoding the suite output.
        with log_path.open("xb", buffering=0) as log:
            with interruptible():
                status = execute(options, evidence, assigned, log)
            receipt(log, "runner exit", status=status)
            os.fsync(log.fileno())
    except (OSError, Refusal) as error:
        status = getattr(error, "status", 1)
        print(f"Apple companion evidence: {error}", file=sys.stderr)
    print(f"Apple companion exit {status}, transcript {log_path}", file=sys.stderr)
    return status


if __name__ == "__main__":
    sys.exit(main())
