"""Offline acceptance of the standalone Apple helper's operator entry point."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time

from check import HELPER, HELPER_ID, HOST_ID, absolute_private, gone, require

APP = "NokoAppleNotifier.app"
EXE = Path("Contents/MacOS/NokoAppleNotifier")
SEAL = Path("Contents/_CodeSignature/CodeResources")
SOURCES = ("Protocol.swift", "Endpoint.swift", "Native.swift", "Audio.swift", "main.swift")
IDENTITY = "offline synthetic identity ; $(never executed)"
DIAGNOSTIC = "offline child diagnostic canary"
PIN = "ab" * 20
HOST_PIN = "cd" * 20
PAYLOAD = b"offline executable payload\n"
SEAL_BYTES = b"synthetic resource envelope\n"
TEAM = "FIXTURE123"
PREFIX = ".noko-apple-install-"
PYTHON_PIN = "3.13.18"
PYTHON_EXE = Path("bin/python3.13")
PYTHON_LIB = Path("lib/libpython3.13.dylib")
PYTHON_FLAGS = ("-I", "-B", "-S")

# Executed by the copied installer as its three absolute tools. The only real
# codesign calls in these doubles are read-only checks of known ad-hoc fixtures.
TOOL = r'''
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

cfg = json.loads((root / "config.json").read_bytes())
mode = cfg["mode"]
fixture = Path(cfg["fixture"]) if cfg["fixture"] else None
kind, *args = sys.argv[1:]
cwd = Path.cwd()
image = Path(args[-1]) if args else None
helper = image is not None and image.name == APP
phase = kind
if kind == "xcrun":
    phase = args[2] if args[1] == "--find" else args[1]
elif kind == "codesign":
    phase = args[0] + ("-helper" if helper else "-host")

with (root / "calls.jsonl").open("a") as log:
    print(json.dumps(dict(kind=kind, args=args, phase=phase, pid=os.getpid(), cwd=str(cwd),
                          private_home=os.environ["HOME"] == str(cwd / "tools"), tmp=os.environ["TMPDIR"],
                          path=os.environ["PATH"], developer=os.environ.get("DEVELOPER_DIR"),
                          python=sys.executable, isolated=sys.flags.isolated, no_site=sys.flags.no_site,
                          no_bytecode=sys.dont_write_bytecode)), file=log)

def fail():
    print(DIAGNOSTIC, IDENTITY, file=sys.stderr)
    raise SystemExit(71)

def hold(point):
    (root / "ready").write_text(point)
    until = time.monotonic() + 30
    while not (root / "release").exists():
        if time.monotonic() > until:
            fail()
        time.sleep(0.01)

def real_signature(*argv):
    result = subprocess.run(["/usr/bin/codesign", *argv], cwd=cwd, capture_output=True, timeout=8,
                            env={"LC_ALL": "C", "HOME": str(cwd / "tools"),
                                 "TMPDIR": str(cwd / "tools"), "PATH": "/usr/bin:/bin"})
    if result.returncode:
        fail()
    return result.stdout + result.stderr

if kind == "xcode-select":
    assert args == ["-p"]
    if mode == "timeout":
        hold("tool-timeout")
    # The installer verifies these paths as root-owned developer-tool
    # metadata. No command under this synthetic selection is executed.
    print("/usr")
elif kind == "xcrun" and args[:2] == ["--no-cache", "--find"]:
    print({"swiftc": "/usr/bin/true", "lipo": "/usr/bin/false"}[args[2]])
elif kind == "xcrun" and args[:2] == ["--no-cache", "lipo"]:
    assert Path(args[2]).is_file() and args[3:] == ["-verify_arch", os.uname().machine]
elif kind == "xcrun" and args[:2] == ["--no-cache", "swiftc"]:
    if mode in ("compile", "tool-interrupt"):
        image.write_bytes(b"partial output")
        hold("partial-compile")
        fail()
    if fixture:
        shutil.copyfile(fixture / EXE, image)
    else:
        image.write_bytes(PAYLOAD)
    image.chmod(0o755)
elif kind == "codesign" and args[0] == "--sign" and helper:
    if mode == "sign":
        fail()
    if fixture:
        for name in ("Resources", "_CodeSignature"):
            shutil.copytree(fixture / "Contents" / name, image / "Contents" / name)
    elif mode != "missing-seal":
        (image / SEAL).parent.mkdir()
        (image / SEAL).write_bytes(SEAL_BYTES)
elif kind == "codesign" and args[0] == "--verify":
    if helper and mode == "verify":
        hold("signed-before-strict-failure")
        fail()
    if fixture:
        identifier = HELPER_ID if helper else HOST_ID
        real_signature("--verify", "--strict", "--all-architectures", "--test-requirement",
                       f'=identifier "{identifier}"', image)
        with (root / "strict.jsonl").open("a") as log:
            print(json.dumps(str(image)), file=log)
elif kind == "codesign" and args[0] == "--display":
    if helper and mode == "display":
        fail()
    executable = image / EXE if helper else image
    ident = HELPER_ID if helper else HOST_ID
    team, pin = TEAM, PIN if helper else HOST_PIN
    if fixture:
        observed = real_signature("--display", "--verbose=4", "--arch", os.uname().machine, image)
        pins = re.findall(rb"^CDHash=([0-9a-f]{40})$", observed, flags=re.M)
        ids = re.findall(rb"^Identifier=(.*)$", observed, flags=re.M)
        if len(pins) != 1 or ids != [ident.encode()]:
            fail()
        pin = pins[0].decode()
    if helper:
        if mode == "wrong-team":
            team = "DIFFERENT1"
        if mode == "wrong-id":
            ident = "fixture.wrong"
        if mode == "bad-pin":
            pin = pin[:-1]
        if mode == "conflicting-pin":
            print(f"CDHash={HOST_PIN}")
        print("CodeDirectory v=20500 size=1024 flags=0x10000(runtime) hashes=8+5")
        print("Sealed Resources " + ("version=1 rules=1 files=1" if mode == "bad-seal"
                                     else "version=2 rules=1 files=1"))
    print(f"Executable={executable}\nIdentifier={ident}\nTeamIdentifier={team}\nCDHash={pin}")
else:
    fail()
'''

# Coverage at syscall boundaries in the private copy. Normal success and
# collision both call the original Darwin renameatx_np with the original FDs.
FAULTS = r'''
import json
from pathlib import Path
import time

_config = json.loads((_root / "config.json").read_bytes())
_mode = _config["mode"]
_rename_binding = exclusive_rename
_publish = Attempt.publish
_after = False
_fired = False
_close_fd = None

def _observe(point):
    with (_root / "boundaries.log").open("a") as log:
        print(point, file=log)

def _hold(point):
    (_root / "ready").write_text(point)
    until = time.monotonic() + 30
    while not (_root / "release").exists():
        if time.monotonic() > until:
            raise OSError(errno.ETIMEDOUT, "fixture barrier")
        time.sleep(0.01)

def _checked_publish(self):
    if _mode == "parent":
        _hold("before-custody-recheck")
    return _publish(self)

Attempt.publish = _checked_publish

def exclusive_rename():
    native = _rename_binding()

    def observe_rename(work, source, target, dest, flags):
        global _after
        assert source == dest == b"NokoAppleNotifier.app" and flags == 0x00000004
        assert identity(os.fstat(work)) != identity(os.fstat(target))
        _observe("rename entered")
        if _mode in ("before", "collision"):
            _hold("before-exclusive-rename")
        if _mode == "unsupported":
            ctypes.set_errno(errno.ENOTSUP)
            return -1
        result = native(work, source, target, dest, flags)
        error = ctypes.get_errno()
        if result == 0:
            _after = True
            _observe("rename succeeded")
            if _mode == "after":
                _hold("after-exclusive-rename")
            if _mode == "lost-ack":
                result, error = -1, errno.EIO
        ctypes.set_errno(error)
        return result

    return observe_rename

class _FileFaults:
    def __getattr__(self, name):
        return getattr(_os, name)

    def fsync(self, fd):
        global _fired, _close_fd
        if not _fired:
            if (_mode == "sync-pre" and not _after) or (_mode == "sync-post" and _after):
                _fired = True
                _observe(_mode)
                raise OSError(errno.EIO, "fixture sync fault")
            if _mode == "close-pre" and not _after and stat.S_ISREG(_os.fstat(fd).st_mode):
                _close_fd = fd
        _os.fsync(fd)

    def close(self, fd):
        global _fired
        _os.close(fd)
        if not _fired and ((_mode == "close-pre" and fd == _close_fd)
                           or (_mode == "close-post" and _after)):
            _fired = True
            _observe(_mode)
            raise OSError(errno.EIO, "fixture close fault")

_os = os
os = _FileFaults()
'''


def replace_once(source, original, replacement):
    require(source.count(original) == 1, f"reviewed installer binding changed: {original}")
    return source.replace(original, replacement)


def snapshot(path, *, allow_fifo=False):
    """Compare bytes and modes without following symlinks or using installer state."""
    info = path.lstat()
    mode = info.st_mode
    if stat.S_ISLNK(mode):
        return mode, os.readlink(path)
    if stat.S_ISDIR(mode):
        return mode, {child.name: snapshot(child, allow_fifo=allow_fifo) for child in sorted(path.iterdir())}
    if allow_fifo and stat.S_ISFIFO(mode):
        return mode, None
    require(stat.S_ISREG(mode), f"unexpected file type in {path}")
    return mode, path.read_bytes()


def absent(path):
    return not os.path.lexists(path)


def runner_python():
    literal = sys.executable
    python = Path(literal)
    require(sys.platform == "darwin" and sys.version_info[:3] == (3, 13, 18)
            and python.is_absolute() and literal == str(python)
            and all(part not in (".", "..") for part in literal.split("/"))
            and not literal.startswith("//")
            and python.parts[-3:] == (PYTHON_PIN, *PYTHON_EXE.parts),
            "invoke the trusted project Python by its literal .../3.13.18/bin/python3.13 path")
    uid = os.geteuid()
    for parent in reversed(python.parents):
        info = parent.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid in (0, uid) and not info.st_mode & 0o6022,
                f"unsafe Python runner ancestor: {parent}")
    prefix = python.parent.parent
    info = prefix.lstat()
    require(info.st_uid == uid and stat.S_IMODE(info.st_mode) == 0o700,
            "the offline Python prefix must be operator-owned and mode 0700")
    info = python.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid in (0, uid) and not info.st_mode & 0o6022
            and info.st_nlink == 1 and os.access(python, os.X_OK), "unsafe Python runner executable")
    return python


def write_bootstrap_fixture(prefix, script):
    # This scaffold is deliberately not a Python distribution. Its executable
    # only records an invocation. The real install cases use the supplied mirror.
    prefix.mkdir(parents=True, mode=0o700)
    python = prefix / PYTHON_EXE
    python.parent.mkdir(mode=0o700)
    python.write_text(script)
    python.chmod(0o700)
    stdlib = prefix / "lib/python3.13"
    nested = stdlib / "encodings"
    nested.mkdir(parents=True, mode=0o700)
    (nested / "__init__.py").write_bytes(b"# inert stdlib marker\n")
    (prefix / PYTHON_LIB).write_bytes(b"not a dynamic library\n")


class Stage:
    def __init__(self, directory, fixture=None, faults=False):
        self.root = absolute_private(directory)
        self.source = self.root / "source"
        self.source.mkdir(mode=0o700)
        self.bin = self.root / "bin"
        self.bin.mkdir(mode=0o700)
        self.final = self.bin / APP
        self.fixture = fixture
        self.python = runner_python()
        self.python_root = self.python.parent.parent
        for name in ("Info.plist", "entitlements.plist", *SOURCES):
            shutil.copyfile(HELPER / name, self.source / name)
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.tmp = self.root / "tmp"
        self.tmp.mkdir(mode=0o700)
        program = self.root / "tool.py"
        program.write_text(f"""
from pathlib import Path
root = Path({str(self.root)!r})
APP = {APP!r}
EXE = Path({str(EXE)!r})
SEAL = Path({str(SEAL)!r})
""" + "\n".join(f"{name} = {globals()[name]!r}" for name in
                 ("HELPER_ID", "HOST_ID", "IDENTITY", "DIAGNOSTIC", "PIN", "HOST_PIN", "TEAM",
                  "PAYLOAD", "SEAL_BYTES")) + "\n" + TOOL)
        installer = (HELPER / "install.py").read_text()
        for name, leaf in (("XCODE_SELECT", "xcode-select"), ("XCRUN", "xcrun"), ("CODESIGN", "codesign")):
            tool = self.root / leaf
            command = shlex.join([str(self.python), *PYTHON_FLAGS, str(program), leaf])
            tool.write_text(f"#!/bin/sh\nexec {command} \"$@\"\n")
            tool.chmod(0o700)
            installer = replace_once(installer, f'{name} = "/usr/bin/{leaf}"', f"{name} = {str(tool)!r}")
        stage = (HELPER / "stage.sh").read_bytes()
        entry = self.source / "stage.sh"
        entry.write_bytes(stage)
        require(entry.read_bytes() == stage, "copied stage.sh differs from the production entry point")
        (self.root / "bootstrap.json").write_text(json.dumps(dict(
            python=str(self.python), python_root=str(self.python_root), flags=PYTHON_FLAGS,
            stage_sha256=hashlib.sha256(stage).hexdigest(), stage_copy_equal=True)) + "\n")
        (self.source / "install.py").write_text(installer)
        publish = (HELPER / "publish.py").read_text()
        if faults:
            require('libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)' in publish
                    and "rename = libc.renameatx_np" in publish, "reviewed exclusive rename binding changed")
            publish += f"\nfrom pathlib import Path\n_root = Path({str(self.root)!r})\n" + FAULTS
        (self.source / "publish.py").write_text(publish)
        self.source_before = snapshot(self.source)

        # All fallback candidates are inert canaries in the private fixture.
        self.trap = self.home / "fallback-executed"
        self.path = self.home / "path"
        self.path.mkdir(mode=0o700)
        canary = f"#!/bin/sh\nprintf '%s\\n' fallback > {shlex.quote(str(self.trap))}\nexit 72\n"
        for leaf in ("python", "python3", "python3.13", "mise", "xcrun", "xcode-select", "codesign"):
            tool = self.path / leaf
            tool.write_text(canary)
            tool.chmod(0o700)
        self.mise = self.home / ".local/share/mise"
        decoy = self.mise / "installs/python" / PYTHON_PIN
        write_bootstrap_fixture(decoy, canary)

    def synthetic_host(self):
        host = self.bin / "noko"
        host.write_bytes(b"synthetic standalone host\n")
        host.chmod(0o700)

    def configure(self, mode):
        for name in ("ready", "release", "calls.jsonl", "boundaries.log", "strict.jsonl"):
            (self.root / name).unlink(missing_ok=True)
        (self.root / "config.json").write_text(json.dumps(
            dict(mode=mode, fixture=str(self.fixture) if self.fixture else None)))

    def start(self, mode="success", target=None, identity=IDENTITY, *, stage_args=None, entry=None, trace=False):
        self.configure(mode)
        env = {"PATH": str(self.path), "HOME": str(self.home), "TMPDIR": str(self.tmp),
               "TMP": str(self.tmp), "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.home / "config"),
               "XDG_DATA_HOME": str(self.home / "data"), "XDG_STATE_HOME": str(self.home / "state"),
               "XDG_CACHE_HOME": str(self.home / "cache"), "PYTHONPATH": str(self.path),
               "PYTHONHOME": str(self.home), "PYTHONUSERBASE": str(self.home),
               "PYTHONEXECUTABLE": str(self.path / "python3.13"), "MISE_DATA_DIR": str(self.mise),
               "__PYVENV_LAUNCHER__": str(self.path / "python3.13"), "DEVELOPER_DIR": str(self.path),
               "NOKO_BOOTSTRAP_ENV_CANARY": "must not reach the interpreter"}
        if stage_args is None:
            stage_args = ["--python-root", self.python_root, target or self.bin, identity]
        shell = ["/bin/sh", "-x"] if trace else ["/bin/sh"]
        return subprocess.Popen([*shell, entry or self.source / "stage.sh", *stage_args],
                                cwd=self.root, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def hold(self, child, point):
        deadline = time.monotonic() + 12
        marker = self.root / "ready"
        while time.monotonic() < deadline and child.poll() is None:
            if marker.exists() and marker.read_text() == point:
                return
            time.sleep(0.01)
        raise AssertionError(f"installer did not reach {point}")

    def release(self):
        (self.root / "release").touch()

    def calls(self):
        trace = self.root / "calls.jsonl"
        return [json.loads(line) for line in trace.read_text().splitlines()] if trace.exists() else []

    def boundaries(self):
        trace = self.root / "boundaries.log"
        return trace.read_text().splitlines() if trace.exists() else []

    def record(self, child, label, out, err):
        def scrub(value):
            return os.fsdecode(value).replace(IDENTITY, "[identity]").replace(DIAGNOSTIC, "[child diagnostic]")

        with (self.root / "attempts.jsonl").open("a") as log:
            print(json.dumps(dict(label=label, exit=child.returncode, stdout=scrub(out),
                                  stderr=scrub(err), calls=self.calls(),
                                  boundaries=self.boundaries())), file=log)

    def finish(self, child, label, out, err, status, diagnostic):
        require(child.returncode == status, f"{label}: exit {child.returncode}, see {self.root / 'attempts.jsonl'}")
        require(IDENTITY.encode() not in out + err and DIAGNOSTIC.encode() not in out + err
                and b"Traceback" not in out + err, f"{label}: leaked child or operator diagnostics")
        if status:
            require(not out, f"{label}: failed attempt acknowledged publication")
        if diagnostic is not None:
            require(diagnostic.encode() in err, f"{label}: expected {diagnostic!r}, got {err!r}")
        require(all(gone(call["pid"]) for call in self.calls()), f"{label}: tool left running")
        require(absent(self.trap), f"{label}: used a fallback tool or interpreter")
        require(snapshot(self.source) == self.source_before, f"{label}: private source state changed")
        return out, err

    def attempt(self, label, *, mode="success", status=0, diagnostic=None, point=None, at_barrier=None,
                stop=None, release=True, **kwargs):
        child = self.start(mode, **kwargs)
        try:
            if point:
                self.hold(child, point)
                at_barrier()
                if stop:
                    child.send_signal(stop)
                elif release:
                    self.release()
            out, err = child.communicate(timeout=28)
        except BaseException:
            if child.poll() is None:
                # First give the installer a chance to reap any active tool.
                child.terminate()
            try:
                out, err = child.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                for call in self.calls():
                    if not gone(call["pid"]):
                        try:
                            os.killpg(call["pid"], signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                child.kill()
                out, err = child.communicate(timeout=4)
            self.record(child, label, out, err)
            raise
        self.record(child, label, out, err)
        return self.finish(child, label, out, err, status, diagnostic)

    def workspace(self):
        calls = self.calls()
        require(calls, "no tool opened the workspace")
        return Path(calls[0]["cwd"])

    def stage_names(self):
        return {p.name for p in self.bin.iterdir() if p.name.startswith(PREFIX)}

    def success(self, label="install", pin=PIN, retained=()):
        out, err = self.attempt(label)
        arch = os.uname().machine
        require(not err and out.decode() == f"Installed {APP} ({arch})\nhelper_cdhash={pin}\n",
                f"{label}: incorrect architecture-specific acknowledgement")
        self.check_tool_sequence()
        require(self.stage_names() == set(retained), f"{label}: wrong scratch cleanup")
        if self.fixture:
            expected = snapshot(self.fixture)[1]
            _, contents = expected["Contents"]
            expected["Contents"] = (stat.S_IFDIR | 0o755, contents)
            contents["Info.plist"] = (stat.S_IFREG | 0o644, contents["Info.plist"][1])
            _, macos = contents["MacOS"]
            contents["MacOS"] = (stat.S_IFDIR | 0o755, macos)
            macos[EXE.name] = (stat.S_IFREG | 0o755, macos[EXE.name][1])
            require(snapshot(self.final) == (stat.S_IFDIR | 0o700, expected), "installed seal or payload changed")
        else:
            self.complete()
        return pin

    def complete(self):
        require(self.final.is_dir() and not self.final.is_symlink(), "missing complete final bundle")
        require({str(p.relative_to(self.final)) for p in self.final.rglob("*")} == {
            "Contents", "Contents/MacOS", "Contents/_CodeSignature",
            "Contents/Info.plist", str(EXE), str(SEAL)}, "unexpected published inventory")
        require((self.final / EXE).read_bytes() == PAYLOAD
                and stat.S_IMODE((self.final / EXE).stat().st_mode) == 0o755
                and (self.final / SEAL).read_bytes() == SEAL_BYTES
                and (self.final / "Contents/Info.plist").read_bytes() == (HELPER / "Info.plist").read_bytes(),
                "published tree is incomplete")

    def check_tool_sequence(self):
        calls = self.calls()
        work = self.workspace()
        arch = os.uname().machine
        require(work.parent == self.bin and re.fullmatch(PREFIX + r"[0-9a-f]{32}", work.name),
                "tools escaped private bin workspace")
        staged = work / APP
        host = self.bin / "noko"

        def inspect(image, exe, identifier):
            return [
                ("xcrun", ["--no-cache", "lipo", exe, "-verify_arch", arch]),
                ("codesign", ["--verify", "--strict", "--all-architectures", "--test-requirement",
                              f'=anchor apple generic and identifier "{identifier}"', image]),
                ("codesign", ["--display", "--verbose=4", "--arch", arch, image]),
            ]

        expected = [
            ("xcode-select", ["-p"]),
            ("xcrun", ["--no-cache", "--find", "swiftc"]),
            ("xcrun", ["--no-cache", "--find", "lipo"]),
            *inspect(host, host, HOST_ID),
            ("xcrun", ["--no-cache", "swiftc", "-Onone", *(self.source / name for name in SOURCES),
                       "-o", staged / EXE]),
            ("codesign", ["--sign", IDENTITY, "--identifier", HELPER_ID, "--options", "runtime",
                          "--entitlements", self.source / "entitlements.plist", staged]),
            *inspect(staged, staged / EXE, HELPER_ID),
            *inspect(host, host, HOST_ID),
            *inspect(staged, staged / EXE, HELPER_ID),
            *inspect(self.final, self.final / EXE, HELPER_ID),
        ]
        require([(call["kind"], call["args"]) for call in calls] ==
                [(tool, [str(arg) for arg in args]) for tool, args in expected],
                "unexpected tool order or exact arguments")
        for call in calls:
            require(call["cwd"] == str(work) and call["tmp"] == str(work / "tools")
                    and call["path"] == "/usr/bin:/bin", "uncontrolled tool cwd or environment")
            require(call["developer"] == (None if call["kind"] == "xcode-select" else "/usr"),
                    "developer directory was not pinned")
            require(call["python"] == str(self.python) and call["isolated"]
                    and call["no_site"] and call["no_bytecode"], "tool double used the wrong Python or flags")
            if call["phase"] != "--sign-helper":
                require(call["private_home"], "a read-only tool received non-fixture HOME")


class InstallCase(Stage):
    def __init__(self, directory):
        super().__init__(directory, faults=True)
        self.synthetic_host()
        storage = self.bin / "noko-storage"
        storage.write_bytes(b"standalone storage sibling\n")
        storage.chmod(0o700)
        private = self.home / ".noko/apple"
        private.mkdir(parents=True, mode=0o700)
        policy = private / "effects.json"
        policy.write_text(json.dumps(dict(version=1, generation=1, helper_cdhash=PIN,
                                          phone_calls=False, grants=[])))
        policy.chmod(0o600)
        self.prior = absolute_private(self.root / "prior-bin")
        for leaf in ("noko", "noko-storage"):
            shutil.copy2(self.bin / leaf, self.prior / leaf)
        older = self.prior / APP
        exe = older / EXE
        exe.parent.mkdir(parents=True)
        exe.write_bytes(b"previous deployment\n")
        exe.chmod(0o755)
        (older / SEAL).parent.mkdir()
        (older / SEAL).write_bytes(b"previous resource seal\n")
        shutil.copyfile(HELPER / "Info.plist", older / "Contents/Info.plist")
        self.protected = {path: snapshot(path) for path in
                          (self.bin / "noko", storage, self.home, self.tmp, self.prior)}

    def unchanged(self):
        for path, expected in self.protected.items():
            require(snapshot(path) == expected, f"installation modified {path}")

    def invisible(self, point):
        require(absent(self.final), f"{point}: prematurely published the discovery name")
        work = self.workspace()
        require(stat.S_IMODE(work.stat().st_mode) == 0o700, "scratch was not private")
        staged = work / APP
        if point == "partial-compile":
            require((staged / EXE).read_bytes() == b"partial output", "compiler fault did not write")
        if point == "signed-before-strict-failure":
            require((staged / EXE).read_bytes() == PAYLOAD and (staged / SEAL).read_bytes() == SEAL_BYTES,
                    "strict fault did not reach the signed candidate")
        self.unchanged()

    def retry(self, label):
        self.success(label)
        self.unchanged()
        print(f"PASS {label}", flush=True)


def tool_failures(folder):
    for mode, point, diagnostic, phase in (
        ("compile", "partial-compile", "Swift compilation failed", "swiftc"),
        ("verify", "signed-before-strict-failure", "strict signature verification failed", "--verify-helper"),
        ("sign", None, "helper signing failed", "--sign-helper"),
        ("display", None, "signature inspection failed", "--display-helper"),
        ("bad-pin", None, "invalid signing identity, executable or CDHash", "--display-helper"),
        ("conflicting-pin", None, "ambiguous signature inspection", "--display-helper"),
        ("wrong-team", None, "host and helper signing teams differ", "--display-helper"),
        ("wrong-id", None, "invalid signing identity, executable or CDHash", "--display-helper"),
        ("bad-seal", None, "helper lacks a v2 resource seal", "--display-helper"),
        ("missing-seal", None, "helper resource seal is missing", "--sign-helper"),
        ("timeout", "tool-timeout", "developer tool selection failed", "xcode-select"),
        ("tool-interrupt", "partial-compile", "installation interrupted", "swiftc"),
    ):
        case = InstallCase(folder / mode)
        start = time.monotonic()
        case.attempt(mode, mode=mode, status=1, diagnostic=diagnostic, point=point,
                     at_barrier=lambda: case.invisible(point),
                     stop=signal.SIGTERM if mode == "tool-interrupt" else None, release=mode != "timeout")
        if mode == "timeout":
            require(19 <= time.monotonic() - start < 27 and (case.root / "ready").read_text() == "tool-timeout",
                    "developer selection did not reach its production timeout")
        require(case.calls()[-1]["phase"] == phase and not case.boundaries(), f"{mode}: wrong failure point")
        require(absent(case.final) and not case.stage_names(), f"{mode}: partial publication or leaked scratch")
        case.unchanged()
        case.retry(f"{mode} and identical retry")


def input_refusals(folder):
    for mode in ("missing-host", "host-link", "host-hardlink", "host-mode", "bin-mode", "bin-link",
                 "unsafe-ancestor", "app-interior", "traversal", "bundle-exists", "dangling-final", "adhoc"):
        case = InstallCase(folder / mode)
        host = case.bin / "noko"
        target = case.bin
        identity = IDENTITY
        if mode == "missing-host":
            host.unlink()
        elif mode in ("host-link", "host-hardlink"):
            host.unlink()
            prior = case.prior / "noko"
            if mode == "host-link":
                host.symlink_to(prior)
            else:
                os.link(prior, host)
        elif mode == "host-mode":
            host.chmod(0o722)
        elif mode == "bin-mode":
            case.bin.chmod(0o720)
        elif mode == "bin-link":
            target = case.root / "link"
            target.symlink_to(case.bin)
        elif mode in ("unsafe-ancestor", "app-interior"):
            parent = case.root / ("unsafe" if mode == "unsafe-ancestor" else "Other.app")
            parent.mkdir(mode=0o700)
            target = parent / "bin"
            shutil.copytree(case.bin, target)
            if mode == "unsafe-ancestor":
                parent.chmod(0o720)
        elif mode == "traversal":
            target = str(case.bin) + "/../bin"
        elif mode == "bundle-exists":
            shutil.copytree(case.prior / APP, case.final)
        elif mode == "dangling-final":
            case.final.symlink_to(case.root / "uncreated")
        else:
            identity = "-"
        before = snapshot(case.bin)
        extra = Path(target)
        extra_before = snapshot(extra)
        _, err = case.attempt(mode, target=target, identity=identity, status=1)
        require(err.startswith(b"Apple helper installation failed:") and not case.calls()
                and not case.boundaries(), f"{mode}: invalid input reached developer tools")
        require(snapshot(case.bin) == before and snapshot(extra) == extra_before
                and snapshot(case.prior) == case.protected[case.prior] and not case.stage_names(),
                f"{mode}: refusal changed the controlled filesystem")
        print(f"PASS {mode}", flush=True)


def bootstrap_controls(folder):
    case = InstallCase(folder)
    fixture = case.root / "bootstrap inputs with spaces"
    prefix = fixture / PYTHON_PIN
    probe = case.root / "interpreter-started"
    probe_env = case.root / "interpreter-env"
    script = ("#!/bin/sh\n"
              f'printf "%s\\n" "$0" "$@" > {shlex.quote(str(probe))}\n'
              f"/usr/bin/env > {shlex.quote(str(probe_env))}\n"
              "exit 73\n")

    def argv(root):
        return ["--python-root", root, case.bin, IDENTITY]

    def untouched(label, before):
        require(not case.calls() and not case.boundaries(), f"{label}: reached developer tools or publication")
        require(snapshot(case.bin) == before and absent(case.final) and not case.stage_names(),
                f"{label}: changed the destination")
        case.unchanged()

    account_root = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".local/share/mise/installs/python" / PYTHON_PIN

    def refuse(label, args, *, entry=None, trace=False):
        inputs = snapshot(fixture, allow_fifo=True)
        before = snapshot(case.bin)
        _, error = case.attempt(label, stage_args=args, entry=entry, trace=trace, status=1)
        require(any(line.startswith((b"Apple helper installation refused.", b"Usage: "))
                    for line in error.splitlines()), f"{label}: did not reach a shell refusal")
        require(absent(probe) and absent(probe_env), f"{label}: started an interpreter")
        require(snapshot(fixture, allow_fifo=True) == inputs, f"{label}: changed bootstrap inputs")
        untouched(label, before)
        if not trace:
            print(f"PASS {label}", flush=True)
        return error

    write_bootstrap_fixture(prefix, script)
    before = snapshot(case.bin)
    inputs = snapshot(fixture)
    # A positive probe makes the invocation marker meaningful and observes the
    # shell handoff before Python can interpret or strip any environment keys.
    case.attempt("isolated bootstrap handoff", stage_args=argv(prefix), status=73)
    observed = probe.read_text().splitlines()
    require(observed == [str(prefix / PYTHON_EXE), *PYTHON_FLAGS,
                         str(case.source / "install.py"), str(case.bin), IDENTITY],
            "bootstrap changed the executable, flags or installer operands")
    seen = dict(line.split("=", 1) for line in probe_env.read_text().splitlines())
    # /bin/sh may export its own process bookkeeping while starting the probe.
    require({key: value for key, value in seen.items() if key not in ("PWD", "SHLVL", "_")} == {"LC_ALL": "C"},
            "bootstrap did not clear the inherited environment")
    untouched("isolated bootstrap handoff", before)
    require(snapshot(fixture) == inputs, "bootstrap probe changed its input tree")
    (case.root / "handoff.json").write_text(json.dumps(dict(
        argv=[*observed[:-1], "[identity]"], environment=seen, exit=73)) + "\n")
    probe.unlink()
    probe_env.unlink()
    print("PASS isolated bootstrap handoff with spaces", flush=True)

    # A missing adjacent installer stops the real legacy shell path before it
    # can run anything from the operator's account installation.
    legacy = fixture / "legacy/stage.sh"
    legacy.parent.mkdir(mode=0o700)
    shutil.copyfile(case.source / "stage.sh", legacy)
    def selected_account(error):
        assignments = {token.partition("=")[2] for line in os.fsdecode(error).splitlines() if line.startswith("+ ")
                       for token in shlex.split(line[2:]) if "=" in token}
        return str(account_root) in assignments or str(account_root / PYTHON_EXE) in assignments

    error = refuse("legacy account selection", [case.bin, IDENTITY], entry=legacy, trace=True)
    require(selected_account(error),
            "legacy bootstrap did not select the account database's pinned runtime")
    print("PASS legacy account selection", flush=True)

    # Use a public dummy operand for the trace because sh -x can echo argv.
    error = refuse("explicit bootstrap does not retry the account runtime",
                   [*argv(fixture / "missing" / PYTHON_PIN)[:-1], "offline routing probe"], trace=True)
    require(not selected_account(error), "explicit bootstrap retried the account database runtime")
    print("PASS explicit bootstrap does not retry the account runtime", flush=True)

    for label, args in (
        ("bootstrap no arguments", []),
        ("bootstrap one argument", ["--python-root"]),
        ("bootstrap three arguments", argv(prefix)[:-1]),
        ("bootstrap five arguments", [*argv(prefix), "extra"]),
        ("bootstrap unknown option", ["--python-prefix", *argv(prefix)[1:]]),
        ("bootstrap option after operands", [case.bin, IDENTITY, "--python-root", prefix]),
        ("bootstrap empty prefix", argv("")),
        ("bootstrap relative prefix", argv(prefix.relative_to(case.root))),
        ("bootstrap traversal", argv(f"{prefix}/../{PYTHON_PIN}")),
        ("bootstrap dot component", argv(f"{prefix.parent}/./{PYTHON_PIN}")),
        ("bootstrap repeated slash", argv(f"{prefix.parent}//{PYTHON_PIN}")),
        ("bootstrap trailing slash", argv(f"{prefix}/")),
    ):
        refuse(label, args)

    wrong = prefix.with_name("3.13.17")
    prefix.rename(wrong)
    refuse("bootstrap wrong pin", argv(wrong))
    wrong.rename(prefix)
    linked = fixture / "linked parent"
    linked.symlink_to(fixture)
    refuse("bootstrap linked parent", argv(linked / PYTHON_PIN))
    linked.unlink()
    linked.mkdir(mode=0o700)
    linked_prefix = linked / PYTHON_PIN
    linked_prefix.symlink_to(prefix)
    refuse("bootstrap linked prefix", argv(linked_prefix))
    fixture.chmod(0o720)
    refuse("bootstrap writable parent", argv(prefix))
    fixture.chmod(0o700)
    prefix.chmod(0o755)
    refuse("bootstrap prefix mode is not 0700", argv(prefix))
    prefix.chmod(0o700)

    python = prefix / PYTHON_EXE
    library = prefix / PYTHON_LIB
    nested = prefix / "lib/python3.13/encodings/__init__.py"
    for label, path, mode in (
        ("bootstrap executable has no execute bit", python, 0o600),
        ("bootstrap writable executable", python, 0o720),
        ("bootstrap writable dylib", library, 0o664),
        ("bootstrap writable nested stdlib", nested, 0o664),
    ):
        original = stat.S_IMODE(path.stat().st_mode)
        path.chmod(mode)
        refuse(label, argv(prefix))
        path.chmod(original)

    for path in (python, library, nested):
        original = path.with_name(path.name + ".saved")
        path.rename(original)
        if path != nested:
            refuse(f"bootstrap missing {path.name}", argv(prefix))
        path.symlink_to(original)
        refuse(f"bootstrap linked {path.name}", argv(prefix))
        path.unlink()
        os.link(original, path)
        refuse(f"bootstrap multiply linked {path.name}", argv(prefix))
        path.unlink()
        original.rename(path)
    stdlib = prefix / "lib/python3.13"
    original = stdlib.with_name("stdlib.saved")
    stdlib.rename(original)
    refuse("bootstrap missing standard library", argv(prefix))
    original.rename(stdlib)

    zip_file = prefix / "lib/python313.zip"
    zip_file.touch(mode=0o664)
    zip_file.chmod(0o664)
    refuse("bootstrap writable zip", argv(prefix))
    zip_file.unlink()
    zip_file.symlink_to("missing-zip")
    refuse("bootstrap dangling zip", argv(prefix))
    zip_file.unlink()
    fifo = prefix / "bin/special"
    os.mkfifo(fifo, mode=0o600)
    refuse("bootstrap special file outside stdlib", argv(prefix))
    fifo.unlink()
    for redirect in ("pyvenv.cfg", "bin/pyvenv.cfg", "bin/python3.13._pth",
                     "lib/libpython3.13._pth", "bin/pybuilddir.txt"):
        path = prefix / redirect
        path.write_text("redirect-canary\n")
        refuse(f"bootstrap startup redirect {redirect}", argv(prefix))
        path.unlink()
        path.symlink_to("missing-redirect")
        refuse(f"bootstrap dangling startup redirect {redirect}", argv(prefix))
        path.unlink()


def boundaries(folder):
    for mode in ("before", "after"):
        case = InstallCase(folder / mode)

        def inspect():
            if mode == "before":
                case.invisible(mode)
                require((case.workspace() / APP / SEAL).read_bytes() == SEAL_BYTES,
                        "pre-rename stop did not reach a complete candidate")
            else:
                case.complete()
                require(absent(case.workspace() / APP), "exclusive rename left the staging app reachable")
            case.unchanged()

        case.attempt(mode, mode=mode, status=-signal.SIGKILL, point=f"{mode}-exclusive-rename",
                     at_barrier=inspect, stop=signal.SIGKILL)
        stages = case.stage_names()
        require(len(stages) == 1, f"{mode}: expected one interrupted attempt")
        work = case.bin / next(iter(stages))
        retained = snapshot(work)
        if mode == "before":
            require(absent(case.final), "pre-rename interruption published")
            case.success("recover after pre-publication interruption", retained=stages)
        else:
            case.complete()
            published = snapshot(case.final)
            case.attempt("inspect and refuse retry", status=1, diagnostic="destination already exists")
            require(not case.calls() and snapshot(case.final) == published,
                    "post-publication interruption was retried or overwritten")
        require(snapshot(work) == retained, "retry reclaimed a different attempt's scratch")
        case.unchanged()
        print(f"PASS {mode}-rename interruption and reopen", flush=True)

    case = InstallCase(folder / "collision")
    competitor = case.prior / APP

    def race():
        case.invisible("collision")
        shutil.copytree(competitor, case.final)

    case.attempt("rename collision", mode="collision", status=1, diagnostic="destination already exists",
                 point="before-exclusive-rename", at_barrier=race)
    require(snapshot(case.final) == snapshot(competitor) and not case.stage_names()
            and case.boundaries() == ["rename entered"], "exclusive rename overwrote a competing entry")
    case.unchanged()
    print("PASS exclusive publication collision", flush=True)

    case = InstallCase(folder / "parent")
    original = case.bin.with_name("moved-bin")

    def substitute():
        case.invisible("parent")
        case.bin.rename(original)
        case.bin.mkdir(mode=0o700)
        (case.bin / "sentinel").write_bytes(b"replacement directory\n")

    case.attempt("parent substituted", mode="parent", status=1,
                 diagnostic="an installation entry changed or is unsafe",
                 point="before-custody-recheck", at_barrier=substitute)
    require(not case.boundaries() and absent(case.final) and absent(original / APP)
            and list(case.bin.iterdir()) == [case.bin / "sentinel"]
            and (case.bin / "sentinel").read_bytes() == b"replacement directory\n",
            "parent substitution wrote outside pinned custody")
    require(len(list(original.glob(PREFIX + "*"))) == 1, "uncertain scratch custody was swept")
    case.bin.rename(case.bin.with_name("replacement"))
    original.rename(case.bin)
    case.unchanged()
    print("PASS parent substitution", flush=True)


def io_failures(folder):
    for mode in ("unsupported", "sync-pre", "close-pre", "sync-post", "close-post", "lost-ack"):
        case = InstallCase(folder / mode)
        post = mode in ("sync-post", "close-post", "lost-ack")
        diagnostic = ("publication or acknowledgement is uncertain" if post else
                      "exclusive publication is unavailable" if mode == "unsupported" else
                      "a filesystem, tool or I/O operation failed")
        case.attempt(mode, mode=mode, status=1, diagnostic=diagnostic)
        expected = (["rename entered", "rename succeeded"] if post else
                    ["rename entered"] if mode == "unsupported" else [])
        if mode.startswith(("sync-", "close-")):
            expected.append(mode)
        require(case.boundaries() == expected, f"{mode}: failed at a different syscall boundary")
        if post:
            case.complete()
            observed = snapshot(case.bin)
            case.attempt("refuse overwrite after uncertainty", status=1, diagnostic="destination already exists")
            require(snapshot(case.bin) == observed and not case.calls(), "retry overwrote the recovered publication")
        else:
            require(absent(case.final) and not case.stage_names(), f"{mode}: partial publication or leaked scratch")
            case.retry(f"{mode} and identical retry")
        case.unchanged()
        if post:
            print(f"PASS {mode} and recovered final entry", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    options = parser.parse_args()
    os.umask(0o022)
    folder = absolute_private(options.directory)
    bootstrap_controls(folder / "bootstrap")
    tool_failures(folder)
    input_refusals(folder)
    boundaries(folder)
    io_failures(folder)


if __name__ == "__main__":
    main()
