"""Immutable formal attempts and their replaceable evidence indices."""
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile


def key(record):
    return hashlib.sha256(json.dumps(record, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def unique_object(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError(f"duplicate JSON key: {name}")
        result[name] = value
    return result


def read(path):
    return json.loads(path.read_text(), object_pairs_hook=unique_object)


def read_index(path):
    try:
        row = read(path)
        return row if isinstance(row, dict) else None
    except (OSError, ValueError):
        return None


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, row, replace=False):
    if replace:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
            pending = Path(stream.name)
            json.dump(row, stream, sort_keys=True, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        pending.replace(path)
    else:
        with path.open("x") as stream:
            json.dump(row, stream, sort_keys=True, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
    sync_dir(path.parent)


def regular(path):
    info = path.lstat()
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def describe(path):
    if not regular(path):
        raise ValueError(f"expected private regular evidence file: {path}")
    return {"path": str(path), "length": path.stat().st_size, "sha256": digest(path)}


def intact(record, parent):
    try:
        path = Path(record["path"])
        return path.parent == parent and path.parent.resolve() == parent and describe(path) == record
    except (TypeError, KeyError, ValueError, OSError):
        return False


def origin(index, folder, cache=None):
    """Validate an index before following its immutable attempt pointer."""
    ref = read_index(index)
    if ref is None:
        return None
    try:
        entry = ref["manifest"]
        path = Path(entry["path"])
        identity = (path, entry["sha256"], entry["length"])
        if cache is not None and identity in cache:
            return cache[identity]
        if path.parent.parent == folder and intact(entry, path.parent):
            result = read(path), path.parent
            if cache is not None:
                cache[identity] = result
            return result
    except (TypeError, KeyError, OSError, ValueError):
        pass
    return None
