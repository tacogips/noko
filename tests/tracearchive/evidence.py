"""Receipts for executed archive commands. The checkout work lock covers lookup and publication."""

import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tempfile

from archive import decode, Failure, regular, require


def write_json(path, value):
    with path.open("x", encoding="utf-8") as output:
        json.dump(value, output, indent=2, sort_keys=True)
        output.write("\n")


def key_for(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


class InputFiles:
    """Hash large toolchains once per file identity, rechecking membership and metadata."""

    def __init__(self):
        self.hashes = {}

    def file(self, path):
        resolved = path.resolve(strict=True)
        with os.fdopen(os.open(resolved, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            def identity():
                info = os.fstat(stream.fileno())
                require(stat.S_ISREG(info.st_mode), f"not a regular input: {path}")
                return (info.st_dev, info.st_ino, info.st_size, info.st_mode,
                        info.st_mtime_ns, info.st_ctime_ns)

            before = identity()
            if before not in self.hashes:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
                require(before == identity(), f"input changed while hashing: {path}")
                self.hashes[before] = digest
            return {"resolved": str(resolved), "size": before[2], "mode": stat.S_IMODE(before[3]),
                    "sha256": self.hashes[before]}

    def tree(self, root):
        files = {}

        def visit(directory, parents):
            resolved = directory.resolve(strict=True)
            require(resolved not in parents, f"cyclic input directory: {directory}")
            files[str(directory)] = {"directory": str(resolved)}
            for child in sorted(directory.iterdir()):
                if child.is_dir():
                    visit(child, parents | {resolved})
                else:
                    files[str(child)] = self.file(child)

        visit(root, set())
        return files


class Result:
    def __init__(self, directory, info, streams=None):
        self.directory = directory
        self.status = info["exit"]
        self.stdout, self.stderr = (streams if streams is not None else
                                    (regular(directory / "stdout"), regular(directory / "stderr")))

    def text(self):
        return self.stdout.decode("utf-8") + self.stderr.decode("utf-8")


def payload(data, mode):
    return {"size": len(data), "sha256": hashlib.sha256(data).hexdigest(), "mode": mode}


def product(path):
    data = regular(path)
    info = path.stat()
    require(info.st_nlink == 1, f"aliased evidence file: {path}")
    return data, payload(data, stat.S_IMODE(info.st_mode))


def restore(path, data, mode):
    with path.open("xb") as output:
        output.write(data)
    path.chmod(mode)
    require(product(path)[1] == payload(data, mode), f"restore differs: {path}")


def matches_command(info, inputs, directory):
    env = dict(info["env"])
    for name in ("TMPDIR", "TMP", "TEMP"):
        if inputs["env"][name] == "<private-temp>":
            scratch = Path(env[name])
            if not scratch.is_absolute() or not re.fullmatch(r"command\.[a-z0-9_]+", scratch.name):
                return False
            env[name] = "<private-temp>"
    return (env == inputs["env"]
            and all(info[name] == inputs[name] for name in ("argv", "cwd", "timeout_seconds", "stdin"))
            and all(info[stream] == str(directory / stream) for stream in ("stdout", "stderr"))
            and type(info["exit"]) is int
            and (inputs["expected_exit"] is None or info["exit"] == inputs["expected_exit"])
            and info["cleanup"] == "complete" and info["timed_out"] is False
            and "spawn_error" not in info)


class Receipts:
    def __init__(self, index, attempts):
        self.index = index
        self.attempts = attempts

    def lookup(self, key, outputs):
        try:
            marker = decode(regular(self.index / f"{key}.json"))
            require(isinstance(marker, dict) and set(marker) == {"attempt", "command", "receipt"},
                    "invalid receipt pointer")
            require(isinstance(marker["attempt"], str)
                    and re.fullmatch(r"tracearchive\.[a-z0-9_]+", marker["attempt"])
                    and isinstance(marker["command"], str)
                    and re.fullmatch(r"[0-9]+-[a-zA-Z0-9_.-]+", marker["command"]), "unsafe receipt origin")
            directory = self.attempts / marker["attempt"] / marker["command"]
            data, description = product(directory / "receipt.json")
            require(description == marker["receipt"], "damaged receipt")
            receipt = decode(data)
            require(receipt["key"] == key and key_for(receipt["inputs"]) == key, "receipt input mismatch")
            require(receipt["outputs"] == list(outputs), "receipt output set differs")
            files = ["result.json", "stdout", "stderr", *outputs]
            require(set(receipt["files"]) == set(files), "incomplete receipt inventory")
            contents = {}
            for name in files:
                contents[name], description = product(directory / name)
                require(description == receipt["files"][name], f"damaged receipt file: {name}")
            info = decode(contents["result.json"])
            require(info["exit"] == receipt["exit"] and matches_command(info, receipt["inputs"], directory),
                    "incomplete or mismatched command evidence")
            return Result(directory, info, (contents["stdout"], contents["stderr"])), contents, receipt["files"]
        except (Failure, OSError, ValueError, TypeError, KeyError):
            return None

    def publish(self, inputs, key, result, outputs):
        directory = result.directory
        info = decode(regular(directory / "result.json"))
        require(info["exit"] == result.status and matches_command(info, inputs, directory),
                f"incomplete or mismatched command evidence: {directory}")
        files = {}
        for name, path in outputs.items():
            data, description = product(path)
            restore(directory / name, data, description["mode"])
        for name, judged in (("stdout", result.stdout), ("stderr", result.stderr)):
            data, files[name] = product(directory / name)
            require(data == judged, f"log changed after judgment: {directory / name}")
        for name in ("result.json", *outputs):
            files[name] = product(directory / name)[1]
        write_json(directory / "receipt.json", {
            "key": key, "inputs": inputs, "exit": result.status,
            "outputs": list(outputs), "files": files,
        })
        marker = {"attempt": directory.parent.name, "command": directory.name,
                  "receipt": product(directory / "receipt.json")[1]}
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=self.index, delete=False) as pending:
            source = Path(pending.name)
            try:
                json.dump(marker, pending, sort_keys=True)
                pending.close()
                os.replace(source, self.index / f"{key}.json")
            finally:
                source.unlink(missing_ok=True)
