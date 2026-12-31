"""Private serial build plan for one social.sh invocation."""
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import stat
import subprocess
import sys
import tempfile


# Cover a superset of imports and embedded assets, including probe scripts.
# Scratch trees are excluded except the two prepared native dependencies.
TREES = ("odin", "tests", "vendor", "platform", "packaging", "docs", "src",
         "examples", "scripts", "proofs", "specs", "replay", "counter", "lean-odin")
PREPARED = ("vendor/hako/.raven/libhako_sqlite.a", "vendor/odin-http-client/.raven/tls")
SKIP = {".git", ".raven", ".riela", ".lake", "__pycache__", ".DS_Store"}


def file_identity(path):
    with path.open("rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"not a regular input: {path}")
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    after = path.stat()
    if _identity(info) != _identity(after):
        raise ValueError(f"input changed during read: {path}")
    return [*_identity(info), digest]


def _identity(info):
    return [info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns]


def executable(path):
    if not stat.S_ISREG(path.lstat().st_mode) or not os.access(path, os.X_OK):
        raise ValueError(f"not a regular executable: {path}")
    return file_identity(path)


def tree(path, ancestors=frozenset()):
    relative = str(path)
    link = os.readlink(path) if path.is_symlink() else None
    try:
        info = path.stat()
    except FileNotFoundError:
        # Track optional/missing entries too, including the destination of a
        # dangling link. Required prepared files are checked separately.
        yield [relative, link, "absent"]
        return
    if stat.S_ISDIR(info.st_mode):
        inode = (info.st_dev, info.st_ino)
        if inode in ancestors:
            raise ValueError(f"input tree cycle: {path}")
        yield [relative, link, inode]
        for child in sorted(path.iterdir()):
            if child.name not in SKIP:
                yield from tree(child, ancestors | {inode})
    else:
        yield [relative, link, file_identity(path)]


def capture(command):
    reply = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, check=True, timeout=30)
    return os.fsdecode(reply.stdout).strip()


def snapshot(odin, cli, worker):
    odin = Path(odin)
    odin_root = Path(capture([odin, "root"])).resolve(strict=True)
    paths = [*(Path(p) for p in (*TREES, *PREPARED)),
             *(odin_root / name for name in ("base", "core", "vendor"))]
    for item in PREPARED:
        Path(item).resolve(strict=True)
    values = [str(Path.cwd()), platform.system(), platform.machine(), platform.release(),
              sorted(os.environ.items()), str(odin.resolve(strict=True)), file_identity(odin),
              capture([odin, "version"]), str(odin_root), executable(cli), executable(worker)]
    if sys.platform == "darwin":
        xcrun = "/usr/bin/xcrun"
        sdk = Path(capture([xcrun, "--show-sdk-path"]))
        values.extend([str(sdk.resolve(strict=True)), capture([xcrun, "--show-sdk-version"])])
        paths.extend(sdk / name for name in ("SDKSettings.json", "SDKSettings.plist"))
        paths.extend(Path(capture([xcrun, "--find", tool])) for tool in ("clang", "ld"))
    digest = hashlib.sha256()
    digest.update(json.dumps(values).encode() + b"\n")
    for path in paths:
        for entry in tree(path):
            digest.update(json.dumps(entry).encode() + b"\n")
    return digest.hexdigest()


class Builds:
    def __init__(self, evidence, odin, cli, worker):
        self.evidence = evidence
        self.odin = odin
        self.cli = Path(cli)
        self.worker = Path(worker)
        self.plan = evidence / "build-plan.json"

    def inputs(self):
        return snapshot(self.odin, self.cli, self.worker)

    def read(self):
        return json.loads(self.plan.read_text())

    def write(self, plan):
        temp = self.plan.with_suffix(".tmp")
        temp.write_text(json.dumps(plan, indent=2) + "\n")
        temp.replace(self.plan)

    def register(self, label, recipe):
        if not re.fullmatch(r"[a-z0-9-]+", label):
            raise ValueError("invalid build label")
        plan = self.read() if self.plan.exists() else {"labels": {}, "builds": {}}
        if "inputs" in plan or any(arg.startswith("-out:") for arg in recipe):
            raise ValueError("late or invalid recipe")
        package = Path(recipe[1]).resolve(strict=True)
        key = hashlib.sha256(json.dumps([str(package), recipe]).encode()).hexdigest()
        previous = plan["labels"].setdefault(label, key)
        if previous != key:
            raise ValueError(f"conflicting recipes for {label}")
        plan["builds"].setdefault(key, {"producer": label, "recipe": recipe})
        self.write(plan)

    def seal(self):
        plan = self.read() if self.plan.exists() else {"labels": {}, "builds": {}}
        inputs = self.inputs()
        keys = {recipe: hashlib.sha256(f"{inputs}:{recipe}".encode()).hexdigest()
                for recipe in plan["builds"]}
        plan["labels"] = {label: keys[recipe] for label, recipe in plan["labels"].items()}
        plan["builds"] = {keys[recipe]: build for recipe, build in plan["builds"].items()}
        plan["inputs"] = inputs
        self.write(plan)

    def check(self, plan):
        if "invalid" in plan:
            raise ValueError("social build inputs already invalidated")
        try:
            if self.inputs() != plan["inputs"]:
                raise ValueError("social build input drift")
        except (OSError, ValueError, subprocess.SubprocessError):
            plan["invalid"] = True
            self.write(plan)
            raise

    def use(self, label, recipe):
        plan = self.read()
        build = plan["builds"][plan["labels"][label]]
        if build["recipe"] != recipe:
            raise ValueError(f"unplanned recipe for {label}")
        self.check(plan)
        output = self.evidence / "bin" / build["producer"]
        if "status" in build:
            if build["status"] != 0:
                return build["status"]
            self.check_output(plan, build)
        else:
            if self.produce(plan, build, output) != 0:
                return build["status"]
        print(output)
        return 0

    def check_output(self, plan, build):
        try:
            unchanged = executable(self.evidence / "bin" / build["producer"]) == build["output"]
        except (OSError, ValueError):
            unchanged = False
        if not unchanged:
            plan["invalid"] = True
            self.write(plan)
            raise ValueError(f"social executable drift: {build['producer']}")

    def produce(self, plan, build, output):
        label = build["producer"] + "-build"
        log = self.evidence / "logs" / (label + ".log")
        status = 1
        with log.open("x") as stream:
            try:
                with tempfile.TemporaryDirectory(prefix="produce.", dir=output.parent) as directory:
                    staged = Path(directory) / output.name
                    command = [self.odin, *build["recipe"], f"-out:{staged}"]
                    print(label, json.dumps(command), file=stream, flush=True)
                    done = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=stream,
                                          stderr=subprocess.STDOUT, timeout=1800)
                    if done.returncode:
                        status = done.returncode if done.returncode > 0 else 128 - done.returncode
                    else:
                        executable(staged)
                        staged.chmod(0o500)
                        self.check(plan)
                        if os.path.lexists(output):
                            raise ValueError(f"unexpected existing output: {output}")
                        staged.replace(output)
                        build["output"] = executable(output)
                        status = 0
            except (OSError, ValueError, subprocess.TimeoutExpired) as error:
                print(error, file=stream)
            print(f"\nExit status: {status}", file=stream)
        build["status"] = status
        self.write(plan)
        with (self.evidence / "commands.tsv").open("a", newline="") as receipt:
            csv.writer(receipt, delimiter="\t", lineterminator="\n").writerow([label, status, log])
        print(f"{label} exit={status} {log}", file=sys.stderr)
        return status

    def complete(self):
        plan = self.read()
        self.check(plan)
        for build in plan["builds"].values():
            if build.get("status") != 0:
                raise ValueError(f"build did not complete successfully: {build['producer']}")
            self.check_output(plan, build)


def main(argv):
    evidence, odin, cli, worker, action, *args = argv
    builds = Builds(Path(evidence), odin, cli, worker)
    if action == "register":
        builds.register(args[0], args[1:])
    elif action == "seal":
        builds.seal()
    elif action == "use":
        return builds.use(args[0], args[1:])
    elif action == "complete":
        builds.complete()
    else:
        raise ValueError("unknown build plan operation")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (KeyError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Social build plan: {error}", file=sys.stderr)
        sys.exit(1)
