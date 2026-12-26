"""Checked, no-follow snapshots of a store tree for the gates that prove that a
request changed nothing. The root is an entry of its own, named ".". A listing,
stat or read that fails raises OSError, so an unreadable tree never compares
equal to another.

controls(scratch) is the control of the helper; each gate that uses it runs it."""
import hashlib
import os
from pathlib import Path
import stat
import tempfile


def _entries(root, scandir):
    """(relative name, path, lstat) of root and of everything under it."""
    root = os.fspath(root)
    top = os.lstat(root)
    yield ".", root, top
    pending = [root] if stat.S_ISDIR(top.st_mode) else []
    while pending:
        with scandir(pending.pop()) as found:
            paths = [entry.path for entry in found]
        for path in sorted(paths):
            st = os.lstat(path)
            yield os.path.relpath(path, root), path, st
            if stat.S_ISDIR(st.st_mode):
                pending.append(path)


def tree(root, scandir=os.scandir):
    """Names, types, modes, link targets and content digests; links not followed."""
    seen = {}
    for name, path, st in _entries(root, scandir):
        mode = st.st_mode
        if stat.S_ISLNK(mode):
            seen[name] = ("link", os.readlink(path))
        elif stat.S_ISDIR(mode):
            seen[name] = ("dir", mode)
        elif stat.S_ISREG(mode):
            seen[name] = ("file", mode, hashlib.sha256(Path(path).read_bytes()).hexdigest())
        else:
            seen[name] = ("other", mode)
    return seen


def stat_tree(root, scandir=os.scandir):
    """Inode, mtime, mode and size of everything under root, directories
    included; of root itself its inode and mode."""
    return {name: (st.st_ino, st.st_mode) if name == "." else (st.st_ino, st.st_mtime_ns, st.st_mode, st.st_size)
            for name, _, st in _entries(root, scandir)}


def _require(ok, detail):
    if not ok:
        raise SystemExit(f"store snapshot control failed: {detail}")


def controls(scratch):
    """Over a private tree below scratch: an unchanged tree compares equal, a
    mode or link change does not, and a failed listing is an error."""
    base = Path(tempfile.mkdtemp(prefix="snapshot.", dir=scratch))
    root, empty = base / "root", base / "empty"
    for directory in (root, root / "dir", empty):
        directory.mkdir(mode=0o700)
        os.chmod(directory, 0o700)
    (root / "file").write_bytes(b"content")
    os.chmod(root / "file", 0o600)
    os.symlink("file", root / "link")
    first = tree(root)
    _require(sorted(first) == [".", "dir", "file", "link"], sorted(first))
    _require(tree(root) == first, "an unchanged tree differs")
    for label, path, changed, restored in (("root mode", root, 0o500, 0o700),
                                           ("child mode", root / "file", 0o400, 0o600)):
        os.chmod(path, changed)
        _require(tree(root) != first, f"a changed {label} compares equal")
        os.chmod(path, restored)
        _require(tree(root) == first, f"a restored {label} differs")
    (root / "link").unlink()
    os.symlink("dir", root / "link")
    _require(tree(root) != first, "a changed link target compares equal")

    def refused(path):
        raise PermissionError(f"injected: {path}")

    for snapshot in (tree, stat_tree):
        for target in (empty, root):
            try:
                snapshot(target, refused)
            except PermissionError:
                continue
            _require(False, f"{snapshot.__name__} of {target.name} passed a failed listing")
