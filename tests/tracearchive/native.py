"""Private work trees, tool custody, and complete subprocess evidence."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import tomllib

from archive import blob, decode, regular, require, Failure


ROOT = Path(__file__).resolve().parents[2]
VENDOR = ROOT / "vendor/raven"
PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
GATE = "examples/gate_controller"
RATE = "examples/rate_limiter"
GATE_SPEC = "specs/gate_controller_spec.qnt"
EXTRACTED = "specs/extracted/gate_controller.qnt"
RATE_SPEC = "specs/rate_limiter.qnt"
PROOF = "proofs/RateLimiter.lean"
HELPER = "tests/rl_mutate.py"
BINDINGS = f"{RATE}/lean_bindings.gen.odin"
RUNTIME = "lean-odin/runtime.c"
GATE_FILES = (
    f"{GATE}/gate_controller.odin",
    f"{GATE}/replay/main.odin",
    f"{GATE}/replay/gate_adapter.gen.odin",
    f"{GATE}/replay/gate_types.gen.odin",
    f"{GATE}/replay/raven.model.json",
    GATE_SPEC, EXTRACTED,
)
RATE_FILES = (
    f"{RATE}/verify_main.odin", f"{RATE}/rate_limiter.odin",
    f"{RATE}/rate_limiter_adapter.gen.odin", f"{RATE}/rate_limiter_types.gen.odin",
    f"{RATE}/raven.model.json", BINDINGS, RATE_SPEC, PROOF, HELPER, RUNTIME,
)


def write_json(path, value):
    with path.open("x", encoding="utf-8") as output:
        json.dump(value, output, indent=2, sort_keys=True)
        output.write("\n")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tool(name, search_path):
    located = shutil.which(name, path=search_path)
    require(located is not None and Path(located).is_absolute(), f"missing absolute tool {name}")
    path = Path(located).resolve(strict=True)
    require(path.is_file() and os.access(path, os.X_OK), f"not an executable: {path}")
    return path


class Result:
    def __init__(self, directory, info):
        self.directory = directory
        self.status = info["exit"]
        self.stdout = (directory / "stdout").read_bytes()
        self.stderr = (directory / "stderr").read_bytes()

    def text(self):
        return self.stdout.decode("utf-8") + self.stderr.decode("utf-8")


class Run:
    def __init__(self, odin_root):
        base = (ROOT / ".raven").resolve(strict=True)
        require(base.is_dir(), "prepare the checkout-owned .raven before running the archive check")
        self.evidence = Path(tempfile.mkdtemp(prefix="tracearchive.", dir=base))
        self.work = self.evidence / "work"
        self.work.mkdir()
        self.temp = None
        self.number = 0
        self.verdicts = []

        # Use only the coordinator's absolute tool search paths. Do not inherit
        # loader overrides, update modes, user config, or provider credentials.
        self.path = os.pathsep.join(p for p in os.get_exec_path() if Path(p).is_absolute())
        for name in ("home", "config", "cache", "data", "raven-builds", "compile-slots"):
            (self.work / name).mkdir()
        self.env = {
            "PATH": self.path,
            "HOME": str(self.work / "home"),
            "XDG_CONFIG_HOME": str(self.work / "config"),
            "XDG_CACHE_HOME": str(self.work / "cache"),
            "XDG_DATA_HOME": str(self.work / "data"),
            "RAVEN_BUILD_ROOT": str(self.work / "raven-builds"),
            "RAVEN_COMPILE_SLOT_DIR": str(self.work / "compile-slots"),
            "RAVEN_COMPILE_SLOTS": "1",
            "RAVEN_UPDATE": "0",
            "RAVEN_UPDATE_REGRESSION": "0",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_NO_LAZY_FETCH": "1",
            "GIT_TERMINAL_PROMPT": "0",
            "PYTHONDONTWRITEBYTECODE": "1",
            "LC_ALL": "C",
        }
        self.temp = Path(tempfile.mkdtemp(prefix="run.", dir=odin_root))
        self.env.update(dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(self.temp)))

    def command(self, label, argv, cwd=None, extra=None, expect=0):
        self.number += 1
        directory = self.evidence / f"{self.number:03d}-{label}"
        directory.mkdir()
        argv = list(map(str, argv))
        cwd = cwd or self.work
        env = dict(self.env, **(extra or {}))
        info = {"argv": argv, "cwd": str(cwd), "env": env, "timeout_seconds": 180,
                "stdout": str(directory / "stdout"), "stderr": str(directory / "stderr"),
                "exit": None, "timed_out": False}
        try:
            with (directory / "stdout").open("xb") as stdout, (directory / "stderr").open("xb") as stderr:
                # One synchronous, owned process group so a timeout also stops
                # compiler and shrink children before logs are judged.
                with subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                      stdout=stdout, stderr=stderr, process_group=0) as child:
                    try:
                        child.wait(timeout=info["timeout_seconds"])
                    except subprocess.TimeoutExpired:
                        info["timed_out"] = True
                        self.stop(child)
                    except BaseException:
                        self.stop(child)
                        raise
                    finally:
                        info["exit"] = child.returncode
        except OSError as error:
            info["spawn_error"] = str(error)
            raise Failure(f"{label}: {error}; logs at {directory}") from error
        finally:
            write_json(directory / "result.json", info)
        require(not info["timed_out"], f"{label}: timeout; logs at {directory}")
        require(expect is None or info["exit"] == expect,
                f"{label}: exit {info['exit']}, expected {expect}; logs at {directory}")
        return Result(directory, info)

    @staticmethod
    def stop(child):
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait()

    def configure(self):
        self.git = tool("git", self.path)
        self.odin = tool("odin", self.path)
        self.quint = tool("quint", self.path)
        self.lean = tool("lean", self.path)
        self.python = tool(sys.executable, self.path)
        self.raven = ROOT / "bin/raven"
        receipt = decode(regular(ROOT / "bin/.raven-bootstrap.json"))
        require(self.raven.resolve(strict=True) == self.raven and self.raven.is_file()
                and os.access(self.raven, os.X_OK), "missing checkout Raven executable")
        require(type(receipt) is dict and receipt.get("pin") == PIN and receipt.get("checkout") == str(ROOT)
                and receipt.get("executable") == digest(self.raven), "Raven executable does not match the pinned receipt")
        odin_version = self.command("odin-version", [self.odin, "version"]).text().strip()
        require(receipt.get("odin") == [str(self.odin), digest(self.odin), odin_version],
                "Odin does not match the Raven bootstrap receipt")
        # The native executable accepts these explicit overrides. PATH also
        # contains the same tools for any subordinate build commands.
        self.env.update(RAVEN_TOOL_ODIN=str(self.odin), RAVEN_TOOL_QUINT=str(self.quint),
                        RAVEN_TOOL_LEAN=str(self.lean), RAVEN_TOOL_PYTHON=str(self.python))
        versions = {}
        for name, executable, flag in (("lean", self.lean, "--version"), ("quint", self.quint, "--version"),
                                        ("python", self.python, "--version")):
            versions[name] = self.command(f"{name}-version", [executable, flag]).text().strip()
        self.lean_prefix = Path(self.command("lean-prefix", [self.lean, "--print-prefix"]).stdout.decode().strip())
        require(self.lean_prefix.is_absolute() and (self.lean_prefix / "lib/lean").is_dir(),
                "Lean reported an invalid sysroot")
        require(self.lean.samefile(self.lean_prefix / "bin/lean"), "Lean does not match its sysroot")
        # Mise may put only lean and lake on PATH; leanc is part of the same
        # toolchain release even when it is absent from the exposed binaries.
        self.leanc = tool(str(self.lean_prefix / "bin/leanc"), self.path)
        self.env["RAVEN_TOOL_LEANC"] = str(self.leanc)
        config = regular(ROOT / "mise.toml")
        pins = tomllib.loads(config.decode())["tools"]
        for name, key in (("lean", "github:leanprover/lean4"), ("quint", "github:quint-co/quint")):
            version = re.escape(pins[key]["version"])
            require(re.search(rf"(?<![0-9.])v?{version}(?![0-9.])", versions[name]),
                    f"{name} version does not match the checkout's tool pin")
        write_json(self.evidence / "tools.json", {
            "raven_pin": PIN, "raven_receipt": receipt, "versions": versions,
            "lean_prefix": str(self.lean_prefix), "mise_sha256": hashlib.sha256(config).hexdigest(),
            "tools": {str(path): digest(path)
                      for path in (self.git, self.odin, self.quint, self.lean, self.leanc, self.python, self.raven)},
        })

    def pinned_sources(self):
        require(VENDOR.resolve(strict=True) == VENDOR and VENDOR.is_dir(), "Raven vendor is not a physical directory")
        root = self.command("raven-worktree", [self.git, "rev-parse", "--show-toplevel"], VENDOR)
        require(root.stdout.decode().strip() == str(VENDOR), "Raven submodule is missing")
        link = self.command("raven-gitlink", [self.git, "ls-tree", "HEAD", "--", "vendor/raven"], ROOT)
        require(link.stdout.decode().strip() == f"160000 commit {PIN}\tvendor/raven", "Noko Raven gitlink drift")
        head = self.command("raven-head", [self.git, "rev-parse", "HEAD"], VENDOR)
        require(head.stdout.decode().strip() == PIN, "Raven vendor HEAD drift")
        listing = self.command("raven-input-tree", [self.git, "ls-tree", "-rz", PIN, "--",
                                                  *GATE_FILES, *RATE_FILES, "quint-odin"], VENDOR)
        entries = {}
        for item in listing.stdout.decode().split("\0"):
            if not item:
                continue
            metadata, name = item.split("\t", 1)
            mode, kind, object_id = metadata.split()
            path = Path(name)
            if name not in GATE_FILES + RATE_FILES and (
                    path.parent != Path("quint-odin") or path.suffix != ".odin" or name.endswith("_test.odin")):
                continue
            require(kind == "blob" and mode in ("100644", "100755") and name not in entries,
                    f"unexpected pinned source entry {name}")
            data = regular(VENDOR / path)
            require(blob(data) == object_id, f"pinned source drift {name}")
            entries[name] = data
        require(set(GATE_FILES + RATE_FILES) <= entries.keys(), "missing required pinned sources or mutation helper")
        self.quint_files = tuple(name for name in entries if Path(name).parent == Path("quint-odin"))
        require(self.quint_files, "no authenticated quint-odin sources")
        self.sources = entries
        write_json(self.evidence / "source-hashes.json",
                   {name: hashlib.sha256(data).hexdigest() for name, data in entries.items()})

    def tree(self, label, names):
        cwd = self.work / label
        cwd.mkdir()
        for name in sorted((*names, *self.quint_files)):
            target = cwd / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("xb") as output:
                output.write(self.sources[name])
        return cwd

    def finish(self, status, problem):
        # Keep all command logs. Retain witnesses separately from temporary
        # source trees and build products, which are useful on failure only.
        if status == 0:
            try:
                shutil.rmtree(self.work)
                if self.temp is not None:
                    shutil.rmtree(self.temp)
            except OSError as error:
                status, problem = 1, f"scratch cleanup failed: {error}"
        write_json(self.evidence / "summary.json", {
            "exit": status, "failure": problem, "commands": self.number, "verdicts": self.verdicts,
        })
        print(f"tracearchive evidence {self.evidence / 'summary.json'}", flush=True)
        return status
