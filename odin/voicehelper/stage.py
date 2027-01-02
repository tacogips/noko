"""Stage the optional Darwin voice helper in a private CLI prefix."""

import contextlib
import ctypes
import hashlib
import os
from pathlib import Path
import secrets
import stat
import subprocess
import sys

HELPER = "noko-voice-capture"
SIDECAR = HELPER + ".sha256"
SOURCE = Path(__file__).resolve().parent
MAX_HELPER = 256 * 1024 * 1024
RENAME_EXCL = 0x00000004
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
READ_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC


class StageError(Exception):
    pass


def entry(parent, name):
    return os.stat(name, dir_fd=parent, follow_symlinks=False)


def exists(parent, name):
    try:
        entry(parent, name)
    except FileNotFoundError:
        return False
    return True


def identity(info):
    return info.st_dev, info.st_ino


def fingerprint(info):
    return identity(info), info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_mode


def open_directory(stack, parent, name, *, private=True):
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    stack.callback(os.close, fd)
    info = os.fstat(fd)
    if private and (info.st_uid != os.geteuid() or info.st_mode & 0o022):
        raise StageError("staging requires owner-controlled directories")
    return fd


def check_bound(parent, name, fd):
    if identity(entry(parent, name)) != identity(os.fstat(fd)):
        raise StageError("staging directory changed")


def check_cli(bin_fd):
    cli = []
    for name in ("noko", "noko-storage"):
        info = entry(bin_fd, name)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid not in (0, os.geteuid())
                or info.st_mode & 0o022 or not info.st_mode & 0o111
                or not os.access(name, os.X_OK, dir_fd=bin_fd, follow_symlinks=False)):
            raise StageError("prefix must contain regular, executable CLI programs")
        cli.append(fingerprint(info))
    return cli


def compile_helper():
    subprocess.run(
        ["/usr/bin/xcrun", "--no-cache", "--sdk", "macosx", "swiftc",
         "-target", "arm64-apple-macosx11.0", "-O",
         str(SOURCE / "VoiceCapture.swift"), str(SOURCE / "Native.swift"), "-o", HELPER,
         "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
         "-Xlinker", str(SOURCE / "Info.plist")],
        env={"PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL, check=True,
    )


def sign_helper():
    subprocess.run(
        ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", HELPER],
        env={"PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL, check=True,
    )


def verify_signature():
    subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict", HELPER],
        env={"PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL, check=True,
    )


def owned_file(info):
    return (stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            and info.st_uid == os.geteuid() and not info.st_mode & 0o022)


def record_helper(directory, owned, *, required):
    try:
        info = entry(directory, HELPER)
    except FileNotFoundError:
        if required:
            raise
        return
    if not owned_file(info):
        raise StageError("unsafe compiler or signer output")
    owned[HELPER] = identity(info)


def hash_helper(directory, owned):
    with contextlib.ExitStack() as stack:
        fd = os.open(HELPER, READ_FILE, dir_fd=directory)
        stack.callback(os.close, fd)
        before = os.fstat(fd)
        if (not owned_file(before) or identity(before) != owned[HELPER]
                or stat.S_IMODE(before.st_mode) != 0o755 or not 0 < before.st_size <= MAX_HELPER):
            raise StageError("invalid signed helper")

        digest = hashlib.sha256()
        remaining = before.st_size
        while remaining:
            chunk = os.read(fd, min(remaining, 65536))
            if not chunk:
                raise StageError("signed helper shortened")
            remaining -= len(chunk)
            digest.update(chunk)
        if os.read(fd, 1) or fingerprint(os.fstat(fd)) != fingerprint(before):
            raise StageError("signed helper changed")
        return digest.hexdigest().encode("ascii") + b"\n", fingerprint(before)


def write_digest(fd, digest):
    remaining = memoryview(digest)
    while remaining:
        count = os.write(fd, remaining)
        if count <= 0:
            raise StageError("incomplete digest write")
        remaining = remaining[count:]


def stage_digest(directory, owned, digest):
    with contextlib.ExitStack() as stack:
        fd = os.open(SIDECAR, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                     0o600, dir_fd=directory)
        stack.callback(os.close, fd)
        owned[SIDECAR] = identity(os.fstat(fd))
        os.fchmod(fd, 0o644)
        write_digest(fd, digest)
        os.fsync(fd)
        before = os.fstat(fd)
        os.lseek(fd, 0, os.SEEK_SET)
        reopened = bytearray()
        while len(reopened) <= len(digest):
            chunk = os.read(fd, len(digest) + 1 - len(reopened))
            if not chunk:
                break
            reopened.extend(chunk)
        if (not owned_file(before) or stat.S_IMODE(before.st_mode) != 0o644
                or before.st_size != len(digest) or reopened != digest
                or fingerprint(os.fstat(fd)) != fingerprint(before)):
            raise StageError("invalid digest output")
        return fingerprint(before)


def exclusive_publish(parent, source):
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(parent, os.fsencode(source), parent, b"noko", RENAME_EXCL) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def clean_stage(parent, name, directory, owned):
    try:
        check_bound(parent, name, directory)
    except (OSError, StageError) as error:
        raise StageError("staging cleanup incomplete; directory changed") from error

    incomplete = False
    for leaf in os.listdir(directory):
        try:
            info = entry(directory, leaf)
            if owned.get(leaf) != identity(info) or not owned_file(info):
                incomplete = True
                continue
            os.unlink(leaf, dir_fd=directory)
        except OSError:
            incomplete = True
    if incomplete:
        raise StageError("staging cleanup incomplete; unexpected or unremovable entry")
    try:
        check_bound(parent, name, directory)
        os.rmdir(name, dir_fd=parent)
    except (OSError, StageError) as error:
        raise StageError("staging cleanup incomplete; cannot remove staging directory") from error


def stage(prefix):
    if sys.platform != "darwin" or os.uname().machine != "arm64":
        raise StageError("staging requires Darwin arm64")
    # Resolve ancestor aliases (for example /var), but never accept a symlink
    # at the prefix itself or at bin, libexec or the destination.
    requested = Path(prefix).absolute()
    if not requested.name or requested.name == "..":
        raise StageError("a private CLI prefix is required")
    parent_path = requested.parent.resolve(strict=True)

    old_umask = os.umask(0o077)
    try:
        with contextlib.ExitStack() as stack:
            initial_cwd = os.open(".", DIRECTORY)
            stack.callback(os.close, initial_cwd)
            parent = open_directory(stack, None, parent_path.anchor, private=False)
            for directory in parent_path.parts[1:]:
                parent = open_directory(stack, parent, directory, private=False)
            prefix_fd = open_directory(stack, parent, requested.name)
            bin_fd = open_directory(stack, prefix_fd, "bin")
            original_cli = check_cli(bin_fd)
            try:
                os.mkdir("libexec", 0o700, dir_fd=prefix_fd)
            except FileExistsError:
                pass
            libexec = open_directory(stack, prefix_fd, "libexec")
            if exists(libexec, "noko"):
                raise StageError("libexec/noko already exists")

            slot = ".voice-" + secrets.token_hex(16)
            os.mkdir(slot, 0o700, dir_fd=libexec)
            try:
                scratch = open_directory(stack, libexec, slot)
            except (OSError, StageError) as error:
                raise StageError("staging cleanup incomplete; cannot open staging directory") from error
            owned = {}
            published = False
            try:
                os.fchdir(scratch)
                # Tools run synchronously in the pinned directory. Compile can
                # leave a partial regular output, so record it even on failure.
                try:
                    compile_helper()
                except BaseException:
                    record_helper(scratch, owned, required=False)
                    raise
                record_helper(scratch, owned, required=True)
                with contextlib.ExitStack() as product:
                    binary = os.open(HELPER, READ_FILE, dir_fd=scratch)
                    product.callback(os.close, binary)
                    info = os.fstat(binary)
                    if (identity(info) != owned[HELPER] or not owned_file(info)
                            or not 0 < info.st_size <= MAX_HELPER):
                        raise StageError("invalid compiler output")
                    os.fchmod(binary, 0o755)
                sign_helper()
                record_helper(scratch, owned, required=True)
                verify_signature()
                digest, signed = hash_helper(scratch, owned)
                sidecar = stage_digest(scratch, owned, digest)
                os.fchdir(initial_cwd)

                if (sorted(os.listdir(scratch)) != sorted((HELPER, SIDECAR))
                        or fingerprint(entry(scratch, HELPER)) != signed
                        or fingerprint(entry(scratch, SIDECAR)) != sidecar):
                    raise StageError("staged pair changed")
                check_bound(parent, requested.name, prefix_fd)
                check_bound(prefix_fd, "libexec", libexec)
                check_bound(prefix_fd, "bin", bin_fd)
                check_bound(libexec, slot, scratch)
                if check_cli(bin_fd) != original_cli:
                    raise StageError("CLI programs changed while staging")
                exclusive_publish(libexec, slot)
                published = True
            finally:
                try:
                    os.fchdir(initial_cwd)
                finally:
                    if not published:
                        clean_stage(libexec, slot, scratch, owned)
    finally:
        os.umask(old_umask)


def main():
    if len(sys.argv) != 2:
        print("usage: stage.py PREFIX", file=sys.stderr)
        return 2
    try:
        stage(sys.argv[1])
    except (OSError, StageError, subprocess.CalledProcessError) as error:
        print(f"voice helper staging failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
