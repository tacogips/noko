"""Prepare disposable delivery inputs and run an explicit offline child.

Run with Python 3.11+ from the coordinator's original environment. Use
--observe to obtain candidate snapshot digests for independent review.
Supply reviewed digests to run a child. The build-stage executable is the
already-built tests/desktop_delivery/build_stage consumer.

Invoke delivery.py with an absolute Python executable, -IB, and its four
arguments. That harness owns the inner network and fault sandboxes.
"""

import argparse
from collections import defaultdict, deque
from contextlib import contextmanager
import ctypes
from dataclasses import dataclass
import errno
import hashlib
import json
import os
from pathlib import Path
import posixpath
import re
import shlex
import signal
import stat
import struct
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[3]
GIT = "/usr/bin/git"
CLT = Path("/Library/Developer/CommandLineTools")
SANDBOX = ("/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)")
SOKO = "2596ef557673c1391ce557dfe8f5ee01d1c991be"
HAKO = "vendor/hako/.raven/libhako_sqlite.a"
TLS = "vendor/odin-http-client/.raven/tls"
EMAKI_GEKKO = "vendor/emaki/odin/gekko"
GEKKO_SUBMODULE = "vendor/emaki/vendor/gekko"
ROLES = ("odin/cmd/noko-app", "odin/cmd/noko", "odin/cmd/noko-storage")
DELIVERY = ROOT / "tests/native_completion/services/delivery.py"
LIBRARIES = ("libs/libLLVM.dylib", "libs/libzstd.1.5.7.dylib")
COLLECTIONS = {"core", "base", "vendor", "shared"}
OS_TAGS = {"darwin", "linux", "windows", "freebsd", "openbsd", "netbsd", "haiku",
           "dragonfly", "solaris", "android", "essence", "js", "wasi", "orca", "freestanding"}
ARCH_TAGS = {"arm64", "arm32", "amd64", "i386", "wasm32", "wasm64p32", "riscv64"}
TARGET_TAGS = {"darwin", "arm64", "darwin:default", "default"}
VALGRIND_PACKAGE = "core/sys/valgrind"
VALGRIND_FILES = ("callgrind.odin", "helgrind.odin", "memcheck.odin", "valgrind.odin")
TOKEN = re.compile(
    r'//[^\n]*|/\*|"(?:\\.|[^"\\])*"|\x60[^\x60]*\x60|\'(?:\\.|[^\'\\])*\'|'
    r'#[a-zA-Z_][a-zA-Z_0-9]*|[a-zA-Z_][a-zA-Z_0-9]*|[^\s]', re.DOTALL
)
COMMENT = re.compile(r"/\*|\*/")
MAX_FILE = 2 * 1024**3


class ExportError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise ExportError(message)


def digest(value, length=64):
    require(re.fullmatch(f"[0-9a-f]{{{length}}}", value) and int(value, 16),
            f"expected a nonzero lowercase {length}-digit hexadecimal pin")
    return value


def absolute(value):
    path = Path(value)
    require(path.is_absolute(), f"expected an absolute path: {value}")
    return path


def stable(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns, getattr(info, "st_flags", 0))


@contextmanager
def input_file(path):
    # Reject intermediate aliases as well as a replaced leaf. Callers that
    # intentionally use Apple SDK aliases first resolve them inside the SDK.
    require(path.resolve(strict=True) == path, f"unexpected input alias: {path}")
    before = path.lstat()
    require(stat.S_ISREG(before.st_mode) and before.st_size <= MAX_FILE,
            f"expected a bounded regular file: {path}")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        require(stable(os.fstat(fd)) == stable(before), f"input changed: {path}")
        yield stream, before
        require(stable(os.fstat(fd)) == stable(before) and stable(path.lstat()) == stable(before),
                f"input changed: {path}")


def copy_file(path, target, mode=0o600, *, expected=None, git_blob=False):
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with input_file(path) as (stream, info):
        check = hashlib.sha1() if git_blob else hashlib.sha256()
        if git_blob:
            check.update(f"blob {info.st_size}\0".encode("ascii"))
        with target.open("xb") as output:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                if expected is not None:
                    check.update(chunk)
                output.write(chunk)
            os.fchmod(output.fileno(), mode)
        if expected is not None:
            require(check.hexdigest() == expected, f"input pin mismatch: {path}")


def write_file(path, data, mode=0o600):
    with path.open("xb") as stream:
        stream.write(data)
        os.fchmod(stream.fileno(), mode)


def arm64_image(path):
    with input_file(path) as (stream, info):
        magic = stream.read(4)
        if magic == b"\xcf\xfa\xed\xfe":
            return stream.read(4) == b"\x0c\x00\x00\x01"
        if magic not in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
            return False
        count = int.from_bytes(stream.read(4), "big")
        if not 0 < count <= 32:
            return False
        entry = ">IIIII" if magic[-1] == 0xbe else ">IIQQII"
        for _ in range(count):
            data = stream.read(struct.calcsize(entry))
            if len(data) != struct.calcsize(entry):
                return False
            cpu, _, at, size, *_ = struct.unpack(entry, data)
            if cpu == 0x0100000c and size >= 32 and at + size <= info.st_size:
                stream.seek(at)
                return stream.read(8) == b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01"
        return False


def private_directory(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
            and info.st_uid == os.geteuid(), f"expected an owner-only directory: {path}")
    # Match Darwin's extended ACL check in desktopdelivery/local.
    libc = ctypes.CDLL(None, use_errno=True)
    acl_get = libc.acl_get_fd_np
    acl_get.restype = ctypes.c_void_p
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        acl = acl_get(fd, 0x100)
        if acl is None:
            require(ctypes.get_errno() == errno.ENOENT, f"cannot read ACL: {path}")
        else:
            entry = ctypes.c_void_p()
            result = libc.acl_get_entry(ctypes.c_void_p(acl), 0, ctypes.byref(entry))
            why = ctypes.get_errno()
            freed = libc.acl_free(ctypes.c_void_p(acl))
            require(result == -1 and why == errno.EINVAL and entry.value is None and freed == 0,
                    f"expected a directory without an ACL: {path}")
        require(os.path.samestat(os.fstat(fd), info), f"directory changed: {path}")
    finally:
        os.close(fd)


def run_probe(argv, env, cwd, timeout=180):
    result = subprocess.run([*SANDBOX, *argv], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=timeout)
    if result.returncode or result.stderr:
        detail = result.stderr[:4096].decode("utf-8", "replace").strip()
        raise ExportError(f"{argv[0]} {argv[1]} exited {result.returncode}: {detail}")
    return result.stdout


@dataclass(frozen=True)
class GitEntry:
    mode: bytes
    oid: str


class TrackedSource:
    """Use only committed worktree bytes, with gitlinks verified on first use."""

    def __init__(self, root, revision, env):
        self.root = root
        self.env = {**env, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                    "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
                    "GIT_TERMINAL_PROMPT": "0"}
        self.entries = {}
        self.children = defaultdict(list)
        self.revisions = {}
        self.add_repo("", revision)
        soko = self.entries.get("vendor/soko")
        require(soko == GitEntry(b"160000", SOKO), f"vendor/soko gitlink must be {SOKO}")
        self.add_repo("vendor/soko", SOKO)

    def git(self, path, *argv):
        return run_probe([GIT, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                          "-c", "core.untrackedCache=false", "-C", path, *argv], self.env, self.root)

    def add_repo(self, prefix, revision):
        path = self.root / prefix
        require(self.git(path, "rev-parse", "--show-toplevel") == os.fsencode(path) + b"\n",
                f"expected a checkout at {path}")
        require(self.git(path, "rev-parse", "--verify", "HEAD") == revision.encode() + b"\n",
                f"{path} must be at {revision}")
        dirty = self.git(path, "status", "--porcelain=v1", "-z", "--ignore-submodules=all",
                         "--untracked-files=normal" if not prefix else "--untracked-files=no")
        require(not dirty, f"checkout has local changes: {path}")
        self.revisions[prefix] = revision
        listing = self.git(path, "ls-tree", "-r", "-z", "--full-tree", revision)
        for record in listing.split(b"\0")[:-1]:
            header, name = record.split(b"\t", 1)
            mode, _, oid = header.split()
            relative = safe_relative(posixpath.join(prefix, os.fsdecode(name)))
            self.entries[relative] = GitEntry(mode, digest(oid.decode(), 40))
            self.children[posixpath.dirname(relative)].append(relative)

    def populate(self, relative):
        parts = relative.split("/")
        for count in range(1, len(parts) + 1):
            prefix = "/".join(parts[:count])
            entry = self.entries.get(prefix)
            if entry and entry.mode == b"160000" and prefix not in self.revisions:
                require(prefix != "vendor/raven", "delivery unexpectedly depends on Raven")
                self.add_repo(prefix, entry.oid)

    def source_path(self, relative):
        """Materialize Emaki's one tracked package alias as regular files."""
        if relative == EMAKI_GEKKO or relative.startswith(EMAKI_GEKKO + "/"):
            self.populate("vendor/emaki")
            link = self.root / EMAKI_GEKKO
            expected = b"../vendor/gekko"
            oid = hashlib.sha1(b"blob %d\0" % len(expected) + expected).hexdigest()
            require(self.entries.get(EMAKI_GEKKO) == GitEntry(b"120000", oid)
                    and link.is_symlink() and os.fsencode(os.readlink(link)) == expected,
                    "unexpected Emaki Gekko alias")
            target = self.entries.get(GEKKO_SUBMODULE)
            require(target is not None and target.mode == b"160000", "missing Emaki Gekko gitlink")
            relative = GEKKO_SUBMODULE + relative[len(EMAKI_GEKKO):]
        self.populate(relative)
        return relative

    def files(self, package):
        actual = self.source_path(package)
        return [posixpath.join(package, posixpath.basename(f)) for f in self.children[actual]]

    def export(self, relative, target):
        relative = self.source_path(relative)
        entry = self.entries.get(relative)
        require(entry is not None and entry.mode in (b"100644", b"100755"),
                f"missing tracked regular input: {relative}")
        mode = 0o700 if entry.mode == b"100755" else 0o600
        copy_file(self.root / relative, target, mode, expected=entry.oid, git_blob=True)

    def recheck_heads(self):
        for prefix, revision in self.revisions.items():
            require(self.git(self.root / prefix, "rev-parse", "--verify", "HEAD") ==
                    revision.encode() + b"\n", f"checkout changed during export: {prefix or '.'}")


def safe_relative(value):
    parts = value.split("/")
    require(all(part.lower() not in ("", ".", "..", ".git") and "\0" not in part and
                len(os.fsencode(part)) <= 255 for part in parts),
            f"invalid relative input path: {value}")
    return value


def platform_file(name, data):
    suffix = name.removesuffix(".odin").split("_")
    if suffix[-1] == "test" or name.startswith((".", "_")):
        return False
    for tag in reversed(suffix[1:]):
        if tag not in OS_TAGS | ARCH_TAGS:
            break
        if tag not in TARGET_TAGS:
            return False
    # In the pinned compiler commas separate alternatives and whitespace
    # combines tags. Multiple build directives must all match.
    for constraint in re.findall(rb"(?m)^\s*#\+build[ \t]+([^\r\n]+)", data):
        alternatives = constraint.decode().split("//", 1)[0].split(",")
        if not any(all((tag.removeprefix("!") in TARGET_TAGS) != tag.startswith("!")
                       for tag in option.split()) and option.strip() for option in alternatives):
            return False
    return True


def intrinsic_declarations(tree, member, data):
    # The pinned Odin compiler provides this package internally. Its one
    # on-disk file documents the declarations and deliberately targets no OS.
    return (tree == "compiler" and member == "base/intrinsics/intrinsics.odin"
            and re.search(rb"(?m)^#\+build ignore\s*\npackage intrinsics\s*$", data) is not None)


def tokens(text):
    at = 0
    while match := TOKEN.search(text, at):
        word = match[0]
        at = match.end()
        if word.startswith("//"):
            continue
        if word == "/*":
            depth = 1
            while depth:
                end = COMMENT.search(text, at)
                require(end is not None, "unterminated Odin block comment")
                at = end.end()
                depth += 1 if end[0] == "/*" else -1
            continue
        yield word


def quoted_path(word):
    require(word.startswith(('"', "`")), "expected a literal Odin input path")
    value = word[1:-1]
    require("\\" not in value and bool(value), f"unsupported Odin input path: {word}")
    return value


def references(data):
    words = list(tokens(data.decode("utf-8")))
    for index, word in enumerate(words):
        if word == "import":
            cursor = index + 1
            foreign = index > 0 and words[index - 1] == "foreign"
            if re.fullmatch(r"[a-zA-Z_][a-zA-Z_0-9]*", words[cursor]):
                cursor += 1
            if foreign and words[cursor] == "{":
                cursor += 1
                while words[cursor] != "}":
                    if words[cursor] not in (",", ";"):
                        yield "foreign", quoted_path(words[cursor])
                    cursor += 1
            else:
                yield "foreign" if foreign else "package", quoted_path(words[cursor])
        elif word in ("#load", "#load_or", "#load_hash", "#load_directory"):
            require(word == "#load" and words[index + 1] == "(", f"unsupported Odin loader: {word}")
            yield "file", quoted_path(words[index + 2])


class CompilerInputs:
    """Follow literal Odin imports and loads from the three production roots."""

    def __init__(self, tracked, source, odin_root, toolchain, hako, tls):
        self.tracked = tracked
        self.roots = {"source": source, "compiler": toolchain}
        self.odin_root = odin_root
        self.hako = hako
        self.tls = tls
        self.copied = set()
        # The Darwin link requires these even without a literal foreign import.
        self.system = {"c", "m", "System"}

    def put(self, tree, relative):
        relative = safe_relative(relative)
        key = tree, relative
        path = self.roots[tree] / relative
        if key in self.copied:
            return path
        if tree == "compiler":
            copy_file(self.odin_root / relative, path)
        elif relative == HAKO:
            copy_file(self.hako, path)
        elif relative.startswith(TLS + "/"):
            copy_file(self.tls / relative[len(TLS) + 1:], path)
        else:
            self.tracked.export(relative, path)
        self.copied.add(key)
        return path

    def package_files(self, tree, relative):
        if tree == "compiler":
            parent = self.odin_root / relative
        elif relative == TLS:
            parent = self.tls
        else:
            return sorted(self.tracked.files(relative))
        require(parent.resolve(strict=True) == parent and parent.is_dir(), f"invalid package: {parent}")
        return sorted(f"{relative}/{path.name}" for path in parent.iterdir())

    def stage_valgrind(self, members):
        # Pinned core/sync imports this package on arm64, where Odin excludes
        # all four files. Keep their original bytes in the toolchain snapshot.
        require(members == [f"{VALGRIND_PACKAGE}/{name}" for name in VALGRIND_FILES],
                f"unexpected compiler package membership: {VALGRIND_PACKAGE}")
        for member in members:
            data = self.put("compiler", member).read_bytes()
            require(data.startswith(b"#+build amd64\npackage sys_valgrind\n")
                    and len(re.findall(rb"(?m)^[ \t]*#\+build\b", data)) == 1,
                    f"unexpected compiler package declaration or build constraint: {member}")

    def stage(self):
        self.put("source", "VERSION")
        for vendor in ("vendor/emaki", "vendor/hako", "vendor/odin-http-client"):
            entry = self.tracked.entries.get(vendor)
            require(entry is not None and entry.mode == b"160000", f"expected checked-in gitlink: {vendor}")
            self.tracked.populate(vendor)
        archive = self.put("source", HAKO)
        with archive.open("rb") as stream:
            require(stream.read(8) == b"!<arch>\n", "Hako SQLite must be a self-contained archive")
        packages = deque([*(("source", role) for role in ROLES), ("source", TLS),
                          *(("compiler", f"base/{name}") for name in ("builtin", "intrinsics", "runtime"))])
        visited = set()
        while packages:
            tree, relative = packages.popleft()
            if (tree, relative) in visited:
                continue
            visited.add((tree, relative))
            members = self.package_files(tree, relative)
            if tree == "compiler" and relative == VALGRIND_PACKAGE:
                self.stage_valgrind(members)
                continue
            active = 0
            intrinsic = False
            for member in members:
                name = posixpath.basename(member)
                if not name.endswith(".odin") or not platform_file(name, b""):
                    continue
                was_copied = (tree, member) in self.copied
                staged = self.put(tree, member)
                data = staged.read_bytes()
                if not platform_file(name, data):
                    if intrinsic_declarations(tree, member, data):
                        # Keep this input in the reviewed toolchain digest.
                        intrinsic = True
                        continue
                    if not was_copied:
                        staged.unlink()
                        self.copied.remove((tree, member))
                    continue
                active += 1
                for kind, value in references(data):
                    self.follow(packages, tree, relative, kind, value)
            require(active or intrinsic, f"no Darwin arm64 sources for package: {relative}")
        for directory in ("vendor/emaki", "vendor/soko"):
            require((self.roots["source"] / directory).is_dir(), f"missing required delivery input: {directory}")

    def follow(self, packages, tree, relative, kind, value):
        collection, colon, leaf = value.partition(":")
        if colon:
            if kind == "foreign" and collection == "system":
                # Conditional foreign imports in the pinned core libc files
                # mention Windows import libraries in otherwise shared files.
                if not leaf.lower().endswith(".lib"):
                    self.system.add(leaf)
                return
            require(collection in COLLECTIONS, f"unsupported Odin collection: {value}")
            tree = "compiler"
            target = safe_relative(f"{collection}/{leaf}")
        else:
            if kind == "foreign" and "/" not in value and "." not in value:
                self.system.add(value)
                return
            require(not value.startswith("/"), f"absolute Odin input: {value}")
            target = safe_relative(posixpath.normpath(posixpath.join(relative, value)))
        if kind == "package":
            packages.append((tree, target))
        else:
            self.put(tree, target)


FRAMEWORK_DIRS = ("System/Library/Frameworks", "System/Library/PrivateFrameworks",
                  "System/Library/SubFrameworks")
SDK_REFERENCE = re.compile(rb"""(?<![\w/])/(?:usr/lib|System/Library)/[^"'\s,\[\]{}]+""")
APPLE_LINK_INPUTS = ("usr/bin/clang", "usr/bin/ld", "usr/lib/libtapi.dylib",
                     "usr/lib/libcodedirectory.dylib", "usr/lib/libLTO.dylib",
                     "usr/lib/libswiftDemangle.dylib")


def apple_path(path):
    real = path.resolve(strict=True)
    require(real.is_relative_to(CLT), f"Apple input outside Command Line Tools: {path}")
    for ancestor in (real, *real.parents):
        info = ancestor.lstat()
        require(info.st_uid == 0 and not info.st_mode & 0o022,
                f"Apple input is writable by a non-owner: {ancestor}")
    return real


def sdk_members(sdk, libraries):
    """Project macOS linker stubs, including absolute install-name references."""
    pending = deque()
    for name in sorted(libraries):
        require(re.fullmatch(r"[a-zA-Z0-9_+.\-]+", name), f"unsupported system library: {name}")
        if name.endswith(".framework"):
            leaf = name.removesuffix(".framework")
            choices = [f"{directory}/{name}/{leaf}.tbd" for directory in FRAMEWORK_DIRS]
        else:
            leaf = name.removesuffix(".dylib")
            choices = [f"usr/lib/lib{leaf}.tbd"]
        found = next((relative for relative in choices if (sdk / relative).is_file()), None)
        require(found is not None, f"SDK is missing linker stub for {name}")
        pending.append(found)

    visited = set()
    inspected = set()
    while pending:
        relative = safe_relative(pending.popleft())
        if relative in visited:
            continue
        visited.add(relative)
        actual = (sdk / relative).resolve(strict=True)
        require(actual.is_relative_to(sdk), f"SDK link escapes the selected SDK: {relative}")
        yield relative, actual
        canonical = actual.relative_to(sdk).as_posix()
        if canonical != relative:
            pending.append(canonical)
        if actual in inspected:
            continue
        inspected.add(actual)
        with input_file(actual) as (stream, info):
            require(info.st_size <= 32 * 1024**2, f"oversized SDK stub: {actual}")
            raw = stream.read().replace(b"\\/", b"/")
        for match in SDK_REFERENCE.finditer(raw):
            reference = os.fsdecode(match[0][1:])
            if reference.endswith(".dylib"):
                reference = reference.removesuffix(".dylib")
            elif ".framework/" not in reference:
                continue
            stub = reference.removesuffix(".tbd") + ".tbd"
            # Stubs can also describe install names exclusive to other Apple
            # platforms. Only the selected macOS SDK can supply their files.
            if (sdk / stub).is_file() or (sdk / stub).is_symlink():
                pending.append(stub)


def stage_sdk(sdk, target, libraries):
    sdk = apple_path(sdk)
    require(sdk.parent == CLT / "SDKs" and re.fullmatch(r"MacOSX[0-9.]+\.sdk", sdk.name),
            "use a versioned macOS SDK from Apple Command Line Tools")
    for name in ("SDKSettings.json", "SDKSettings.plist"):
        copy_file(apple_path(sdk / name), target / name)
    settings = json.loads((target / "SDKSettings.json").read_bytes())
    macos = settings.get("SupportedTargets", {}).get("macosx", {})
    require("arm64" in macos.get("Archs", ()) and "14.0" in macos.get("ValidDeploymentTargets", ()),
            "SDK must support macOS arm64 with deployment target 14.0")
    for directory in FRAMEWORK_DIRS:
        (target / directory).mkdir(mode=0o700, parents=True, exist_ok=True)
    for relative, real in sdk_members(sdk, libraries):
        copy_file(apple_path(real), target / relative)


def apple_link_manifest():
    files = {}
    for relative in APPLE_LINK_INPUTS:
        path = apple_path(CLT / relative)
        require(path == CLT / relative, f"unexpected Apple tool alias: {path}")
        with input_file(path) as (stream, _):
            files[str(path)] = hashlib.file_digest(stream, "sha256").hexdigest()
    for name in ("clang", "ld"):
        path = CLT / "usr/bin" / name
        require(arm64_image(path) and os.access(path, os.X_OK), f"expected executable arm64 Apple {name}")
    return (json.dumps(files, sort_keys=True, indent=2) + "\n").encode("ascii")


def stage_compiler(odin_root, toolchain):
    copy_file(odin_root / "odin", toolchain / "odin", 0o755)
    for relative in ("odin", *LIBRARIES):
        path = toolchain / relative
        if relative != "odin":
            copy_file(odin_root / relative, path)
        require(arm64_image(path), f"expected an arm64 Mach-O image: {relative}")

    # Use the installed Apple tools in place so ld retains its verified
    # relative dylib lookup and clang retains its compiler resource directory.
    # Odin receives only this bin directory and the macOS system directories.
    binary = toolchain / "bin"
    binary.mkdir(mode=0o700)
    write_file(binary / "xcrun", b"""#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = --sdk ] && [ "$2" = macosx ] &&
    [ "$3" = --show-sdk-path ] && [ -n "${SDKROOT:-}" ] || exit 2
printf '%s\n' "$SDKROOT"
""", 0o755)
    clang = shlex.quote(str(CLT / "usr/bin/clang"))
    ld = shlex.quote(str(CLT / "usr/bin/ld"))
    write_file(binary / "clang", f"""#!/bin/sh
[ -n "${{SDKROOT:-}}" ] || exit 2
# Discard the pinned Odin driver's conventional package-manager searches.
for arg do
    shift
    case "$arg" in
        -L/usr/local/lib|-L/opt/homebrew/lib|-L/opt/local/lib|-Wl,-L/usr/local/lib) ;;
        *) set -- "$@" "$arg" ;;
    esac
done
exec {clang} --no-default-config --ld-path={ld} "$@" \\
    -isysroot "$SDKROOT" -Wl,-Z -L"$SDKROOT/usr/lib" \\
    -F"$SDKROOT/System/Library/Frameworks" -F"$SDKROOT/System/Library/PrivateFrameworks" \\
    -F"$SDKROOT/System/Library/SubFrameworks"
""".encode("ascii"), 0o755)
    manifest = apple_link_manifest()
    write_file(toolchain / "apple-link-tools.json", manifest)
    return manifest


def child_environment(run):
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "PYTHONDONTWRITEBYTECODE": "1",
           "DEVELOPER_DIR": str(CLT)}
    for variable, name in {
        "HOME": "home", "TMPDIR": "tmp", "XDG_CONFIG_HOME": "config",
        "XDG_DATA_HOME": "data", "XDG_STATE_HOME": "state", "XDG_CACHE_HOME": "cache",
    }.items():
        path = run / name
        path.mkdir(mode=0o700)
        env[variable] = str(path)
    env["TMP"] = env["TEMP"] = env["TMPDIR"]
    return env


def snapshot(driver, path, env, root):
    before = path.lstat()
    result = run_probe([driver, "snapshot", path], env, root)
    require(stable(path.lstat()) == stable(before), f"snapshot root changed: {path}")
    require(re.fullmatch(rb"[0-9a-f]{64}\n", result), f"malformed snapshot result: {path.name}")
    return digest(result[:-1].decode("ascii"))


def run_child(argv, env, root, stage_driver):
    # Seatbelt profiles cannot be nested. delivery.py also owns the Unix
    # grant sockets and the fault profile for one specific native command.
    # Keep that harness's existing sandboxes at their original boundaries.
    delivery = len(argv) > 2 and (root / argv[2]).resolve() == DELIVERY
    if delivery:
        require(len(argv) == 7 and argv[1] == "-IB" and
                Path(argv[0]).resolve() == Path(sys.executable).resolve() and
                (root / argv[6]).resolve() == stage_driver.resolve(),
                "delivery.py needs the current Python with -IB and the supplied stage driver")
    command = argv if delivery else [*SANDBOX, *argv]
    with subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL, process_group=0) as child:
        try:
            result = child.wait()
        except Interrupted:
            # Kill the owned group before removing its inputs. Ignore later
            # signals while waiting for the foreground child to be reaped.
            for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(signum, signal.SIG_IGN)
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()
            raise
    return result if result >= 0 else 128 - result


def _has_pinned_version(output):
    return re.fullmatch(rb"odin version dev-2026-12(?:[: ][^\n]*|-nightly(?::[0-9a-f]{7,40})?)?\n", output) is not None


def _has_invoked_compiler_version(output, executable):
    if _has_pinned_version(output):
        return True
    return (executable.startswith(b"/") and executable.endswith(b"/odin")
            and b"\0" not in executable and b"\n" not in executable
            and output.startswith(executable)
            and _has_pinned_version(output[len(executable) - len(b"odin"):]))


def handoff(args, run, root):
    env = child_environment(run)
    driver = run / "snapshot-driver"
    copy_file(args.stage_driver.resolve(strict=True), driver, 0o755, expected=args.stage_driver_digest)
    require(arm64_image(driver), "the supplied build-stage consumer must be arm64")
    tracked = TrackedSource(root, args.revision, env)
    source, toolchain = run / "source", run / "toolchain"
    for path in (source, toolchain):
        path.mkdir(mode=0o700)
    odin_root = args.odin_root.resolve(strict=True)
    compiler = CompilerInputs(tracked, source, odin_root, toolchain,
                              args.hako.resolve(strict=True), args.tls.resolve(strict=True))
    compiler.stage()
    manifest = stage_compiler(odin_root, toolchain)
    stage_sdk(args.sdk, toolchain / "sdk", compiler.system)
    tracked.recheck_heads()

    source_pin = snapshot(driver, source, env, root)
    toolchain_pin = snapshot(driver, toolchain, env, root)
    identities = [path.lstat() for path in (source, toolchain)]
    if not args.observe:
        require(source_pin == args.source_digest, "source snapshot differs from the reviewed pin")
        require(toolchain_pin == args.toolchain_digest, "toolchain snapshot differs from the reviewed pin")
    require(manifest == apple_link_manifest(), "Apple link tools changed during export")
    if args.observe:
        print(json.dumps({"revision": args.revision, "source_digest": source_pin,
                          "toolchain_digest": toolchain_pin, "apple_link_tools": json.loads(manifest)},
                         sort_keys=True), flush=True)
        return 0

    version_env = {**env, "ODIN_ROOT": str(toolchain), "SDKROOT": str(toolchain / "sdk"),
                   "PATH": f"{toolchain / 'bin'}:/usr/bin:/bin", "MACOSX_DEPLOYMENT_TARGET": "14.0"}
    exe = toolchain / "odin"
    version = run_probe([exe, "version"], version_env, run, timeout=30)
    require(_has_invoked_compiler_version(version, os.fsencode(exe)),
            "expected the pinned Odin dev-2026-12 compiler")

    child_env = {**env, "NOKO_DELIVERY_SOURCE": str(source), "NOKO_DELIVERY_TOOLCHAIN": str(toolchain),
                 "NOKO_DELIVERY_REVISION": args.revision, "NOKO_DELIVERY_SOURCE_DIGEST": source_pin,
                 "NOKO_DELIVERY_TOOLCHAIN_DIGEST": toolchain_pin}
    result = run_child(args.child, child_env, root, args.stage_driver)
    require(manifest == apple_link_manifest(), "Apple link tools changed during delivery")
    if result == 0:
        for path, info, pin in zip((source, toolchain), identities, (source_pin, toolchain_pin)):
            require(stable(path.lstat()) == stable(info) and snapshot(driver, path, env, root) == pin,
                    f"exported {path.name} changed during delivery")
    return result


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", required=True, help="reviewed checkout HEAD")
    parser.add_argument("--odin-root", required=True, type=absolute, help="directory of pinned Odin")
    parser.add_argument("--sdk", required=True, type=absolute, help="local Apple CLT macOS SDK")
    parser.add_argument("--stage-driver", required=True, type=absolute)
    parser.add_argument("--stage-driver-digest", required=True, help="SHA-256 of the coordinator's driver")
    parser.add_argument("--hako", type=absolute, default=ROOT / HAKO, help="prepared Hako SQLite archive")
    parser.add_argument("--tls", type=absolute, default=ROOT / TLS, help="prepared HTTP TLS package")
    parser.add_argument("--observe", action="store_true", help="print candidate pins and launch no child")
    parser.add_argument("--source-digest", help="independently reviewed source snapshot")
    parser.add_argument("--toolchain-digest", help="independently reviewed toolchain snapshot")
    parser.add_argument("child", nargs=argparse.REMAINDER, help="-- /absolute/executable ARGS...")
    args = parser.parse_args(argv)
    args.revision = digest(args.revision, 40)
    args.stage_driver_digest = digest(args.stage_driver_digest)
    if args.observe:
        require(not (args.child or args.source_digest or args.toolchain_digest),
                "--observe takes no child or reviewed snapshot pins")
    else:
        require(args.child[:1] == ["--"] and len(args.child) > 1, "supply -- /absolute/child [args]")
        args.child = args.child[1:]
        absolute(args.child[0])
        require(args.source_digest and args.toolchain_digest, "supply both reviewed snapshot pins")
        args.source_digest = digest(args.source_digest)
        args.toolchain_digest = digest(args.toolchain_digest)
    return args


class Interrupted(SystemExit):
    pass


def stop(signum, _frame):
    raise Interrupted(128 + signum)


def main(argv):
    mask = os.umask(0o077)
    previous = {}
    try:
        args = parse_args(argv)
        require(sys.platform == "darwin" and os.uname().machine == "arm64",
                "delivery export requires a native Darwin arm64 host")
        require(Path.cwd() == ROOT, "run from the delivery checkout root")
        for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
            previous[signum] = signal.signal(signum, stop)
        # Resolve placement with the original environment, before creating a
        # synthetic HOME or starting any child that consumes delivery inputs.
        result = subprocess.run([sys.executable, "-IB", "scripts/odin_paths.py"], cwd=ROOT,
                                check=True, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL)
        build_root = absolute(os.fsdecode(result.stdout.rstrip(b"\n")))
        private_directory(build_root)
        with tempfile.TemporaryDirectory(prefix="run.", dir=build_root) as temporary:
            run = Path(temporary)
            private_directory(run)
            return handoff(args, run, ROOT)
    except (ExportError, OSError, subprocess.SubprocessError, ValueError) as error:
        print(f"delivery export: {error}", file=sys.stderr, flush=True)
        return 1
    finally:
        os.umask(mask)
        for signum, handler in previous.items():
            signal.signal(signum, handler)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
