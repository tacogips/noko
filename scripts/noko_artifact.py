"""Share one production `-o:speed` Noko build inside one live verification run.

See docs/migration/noko-speed-build-ownership.md.

  noko_artifact.py run -- COMMAND...     own a session while COMMAND runs
  noko_artifact.py build -- ARGV...      deliver one build, or exec ARGV unchanged
  noko_artifact.py release OUTPUT        deliver the build:noko recipe at OUTPUT

Without a session every delivery is the original compiler command.
"""

import contextlib
import dataclasses
import errno
import fcntl
import hashlib
import hmac
import json
import os
import platform
import re
import secrets
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))
from odin_paths import build_dir  # noqa: E402

STATE_VARIABLE = "NOKO_ARTIFACT_STATE"
CAPABILITY_VARIABLE = "NOKO_ARTIFACT_CAPABILITY"
TASK_VARIABLE = "MISE_TASK_NAME"
SOURCE = "odin/cmd/noko"
SPEED = "-o:speed"
RECORD = "session.json"
LIFETIME_LOCK = "session.lifetime.lock"
PUBLISH_LOCK = "session.publish.lock"
PUBLISHED = "session.published.json"
INVALID = "session.invalid"
LEDGER = "session.ledger.jsonl"
MASTER = "noko"
RECEIPT = "receipt.json"
MASTER_MODE = 0o555
RECEIPT_MODE = 0o444
SEALED_MODE = 0o500
REJECTED = 3
SOURCE_TREES = ("odin", "vendor")
SKIPPED_DIRECTORIES = {".git", ".lake", ".raven", "__pycache__"}
INPUT_SUFFIXES = {".odin", ".a", ".o", ".dylib", ".c", ".h", ".s", ".asm", ".lock"}
PREPARED_TREES = ("vendor/hako/.raven", "vendor/odin-http-client/.raven/tls")
ENVIRONMENT_PREFIXES = ("ODIN_", "DYLD_", "LD_", "MACOSX_", "SDK")
ENVIRONMENT_NAMES = {
    "DEVELOPER_DIR", "LIBRARY_PATH", "CPATH", "C_INCLUDE_PATH", "CC", "CFLAGS",
    "LDFLAGS", "SOURCE_DATE_EPOCH", "ZERO_AR_DATE",
}
# Scratch placement and test runner switches never reach a production compile.
ENVIRONMENT_IRRELEVANT = ("ODIN_BUILD_ROOT", "ODIN_TEST_")
LOAD = re.compile(rb"#load(_hash|_directory)?\s*\(\s*(\"[^\"\n]*\")?")
FOREIGN = re.compile(rb"^[ \t]*foreign[ \t]+import\b[^\n{\"]*(\{[^}]*\}|\"[^\"\n]*\")", re.M)
QUOTED = re.compile(rb"\"([^\"\n]*)\"")


class Fallback(Exception):
    """Reuse does not apply. The original command runs unchanged."""


class Rejected(Exception):
    """A session or its inputs cannot be trusted. Nothing is delivered."""


def framed_digest(entries):
    """SHA-256 over sorted, length framed (name, content digest) pairs."""
    total = hashlib.sha256()
    for name, content in sorted(entries):
        raw = os.fsencode(name)
        total.update(len(raw).to_bytes(8, "big") + raw + content)
    return total.hexdigest()


def content_digest(path):
    try:
        with open(path, "rb") as handle:
            return hashlib.file_digest(handle, "sha256").digest()
    except FileNotFoundError:
        return b"missing"


def walk_files(top, skipped=SKIPPED_DIRECTORIES):
    for folder, names, files in os.walk(top, followlinks=True):
        names[:] = sorted(name for name in names if name not in skipped)
        for name in files:
            yield Path(folder, name)


def referenced_inputs(source, text):
    """Files a source loads or links by relative path. Unreadable forms preclude reuse."""
    code = b"\n".join(line for line in text.split(b"\n") if not line.lstrip().startswith(b"//"))
    for match in LOAD.finditer(code):
        if match.group(2) is None:
            raise Fallback("unproven-load")
        target = source.parent / os.fsdecode(match.group(2)[1:-1])
        if match.group(1) == b"_directory":
            yield from walk_files(target, skipped=set())
        else:
            yield target
    for match in FOREIGN.finditer(code):
        for name in QUOTED.findall(match.group(1)):
            if not name.startswith(b"system:"):
                yield source.parent / os.fsdecode(name)


def tree_identity(root):
    paths = set()
    for tree in SOURCE_TREES:
        for path in walk_files(root / tree):
            if path.suffix in INPUT_SUFFIXES:
                paths.add(path)
                if path.suffix == ".odin":
                    paths.update(referenced_inputs(path, path.read_bytes()))
    for tree in PREPARED_TREES:
        # The prepared tree itself may be a placed link, so resolve its top only.
        top = root / tree
        for path in walk_files(os.path.realpath(top), skipped={".git", "__pycache__"}):
            paths.add(top / path.relative_to(os.path.realpath(top)))
    return framed_digest(
        (os.path.relpath(os.path.normpath(path), root), content_digest(path))
        for path in paths
        if not os.path.isdir(path)
    )


def git_output(directory, *args):
    done = subprocess.run(
        ["git", "--no-optional-locks", "-C", str(directory), *args], capture_output=True
    )
    if done.returncode:
        raise Fallback("unproven-git")
    return done.stdout.decode()


def gitlink_identity(root):
    """Every declared submodule is checked out at its pinned commit with clean sources."""
    declared = git_output(
        root, "config", "--file", ".gitmodules", "--get-regexp", r"^submodule\..*\.path$"
    )
    lines = git_output(root, "submodule", "status", "--recursive").splitlines()
    present = {line[1:].split()[1] for line in lines}
    if {line.split()[1] for line in declared.splitlines()} - present:
        raise Rejected("a declared submodule is missing")
    for line in lines:
        if not line.startswith(" "):
            raise Rejected(f"submodule pin differs: {line[1:].split()[1]}")
        path = root / line.split()[1]
        if git_output(path, "status", "--porcelain", "--untracked-files=no"):
            raise Rejected(f"submodule sources are modified: {line.split()[1]}")
    return framed_digest((line.split()[1], line.split()[0].encode()) for line in lines)


def command_output(argv):
    done = subprocess.run(argv, capture_output=True)
    if done.returncode:
        raise Fallback("unproven-toolchain")
    return done.stdout.strip()


def toolchain_identity(config, environ):
    compiler = shutil.which(config.compiler, path=environ.get("PATH"))
    if not compiler:
        raise Fallback("unproven-toolchain")
    odin_root = Path(os.fsdecode(command_output([compiler, "root"])))
    collections = {"base", "core"}
    for tree in SOURCE_TREES:
        for path in walk_files(config.root / tree):
            if path.suffix == ".odin":
                found = re.findall(rb'"vendor:([A-Za-z0-9_]+)', path.read_bytes())
                collections.update(f"vendor/{os.fsdecode(name)}" for name in found)
    entries = [
        (f"library/{path.relative_to(odin_root)}", content_digest(path))
        for collection in collections
        for path in walk_files(odin_root / collection)
        if path.suffix in INPUT_SUFFIXES
    ]
    values = {
        "compiler": os.path.realpath(compiler),
        "compiler-bytes": content_digest(compiler).hex(),
        "version": command_output([compiler, "version"]).decode(),
        "root": str(odin_root),
        "machine": platform.machine(),
        "system": platform.release(),
    }
    if sys.platform == "darwin":
        values["cpu"] = command_output(["sysctl", "-n", "machdep.cpu.brand_string"]).decode()
        values["sdk"] = command_output(["xcrun", "--show-sdk-path"]).decode()
        values["sdk-version"] = command_output(["xcrun", "--show-sdk-version"]).decode()
    for tool in ("clang", "ld"):
        found = shutil.which(tool, path=environ.get("PATH"))
        values[tool] = f"{found}:{content_digest(found).hex()}" if found else "missing"
    for name, value in environ.items():
        relevant = name.startswith(ENVIRONMENT_PREFIXES) or name in ENVIRONMENT_NAMES
        if relevant and not name.startswith(ENVIRONMENT_IRRELEVANT):
            values[f"env/{name}"] = value
    entries.extend((key, hashlib.sha256(value.encode()).digest()) for key, value in values.items())
    return framed_digest(entries)


@dataclasses.dataclass(frozen=True)
class Config:
    """Production uses the defaults. Tests supply fixtures through this Python API only."""

    root: Path = ROOT
    compiler: str = "odin"
    gitlinks: object = gitlink_identity
    toolchain: object = toolchain_identity


@dataclasses.dataclass(frozen=True)
class Recipe:
    source: str
    vet: tuple
    output: str


def parse_recipe(config, argv):
    """Accept only the plain production speed build. Anything else falls back."""
    if len(argv) < 3 or argv[0] != "odin" or argv[1] != "build":
        raise Fallback("not-a-build")
    if argv[2] not in (SOURCE, str(config.root / SOURCE)):
        raise Fallback("other-source")
    seen = {}
    for flag in argv[3:]:
        if flag in ("-vet", SPEED):
            kind = flag
        elif flag.startswith(("-vet-packages:", "-out:")) and not flag.endswith(":"):
            kind = flag.partition(":")[0]
        else:
            raise Fallback("unsupported-flag")
        if kind in seen:
            raise Fallback("duplicate-flag")
        seen[kind] = flag
    if not {"-vet", SPEED, "-out"} <= seen.keys():
        raise Fallback("not-plain-speed")
    vet = tuple(flag for flag in argv[3:] if flag.startswith("-vet"))
    return Recipe(argv[2], vet, seen["-out"].removeprefix("-out:"))


def session_parent_name(root):
    return f"{root.name}-{hashlib.sha256(os.fsencode(root)).hexdigest()[:12]}"


def owned(path, kind, mode):
    info = os.lstat(path)
    if not kind(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != mode:
        raise Rejected(f"untrusted session entry {Path(path).name}")
    return info


def read_private(path, mode=0o600):
    info = owned(path, stat.S_ISREG, mode)
    if info.st_nlink != 1:
        raise Rejected(f"linked session entry {path.name}")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as handle:
        return handle.read()


def write_private(path, data, mode=0o600):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    descriptor = os.open(path, flags, 0o600)
    # Only this call created the file, so only its own partial write is removed.
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
            os.fchmod(handle.fileno(), mode)
    except BaseException:
        Path(path).unlink(missing_ok=True)
        raise


def member_state(config, environ):
    """Prove that the caller belongs to a live session of this checkout."""
    state = Path(environ.get(STATE_VARIABLE, ""))
    capability = environ.get(CAPABILITY_VARIABLE, "")
    try:
        if (
            not state.is_absolute()
            or os.path.realpath(state) != str(state)
            or not state.name.startswith("run.")
            or state.parent.name != session_parent_name(config.root)
        ):
            raise Rejected("session path does not belong to this checkout")
        info = owned(state, stat.S_ISDIR, 0o700)
        record = json.loads(read_private(state / RECORD))
        expected = [str(config.root), os.getuid(), info.st_dev, info.st_ino]
        if [record["root"], record["uid"], record["dev"], record["ino"]] != expected:
            raise Rejected("session record does not match")
        digest = hashlib.sha256(capability.encode()).hexdigest()
        if not hmac.compare_digest(digest, record["capability"]):
            raise Rejected("session capability does not match")
        owned(state / LIFETIME_LOCK, stat.S_ISREG, 0o600)
        with open(state / LIFETIME_LOCK, "rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return state
        raise Rejected("session owner is gone")
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise Rejected(f"malformed session: {type(error).__name__}") from error


def record_event(state, environ, event, output="", reason=""):
    line = json.dumps({
        "task": environ.get(TASK_VARIABLE, ""),
        "output": Path(output).name,
        "event": event,
        "reason": reason,
    })
    with open(state / LEDGER, "a") as ledger:
        ledger.write(line + "\n")


def events(state):
    try:
        return [json.loads(line) for line in (state / LEDGER).read_text().splitlines()]
    except FileNotFoundError:
        return []


def stand_down(watchdog, writer, reaped):
    """Stand the watchdog down, reap it and return why it failed, or None."""
    failure = None
    if reaped:
        # The child is reaped, so the watchdog must not signal its identity.
        try:
            if os.write(writer, b".") != 1:
                failure = OSError(errno.EIO, "the compiler watchdog was not stood down")
        except OSError as error:
            failure = OSError(error.errno, "the compiler watchdog was not stood down")
        if failure:
            # Still unreaped, so this identity is ours. It must be gone before
            # the pipe closes, or end of file would make it signal the child.
            with contextlib.suppress(OSError):
                os.kill(watchdog, signal.SIGKILL)
    with contextlib.suppress(OSError):
        os.close(writer)
    try:
        status = os.waitpid(watchdog, 0)[1]
    except OSError as error:
        return failure or OSError(error.errno, "the compiler watchdog was not reaped")
    if status and not failure:
        failure = OSError(errno.ECHILD, "the compiler watchdog failed")
    return failure


def supervise(argv, cwd=None, env=None, capture=False):
    """Run a compiler child that cannot outlive this process, even after SIGKILL.

    Every acquisition is covered: whatever fails, the pipe is closed, the child
    group and the watchdog are reaped, the handlers are restored and the first
    failure is the one raised. A watchdog that failed to set up, left early or
    could not be stood down fails the run, whatever the compiler returned.
    """
    reader = writer = child = watchdog = output = failure = None
    previous = {}

    def forward(number, _frame):
        # A reaped identity may already name another process group.
        if child.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, number)

    try:
        reader, writer = os.pipe()
        pipe = subprocess.PIPE if capture else None
        child = subprocess.Popen(
            argv, cwd=cwd, env=env, process_group=0, stdout=pipe,
            stderr=subprocess.STDOUT if capture else None,
        )
        watchdog = os.fork()
        if watchdog == 0:
            status = 1
            try:
                os.close(writer)
                os.setpgid(0, 0)
                null = os.open(os.devnull, os.O_RDWR)
                for descriptor in (0, 1, 2):
                    os.dup2(null, descriptor)
                if child.stdout:
                    child.stdout.close()
                if not os.read(reader, 1):
                    os.killpg(child.pid, signal.SIGKILL)
                status = 0
            finally:
                os._exit(status)
        os.close(reader)
        reader = None
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            previous[number] = signal.signal(number, forward)
        output = child.communicate()[0]
    finally:
        if child is not None:
            if child.returncode is None:
                with contextlib.suppress(OSError):
                    os.killpg(child.pid, signal.SIGKILL)
                with contextlib.suppress(OSError):
                    child.wait()
            if child.stdout:
                with contextlib.suppress(OSError):
                    child.stdout.close()
        if reader is not None:
            with contextlib.suppress(OSError):
                os.close(reader)
        if watchdog:
            failure = stand_down(watchdog, writer, child.returncode is not None)
        elif writer is not None:
            with contextlib.suppress(OSError):
                os.close(writer)
        for number, handler in previous.items():
            signal.signal(number, handler)
    # Reached only without an earlier failure, which keeps its precedence.
    if failure:
        raise failure
    return child.returncode, output or b""


def emit(data):
    sys.stdout.flush()
    sys.stdout.buffer.write(data)
    sys.stdout.flush()


def check_diagnostics(config, recipe, environ):
    """Run the caller's own vet options through a genuine `odin check`."""
    command = [config.compiler, "check", recipe.source, *recipe.vet]
    status, output = supervise([*command, SPEED], config.root, environ, capture=True)
    if status and b".odin(" not in output and b"flag" in output.lower():
        # This compiler has no speed setting for check. It can only matter to
        # diagnostics when a source selects code by optimization mode.
        for tree in SOURCE_TREES:
            for path in walk_files(config.root / tree):
                if path.suffix == ".odin" and b"ODIN_OPTIMIZATION_MODE" in path.read_bytes():
                    raise Fallback("check-unsupported")
        status, output = supervise(command, config.root, environ, capture=True)
    emit(output)
    return status


def file_facts(info):
    return [info.st_dev, info.st_ino, info.st_uid, info.st_mode, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns]


def usable(path):
    """A nonempty, executable, singly linked regular file."""
    try:
        info = os.lstat(path)
    except OSError:
        return False
    return bool(
        stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size
        and info.st_mode & stat.S_IXUSR
    )


def publish(config, state, produced, identity):
    """Stage a sealed private copy of a verified build and rename it into place."""
    placed = config.root / ".raven"
    if not placed.is_dir():
        return False
    output_root = Path(os.path.realpath(placed))
    if output_root.stat().st_uid != os.getuid():
        raise Rejected("the Raven output root has another owner")
    holder = Path(tempfile.mkdtemp(prefix="noko-artifact.", dir=output_root))
    # Recorded before any content, so the owner can always remove it.
    with open(state / "session.holders", "a") as holders:
        holders.write(f"{holder}\n")
    staging = holder / "staging"
    staging.mkdir(mode=0o700)
    data = produced.read_bytes()
    write_private(staging / MASTER, data, MASTER_MODE)
    receipt = json.dumps({
        "identity": identity,
        "sha256": hashlib.sha256(data).hexdigest(),
        "mode": stat.S_IMODE(os.lstat(produced).st_mode),
        "master": file_facts(os.lstat(staging / MASTER)),
    }).encode()
    write_private(staging / RECEIPT, receipt, RECEIPT_MODE)
    published = holder / "published"
    os.rename(staging, published)
    published.chmod(SEALED_MODE)
    write_private(state / PUBLISHED, json.dumps({
        "directory": str(published),
        "receipt": hashlib.sha256(receipt).hexdigest(),
        "facts": file_facts(os.lstat(published)),
    }).encode())
    return True


def sealed_master(state):
    """Return (receipt, bytes) after verifying the seal against publication."""
    try:
        publication = json.loads(read_private(state / PUBLISHED))
        directory = Path(publication["directory"])
        if os.path.realpath(directory) != str(directory):
            raise Rejected("sealed directory moved")
        if file_facts(os.lstat(directory)) != publication["facts"]:
            raise Rejected("sealed directory changed")
        raw = read_private(directory / RECEIPT, RECEIPT_MODE)
        if hashlib.sha256(raw).hexdigest() != publication["receipt"]:
            raise Rejected("receipt changed")
        receipt = json.loads(raw)
        descriptor = os.open(directory / MASTER, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(descriptor, "rb") as master:
            if file_facts(os.fstat(master.fileno())) != receipt["master"]:
                raise Rejected("master changed")
            data = master.read()
        if not data or hashlib.sha256(data).hexdigest() != receipt["sha256"]:
            raise Rejected("master content changed")
        return receipt, data
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise Rejected(f"sealed product is unreadable: {type(error).__name__}") from error


def current_identity(config, environ):
    return {
        "tree": tree_identity(config.root),
        "gitlinks": config.gitlinks(config.root),
        "toolchain": config.toolchain(config, environ),
    }


def require_unchanged(state, before, after, output=None):
    if before == after:
        return
    if output is not None:
        output.unlink(missing_ok=True)
    (state / INVALID).touch()
    raise Rejected("compile inputs changed during the session")


def copy_out(data, destination, mode):
    write_private(destination, data, 0o600)
    try:
        if destination.read_bytes() != data:
            raise Rejected("delivered bytes differ")
        destination.chmod(mode)
    except BaseException:
        destination.unlink(missing_ok=True)
        raise


def produce(config, state, recipe, argv, environ, identity):
    destination = config.root / recipe.output
    record_event(state, environ, "build", recipe.output)
    status, _ = supervise([config.compiler, *argv[1:]], config.root, environ)
    if status:
        record_event(state, environ, "failure", recipe.output, "build")
        return status
    if not usable(destination):
        record_event(state, environ, "failure", recipe.output, "product")
        raise Rejected("the compiler succeeded without a usable product")
    require_unchanged(state, identity, current_identity(config, environ), destination)
    if not publish(config, state, destination, identity):
        record_event(state, environ, "fallback", recipe.output, "no-output-root")
    return 0


def deliver(config, state, recipe, environ, identity):
    destination = config.root / recipe.output
    receipt, data = sealed_master(state)
    if receipt["identity"]["toolchain"] != identity["toolchain"]:
        raise Fallback("toolchain-differs")
    require_unchanged(state, receipt["identity"], identity)
    record_event(state, environ, "check", recipe.output)
    status = check_diagnostics(config, recipe, environ)
    if status:
        record_event(state, environ, "failure", recipe.output, "check")
        return status
    copy_out(data, destination, receipt["mode"])
    require_unchanged(state, identity, current_identity(config, environ), destination)
    record_event(state, environ, "copy", recipe.output)
    return 0


def acquire(config, argv, environ, cwd):
    """Produce or deliver one build. Raises Fallback or Rejected."""
    state = member_state(config, environ)
    try:
        if os.path.realpath(cwd) != str(config.root):
            raise Fallback("other-directory")
        recipe = parse_recipe(config, argv)
        with open(state / PUBLISH_LOCK, "ab") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if (state / INVALID).exists():
                raise Rejected("an earlier input change invalidated this session")
            if os.path.lexists(config.root / recipe.output):
                raise Rejected("the output already exists")
            identity = current_identity(config, environ)
            if (state / PUBLISHED).exists():
                return deliver(config, state, recipe, environ, identity)
            return produce(config, state, recipe, argv, environ, identity)
    except Fallback as reason:
        output = next((a[5:] for a in argv if a.startswith("-out:")), "")
        record_event(state, environ, "fallback", output, str(reason))
        raise
    except Rejected as reason:
        record_event(state, environ, "failure", reason=str(reason))
        raise


def command(argv):
    """Route a check script's build through this session. Standalone argv is unchanged."""
    if not os.environ.get(STATE_VARIABLE):
        return argv
    return [sys.executable, "-IB", str(Path(__file__).resolve()), "build", "--", *map(str, argv)]


def launch_status(error):
    return 127 if isinstance(error, FileNotFoundError) else 126


def execute_original(argv):
    """Replace this process so streams, signals and status are the compiler's own."""
    sys.stdout.flush()
    sys.stderr.flush()
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    signal.signal(signal.SIGXFSZ, signal.SIG_DFL)
    try:
        os.execvp(argv[0], argv)
    except OSError as error:
        print(f"noko-artifact: cannot launch {argv[0]}: {error.strerror}", file=sys.stderr)
        return launch_status(error)


def mirror_status(code):
    """End with the same signal as a signalled child. Otherwise return its status."""
    if code >= 0:
        return code
    if -code not in (signal.SIGKILL, signal.SIGSTOP):
        signal.signal(-code, signal.SIG_DFL)
    os.kill(os.getpid(), -code)
    return 128 - code


def build(argv, config=Config()):
    if not os.environ.get(STATE_VARIABLE):
        return execute_original(argv)
    try:
        return mirror_status(acquire(config, argv, dict(os.environ), os.getcwd()))
    except Fallback:
        return execute_original(argv)
    except Rejected as reason:
        print(f"noko-artifact: rejected: {reason}", file=sys.stderr)
        return REJECTED
    except OSError as error:
        print(f"noko-artifact: failed: {error.strerror}", file=sys.stderr)
        return launch_status(error)


def release_recipe(root, output):
    """The single literal production line of build:noko with only its output replaced."""
    import tomllib

    with (root / "mise.toml").open("rb") as handle:
        script = tomllib.load(handle)["tasks"]["build:noko"]["run"]
    lines = [line for line in script.splitlines() if line.startswith(f"odin build {SOURCE} ")]
    words = shlex.split(lines[0]) if len(lines) == 1 else []
    if not words or words[-1] != "-out:$work/noko":
        raise SystemExit("noko-artifact: cannot read the build:noko recipe")
    return [*words[:-1], f"-out:{output}"]


@contextlib.contextmanager
def session(config, parent):
    """Own one private session. Remove only what this session created."""
    state = Path(tempfile.mkdtemp(prefix="run.", dir=parent))
    errors = []
    lock = None
    try:
        lock = open(state / LIFETIME_LOCK, "xb")
        os.fchmod(lock.fileno(), 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX)
        capability = secrets.token_hex(32)
        info = os.lstat(state)
        write_private(state / RECORD, json.dumps({
            "root": str(config.root),
            "uid": os.getuid(),
            "dev": info.st_dev,
            "ino": info.st_ino,
            "capability": hashlib.sha256(capability.encode()).hexdigest(),
        }).encode())
        environment = {
            STATE_VARIABLE: str(state),
            CAPABILITY_VARIABLE: capability,
            "TMPDIR": str(state),
            "TMP": str(state),
            "TEMP": str(state),
        }
        yield state, environment, errors
    finally:
        try:
            remove_session(state)
        except OSError as error:
            errors.append(error.strerror)
            print(f"noko-artifact: cleanup failed: {error.strerror}", file=sys.stderr)
        if lock:
            lock.close()


def make_writable(top):
    for folder, _, _ in os.walk(top):
        if not os.path.islink(folder):
            os.chmod(folder, 0o700)


def remove_session(state):
    try:
        holders = (state / "session.holders").read_text().splitlines()
    except FileNotFoundError:
        holders = []
    for holder in (*holders, str(state)):
        path = Path(holder)
        owned_name = path == state or path.name.startswith("noko-artifact.")
        if owned_name and path.is_dir() and not path.is_symlink():
            make_writable(path)
            shutil.rmtree(path)


def summarize(config, state):
    found = events(state)
    counts = {}
    for entry in found:
        key = " ".join(filter(None, (entry["event"], entry["reason"])))
        counts[key] = counts.get(key, 0) + 1
    placed = config.root / ".raven"
    if found and placed.is_dir():
        log = placed / f"noko-artifact-{state.name}.jsonl"
        log.write_text("".join(json.dumps(entry) + "\n" for entry in found))
        print(f"noko-artifact: ledger {log}", flush=True)
    print(f"noko-artifact: counts {json.dumps(counts, sort_keys=True)}", flush=True)


def run(argv, config=Config(), parent=None):
    """Run one foreground command as the owner of a new session."""
    if os.environ.get(STATE_VARIABLE):
        print("noko-artifact: rejected: nested session", file=sys.stderr)
        return REJECTED
    config = dataclasses.replace(config, root=config.root.resolve())
    with session(config, parent or build_dir(config.root)) as (state, environment, errors):
        try:
            child = subprocess.Popen(argv, env=dict(os.environ, **environment))
        except OSError as error:
            print(f"noko-artifact: cannot launch: {error.strerror}", file=sys.stderr)
            return launch_status(error)

        def forward(number, _frame):
            child.send_signal(number)

        # The terminal delivers SIGINT to the whole group. Only wait for it here.
        previous = {
            signal.SIGINT: signal.signal(signal.SIGINT, lambda *_: None),
            signal.SIGTERM: signal.signal(signal.SIGTERM, forward),
            signal.SIGHUP: signal.signal(signal.SIGHUP, forward),
        }
        try:
            code = child.wait()
            summarize(config, state)
        finally:
            for number, handler in previous.items():
                signal.signal(number, handler)
    status = 128 - code if code < 0 else code
    return status or (1 if errors else 0)


def main(argv):
    match argv:
        case ["run", "--", first, *rest]:
            return run([first, *rest])
        case ["build", "--", first, *rest]:
            return build([first, *rest])
        case ["release", output]:
            return build(release_recipe(ROOT, output))
    print("usage: noko_artifact.py run -- CMD | build -- ARGV | release OUTPUT", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
