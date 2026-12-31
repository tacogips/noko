"""Private work trees, tool custody, and complete subprocess evidence."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib

from archive import blob, decode, regular, require, Failure
from evidence import InputFiles, Receipts, Result, key_for, restore, write_json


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


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tool(name, search_path):
    located = shutil.which(name, path=search_path)
    require(located is not None and Path(located).is_absolute(), f"missing absolute tool {name}")
    path = Path(located).resolve(strict=True)
    require(path.is_file() and os.access(path, os.X_OK), f"not an executable: {path}")
    return path


def directory(path):
    require(path.is_dir() and path.resolve(strict=True) == path, f"unsafe archive directory: {path}")


class Run:
    def __init__(self, odin_root, root=ROOT):
        self.root = root
        self.temp = Path(tempfile.mkdtemp(prefix="run.", dir=odin_root))
        self.evidence = self.temp
        self.work = self.temp
        self.lease = None
        self.number = 0
        self.verdicts = []
        self.receipts_used = []
        self.staged = {}
        self.libraries = {}
        self.inputs = InputFiles()
        fresh = os.environ.get("RAVEN_VERIFY_FRESH", "")
        self.release = os.environ.get("ODIN_CHECK_RELEASE", "")
        self.fresh = fresh == "1" or any(
            os.environ.get(name, "").lower() in {"1", "true"} for name in ("CI", "GITHUB_ACTIONS")
        ) or self.release == "1"
        self.fresh_setting = fresh

        # Pass only tool paths and archive settings to subprocesses.
        self.path = os.pathsep.join(p for p in os.get_exec_path() if Path(p).is_absolute())
        self.env = {
            "PATH": self.path,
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
        self.env.update(dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(self.temp)))

    def prepare(self):
        require(self.fresh_setting in ("", "0", "1") and self.release in ("", "1"),
                "invalid formal freshness or Odin check mode")
        self.raven = self.root / "bin/raven"
        self.bootstrap = decode(regular(self.root / "bin/.raven-bootstrap.json"))
        require(self.raven.resolve(strict=True) == self.raven and self.raven.is_file()
                and os.access(self.raven, os.X_OK), "missing checkout Raven executable")
        require(type(self.bootstrap) is dict and self.bootstrap.get("pin") == PIN
                and self.bootstrap.get("checkout") == str(self.root)
                and self.bootstrap.get("executable") == digest(self.raven),
                "Raven executable does not match the pinned receipt")
        home_log = None
        output = os.environ.get("RAVEN_OUTPUT_DIR")
        if output is None or output == "":
            home = {name: os.environ[name] for name in ("HOME", "RAVEN_BUILD_ROOT", "XDG_CONFIG_HOME")
                    if name in os.environ}
            result = self.command("raven-home", [self.raven, "home"], self.root, home)
            home_log = result.directory
            output = result.stdout.decode().removesuffix("\n")
        base = Path(output)
        require(base.is_absolute() and not any(c in output for c in "\n\r\0") and ".." not in base.parts,
                "Raven reported an invalid output directory")
        base = base.resolve(strict=True)
        directory(base)
        # Absolute linker paths must be identical during compilation and every
        # subsequent loader probe. Only one foreground invocation can use this
        # checkout's work path. Attempts and their logs get independent names.
        store = base / ("tracearchive-v1-" + key_for(str(self.root))[:16])
        store.mkdir(mode=0o700, exist_ok=True)
        directory(store)
        attempts = store / "attempts"
        index = store / "receipts"
        for path in (attempts, index):
            path.mkdir(mode=0o700, exist_ok=True)
            directory(path)
        target = Path(tempfile.mkdtemp(prefix="tracearchive.", dir=attempts))
        if home_log is not None:
            destination = target / home_log.name
            destination.mkdir()
            for stream in ("stdout", "stderr"):
                shutil.copyfile(home_log / stream, destination / stream)
            info = decode(regular(home_log / "result.json"))
            write_json(destination / "result.json", dict(info, stdout=str(destination / "stdout"),
                                                         stderr=str(destination / "stderr")))
        self.evidence = target
        self.lease = os.open(store / "work.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        fcntl.flock(self.lease, fcntl.LOCK_EX)
        work = store / "work"
        require(not os.path.lexists(work), f"work from an interrupted archive invocation remains at {work}")
        work.mkdir(mode=0o700)
        self.work = work
        self.receipts = Receipts(index, attempts)
        for name, setting in (
            ("home", "HOME"), ("config", "XDG_CONFIG_HOME"), ("cache", "XDG_CACHE_HOME"),
            ("data", "XDG_DATA_HOME"), ("raven-builds", "RAVEN_BUILD_ROOT"),
            ("compile-slots", "RAVEN_COMPILE_SLOT_DIR"),
        ):
            dest = self.work / name
            dest.mkdir()
            self.env[setting] = str(dest)

    def command(self, label, argv, cwd=None, extra=None, expect=0):
        self.number += 1
        directory = self.evidence / f"{self.number:03d}-{label}"
        directory.mkdir()
        argv = list(map(str, argv))
        cwd = cwd or self.work
        env = dict(self.env, **(extra or {}))
        scratch = tempfile.mkdtemp(prefix="command.", dir=self.temp)
        for name in ("TMPDIR", "TMP", "TEMP"):
            if env[name] == str(self.temp):
                env[name] = scratch
        info = {"argv": argv, "cwd": str(cwd), "env": env, "timeout_seconds": 180,
                "stdout": str(directory / "stdout"), "stderr": str(directory / "stderr"), "stdin": "null",
                "started": time.time(), "exit": None, "timed_out": False,
                "cleanup": "incomplete"}
        stdout = stderr = b""
        try:
            # Capture both streams to EOF and reap the child before committing
            # evidence. A timeout also stops compiler and shrink descendants.
            with subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, process_group=0) as child:
                try:
                    stdout, stderr = child.communicate(timeout=info["timeout_seconds"])
                except subprocess.TimeoutExpired as error:
                    info["timed_out"] = True
                    stdout, stderr = error.output or b"", error.stderr or b""
                    self.stop(child)
                    stdout, stderr = child.communicate(timeout=5)
                except BaseException:
                    self.stop(child)
                    stdout, stderr = child.communicate(timeout=5)
                    raise
                finally:
                    info["exit"] = child.returncode
                info["cleanup"] = "complete"
        except (OSError, subprocess.TimeoutExpired) as error:
            info["spawn_error"] = str(error)
            raise Failure(f"{label}: {error}; logs at {directory}") from error
        finally:
            for name, data in (("stdout", stdout), ("stderr", stderr)):
                with (directory / name).open("xb") as stream:
                    stream.write(data)
            info["finished"] = time.time()
            write_json(directory / "result.json", info)
        require(not info["timed_out"], f"{label}: timeout; logs at {directory}")
        require(expect is None or info["exit"] == expect,
                f"{label}: exit {info['exit']}, expected {expect}; logs at {directory}")
        return Result(directory, info)

    def recorded(self, label, argv, cwd, *, kind, inputs=(), outputs=None, absent=(), missing_inputs=(),
                 extra=None, expect=0, validate=None):
        """Use a receipt only for identical inputs, and reapply the verdict on hits."""
        outputs = outputs or {}
        extra = extra or {}
        require(all(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", name)
                    and name not in {"result.json", "stdout", "stderr", "receipt.json"} for name in outputs),
                f"{label}: unsafe receipt artifact name")
        for output in (*outputs.values(), *absent):
            require(output.parent.resolve(strict=True) == output.parent and not os.path.lexists(output),
                    f"archive destination already exists or is unsafe: {output}")

        def describe():
            require(all(not os.path.lexists(path) for path in missing_inputs),
                    f"{label}: expected a missing input")
            if cwd in self.staged:
                expected = set(inputs)
                roots = {cwd / path.relative_to(cwd).parts[0] for path in expected}
                actual = {entry for root in roots for entry in root.rglob("*") if not entry.is_dir()}
                require(actual == expected and all(path.resolve(strict=True) == path for path in actual),
                        f"{label}: staged input inventory changed")
            environment = dict(self.env, **extra)
            # These three settings select an empty, interchangeable private
            # temporary directory. Keep the actual argv and environment in logs.
            for name in ("TMPDIR", "TMP", "TEMP"):
                if environment[name] == str(self.temp):
                    environment[name] = "<private-temp>"
            return {
                "schema": 1, "kind": kind, "pin": PIN,
                "argv": list(map(str, argv)), "cwd": str(cwd), "env": environment,
                "timeout_seconds": 180, "expected_exit": expect, "stdin": "null",
                "streams": ["stdout", "stderr"],
                "outputs": {name: str(path) for name, path in outputs.items()},
                "absent": list(map(str, absent)),
                "inputs": {str(path): self.inputs.file(path) for path in inputs},
                "missing_inputs": list(map(str, missing_inputs)),
                "toolchain": self.toolchain(kind, inputs),
            }

        def judge(result):
            require(expect is None or result.status == expect, f"{label}: unexpected exit; logs at {result.directory}")
            require(all(not os.path.lexists(path) for path in absent),
                    f"{label}: unexpected output; logs at {result.directory}")
            if validate is not None:
                validate(result)

        description = describe()
        key = key_for(description)
        hit = self.receipts.lookup(key, outputs) if not self.fresh else None
        if hit is not None:
            result, data, manifest = hit
            for name, path in outputs.items():
                restore(path, data[name], manifest[name]["mode"])
            judge(result)
            disposition = "reused"
        else:
            result = self.command(label, argv, cwd, extra, expect)
            judge(result)
            disposition = "executed"
        require(description == describe(), f"{label}: inputs drifted; logs at {result.directory}")
        if hit is None:
            self.receipts.publish(description, key, result, outputs)
        self.receipts_used.append({"command": label, "key": key, "disposition": disposition,
                                   "exit": result.status, "log": str(result.directory),
                                   "result": str(result.directory / "result.json"),
                                   "stdout": str(result.directory / "stdout"),
                                   "stderr": str(result.directory / "stderr")})
        return result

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
        receipt = self.bootstrap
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
        config = regular(self.root / "mise.toml")
        pins = tomllib.loads(config.decode())["tools"]
        for name, key in (("lean", "github:leanprover/lean4"), ("quint", "github:quint-co/quint")):
            version = re.escape(pins[key]["version"])
            require(re.search(rf"(?<![0-9.])v?{version}(?![0-9.])", versions[name]),
                    f"{name} version does not match the checkout's tool pin")
        self.versions = dict(versions, odin=odin_version)
        root = Path(self.command("odin-root", [self.odin, "root"]).stdout.decode().strip())
        require(root.is_absolute() and (root / "core").is_dir() and (root / "base").is_dir(),
                "Odin reported an invalid library root")
        self.odin_root = root
        self.compiler_tools = tuple(
            Path(path) for name in ("cc", "clang", "ld", "as", "ar", "xcrun", "xcode-select")
            if (path := shutil.which(name, path=self.path)) is not None
        )
        self.host = {"system": platform.system(), "release": platform.release(), "machine": platform.machine()}
        if sys.platform == "darwin":
            xcrun = tool("xcrun", self.path)
            sdk = Path(self.command("sdk-path", [xcrun, "--show-sdk-path"]).stdout.decode().strip())
            require(sdk.is_absolute() and sdk.is_dir(), "invalid selected SDK")
            sdk_version = self.command("sdk-version", [xcrun, "--show-sdk-version"]).text().strip()
            for name in ("clang", "ld"):
                executable = Path(self.command(f"sdk-{name}", [xcrun, "--find", name]).stdout.decode().strip())
                require(executable.is_absolute(), f"invalid SDK {name} path")
                self.compiler_tools += (executable,)
            settings = tuple(path for name in ("SDKSettings.json", "SDKSettings.plist")
                             if (path := sdk / name).is_file())
            require(settings, "missing SDK identity")
            self.compiler_tools += settings
            self.host.update(sdk=str(sdk), sdk_version=sdk_version)
        write_json(self.evidence / "tools.json", {
            "raven_pin": PIN, "raven_receipt": receipt, "versions": versions,
            "lean_prefix": str(self.lean_prefix), "mise_sha256": hashlib.sha256(config).hexdigest(),
            "tools": {str(path): digest(path)
                      for path in (self.git, self.odin, self.quint, self.lean, self.leanc, self.python, self.raven)},
        })

    def toolchain(self, kind, inputs):
        tools = {"raven": self.raven, "python": self.python}
        roots = []
        if kind == "codegen":
            tools["quint"] = self.quint
        if kind.startswith("lean-"):
            tools["lean"] = self.lean
            tools["leanc"] = self.leanc
            # Include the standard library's source, olean imports and link
            # objects. The private staged files cover all local import roots.
            roots.append(self.lean_prefix)
            tools.update({str(path): path for path in self.compiler_tools})
        if kind == "lean-build":
            tools["odin"] = self.odin
            roots.extend(self.odin_root / name for name in ("base", "core", "vendor")
                         if (self.odin_root / name).is_dir())
        if kind == "shrink" and any(path in self.libraries for path in inputs):
            roots.append(self.lean_prefix / "lib")
        identities = {name: {"path": str(path), **self.inputs.file(path)} for name, path in tools.items()}
        require(identities["raven"]["sha256"] == self.bootstrap["executable"],
                "Raven executable changed after bootstrap validation")
        return {
            "host": self.host,
            "versions": {name: version for name, version in self.versions.items() if name in tools},
            "tools": identities,
            "roots": {str(root): key_for(self.inputs.tree(root)) for root in roots},
            "driver": {path.name: self.inputs.file(path) for path in
                       (Path(__file__), Path(__file__).with_name("check.py"),
                        Path(__file__).with_name("evidence.py"), Path(__file__).with_name("diagnostics.py"),
                        Path(__file__).with_name("archive.py"))},
        }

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
        self.staged[cwd] = tuple(cwd / name for name in sorted((*names, *self.quint_files)))
        return cwd

    def finish(self, status, problem):
        try:
            if self.lease is not None and self.work != self.temp:
                if status == 0:
                    shutil.rmtree(self.work)
                else:
                    self.work.rename(self.evidence / "failed-work")
            if status == 0:
                shutil.rmtree(self.temp)
        except OSError as error:
            status, problem = 1, f"scratch cleanup failed: {error}"
        finally:
            if self.lease is not None:
                os.close(self.lease)
        write_json(self.evidence / "summary.json", {
            "exit": status, "failure": problem, "commands": self.number, "verdicts": self.verdicts,
            "receipts": self.receipts_used, "fresh": self.fresh,
        })
        print(f"tracearchive evidence {self.evidence / 'summary.json'}", flush=True)
        return status
