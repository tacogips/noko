"""Build, verify and install the optional standalone macOS helper."""

import sys

if __name__ == "__main__" and (
    sys.platform != "darwin" or not sys.flags.isolated or not sys.dont_write_bytecode
    or not sys.flags.no_site or sys.version_info[:3] != (3, 13, 18) or len(sys.argv) != 3
):
    sys.stderr.write("Apple helper installation requires the isolated project Python on macOS.\n")
    raise SystemExit(1)

import os
import plistlib
import pwd
import re
import selectors
import signal
import stat
import subprocess
import time
import types
from contextlib import ExitStack
from xml.parsers.expat import ExpatError

XCODE_SELECT = "/usr/bin/xcode-select"
XCRUN = "/usr/bin/xcrun"
CODESIGN = "/usr/bin/codesign"
HOST_ID = "com.tacogips.noko"
HELPER_ID = "com.tacogips.noko-apple.notifier"
SWIFT_SOURCES = ("Protocol.swift", "Endpoint.swift", "Native.swift", "Audio.swift", "main.swift")
OUTPUT_LIMIT = 65536


def load_publication(source):
    # Read the adjacent source through safe directories. An import could
    # consult an existing .pyc even with bytecode writing disabled.
    parts = source.split("/")
    if parts[0] or any(part in ("", ".", "..") for part in parts[1:]):
        raise ValueError
    with ExitStack() as handles:
        directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        parent = None
        for name in ["/", *parts[1:]]:
            parent = os.open(name, directory_flags, dir_fd=parent)
            handles.callback(os.close, parent)
            info = os.fstat(parent)
            if info.st_uid not in (0, os.geteuid()) or info.st_mode & 0o6022:
                raise ValueError
        fd = os.open("publish.py", os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
                     dir_fd=parent)
        handles.callback(os.close, fd)
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_mode & 0o6022
                or info.st_uid not in (0, os.geteuid()) or info.st_size > OUTPUT_LIMIT):
            raise ValueError
        code = bytearray()
        while len(code) <= OUTPUT_LIMIT:
            chunk = os.read(fd, min(8192, OUTPUT_LIMIT + 1 - len(code)))
            if not chunk:
                break
            code.extend(chunk)
        current = os.fstat(fd)
        named = os.stat("publish.py", dir_fd=parent, follow_symlinks=False)
        if (len(code) != info.st_size or current.st_ctime_ns != info.st_ctime_ns
                or current.st_mtime_ns != info.st_mtime_ns):
            raise ValueError
        if (named.st_dev, named.st_ino) != (info.st_dev, info.st_ino):
            raise ValueError
    module = types.ModuleType("applehelper_publish")
    exec(compile(bytes(code), "publish.py", "exec"), module.__dict__)
    return module


def write_message(fd, message):
    data = memoryview(message.encode("ascii"))
    while data:
        written = os.write(fd, data)
        if written == 0:
            raise OSError
        data = data[written:]


class Installer:
    def __init__(self, publish):
        self.fs = publish
        self.attempt = None
        self.interrupted = False

    def interrupt(self, _signal, _frame):
        # Defer interruption to a checkpoint so that descriptor acquisition,
        # child reaping and recording the rename result cannot be interrupted.
        self.interrupted = True

    def checkpoint(self):
        self.fs.require(not self.interrupted, "installation interrupted")

    def run(self, source, bin_dir, identity):
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            signal.signal(sig, self.interrupt)
        os.umask(0o022)
        try:
            arch, pin = self.install(source, bin_dir, identity)
            self.checkpoint()
            write_message(1, f"Installed NokoAppleNotifier.app ({arch})\nhelper_cdhash={pin}\n")
            return 0
        except (self.fs.Refused, OSError, ValueError, KeyError, AttributeError, NotImplementedError) as error:
            if self.attempt is not None and self.attempt.uncertain:
                reason = "publication or acknowledgement is uncertain. Inspect the bin directory before retrying."
            elif isinstance(error, self.fs.Refused):
                reason = str(error)
            else:
                reason = "a filesystem, tool or I/O operation failed"
            try:
                write_message(2, f"Apple helper installation failed: {reason}\n")
            except OSError:
                pass
            return 1

    def tool(self, argv, phase, env, workspace, seconds=20):
        self.checkpoint()
        self.attempt.check_work()
        self.attempt.staging["tools"].check()
        try:
            return self.capture(argv, env, workspace, seconds)
        except (OSError, subprocess.SubprocessError):
            raise self.fs.Refused(f"{phase} failed") from None

    def capture(self, argv, env, workspace, seconds):
        deadline = time.monotonic() + seconds
        ended = None
        proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, cwd=workspace, env=env, process_group=0)
        output = bytearray()
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stdout, selectors.EVENT_READ)
                while True:
                    self.checkpoint()
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise subprocess.TimeoutExpired(argv, seconds)
                    if not selector.select(min(0.2, remaining)):
                        continue
                    data = os.read(proc.stdout.fileno(), min(8192, OUTPUT_LIMIT + 1 - len(output)))
                    if not data:
                        break
                    output.extend(data)
                    if len(output) > OUTPUT_LIMIT:
                        raise subprocess.SubprocessError
            while True:
                self.checkpoint()
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired(argv, seconds)
                ended = os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
                if ended is not None:
                    break
                time.sleep(min(0.05, remaining))
            if ended.si_code != os.CLD_EXITED or ended.si_status != 0:
                raise subprocess.SubprocessError
            return bytes(output)
        finally:
            try:
                self.reap_group(proc, ended)
            finally:
                proc.stdout.close()

    @staticmethod
    def reap_group(proc, ended):
        # Keep the leader waitable until the last destructive signal. A tool
        # can exit even when a descendant still has the private workspace.
        try:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except PermissionError:
                # Darwin returns EPERM for a group containing only its zombie
                # leader. Accept that case only for an observed exit, and only
                # after establishing that no members remain below.
                if ended is None or ended.si_pid != proc.pid:
                    proc.kill()
                    raise
        finally:
            proc.wait(timeout=5)
        # The numeric ID can now be reused. Only probe it, never signal it.
        deadline = time.monotonic() + 5
        while True:
            try:
                os.killpg(proc.pid, 0)
            except ProcessLookupError:
                return
            except PermissionError:
                pass
            if time.monotonic() >= deadline:
                raise subprocess.SubprocessError("developer tool group did not drain")
            time.sleep(0.02)

    def developer_tools(self, handles, env, workspace):
        fs = self.fs
        selected = self.tool([XCODE_SELECT, "-p"], "developer tool selection", env, workspace)
        fs.require(selected.endswith(b"\n") and selected.count(b"\n") == 1, "invalid developer tools path")
        path = os.fsdecode(selected[:-1])
        developer = fs.DirectoryPath(handles, path, allow_app=True)
        fs.require(all(entry.check().st_uid == 0 for entry in developer.entries),
                   "developer tools must be installed in a system-controlled directory")
        env["DEVELOPER_DIR"] = path

        tools = []
        for tool in ("swiftc", "lipo"):
            found = self.tool([XCRUN, "--no-cache", "--find", tool], "developer tool lookup", env, workspace)
            fs.require(found.endswith(b"\n") and found.count(b"\n") == 1, "invalid developer tool path")
            reported = os.fsdecode(found[:-1])
            fs.components(reported, allow_app=True)
            fs.require(reported.startswith(path + "/"),
                       "developer tool is outside the selected installation")
            directory, name = os.path.split(reported)
            tool_dir = fs.DirectoryPath(handles, directory, allow_app=True)
            linked = os.stat(name, dir_fd=tool_dir.fd, follow_symlinks=False)
            leaf = name
            if stat.S_ISLNK(linked.st_mode):
                leaf = os.readlink(name, dir_fd=tool_dir.fd)
                fs.require(leaf not in ("", ".", "..") and "/" not in leaf, "unsafe developer tool link")
            image = fs.Entry(handles, tool_dir.fd, leaf, executable=True)
            tools.append((name, fs.identity(linked), tool_dir, image))

        def check_tools():
            for name, expected, tool_dir, image in tools:
                fs.require(all(entry.check().st_uid == 0 for entry in tool_dir.entries),
                           "developer tool is outside system custody")
                linked = os.stat(name, dir_fd=tool_dir.fd, follow_symlinks=False)
                fs.require(linked.st_uid == 0 and fs.identity(linked) == expected
                           and image.check().st_uid == 0, "developer tool changed")

        return check_tools

    def inspect(self, image, executable, identifier, arch, env, workspace):
        fs = self.fs
        self.tool([XCRUN, "--no-cache", "lipo", executable, "-verify_arch", arch],
                  "architecture verification", env, workspace)
        self.tool([CODESIGN, "--verify", "--strict", "--all-architectures",
                   "--test-requirement", f'=anchor apple generic and identifier "{identifier}"', image],
                  "strict signature verification", env, workspace)
        output = self.tool([CODESIGN, "--display", "--verbose=4", "--arch", arch, image],
                           "signature inspection", env, workspace)
        fs.require(output.endswith(b"\n") and b"\x00" not in output, "incomplete signature inspection")
        required = [b"Executable", b"Identifier", b"TeamIdentifier", b"CDHash"]
        if identifier == HELPER_ID:
            required += [b"CodeDirectory", b"Sealed Resources"]
        fields = {}
        for line in output[:-1].split(b"\n"):
            key, sep, value = line.partition(b"=")
            for special in (b"CodeDirectory", b"Sealed Resources"):
                if line.startswith(special + b" "):
                    key, sep, value = special, b" ", line[len(special) + 1:]
            if key in required:
                fs.require(sep and key not in fields, "ambiguous signature inspection")
                fields[key] = value
        fs.require(all(key in fields for key in required), "missing signature evidence")
        fs.require(fields[b"Executable"] == os.fsencode(executable)
                   and fields[b"Identifier"] == identifier.encode("ascii")
                   and re.fullmatch(rb"[A-Z0-9]{10}", fields[b"TeamIdentifier"])
                   and re.fullmatch(rb"[0-9a-f]{40}", fields[b"CDHash"]),
                   "invalid signing identity, executable or CDHash")
        if identifier == HELPER_ID:
            flags = re.search(rb"(?:^| )flags=0x([0-9a-f]{1,8})(?=\(| |$)", fields[b"CodeDirectory"])
            fs.require(flags and int(flags[1], 16) & 0x10000, "helper lacks hardened runtime")
            fs.require(re.fullmatch(rb"version=2 rules=[0-9]+ files=[0-9]+", fields[b"Sealed Resources"]),
                       "helper lacks a v2 resource seal")
        return fields[b"TeamIdentifier"], fields[b"CDHash"].decode("ascii")

    def check_bundle(self, bundle, info, expected=None, sync=False):
        fs = self.fs
        tree = fs.bundle_tree(bundle, self.checkpoint, sync=sync)
        require = fs.require
        require(("Contents", "_CodeSignature", "CodeResources") in tree
                and stat.S_ISREG(tree[("Contents", "_CodeSignature", "CodeResources")][1]),
                "helper resource seal is missing")
        with ExitStack() as handles:
            contents = fs.Entry(handles, bundle.fd, "Contents", directory=True)
            plist = fs.Entry(handles, contents.fd, "Info.plist")
            require(fs.read_file(plist, 65536) == info, "signed bundle metadata changed")
            macos = fs.Entry(handles, contents.fd, "MacOS", directory=True)
            fs.Entry(handles, macos.fd, fs.EXE, executable=True)
        if expected is not None:
            require(tree == expected, "bundle changed since inspection")
        return tree

    def install(self, source, bin_dir, identity):
        fs = self.fs
        fs.require(identity.strip() == identity and identity not in ("", "-")
                   and not identity.startswith("-") and len(os.fsencode(identity)) <= 1024
                   and not any(ord(char) < 32 or ord(char) == 127 for char in identity),
                   "a provisioned signing identity is required")
        arch = os.uname().machine
        fs.require(arch in ("arm64", "x86_64"), "unsupported host architecture")
        self.checkpoint()
        with ExitStack() as handles:
            source_dir = fs.DirectoryPath(handles, source)
            input_files = {name: fs.Entry(handles, source_dir.fd, name)
                           for name in ("Info.plist", "entitlements.plist", *SWIFT_SOURCES)}
            input_versions = {name: fs.fingerprint(entry.check()) for name, entry in input_files.items()}
            info = fs.read_file(input_files["Info.plist"], 65536)
            entitlements = fs.read_file(input_files["entitlements.plist"], 65536)
            try:
                metadata = plistlib.loads(info)
                rights = plistlib.loads(entitlements)
            except (plistlib.InvalidFileException, ExpatError, ValueError):
                raise fs.Refused("invalid source bundle metadata") from None
            fs.require(isinstance(metadata, dict) and metadata.get("CFBundleVersion") == "1"
                       and metadata.get("CFBundleIdentifier") == HELPER_ID
                       and metadata.get("CFBundleExecutable") == fs.EXE
                       and metadata.get("CFBundlePackageType") == "APPL"
                       and metadata.get("LSBackgroundOnly") is True
                       and rights == {"com.apple.security.automation.apple-events": True},
                       "unexpected source bundle metadata or entitlements")

            def check_source():
                source_dir.check()
                for name, entry in input_files.items():
                    fs.require(fs.fingerprint(entry.check()) == input_versions[name], "helper source changed")

            target = fs.DirectoryPath(handles, bin_dir)
            final = os.path.join(bin_dir, fs.APP)
            suffix = os.path.join("Contents", "MacOS", fs.EXE)
            fs.components(os.path.join(final, suffix), allow_app=True)
            attempt = self.attempt = fs.Attempt(target, fs.exclusive_rename())
            attempt.check_bin()
            attempt.check_absent()
            host = fs.Entry(handles, target.fd, "noko", executable=True)
            host_path = os.path.join(bin_dir, "noko")
            fs.require(os.access(host_path, os.X_OK), "host is not executable by this operator")
            host_version = fs.fingerprint(host.check())

            def check_host():
                attempt.check_bin()
                fs.require(fs.fingerprint(host.check()) == host_version, "host changed during installation")

            # The private tool home and temporary directory stay outside the app.
            try:
                bundle = attempt.create(handles)
                workspace = os.path.join(bin_dir, attempt.name)
                private = os.path.join(workspace, "tools")
                staged = os.path.join(workspace, fs.APP)
                exe = os.path.join(staged, suffix)
                fs.components(exe, allow_app=True)
                env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": private, "TMPDIR": private}
                check_tools = self.developer_tools(handles, env, workspace)
                check_host()
                check_tools()
                host_signing = self.inspect(host_path, host_path, HOST_ID, arch, env, workspace)
                check_host()

                os.mkdir("Contents", 0o755, dir_fd=bundle.fd)
                contents = fs.Entry(handles, bundle.fd, "Contents", directory=True)
                os.mkdir("MacOS", 0o755, dir_fd=contents.fd)
                macos = fs.Entry(handles, contents.fd, "MacOS", directory=True)
                fs.write_file(contents.fd, "Info.plist", info)
                check_source()
                attempt.check_work()
                check_tools()
                self.tool([XCRUN, "--no-cache", "swiftc", "-Onone",
                           *(os.path.join(source, name) for name in SWIFT_SOURCES), "-o", exe],
                          "Swift compilation", env, workspace, seconds=120)
                check_source()
                attempt.check_work()
                bundle.check()
                contents.check()
                macos.check()
                fs.bundle_tree(bundle, self.checkpoint)
                with ExitStack() as compiled:
                    fs.Entry(compiled, macos.fd, fs.EXE, executable=True)
                # Use the operator's configured keychain search list only for
                # signing. The caller's HOME cannot redirect the signer.
                signing_env = {**env, "HOME": pwd.getpwuid(os.geteuid()).pw_dir}
                self.tool([CODESIGN, "--sign", identity, "--identifier", HELPER_ID, "--options", "runtime",
                           "--entitlements", os.path.join(source, "entitlements.plist"), staged],
                          "helper signing", signing_env, workspace, seconds=60)
                check_source()
                attempt.check_work()
                snapshot = self.check_bundle(bundle, info)
                check_tools()
                signed = self.inspect(staged, exe, HELPER_ID, arch, env, workspace)
                fs.require(signed[0] == host_signing[0], "host and helper signing teams differ")

                self.check_bundle(bundle, info, snapshot, sync=True)
                check_host()
                check_tools()
                fs.require(self.inspect(host_path, host_path, HOST_ID, arch, env, workspace) == host_signing
                           and self.inspect(staged, exe, HELPER_ID, arch, env, workspace) == signed,
                           "signing identity changed before publication")
                check_host()
                check_source()
                self.check_bundle(bundle, info, snapshot)
                self.checkpoint()
                attempt.publish()

                # Reopen by the exact discovery name while the pinned host is
                # still checked. Tool scratch is needed until inspection ends.
                installed = fs.Entry(handles, target.fd, fs.APP, directory=True)
                self.check_bundle(installed, info, snapshot)
                check_host()
                check_tools()
                fs.require(self.inspect(final, os.path.join(final, suffix), HELPER_ID, arch, env, workspace)
                           == signed, "published signing identity changed")
                self.check_bundle(installed, info, snapshot)
                check_host()
            finally:
                attempt.cleanup()

            attempt.check_bin()
            installed.check()
            check_host()
            return arch, signed[1]


def main():
    source = os.path.dirname(__file__)
    try:
        publish = load_publication(source)
    except (OSError, ValueError, SyntaxError, ImportError):
        os.write(2, b"Apple helper installation refused: cannot load the trusted publication module.\n")
        return 1
    return Installer(publish).run(source, *sys.argv[1:])


if __name__ == "__main__":
    raise SystemExit(main())
