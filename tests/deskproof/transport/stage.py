"""Coordinator-only Darwin deskproof staging. Import; there is no acceptance CLI.

An approval is supplied by the coordinator from independent reviewed evidence.
Snapshots returned here describe observations, and do not approve those observations.
"""
from contextlib import contextmanager
from dataclasses import asdict, dataclass
import ctypes
import errno
import fcntl
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import secrets
import selectors
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

PRIVATE = HERE.parent / "private"
spec = importlib.util.spec_from_file_location("deskproof_private_check", PRIVATE / "check.py")
private = importlib.util.module_from_spec(spec)
spec.loader.exec_module(private)
production, digest, VET = private.production, private.digest, private.VET
native_tests = private.native_tests

PLIST = Path("packaging/desktop/stage-info.plist.in")
SHARED = ("examples", "tests", "vendor")
LANES = dict(owner=1, handoff=2, approval=3, custody=4)
# Explicit build recipes, independent of acceptance cases and of the trace name.
OVERLAYS = {
    "owner": ("appservice/owner_steps_darwin.odin", "appservice"),
    "handoff": ("desktopjobs/handoff_steps_darwin.odin", "desktopjobs"),
    "approval": ("launcher/approval_steps_darwin.odin", "cmd/noko-desktop-delivery"),
    "custody": ("desktopdelivery/local/custody_steps_darwin.odin", "desktopdelivery/local"),
}
PREDECESSORS = {
    "owner": {"appservice"},
    "handoff": {"instances", "desktopjobs"},
    "approval": {"deliverylocal"},
    "custody": {"deliverylocal"},
}
APPROVAL_TEST = "main.deskproof_session"
MAX_PATH = 1023
MAX_WORKER_BYTES = 1 << 30
MAX_U64 = (1 << 64) - 1
SERIAL_START = ((1 << 56) - 2, 0)
INDEPENDENT = "physical_independent_ticket_run"


class Rejected(RuntimeError):
    """The attempted build or history has no acceptance credit."""


def require(ok, message):
    if not ok:
        raise Rejected(message)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True,
                      allow_nan=False).encode("ascii")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def hex32(value):
    require(isinstance(value, str) and len(value) == 64 and
            all(c in "0123456789abcdef" for c in value), "invalid SHA-256 encoding")
    return bytes.fromhex(value)


def pin(st):
    return (st.st_dev, st.st_ino, st.st_uid, stat.S_IMODE(st.st_mode))


def signature(st):
    return pin(st), st.st_nlink, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def absolute(path):
    path = Path(path)
    require(path.is_absolute() and path.anchor == "/" and ".." not in path.parts and
            "\0" not in str(path), f"noncanonical absolute path: {path}")
    return path


def _check_physical_name(fd, path):
    if sys.platform == "darwin":
        # Darwin F_GETPATH reports the spelling of the opened object, including case.
        name = fcntl.fcntl(fd, 50, bytes(MAX_PATH + 1)).split(b"\0", 1)[0]
        require(name == os.fsencode(path), f"nonphysical path spelling: {path}")


@contextmanager
def directory(path):
    """Walk all components by descriptor without following symlinks."""
    path = absolute(path)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for name in path.parts[1:]:
            child = os.open(name, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        require(os.path.samestat(os.fstat(fd), path.lstat()), f"directory replaced: {path}")
        _check_physical_name(fd, path)
        yield fd
        require(os.path.samestat(os.fstat(fd), path.lstat()), f"directory replaced: {path}")
        _check_physical_name(fd, path)
    finally:
        os.close(fd)


def private_dir(path):
    with directory(path) as fd:
        mark = pin(os.fstat(fd))
        require(mark[2:] == (os.getuid(), 0o700) and mark[2] == os.geteuid(), f"directory is not private: {path}")
        return mark


@dataclass(frozen=True)
class File:
    path: Path
    pin: tuple
    size: int
    sha256: str

    def record(self):
        return dict(path=str(self.path), pin=self.pin, size=self.size, sha256=self.sha256)


def inspect_file(path, *, mode=None, output=None, limit=None):
    path = absolute(path)
    if mode is not None:
        private_dir(path.parent)
    with directory(path.parent) as parent:
        before = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        require(stat.S_ISREG(before.st_mode), f"not a regular file: {path}")
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, "rb") as stream:
            opened = os.fstat(fd)
            require(signature(opened) == signature(before), f"file replaced: {path}")
            _check_physical_name(fd, path)
            if mode is not None:
                require(opened.st_nlink == 1 and pin(opened)[2:] == (os.getuid(), mode) and
                        opened.st_uid == os.geteuid(),
                        f"unexpected file mode, owner or link count: {path}")
            require(0 <= opened.st_size < sys.maxsize and
                    (limit is None or 0 < opened.st_size <= limit), f"file size outside bound: {path}")
            h = hashlib.sha256()
            remaining = opened.st_size
            while remaining:
                chunk = stream.read(min(remaining, 65536))
                require(chunk, f"short read: {path}")
                remaining -= len(chunk)
                h.update(chunk)
                if output is not None:
                    require(output.write(chunk) == len(chunk), f"short copy: {path}")
            require(not stream.read(1), f"trailing data: {path}")
            require(signature(os.fstat(fd)) == signature(opened) ==
                    signature(os.stat(path.name, dir_fd=parent, follow_symlinks=False)),
                    f"file drift: {path}")
            _check_physical_name(fd, path)
    return File(path, pin(opened), opened.st_size, h.hexdigest())


def verify(file, **options):
    require(inspect_file(file.path, **options) == file, f"file pin or digest changed: {file.path}")


def write(path, data, mode=0o400):
    with path.open("xb") as out:
        require(out.write(data) == len(data), f"short write: {path}")
        os.fchmod(out.fileno(), mode)
        out.flush()
        os.fsync(out.fileno())
    return inspect_file(path, mode=mode)


def copy(file, dest, mode=0o400):
    with dest.open("xb") as out:
        require(inspect_file(file.path, output=out) == file, f"copy input drift: {file.path}")
        os.fchmod(out.fileno(), mode)
        out.flush()
        os.fsync(out.fileno())
    result = inspect_file(dest)
    require((result.size, result.sha256) == (file.size, file.sha256), f"copy mismatch: {dest}")
    return result


def _excluded(name):
    return name in {".raven", "proofs", "__pycache__"} or name.endswith(
        (".bin", ".pyc", "_test.odin"))


def _walk_error(error):
    raise error


def manifest(root, *, production_only=False, checkout=None):
    """Exact files, directories and the pre-existing relative replay fixture links."""
    root = absolute(root)
    rows = {}
    with directory(root):
        for base, dirs, files in os.walk(root, onerror=_walk_error):
            parent = Path(base)
            if production_only:
                dirs[:] = [name for name in dirs if not _excluded(name)]
                files = [name for name in files if not _excluded(name)]
            for name in sorted(dirs + files):
                path = parent / name
                key = path.relative_to(root).as_posix()
                st = path.lstat()
                mode = stat.S_IMODE(st.st_mode)
                if stat.S_ISDIR(st.st_mode):
                    rows[key] = {"kind": "directory", "mode": mode}
                    continue
                target = None
                actual = path
                if stat.S_ISLNK(st.st_mode):
                    target = os.readlink(path)
                    if key in SHARED and path.parent == root and checkout is not None:
                        require(target == str(checkout / key), f"redirected shared link: {key}")
                        with directory(Path(target)):
                            pass
                        rows[key] = {"kind": "root-link", "mode": mode, "target": target,
                                     "pin": pin(st), "targetPin": pin(Path(target).stat())}
                        continue
                    # P/check.py copies these links verbatim. The only permitted
                    # existing in-tree link is the shared replay_scratch fixture.
                    shared_root = root.parent if root.name == "odin" else root
                    require(checkout is not None and name == "replay_scratch.odin" and
                            not Path(target).is_absolute() and
                            Path(os.path.normpath(path.parent / target)) ==
                            shared_root / "tests/replay_scratch/replay_scratch.odin",
                            f"unexpected source link: {key}")
                    actual = checkout / "tests/replay_scratch/replay_scratch.odin"
                item = inspect_file(actual)
                rows[key] = {"kind": "file" if target is None else "link", "mode": mode,
                             "size": item.size, "sha256": item.sha256}
                if target is not None:
                    rows[key]["target"] = target
    return dict(sorted(rows.items()))


def recipe(lane):
    if lane == "jobs-child":
        source = PRIVATE / "desktopjobs/child/main_darwin.odin"
        target = Path("odin/deskproof_child")
        return target, {str(target / source.name): source}
    require(lane in LANES, "unknown staged lane")
    overlay, package = OVERLAYS[lane]
    target = Path("odin") / package if lane == "approval" else Path("odin/deskproof_entry")
    entry = HERE / lane / ("entry_darwin_test.odin" if lane == "approval" else "main_darwin.odin")
    return target, {str(Path("odin") / package / Path(overlay).name): PRIVATE / overlay,
                    str(target / entry.name): entry}


def tree_snapshot(checkout=ROOT):
    return manifest(checkout / "odin", production_only=True, checkout=checkout)


def stage_tree(work, checkout, baseline, plist, delta):
    """Stage the approved production set and exact additions into an empty private work dir."""
    private_dir(work)
    require(not any(work.iterdir()), "staging directory must be empty")
    require(plist.path == checkout / PLIST, "wrong plist input")
    require(tree_snapshot(checkout) == baseline, "production differs from approved manifest")
    hashes = production(checkout / "odin")
    verify(plist)
    for item in delta.values():
        verify(item)
    for name in SHARED:
        with directory(checkout / name):
            pass
        (work / name).symlink_to(checkout / name, target_is_directory=True)
    tree = work / "odin"
    shutil.copytree(checkout / "odin", tree, symlinks=True,
                    ignore=lambda _, names: [name for name in names if _excluded(name)])
    require(production(tree) == hashes and tree_snapshot(checkout) == baseline,
            "production copy differs")
    require(manifest(tree, checkout=checkout) == baseline, "production copy has wrong members or modes")
    expected = {"odin/" + key: row for key, row in baseline.items()}
    expected["odin"] = {"kind": "directory", "mode": stat.S_IMODE((checkout / "odin").stat().st_mode)}
    for name in SHARED:
        mark = pin((work / name).lstat())
        expected[name] = {"kind": "root-link", "mode": mark[3], "target": str(checkout / name),
                          "pin": mark, "targetPin": pin((checkout / name).stat())}

    def add(relative, source):
        rel = Path(relative)
        require(not rel.is_absolute() and ".." not in rel.parts and str(rel) == relative and
                len(rel.parts) > 1 and rel.parts[0] in {"odin", "packaging"}, "invalid staged path")
        dest = work / rel
        require(not os.path.lexists(dest), f"staging collision: {relative}")
        for parent in reversed(rel.parents):
            if parent == Path("."):
                continue
            key = str(parent)
            if key in expected:
                require(expected[key]["kind"] == "directory", f"staging traverses a link: {key}")
            else:
                (work / parent).mkdir(mode=0o700)
                expected[key] = {"kind": "directory", "mode": 0o700}
        item = copy(source, dest)
        expected[relative] = {"kind": "file", "mode": 0o400, "size": item.size,
                              "sha256": item.sha256}

    add(str(PLIST), plist)
    for relative, source in sorted(delta.items()):
        add(relative, source)
    require(manifest(work, checkout=checkout) == expected, "staged membership or bytes differ")
    return dict(sorted(expected.items()))


def now_ms():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC) // 1_000_000


def wait_budget(rows, waits):
    require(type(rows) is int and 0 < rows < 1 << 32, "invalid row count")
    allowance = 0
    seen = set()
    for generation, duration_ms in waits:
        require(len(seen) < rows and type(generation) is int and 0 < generation <= MAX_U64 and
                generation not in seen and
                type(duration_ms) is int and 1 <= duration_ms <= 86_399_000, "invalid expiry allowance")
        seen.add(generation)
        allowance += duration_ms + 2000 + 4000
    return allowance


def budget_end(start, rows, waits):
    require(type(start) is int and 0 <= start <= MAX_U64, "invalid start time")
    allowance = wait_budget(rows, waits) + 8000 * (rows + 3)
    require(allowance <= MAX_U64 - start, "deadline overflow")
    return start + allowance


def environment(scratch, *, build_tools=()):
    private_dir(scratch)
    home = scratch / "home"
    config, state, cache = home / ".config", home / ".local/state", home / ".cache"
    for path in (home, home / ".local", config, state, cache):
        path.mkdir(mode=0o700)
    env = dict(HOME=str(home), TMPDIR=str(scratch), TEMP=str(scratch), TMP=str(scratch),
               XDG_CONFIG_HOME=str(config), XDG_STATE_HOME=str(state), XDG_CACHE_HOME=str(cache),
               OTEL_SDK_DISABLED="true", NO_COLOR="1", LC_ALL="C")
    if build_tools:
        env["PATH"] = os.pathsep.join(map(str, build_tools))
    return env


@contextmanager
def workspace(build_root):
    """Use the coordinator's physical odin_paths.py result, resolved before HOME."""
    build_root = absolute(build_root)
    private_dir(build_root)
    with tempfile.TemporaryDirectory(prefix="run.", dir=build_root) as name:
        yield Path(name)


def _dup(fd):
    return fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 13)


def _spawn(argv, cwd, env, records, cleanup):
    # Move both sources and original target slots above the ABI range.
    saved, sources, changed = {}, {}, []
    require(set(records) in (set(), {9}, {9, 12}), "unexpected inherited launch descriptors")
    require(threading.current_thread() is threading.main_thread() and threading.active_count() == 1,
            "launch requires a dedicated coordinator process")
    try:
        for target, fd in records.items():
            sources[target] = _dup(fd)
        for target in records:
            try:
                inheritable = os.get_inheritable(target)
            except OSError as error:
                if error.errno != errno.EBADF:
                    raise
                saved[target] = None
            else:
                saved[target] = (_dup(target), inheritable)
        for target, source in sources.items():
            os.dup2(source, target, inheritable=False)
            changed.append(target)
        return subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, close_fds=True,
                                pass_fds=tuple(records), process_group=0, umask=0o077)
    finally:
        for target in reversed(changed):
            try:
                before = saved[target]
                if before is None:
                    os.close(target)
                else:
                    os.dup2(before[0], target, inheritable=before[1])
            except OSError as error:
                cleanup.append(f"restore fd {target}: {error}")
        for fd in [*sources.values(), *(item[0] for item in saved.values() if item is not None)]:
            try:
                os.close(fd)
            except OSError as error:
                cleanup.append(f"close staging fd {fd}: {error}")


def _other_group_members(pid):
    if sys.platform == "darwin":
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        members = (ctypes.c_int * 64)()
        ctypes.set_errno(0)
        count = libproc.proc_listpids(2, pid, members, ctypes.sizeof(members))
        require(0 <= count < ctypes.sizeof(members) and count % ctypes.sizeof(ctypes.c_int) == 0 and
                (count != 0 or ctypes.get_errno() == 0), "runner group enumeration failed")
        return any(member not in (0, pid) for member in members)
    # Non-Darwin staging controls use a direct subprocess without descendants.
    return False


@contextmanager
def _open_log(path, cleanup):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        stream = os.fdopen(fd, "wb")
    except BaseException:
        os.close(fd)
        raise
    try:
        yield stream
    finally:
        try:
            stream.close()
        except OSError as error:
            cleanup.append(f"close diagnostic {path}: {error}")


def supervise(argv, cwd, env, end, out, evidence, records=None, *, abort_end=None):
    """Own the runner group until the exact direct-child wait."""
    evidence.update(argv=list(map(str, argv)), stdout=str(out / "stdout.log"),
                    stderr=str(out / "stderr.log"), exitStatus=None, rawStatus=None, eof=[],
                    forced=False, uncertain=False, reaped=False, cleanupErrors=[])
    cleanup = evidence["cleanupErrors"]
    proc = None
    abort_end = end + 8000 if abort_end is None else abort_end

    def remaining(deadline):
        seconds = (deadline - now_ms()) / 1000
        require(seconds > 0, "process deadline expired")
        return seconds

    def drain(selector, deadline):
        while selector.get_map():
            for key, _ in selector.select(remaining(deadline)):
                label, log = key.data
                try:
                    chunk = os.read(key.fd, 65536)
                except BlockingIOError:
                    continue
                if chunk:
                    require(log.write(chunk) == len(chunk), "short diagnostic log write")
                else:
                    selector.unregister(key.fileobj)
                    evidence["eof"].append(label)
                remaining(deadline)

    def observe():
        try:
            info = os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            if info is not None and info.si_pid not in (0, proc.pid):
                evidence["uncertain"] = True
                raise Rejected("runner wait returned a different child")
            return info
        except OSError:
            evidence["uncertain"] = True
            raise

    def reap(deadline, contain=False):
        while not (info := observe()) or not info.si_pid:
            time.sleep(min(0.005, remaining(deadline)))
        try:
            others = _other_group_members(proc.pid)
        except (OSError, Rejected) as error:
            if not contain:
                raise
            cleanup.append(f"forced runner group check: {error}")
            others = True
        require(contain or not others, "runner group still has members")
        try:
            pid, status = os.waitpid(proc.pid, os.WNOHANG)
        except OSError:
            evidence["uncertain"] = True
            raise
        if pid != proc.pid:
            evidence["uncertain"] = True
            raise Rejected("runner exact reap failed")
        proc.returncode = os.waitstatus_to_exitcode(status)
        evidence.update(reaped=True, rawStatus=status, exitStatus=proc.returncode)
        require((info.si_code == os.CLD_EXITED and proc.returncode == info.si_status) or
                (info.si_code in (os.CLD_KILLED, os.CLD_DUMPED) and proc.returncode == -info.si_status),
                "runner wait status changed between observation and reap")
        require(not others, "forced runner group still has members")

    with _open_log(out / "stdout.log", cleanup) as stdout, _open_log(out / "stderr.log", cleanup) as stderr:
        with selectors.DefaultSelector() as selector:
            try:
                remaining(end)
                proc = _spawn(evidence["argv"], cwd, env, records or {}, cleanup)
                evidence["pid"] = proc.pid
                for label, stream, log in (("stdout", proc.stdout, stdout), ("stderr", proc.stderr, stderr)):
                    os.fchmod(log.fileno(), 0o600)
                    os.set_blocking(stream.fileno(), False)
                    selector.register(stream, selectors.EVENT_READ, (label, log))
                require(not cleanup, "launch descriptor restoration failed")
                drain(selector, end)
                reap(end)
                remaining(end)
            except BaseException as error:
                evidence["firstError"] = str(error)
                raise
            finally:
                if proc is not None and not evidence["reaped"] and not evidence["uncertain"]:
                    try:
                        observe()
                        if os.getpgid(proc.pid) == proc.pid:
                            evidence["forced"] = True
                            os.killpg(proc.pid, signal.SIGKILL)
                        else:
                            cleanup.append("runner process group lost")
                            evidence["forced"] = True
                            os.kill(proc.pid, signal.SIGKILL)
                    except (OSError, Rejected) as error:
                        cleanup.append(f"runner containment: {error}")
                    if not evidence["uncertain"]:
                        try:
                            # Preserve data from both streams while containment is still bounded.
                            drain(selector, min(abort_end, now_ms() + 4000))
                        except (OSError, Rejected) as error:
                            cleanup.append(f"forced diagnostic drain: {error}")
                        try:
                            reap(abort_end, contain=True)
                        except (OSError, Rejected) as error:
                            cleanup.append(f"forced runner wait: {error}")
                            if not evidence["reaped"]:
                                evidence["uncertain"] = True
                if proc is not None:
                    for stream in (proc.stdout, proc.stderr):
                        try:
                            stream.close()
                        except OSError as error:
                            cleanup.append(str(error))
                for label, log in (("stdout", stdout), ("stderr", stderr)):
                    try:
                        log.flush()
                        os.fsync(log.fileno())
                        item = inspect_file(out / (label + ".log"), mode=0o600)
                        require(item.pin == pin(os.fstat(log.fileno())), "runner diagnostic name replaced")
                        evidence[label + "File"] = item.record()
                    except (OSError, Rejected) as error:
                        cleanup.append(str(error))
    require(not cleanup, "diagnostic cleanup failed")
    return evidence["exitStatus"]


@dataclass(frozen=True)
class Runner:
    executable: File
    receipt: File
    bound: bool

    def check(self):
        require(type(self.bound) is bool, "missing approved runner build mode")
        verify(self.executable, mode=0o500)
        verify(self.receipt, mode=0o400)
        data = json.loads(read_pinned(self.receipt), object_pairs_hook=_unique_object)
        require(isinstance(data, dict) and type(data.get("exitStatus")) is int and
                data["exitStatus"] == 0 and
                canonical(data.get("executable")) == canonical(self.executable.record()),
                "runner receipt does not attest to this executable")
        argv = data.get("argv")
        require(isinstance(argv, list) and all(isinstance(arg, str) for arg in argv),
                "missing runner compiler invocation")
        defines = [arg for arg in argv if arg.split("=")[0] == "-define:DESKPROOF_BOUND"]
        require(defines == ["-define:DESKPROOF_BOUND=true"] if self.bound else
                defines in ([], ["-define:DESKPROOF_BOUND=false"]), "wrong runner binding definition")
        require([arg for arg in argv if arg.startswith("-o:")] == [check_modes.tool()],
                "runner build mode differs from check_modes")


@dataclass(frozen=True)
class BuildPlan:
    lane: str
    revision: str
    mode: str
    compiler: File
    baseline: dict
    plist: File
    # Exact paths resolved in the checkout, including the selected lane's link sources.
    sources: dict
    # By report category, mapping approved compiler path spelling to SHA-256.
    # Work-local spellings are relative to work; external spellings are absolute.
    dependencies: dict
    # Absolute paths to other independently pinned inputs (SDK/libraries, helper,
    # reviewed link inputs, compiler tools, and the approved fixture).
    inputs: tuple
    # Maps required predecessor labels to independent coordinator receipts.
    predecessors: dict
    # Absolute, coordinator-reviewed compiler tool search dirs and collection mappings.
    tool_dirs: tuple
    collections: tuple = ()


@dataclass(frozen=True)
class Build:
    lane: str
    executable: File
    receipt: File
    runner: Runner | None = None
    worker: File | None = None

    def check(self):
        verify(self.executable, mode=0o500)
        verify(self.receipt, mode=0o400)
        data = json.loads(read_pinned(self.receipt), object_pairs_hook=_unique_object)
        require(data.get("result") == "built" and data.get("lane") == self.lane and
                canonical(data.get("executable")) == canonical(self.executable.record()),
                "build receipt does not attest to this executable")
        if self.runner:
            self.runner.check()
            require(canonical(data.get("runner")) == canonical(
                dict(executable=self.runner.executable.record(), receipt=self.runner.receipt.record())),
                "build receipt has a different checkout runner")
        if self.worker:
            verify(self.worker, mode=0o500, limit=MAX_WORKER_BYTES)
            require(self.worker.path == self.executable.path.with_name("noko"), "worker is not the pinned sibling")
            require(canonical(data.get("worker", {}).get("executable")) == canonical(self.worker.record()),
                    "build receipt has a different worker")


def _dependency_files(work, checkout, expected, external):
    evidence = {}
    paths = {}
    for name, files in expected.items():
        members = {}
        for spelling, wanted in sorted(files.items()):
            path = Path(spelling)
            require(str(path) == spelling and ".." not in path.parts, "invalid dependency spelling")
            if not path.is_absolute():
                require(path.parts and path.parts[0] in {"odin", "packaging", *SHARED},
                        "dependency outside the staged inputs")
                path = work / path
            else:
                absolute(path)
                require(not path.is_relative_to(work), "use relative spellings for staged inputs")
            resolved = path.resolve(strict=True)
            if path.is_relative_to(work) and path.relative_to(work).parts[0] in {"odin", "packaging"}:
                require(resolved.is_relative_to(work) or
                        resolved == checkout / "tests/replay_scratch/replay_scratch.odin",
                        "redirected staged input")
            else:
                require(resolved in external, "external compiler dependency has no approved file pin")
            item = inspect_file(resolved)
            require(item.sha256 == wanted and (resolved not in external or external[resolved] == item),
                    f"compiler dependency differs: {spelling}")
            require(resolved not in paths or paths[resolved] == spelling,
                    f"compiler dependency alias: {spelling}")
            paths[resolved] = spelling
            members[spelling] = item.record()
        evidence[name] = members
    return evidence


def _match_dependency_report(report, work, expected):
    sealed = inspect_file(report)
    raw = json.loads(read_pinned(sealed), object_pairs_hook=_unique_object)
    require(isinstance(raw, dict), "invalid compiler dependency report")
    require(set(raw) == set(expected), "compiler dependency categories differ")
    for key, items in raw.items():
        require(isinstance(items, list), f"invalid compiler dependency category: {key}")
        spellings = []
        for item in items:
            path = absolute(item)
            spellings.append(str(path.relative_to(work)) if path.is_relative_to(work) else str(path))
        require(len(spellings) == len(set(spellings)) and set(spellings) == set(expected[key]),
                f"compiler dependency set differs: {key}")
    return sealed


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key: {key}")
        result[key] = value
    return result


def build_lane(plan, *, build_root, output, runner=None, child=None, checkout=ROOT):
    """Build exactly one staged target; output is a new directory under .raven."""
    checkout = absolute(checkout)
    output = absolute(output)
    _artifact_parent(checkout, output)
    output.mkdir(mode=0o700)
    record = {"lane": plan.lane, "revision": plan.revision, "mode": plan.mode, "result": "failed"}
    try:
        target, source_paths = recipe(plan.lane)
        source_paths = {dest: checkout / source.relative_to(ROOT)
                        for dest, source in source_paths.items()}
        require(set(plan.sources) == set(source_paths.values()), "missing or extra staged sources")
        require(all(item.path == path for path, item in plan.sources.items()), "wrong staged source pin")
        delta = {dest: plan.sources[source] for dest, source in source_paths.items()}
        required = PREDECESSORS.get(plan.lane, {"instances", "desktopjobs"})
        require(set(plan.predecessors) == required, "approved predecessor receipts required")
        require(isinstance(plan.revision, str) and len(plan.revision) in (40, 64) and
                all(c in "0123456789abcdef" for c in plan.revision), "invalid reviewed revision")
        require(plan.mode == check_modes.tool(), "build mode differs from check_modes")
        require(("source_files" in plan.dependencies and plan.dependencies["source_files"] and
                 "load_files" in plan.dependencies), "incomplete dependency plan")
        sources = plan.dependencies["source_files"]
        require(set(delta) <= sources.keys(), "staged overlay or entry missing from compiler plan")
        require(bool(child) == (plan.lane == "handoff"), "handoff requires its separate jobs-child build")
        require(bool(runner) == (plan.lane in LANES), "missing or unexpected checkout runner")
        if runner:
            require(runner.bound, "staged builds require the bound checkout runner")
            runner.check()
            record["runner"] = dict(executable=runner.executable.record(), receipt=runner.receipt.record())
        worker = None
        if child:
            child.check()
            require(child.lane == "jobs-child" and child.executable.path.name == "noko",
                    "unexpected handoff worker build")
            worker = copy(child.executable, output / "noko", 0o500)
            record["worker"] = dict(executable=worker.record(), receipt=child.receipt.record())
        required_files = [plan.compiler, *plan.inputs, *plan.predecessors.values()]
        external = {item.path: item for item in required_files}
        require(len(external) == len(required_files), "duplicate build input pins")
        helpers = ("tests/deskproof/private/check.py", "scripts/check_modes.py", "tests/native_tests.py")
        require({checkout / path for path in helpers} <= set(external), "missing private helper pins")
        for item in required_files:
            verify(item)
        for path in plan.tool_dirs:
            with directory(path):
                pass
        collections = []
        names = set()
        for name, path in plan.collections:
            require(isinstance(name, str) and name.isidentifier() and name not in names,
                    "invalid collection mapping")
            names.add(name)
            with directory(path):
                pass
            collections.append(f"-collection:{name}={path}")
        record.update(compiler=plan.compiler.record(), inputs=[item.record() for item in plan.inputs],
                      predecessors={name: item.record() for name, item in plan.predecessors.items()},
                      copySources={dest: item.record() for dest, item in delta.items()},
                      plist=plan.plist.record(), toolDirs=list(map(str, plan.tool_dirs)),
                      collections=collections)
        with workspace(build_root) as root:
            work = root / "work"
            work.mkdir(mode=0o700)
            env = environment(root, build_tools=plan.tool_dirs)
            approved = stage_tree(work, checkout, plan.baseline, plan.plist, delta)
            dependencies = _dependency_files(work, checkout, plan.dependencies, external)
            staged_copies = {dest: inspect_file(work / dest) for dest in (*delta, str(PLIST))}
            packages = {}
            for member in approved:
                if member.endswith(".odin"):
                    path = Path(member)
                    packages.setdefault(str(path.parent), []).append(path.name)
            record.update(manifest=approved, packages=packages, dependencies=dependencies,
                          copyDestinations={dest: item.record() for dest, item in staged_copies.items()})
            binary = output / ("noko" if plan.lane == "jobs-child" else "companion")
            report = output / "dependencies.json"
            flags = [*VET, "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                     plan.mode, *collections]
            if plan.lane == "approval":
                flags.extend(("-build-mode:test", f"-define:ODIN_TEST_NAMES={APPROVAL_TEST}",
                              "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                              native_tests.STATE_LOG))
            argv = [plan.compiler.path, "build", work / target, *flags, f"-out:{binary}",
                    "-export-dependencies:json", f"-export-dependencies-file:{report}"]
            run = record["process"] = {}
            require(supervise(argv, work, env, now_ms() + 300_000, output, run) == 0,
                    "staged build failed")
            export = _match_dependency_report(report, work, plan.dependencies)
            require(_dependency_files(work, checkout, plan.dependencies, external) == dependencies and
                    manifest(work, checkout=checkout) == approved and tree_snapshot(checkout) == plan.baseline,
                    "compiler or staged inputs drifted")
            for item in (*required_files, *delta.values(), plan.plist):
                verify(item)
            for item in staged_copies.values():
                verify(item)
            if runner:
                runner.check()
            if child:
                child.check()
                verify(worker, mode=0o500)
            # Ensure the compiler output is a regular single-link file before chmod.
            with directory(output) as fd:
                with os.fdopen(os.open(binary.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                       dir_fd=fd), "rb") as stream:
                    mark = os.fstat(stream.fileno())
                    require(stat.S_ISREG(mark.st_mode) and mark.st_nlink == 1 and
                            mark.st_uid == os.getuid() and mark.st_mode & stat.S_IXUSR,
                            "unsafe compiler output")
                    os.fchmod(stream.fileno(), 0o500)
            executable = inspect_file(binary, mode=0o500)
            verify(export)
            record.update(executable=executable.record(), dependencyReport=export.record())
        record["result"] = "built"
    except BaseException as error:
        record["failure"] = str(error)
        raise
    finally:
        receipt = write(output / "build.json", canonical(record))
    return Build(plan.lane, executable, receipt, runner, worker)


def _artifact_parent(checkout, output):
    raven = checkout / ".raven"
    require(output != raven and output.is_relative_to(raven), "evidence must stay under checkout .raven")
    private_dir(output.parent)
    require(not os.path.lexists(output), "evidence directory already exists")


@dataclass(frozen=True)
class History:
    identity: str
    lane: str
    schema: int
    start: int
    operands: tuple
    model: File
    model_revision: str
    model_imports: tuple
    trace: File
    rows: int
    purpose: str
    fixture: str
    route: str
    generator_options: tuple
    name: str | None = None
    seed: int | None = None
    index: int | None = None
    depth: int | None = None
    waits: tuple = ()
    # (parent entry digest, intended field, occurrence, intended first failure)
    negative: tuple = ()

    def record(self):
        return {**asdict(self), "model": self.model.record(), "trace": self.trace.record(),
                "model_imports": [item.record() for item in self.model_imports]}

    def validate(self):
        require(isinstance(self.identity, str) and bool(self.identity) and
                self.lane in {*LANES, "install", "overlap"} and
                self.route in {"private", "public"} and
                all(isinstance(value, str) and value for value in (self.purpose, self.fixture)) and
                all(isinstance(value, str) and "\0" not in value for value in self.generator_options),
                "invalid history identity or route")
        require(len(self.model_revision) in (40, 64) and
                all(c in "0123456789abcdef" for c in self.model_revision), "invalid model revision")
        require(type(self.schema) is int and type(self.start) is int, "invalid selector types")
        if self.lane == "handoff":
            allowed = ((self.schema == 1 and self.start == 1) or
                       (self.schema in (2, 3) and 1 <= self.start <= 4))
            require(self.schema != 2 or (self.route == "public" and self.negative),
                    "frozen handoff requires a public historical negative")
        else:
            allowed = self.schema == 3 and self.start in ((1,) if self.lane == "install" else (1, 2))
        require(allowed and (self.lane in LANES or self.route == "public"), "invalid lane/schema/start/route")
        operands = ((), (), SERIAL_START, (0, 6))[self.start - 1]
        if self.lane == "handoff" and self.start == 2:
            operands = (0, 0)
        require(all(type(value) is int for value in self.operands) and self.operands == operands and
                (self.schema != 1 or self.lane != "handoff" or self.start == 1) and
                ((self.name == INDEPENDENT) == (self.start == 4 and self.lane == "handoff")),
                "invalid initial operands or independent ticket identity")
        if self.index is not None:
            require(self.name is None and type(self.index) is int and self.index >= 0 and
                    type(self.seed) is int and type(self.depth) is int and self.depth >= 0 and
                    self.start != 4, "invalid sampled history identity")
            if self.purpose == "random":
                require(0 <= self.index < 1000 and self.seed == 12345 and
                        self.depth == 60 and self.rows == 61, "invalid positive random sample")
        else:
            require(self.purpose != "random" and isinstance(self.name, str) and self.name and
                    (self.seed is None or type(self.seed) is int) and self.depth is None,
                    "invalid directed history identity")
        if self.negative:
            parent, field, occurrence, first = self.negative
            hex32(parent)
            require(field and first and type(occurrence) is int and 0 <= occurrence < self.rows,
                    "negative history lacks its intended cut")
        require(not self.waits or (self.lane == "handoff" and self.route == "private"),
                "real expiry budgets are for private handoff only")
        budget_end(0, self.rows, self.waits)
        limit = 16 * 1024 * 1024 if self.lane == "custody" else sys.maxsize
        require(type(self.trace.size) is int and 0 < self.trace.size < sys.maxsize and self.trace.size <= limit, "trace outside native reader bound")
        require(len({item.path for item in (self.model, *self.model_imports)}) ==
                len(self.model_imports) + 1, "model input alias")

    def check_inputs(self):
        verify(self.model)
        for item in self.model_imports:
            verify(item)


class Inventory:
    """Exact explicit inventory matched to the independent generation receipt."""
    def __init__(self, entries, approved_sha, generation):
        hex32(approved_sha)
        verify(generation)
        entries = tuple(entries)
        require(entries, "empty approved inventory")
        self._entries = {}
        self.generation = generation
        paths, pins, cases = set(), set(), set()
        for item in entries:
            item.validate()
            # The reviewed namespace (purpose) separates negative, mutation,
            # historical and positive inventories. Raw bytes may repeat.
            case = (item.lane, item.purpose, item.start, item.name, item.seed, item.index, item.negative)
            require(item.identity not in self._entries and item.trace.path not in paths and
                    item.trace.pin[:2] not in pins and case not in cases,
                    "duplicate inventory identity or trace alias")
            item.check_inputs()
            verify(item.trace)
            paths.add(item.trace.path)
            pins.add(item.trace.pin[:2])
            cases.add(case)
            self._entries[item.identity] = (item, sha(canonical(item.record())))
        self.sha256 = sha(canonical(self.record(entries, generation)))
        require(self.sha256 == approved_sha, "inventory differs from independent approval")

    @staticmethod
    def record(entries, generation):
        return {"generation": generation.record(),
                "entries": [item.record() for item in sorted(entries, key=lambda item: item.identity)]}

    def entry(self, identity):
        require(identity in self._entries, "history absent from approved inventory")
        item, wanted = self._entries[identity]
        require(sha(canonical(item.record())) == wanted, "approved entry mutated")
        return item, wanted


def _packed_pin(mark, kind, mode):
    dev, ino, uid, perms = mark
    require(all(type(value) is int for value in mark) and
            -(1 << 31) <= dev < 1 << 32 and 0 < ino <= MAX_U64 and
            0 <= uid < 1 << 32 and perms == mode, "invalid launch pin")
    return struct.pack(">QQII", dev & 0xffffffff, ino, uid, kind | perms)


def _path_bytes(path):
    data = os.fsencode(path)
    require(2 <= len(data) <= MAX_PATH and data.startswith(b"/") and b"\0" not in data and
            all(part not in (b"", b".", b"..") for part in data[1:].split(b"/")),
            "noncanonical launch path")
    return struct.pack(">I", len(data)) + data


def _digest(value):
    raw = hex32(value)
    require(any(raw), "zero launch digest")
    return raw


def _projected_file(file):
    if file is None:
        return bytes(56)
    require(type(file.size) is int and 0 < file.size < sys.maxsize, "invalid image size")
    return _packed_pin(file.pin, stat.S_IFREG, 0o500) + _digest(file.sha256)


def _named_file(file):
    return bytes(60) if file is None else _path_bytes(file.path) + _projected_file(file)


def launch_bytes(history, *, nonce, inventory_sha, entry_sha, build_sha, runner, companion,
                 worker, case_root, case_pin, trace, start_ms, end_ms):
    """Encode the reviewed NDPL/NDPP v1 pair from the already checked pins."""
    history.validate()
    require(type(nonce) is bytes and len(nonce) == 32 and any(nonce), "invalid invocation nonce")
    require(type(end_ms) is int and end_ms == budget_end(start_ms, history.rows, history.waits),
            "incorrect launch budget")
    require((trace.size, trace.sha256) == (history.trace.size, history.trace.sha256),
            "launch trace differs from approved inventory")
    private_route = history.route == "private"
    require(runner is not None and (companion is not None) == private_route and
            (worker is not None) == (private_route and history.lane == "handoff"),
            "launch executables differ from the reviewed route")
    if worker is not None:
        require(worker.path == companion.path.with_name("noko") and worker.size <= MAX_WORKER_BYTES,
                "invalid handoff worker sibling")
    require(history.lane in LANES, "no launch ABI for unbound public consumers")
    scalars = struct.pack(">HBBBI", 1, LANES[history.lane], history.schema, history.start, history.rows)
    hashes = b"".join(map(_digest, (inventory_sha, entry_sha, history.model.sha256,
                                   trace.sha256, build_sha)))
    root = _packed_pin(case_pin, stat.S_IFDIR, 0o700)
    timing = struct.pack(">QQQ", start_ms, end_ms, wait_budget(history.rows, history.waits))
    record = (b"NDPL" + scalars + nonce + hashes + _named_file(runner) + _named_file(companion) +
              _named_file(worker) + _path_bytes(case_root) + root + _path_bytes(trace.path) +
              _packed_pin(trace.pin, stat.S_IFREG, 0o400) + struct.pack(">Q", trace.size) + timing)
    projection = None
    if companion is not None:
        projection = (b"NDPP" + scalars + nonce + hashlib.sha256(record).digest() + hashes +
                      _projected_file(companion) + _projected_file(worker) + root + timing)
    require(len(record) <= 8192, "launch record exceeds reader bound")
    return record, projection


@contextmanager
def record_fd(file):
    verify(file, mode=0o400)
    with directory(file.path.parent) as parent:
        fd = os.open(file.path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        try:
            st = os.fstat(fd)
            _check_physical_name(fd, file.path)
            require(stat.S_ISREG(st.st_mode) and pin(st) == file.pin and st.st_nlink == 1 and
                    0 < st.st_size == file.size <= 8192 and
                    os.path.samestat(st, file.path.lstat()), "launch descriptor differs")
            require(len(data := os.pread(fd, file.size + 1, 0)) == file.size and
                    sha(data) == file.sha256 and signature(st) == signature(os.fstat(fd)),
                    "launch descriptor bytes differ")
            yield fd
        finally:
            os.close(fd)


def read_pinned(file):
    """Read the exact bytes whose digest was independently pinned."""
    content = io.BytesIO()
    verify(file, output=content)
    return content.getvalue()


def _invalid_constant(value):
    raise Rejected(f"invalid JSON constant: {value}")


def _companion_evidence(output, history, record):
    """Preserve each diagnostic independently, even when another is missing."""
    items, data, errors = {}, {}, []
    record["companionExitStatus"] = None
    for label, leaf in (("companionLog", "companion.log"),
                        ("companionStderrLog", "companion.stderr.log"),
                        ("companionProcess", "companion.json")):
        try:
            retain_bytes = label == "companionProcess" or history.lane == "approval"
            content = io.BytesIO() if retain_bytes else None
            item = inspect_file(output / leaf, mode=0o600, output=content,
                                limit=65536 if label == "companionProcess" else None)
            items[label] = item
            if content is not None:
                data[label] = content.getvalue()
            record[label] = item.record()
        except (OSError, ValueError, Rejected) as error:
            errors.append(str(error))
    status = None
    if "companionProcess" in data:
        try:
            status = json.loads(data["companionProcess"].decode("utf-8"), object_pairs_hook=_unique_object,
                                parse_constant=_invalid_constant)
            require(isinstance(status, dict), "companion report must be an object")
            record["companionExitStatus"] = status.get("exitStatus")
        except (ValueError, Rejected) as error:
            errors.append(str(error))
    for item in items.values():
        try:
            verify(item, mode=0o600)
        except (OSError, Rejected) as error:
            errors.append(str(error))
    record["companionErrors"] = errors
    if isinstance(status, dict):
        launch = record.get("launch", {}).get("sha256")
        if not launch or status.get("launchSha") != launch:
            errors.append("companion report launch differs")
        raw, exit_code = status.get("rawStatus"), status.get("exitStatus")
        if status.get("reaped") is True:
            try:
                require(type(raw) is int and 0 <= raw <= 0xffff and type(exit_code) is int and
                        os.waitstatus_to_exitcode(raw) == exit_code, "companion exit does not match exact wait")
            except (ValueError, Rejected) as error:
                errors.append(str(error))
        elif "rawStatus" not in status or "exitStatus" not in status or raw is not None or exit_code is not None:
            errors.append("companion exit claimed without a wait")
        for label, key in (("companionLog", "stdout"), ("companionStderrLog", "stderr")):
            if label in items and canonical(status.get(key)) != canonical(items[label].record()):
                errors.append(f"companion {key} record differs")
        if not (type(status.get("pid")) is int and status["pid"] > 1 and raw == 0 and exit_code == 0 and
                all(status.get(key) is True for key in ("closedFrame", "readerEOF", "reaped", "logsComplete")) and
                all(status.get(key) is False for key in ("forced", "uncertain")) and
                "firstError" in status and status["firstError"] is None and
                type(status.get("cleanupCount")) is int and status["cleanupCount"] == 0 and
                status.get("cleanupErrors") == []):
            errors.append("runner did not report clean companion completion")
    elif "companionProcess" in data:
        errors.append("companion report missing observations")
    if "companionLog" in items and "companionStderrLog" in items:
        if items["companionLog"].pin[:2] == items["companionStderrLog"].pin[:2]:
            errors.append("companion diagnostic paths alias")
    if (history.lane == "approval" and isinstance(status, dict) and status.get("logsComplete") is True and
            type(status.get("exitStatus")) is int and all(key in data for key in ("companionLog", "companionStderrLog"))):
        try:
            transcript = data["companionLog"] + b"\n" + data["companionStderrLog"]
            native_tests.exact([APPROVAL_TEST], status["exitStatus"], transcript.decode("utf-8"))
        except (native_tests.Rejected, UnicodeError) as error:
            errors.append(str(error))
    require(not errors, "companion evidence: " + "; ".join(errors))


@contextmanager
def history_workspace(build_root, process, private_route):
    private_dir(build_root)
    path = Path(tempfile.mkdtemp(prefix="run.", dir=build_root))
    process["workspace"] = str(path)
    try:
        yield path
    finally:
        if (("pid" not in process and not process.get("cleanupErrors")) or
                (process.get("reaped") is True and not process.get("forced") and
                 not process.get("uncertain") and not process.get("cleanupErrors") and
                 (not private_route or process.get("companionComplete") is True))):
            shutil.rmtree(path)


def run_history(inventory, identity, *, runner, output, build_root, build=None,
                public_preflight=None, checkout=ROOT):
    """Run a single approved history. Return process evidence; failed attempts raise.

    Frozen public models require their unchanged lane's complete semantic
    preflight supplied by the coordinator. The callback receives approved
    History and exact bytes, returns True only on success, and has no effects.
    """
    checkout = absolute(checkout)
    output = absolute(output)
    _artifact_parent(checkout, output)
    output.mkdir(mode=0o700)
    process = {"exitStatus": None, "eof": [], "forced": False}
    record = {"identity": identity, "process": process, "result": "failed"}
    try:
        history, entry_sha = inventory.entry(identity)
        verify(inventory.generation)
        history.check_inputs()
        runner.check()
        frozen = history.lane not in LANES
        require(runner.bound != frozen, "runner build does not match history route")
        require((build is not None) == (history.route == "private"),
                "missing or unexpected companion build")
        if not frozen:
            members = ["trace.itf.json", "launch.bin"]
            if build:
                members.extend(("projection.bin", "companion.log", "companion.stderr.log", "companion.json"))
            if history.lane == "handoff" and (build or history.schema == 2):
                members.append("entry.json")
            for member in members:
                _path_bytes(output / member)
        if build:
            require(build.lane == history.lane and build.runner == runner and
                    bool(build.worker) == (history.lane == "handoff"), "build binding mismatch")
            build.check()
        output_pin = private_dir(output)
        trace = copy(history.trace, output / "trace.itf.json")
        verify(trace, mode=0o400)
        require((public_preflight is not None) == frozen, "wrong frozen public preflight")
        if frozen:
            require(public_preflight(history, read_pinned(trace)) is True, "public preflight refused")
            verify(trace, mode=0o400)
        build_receipt = build.receipt if build else runner.receipt
        record.update(inventory=inventory.sha256, entry=entry_sha, generation=inventory.generation.record(),
                      build=build_receipt.record(), trace=trace.record(), runner=runner.executable.record(),
                      rows=history.rows, lane=history.lane, route=history.route, outputPin=output_pin)
        with history_workspace(absolute(build_root), process, history.route == "private") as scratch:
            env = environment(scratch)
            layout = {}
            if not frozen:
                case_root = scratch / "case"
                case_root.mkdir(mode=0o700)
                for leaf in ("home", "scratch", "config", "data", "state", "cache"):
                    child = case_root / leaf
                    _path_bytes(child)
                    child.mkdir(mode=0o700)
                    layout[child] = private_dir(child)
                case_pin = layout[case_root] = private_dir(case_root)
                record.update(caseRoot=str(case_root), casePin=case_pin,
                              caseChildren={path.name: mark for path, mark in layout.items() if path != case_root})
            entry = None
            if history.lane == "handoff" and (history.route == "private" or history.schema == 2):
                entry = write(output / "entry.json", canonical(history.record()))
                require(entry.sha256 == entry_sha, "sealed entry changed")
                record["entryFile"] = entry.record()
            started = now_ms()
            end = budget_end(started, history.rows, history.waits)
            record.update(startMs=started, endMs=end)
            argv = [runner.executable.path, history.lane, trace.path]
            launch = projection = None
            if not frozen:
                raw, peer = launch_bytes(
                    history, nonce=secrets.token_bytes(32), inventory_sha=inventory.sha256,
                    entry_sha=entry_sha, build_sha=build_receipt.sha256, runner=runner.executable,
                    companion=build.executable if build else None, worker=build.worker if build else None,
                    case_root=case_root, case_pin=case_pin, trace=trace, start_ms=started, end_ms=end)
                launch = write(output / "launch.bin", raw)
                record["launch"] = launch.record()
                if peer is not None:
                    projection = write(output / "projection.bin", peer)
                    record["projection"] = projection.record()

            def check_layout():
                require(private_dir(output) == output_pin, "output root replaced")
                for path, mark in layout.items():
                    require(private_dir(path) == mark, f"case directory replaced: {path}")

            def run(records):
                wanted = set() if frozen else ({9, 12} if history.route == "private" else {9})
                require(set(records) == wanted, "launch descriptor set differs from reviewed route")
                runner.check()
                if build:
                    build.check()
                check_layout()
                verify(trace, mode=0o400)
                for file in (entry, launch, projection):
                    if file is not None:
                        verify(file, mode=0o400)
                require(started <= now_ms() < end - 8000, "launch admission expired")
                return supervise(argv, output, env, end - 8000, output, process, records, abort_end=end)

            try:
                if launch is None:
                    code = run({})
                else:
                    with record_fd(launch) as fd:
                        if projection:
                            with record_fd(projection) as peer_fd:
                                code = run({9: fd, 12: peer_fd})
                        else:
                            code = run({9: fd})
                require(code == 0, f"checkout runner exited {code}")
            finally:
                if history.route == "private":
                    try:
                        _companion_evidence(output, history, record)
                        process["companionComplete"] = True
                    except (OSError, ValueError, Rejected, native_tests.Rejected) as error:
                        process["cleanupErrors"] = [*process.get("cleanupErrors", []), str(error)]
                try:
                    runner.check()
                    if build:
                        build.check()
                    history.check_inputs()
                    verify(inventory.generation)
                    verify(history.trace)
                    verify(trace, mode=0o400)
                    for file in (entry, launch, projection):
                        if file is not None:
                            verify(file, mode=0o400)
                    check_layout()
                except (OSError, Rejected) as error:
                    process["cleanupErrors"] = [*process.get("cleanupErrors", []), str(error)]
            require(not process.get("cleanupErrors"), "post-run evidence or cleanup failed")
            require(now_ms() < end - 8000, "completion evidence after deadline")
        record["result"] = "runner-completed"
    except BaseException as error:
        record["failure"] = str(error)
        raise
    finally:
        try:
            write(output / "process.json", canonical(record))
        except (OSError, Rejected) as error:
            raise Rejected(f"failed to seal process receipt at {output}: {error}") from error
    return record
