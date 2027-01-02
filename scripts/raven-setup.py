"""Initialize and bootstrap the checkout's pinned native Raven."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import tomllib

import check_modes

ROOT = Path(__file__).resolve().parents[1]
RAVEN = Path("vendor/raven")
INITIAL_REVISION = "9c689bf12b316b184138447ec91661d797d20ef4"
# Direct repository directories embedded by cli/reuse_identity.odin.
EMBEDDED_DIRECTORIES = (
    "formal", "formal/veil_testdata", "ir", "ir/args", "ir/cmd", "ir/kernel",
    "lean-odin", "quint-odin", "reuse", "reuse/rule", "support", "tests/parity_native/spec",
)
EMBEDDED_ONLY = (
    "formal/veil_testdata/README.md",
    "formal/veil_testdata/coverage.qnt.txt",
    "formal/veil_testdata/definedness.qnt.txt",
    "formal/veil_testdata/reviewed.qnt.txt",
    "formal/veil_testdata/simulated.qnt.txt",
    "lean-odin/lean.odin",
)
LINKS = (Path("ir"), Path("quint-odin"), Path("lean-odin/Audit.lean"), Path("lean-odin/runtime.c"))
OBSOLETE = (Path("lean-odin/audit_axioms.py"), Path("lean-odin/bindings.py"))
VERIFIER_ALIASES = ("raven-lean", "raven-quint")
BIN_ALIASES = ("raven-ir", *VERIFIER_ALIASES)
RECEIPT = ".raven-bootstrap.json"
STAGED_ENTRIES = ("raven", *BIN_ALIASES)
BIN_ENTRIES = (*STAGED_ENTRIES, RECEIPT)
VERIFIER_ENTRIES = ("raven", *VERIFIER_ALIASES)
WORKER = "raven-ir"
WORKER_STAMP = "raven-ir.stamp"
STAMP_LIMIT = 128
STAMP_FORMAT = re.compile(rb"src=[0-9a-f]{16}\nodin=[0-9a-f]{16}\nbin=([1-9][0-9]*:[0-9a-f]{16})\n")


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root, text=True,
                                   env=dict(os.environ, GIT_OPTIONAL_LOCKS="0")).rstrip("\n")


def physical(path):
    if path.resolve() != path or not stat.S_ISDIR(path.lstat().st_mode):
        raise ValueError(f"expected a physical directory at {path}")


def identity(path, fd):
    if not os.path.samestat(path.lstat(), os.fstat(fd)):
        raise ValueError(f"directory was replaced: {path}")


@contextmanager
def directory(path, *, lock=False):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if lock:
            fcntl.flock(fd, fcntl.LOCK_EX)
        identity(path, fd)
        yield fd
    finally:
        os.close(fd)


def exact_index(root):
    expected = f"160000 {INITIAL_REVISION} 0\t{RAVEN}"
    if git(root, "ls-files", "--stage", "--", str(RAVEN)) != expected:
        raise ValueError(f"{RAVEN} must be indexed at {INITIAL_REVISION}")


def check_source(root, *, exact=True):
    vendor = root / RAVEN
    physical(vendor)
    metadata = (vendor / ".git").lstat()
    if not (stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode)):
        raise ValueError(f"unsafe Git metadata at {vendor / '.git'}")
    if Path(git(vendor, "rev-parse", "--show-toplevel")) != vendor:
        raise ValueError(f"{vendor} must be an independent submodule worktree")
    if exact and git(vendor, "rev-parse", "HEAD") != INITIAL_REVISION:
        raise ValueError(f"{vendor} HEAD does not match the pinned revision")
    if git(vendor, "status", "--porcelain", "--untracked-files=all"):
        raise ValueError(f"Raven submodule has local changes: {vendor}")


def link_target(link):
    return str(RAVEN / link if link.parent == Path(".") else Path("..") / RAVEN / link)


def link_plan(root):
    plan = {}
    for link in LINKS + OBSOLETE:
        path = root / link
        physical(path.parent)
        if os.path.lexists(path):
            info = path.lstat()
            if not stat.S_ISLNK(info.st_mode) or os.readlink(path) != link_target(link):
                raise ValueError(f"{link} conflicts with the Raven submodule layout")
            plan[link] = info
    return plan


def setup(root=ROOT):
    physical(root / "vendor")
    modules = root / ".gitmodules"
    if not stat.S_ISREG(modules.lstat().st_mode):
        raise ValueError(f"expected a physical Git modules file at {modules}")
    if git(root, "config", "--file", ".gitmodules", "--get-all", "submodule.vendor/raven.path") != str(RAVEN):
        raise ValueError("invalid Raven submodule declaration")
    if not git(root, "config", "--file", ".gitmodules", "--get", "submodule.vendor/raven.url"):
        raise ValueError("missing Raven submodule URL")
    plan = link_plan(root)
    vendor = root / RAVEN
    if os.path.lexists(vendor):
        physical(vendor)
        if os.path.lexists(vendor / ".git"):
            check_source(root, exact=False)
        elif any(vendor.iterdir()):
            raise ValueError(f"occupied uninitialized Raven source: {vendor}")
    if not os.path.lexists(root / ".git"):
        git(root, "init")
    elif (root / ".git").is_symlink() or Path(git(root, "rev-parse", "--show-toplevel")) != root:
        raise ValueError(f"{root} must be the Git top level")
    if not git(root, "ls-files", "--stage", "--", str(RAVEN)):
        unborn = subprocess.run(["git", "rev-parse", "--verify", "HEAD"], cwd=root,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if unborn.returncode == 0:
            raise ValueError(f"missing Raven gitlink in {root}")
        git(root, "add", "--", ".gitmodules")
        git(root, "update-index", "--add", "--cacheinfo", f"160000,{INITIAL_REVISION},{RAVEN}")
    exact_index(root)
    if not (vendor / ".git").exists() or git(vendor, "rev-parse", "HEAD") != INITIAL_REVISION:
        subprocess.run(["git", "submodule", "update", "--init", "--checkout", "--", str(RAVEN)],
                       cwd=root, check=True)
    exact_index(root)
    check_source(root)
    for link in LINKS:
        source = vendor / link
        if source.resolve(strict=True) != source or not (source.is_dir() if link.parent == Path(".") else source.is_file()):
            raise ValueError(f"invalid Raven source: {source}")
    if link_plan(root).keys() != plan.keys():
        raise ValueError("Raven link layout changed during setup")
    for link, info in plan.items():
        if not os.path.samestat(info, (root / link).lstat()):
            raise ValueError(f"Raven link changed during setup: {link}")
    for link in OBSOLETE:
        if link in plan:
            (root / link).unlink()
    for link in LINKS:
        if link not in plan:
            (root / link).symlink_to(link_target(link))


def digest(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def pinned_blob(path, object_id):
    if object_id is None or path.resolve() != path or not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError(f"unexpected Raven compiler input: {path}")
    data = path.read_bytes()
    header = f"blob {len(data)}\0".encode("ascii")
    if hashlib.sha1(header + data, usedforsecurity=False).hexdigest() != object_id:
        raise ValueError(f"Raven compiler input does not match the pinned tree: {path}")
    return data


def inputs(root, odin, mode):
    exact_index(root)
    check_source(root)
    vendor = root / RAVEN
    tracked = {}
    directories = {name: {} for name in ("cli", *EMBEDDED_DIRECTORIES)}
    for row in git(vendor, "ls-tree", "-rt", INITIAL_REVISION).splitlines():
        metadata, name = row.split("\t", 1)
        git_mode, kind, object_id = metadata.split()
        if git_mode in ("100644", "100755"):
            tracked[name] = object_id
        parent, _, leaf = name.rpartition("/")
        if parent in directories:
            directories[parent][leaf] = kind
    manifest = pinned_blob(vendor / "mise.toml", tracked.get("mise.toml"))
    upstream = tomllib.loads(manifest.decode("utf-8"))["tasks"]["build:raven"]["sources"]
    declared = tomllib.loads((root / "mise.toml").read_text())["tasks"]["build:raven"]["sources"]
    if declared != [str(RAVEN / pattern) for pattern in upstream]:
        raise ValueError("Noko build:raven sources differ from pinned Raven")
    for name, entries in directories.items():
        directory_path = vendor / name
        physical(directory_path)
        actual = {path.name: path for path in directory_path.iterdir()}
        if actual.keys() != entries.keys():
            raise ValueError(f"Raven embedded directory differs from pinned tree: {directory_path}")
        for leaf, kind in entries.items():
            info = actual[leaf].lstat()
            valid = stat.S_ISDIR(info.st_mode) if kind == "tree" else stat.S_ISREG(info.st_mode)
            if not valid:
                raise ValueError(f"unexpected Raven compiler input: {actual[leaf]}")
    # Authenticate embedded-only blobs on both build and reuse without changing the receipt.
    for name in EMBEDDED_ONLY:
        pinned_blob(vendor / name, tracked.get(name))
    sources = {}
    for pattern in upstream:
        matches = list(vendor.glob(pattern))
        if not matches:
            raise ValueError(f"missing Raven compiler inputs: {pattern}")
        for path in matches:
            relative = str(path.relative_to(vendor))
            data = pinned_blob(path, tracked.get(relative))
            sources[relative] = hashlib.sha256(data).hexdigest()
    return {"checkout": str(root), "pin": INITIAL_REVISION, "sources": dict(sorted(sources.items())),
            "odin": [str(odin), digest(odin),
                     subprocess.check_output([odin, "version"], text=True, cwd=root).strip()],
            "mode": mode, "recipe": digest(root / "scripts/raven-setup.py")}


def output_entries(fd, names=None, *, receipt=False):
    """Validate every publication destination before changing any of them."""
    if names is None:
        # Checkout cleanup uses receipt=True to validate the whole bin layout.
        names = BIN_ENTRIES if receipt else STAGED_ENTRIES
    entries = {}
    for name in names:
        try:
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        if name in BIN_ALIASES:
            valid = stat.S_ISLNK(info.st_mode) and os.readlink(name, dir_fd=fd) == "raven"
        else:
            valid = (stat.S_ISREG(info.st_mode) and info.st_nlink == 1
                     and (name == RECEIPT or info.st_mode & stat.S_IXUSR))
        if not valid:
            raise ValueError(f"foreign Raven output entry: {name}")
        entries[name] = info
    return entries


def worker_metadata(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


def worker_snapshot(fd):
    entries = {}
    for name in (WORKER, WORKER_STAMP):
        try:
            entries[name] = worker_metadata(os.stat(name, dir_fd=fd, follow_symlinks=False))
        except FileNotFoundError:
            continue
    return entries


def check_worker_snapshot(fd, previous):
    if worker_snapshot(fd) != previous:
        raise ValueError("Raven IR worker entries changed during installation")


@contextmanager
def open_worker_entry(fd, name, expected):
    def opener(path, flags):
        return os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)

    with open(name, "rb", opener=opener) as data:
        if worker_metadata(os.fstat(data.fileno())) != expected:
            raise ValueError(f"Raven IR worker entry changed before reading: {name}")
        yield data
        if worker_metadata(os.fstat(data.fileno())) != expected:
            raise ValueError(f"Raven IR worker entry changed while reading: {name}")


def verify_worker_entries(fd):
    previous = worker_snapshot(fd)
    if not previous:
        return previous
    for name, (_, _, mode, links, size, _, _) in previous.items():
        if (name == WORKER and stat.S_ISLNK(mode) and links == 1 and WORKER_STAMP not in previous
                and os.readlink(name, dir_fd=fd) == "raven"):
            check_worker_snapshot(fd, previous)
            return previous
        if (not stat.S_ISREG(mode) or links != 1
                or (name == WORKER and (not size or not mode & stat.S_IXUSR))):
            raise ValueError(f"unsafe Raven IR worker entry: {name}")
    if len(previous) != 2:
        raise ValueError("incomplete Raven IR worker pair")

    with open_worker_entry(fd, WORKER_STAMP, previous[WORKER_STAMP]) as data:
        stamp_text = data.read(STAMP_LIMIT + 1)
    stamp = STAMP_FORMAT.fullmatch(stamp_text)
    if len(stamp_text) > STAMP_LIMIT or stamp is None:
        raise ValueError("malformed Raven IR worker stamp")

    # Match the pinned CLI's FNV-1a content fingerprint without executing the worker.
    size = 0
    fingerprint = 0xcbf29ce484222325
    with open_worker_entry(fd, WORKER, previous[WORKER]) as data:
        while chunk := data.read(64 * 1024):
            size += len(chunk)
            for byte in chunk:
                fingerprint = ((fingerprint ^ byte) * 0x100000001b3) & 0xffffffffffffffff
    if stamp[1] != f"{size}:{fingerprint:016x}".encode("ascii"):
        raise ValueError("Raven IR worker stamp does not match the executable")
    check_worker_snapshot(fd, previous)
    return previous


def read_output(fd, name, *, binary=False):
    descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    with os.fdopen(descriptor, "rb") as data:
        info = os.fstat(data.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(f"unsafe Raven output: {name}")
        return hashlib.file_digest(data, "sha256").hexdigest() if binary else json.load(data)


def check_entries(fd, previous, names):
    current = output_entries(fd, names)
    if current.keys() != previous.keys() or any(
        not os.path.samestat(info, current[name]) for name, info in previous.items()
    ):
        raise ValueError("Raven output entries changed during publication")


def publish(path, fd, stage, previous, names, *, worker=None):
    with directory(stage) as staged:
        expected = BIN_ENTRIES if RECEIPT in names else STAGED_ENTRIES
        if set(output_entries(staged, expected)) != set(expected):
            raise ValueError("incomplete staged Raven installation")
        identity(path, fd)
        check_entries(fd, previous, names)
        if worker is not None:
            check_worker_snapshot(fd, worker)
        for name in names:
            if name not in BIN_ALIASES or name not in previous:
                os.replace(name, name, src_dir_fd=staged, dst_dir_fd=fd)


def bootstrap(root=ROOT, *, build=True, checkout_only=False):
    root = root.resolve(strict=True)
    bin_dir = root / "bin"
    if build or checkout_only:
        bin_dir.mkdir(exist_ok=True)
    with directory(bin_dir, lock=True) as fd:
        previous = output_entries(fd, BIN_ENTRIES)
        if build or checkout_only:
            setup(root)
        if checkout_only:
            return None
        compiler = shutil.which("odin")
        if compiler is None:
            raise ValueError("the pinned toolchain did not provide odin")
        odin = Path(compiler).resolve(strict=True)
        mode = check_modes.tool()
        recipe = inputs(root, odin, mode)
        if set(previous) == set(BIN_ENTRIES):
            try:
                saved = read_output(fd, RECEIPT)
            except (ValueError, UnicodeError):
                saved = None
            if saved == dict(recipe, executable=read_output(fd, "raven", binary=True)):
                identity(bin_dir, fd)
                check_entries(fd, previous, BIN_ENTRIES)
                return bin_dir / "raven"
        if not build:
            raise ValueError(f"missing or stale Raven bootstrap receipt in {bin_dir}")
        with tempfile.TemporaryDirectory(dir=bin_dir, prefix=".raven-build-") as scratch:
            stage = Path(scratch)
            boot = stage / "raven-boot"
            subprocess.run([odin, "build", str(root / RAVEN / "cli"), check_modes.tool(),
                            f"-out:{boot}"], cwd=root, check=True)
            install = stage / "install"
            install.mkdir(mode=0o700)
            subprocess.run([boot, "install", install], cwd=root, check=True)
            if inputs(root, odin, mode) != recipe:
                raise ValueError("Raven inputs changed while building")
            receipt = dict(recipe, executable=digest(install / "raven"))
            (install / RECEIPT).write_text(json.dumps(receipt, sort_keys=True) + "\n")
            publish(bin_dir, fd, install, previous, BIN_ENTRIES)
    return bin_dir / "raven"


def query(exe, root, *action):
    value = subprocess.check_output([exe, *action, "--project", root], cwd=root, text=True)
    reply = value.removesuffix("\n")
    path = Path(reply)
    if not path.is_absolute() or any(c in reply for c in "\n\r\0") or ".." in path.parts:
        raise ValueError(f"Raven returned an invalid path: {reply!r}")
    return path


def explicit_policy():
    if os.environ.get("RAVEN_BUILD_ROOT"):
        return True
    config = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "raven/config.toml"
    return config.is_file() and "build-dir" in tomllib.loads(config.read_text()).get("build", {})


def placement(exe, root, *, prepare=False, local=False):
    expected = query(exe, root, "builds", "path")
    if expected.resolve() != expected or expected.is_relative_to(root) or root.is_relative_to(expected):
        raise ValueError(f"invalid Raven build destination: {expected}")
    for ancestor in expected.parents:
        if ancestor.exists() and not ancestor.is_dir():
            raise ValueError(f"Raven build destination has a non-directory parent: {ancestor}")
    if any(p.exists() and p.samefile(root) for p in (expected, *expected.parents)):
        raise ValueError(f"Raven build destination overlaps the checkout: {expected}")
    active, paired = root / ".raven", root / "_apalache-out"
    destinations = (expected, expected / "_apalache-out")
    implicit_local = local and active.is_dir() and not active.is_symlink() and not explicit_policy()
    before = {}
    for slot, dest in zip((active, paired), destinations):
        if implicit_local:
            if os.path.lexists(slot):
                physical(slot)
                before[slot] = slot.stat()
            continue
        if os.path.lexists(dest):
            physical(dest)
        if os.path.lexists(slot):
            if not slot.is_symlink() or not dest.is_dir() or not slot.samefile(dest):
                raise ValueError(f"{slot} conflicts with expected output {dest}")
            before[dest] = dest.stat()
        elif os.path.lexists(dest):
            # Raven can write to this checkout’s output before its links exist.
            before[dest] = dest.stat()
    if prepare:
        subprocess.run([exe, "builds", "prepare", "--project", root], cwd=root, check=True)
    for path, info in before.items():
        if not os.path.samestat(path.lstat(), info):
            raise ValueError(f"Raven output directory was replaced: {path}")
    home = query(exe, root, "home")
    if (query(exe, root, "builds", "path") != expected
            or home != (active if implicit_local else expected)):
        raise ValueError(f"{active} conflicts with the active Raven home at {home}")
    if prepare and not implicit_local:
        for slot, dest in zip((active, paired), destinations):
            physical(dest)
            if not slot.is_symlink() or not slot.samefile(dest):
                raise ValueError(f"{slot} conflicts with expected output {dest}")
    return home


def install_verifier(exe, root):
    home = placement(exe, root, local=True)
    override = os.environ.get("NOKO_RAVEN_DIR")
    with directory(home, lock=True) as fd, directory(exe.parent, lock=True) as bin_fd:
        previous = output_entries(fd, VERIFIER_ENTRIES)
        worker = verify_worker_entries(fd)
        source = read_output(bin_fd, RECEIPT)["executable"]
        if not override and set(previous) == set(VERIFIER_ENTRIES) and (
                read_output(fd, "raven", binary=True) == source):
            identity(home, fd)
            check_entries(fd, previous, VERIFIER_ENTRIES)
            check_worker_snapshot(fd, worker)
            return
        with tempfile.TemporaryDirectory(dir=home, prefix=".noko-bootstrap-") as scratch:
            stage = Path(scratch)
            if override:
                cli = (root / override / "cli").resolve(strict=True)
                subprocess.run(["odin", "build", str(cli), check_modes.tool(), f"-out:{stage / 'raven'}"],
                               cwd=root, check=True)
            else:
                opened = os.open("raven", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=bin_fd)
                with os.fdopen(opened, "rb") as input_file, (stage / "raven").open("xb") as output:
                    info = os.fstat(input_file.fileno())
                    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                        raise ValueError("pinned Raven executable changed before copying")
                    shutil.copyfileobj(input_file, output)
                if digest(stage / "raven") != source:
                    raise ValueError("pinned Raven executable changed before copying")
                (stage / "raven").chmod(0o755)
            subprocess.run([stage / "raven", "self-link", stage], cwd=root, check=True)
            publish(home, fd, stage, previous, VERIFIER_ENTRIES, worker=worker)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", default="checkout",
                        choices=("checkout", "build", "prepare", "migrate", "verifier"))
    action = parser.parse_args().action
    try:
        if action == "checkout":
            bootstrap(checkout_only=True)
            return
        exe = bootstrap()
        if action == "prepare":
            placement(exe, ROOT, prepare=True, local=True)
        elif action == "migrate":
            subprocess.run([exe, "builds", "migrate", "--project", ROOT], cwd=ROOT, check=True)
        elif action == "verifier":
            install_verifier(exe, ROOT)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Raven setup: {error}")


if __name__ == "__main__":
    main()
