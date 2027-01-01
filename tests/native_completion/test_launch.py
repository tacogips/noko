"""Offline controls for the literal tasks and their foreground owner."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import tomllib
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
with patch.object(sys, "path", [str(ROOT / "scripts"), *sys.path]):
    import check_modes

SUITE = Path("tests/native_completion")
PYTHON = Path(sys.executable).resolve(strict=True)
SELECTOR = "NOKO_COMPLETION_APPROVAL_SHA256"
MODE = check_modes.VARIABLE
HEAD = "a" * 40
RAVEN_PIN = re.search(r'^INITIAL_REVISION = "([0-9a-f]{40})"$',
                      (ROOT / "scripts/raven-setup.py").read_text(), re.M)[1]
PREVIOUS_RAVEN_PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
QUERY_LABELS = ["raven-home", "raven-builds-path"]
SYSTEM = "/usr/bin:/bin"
ARM64 = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" + bytes(24)
CONTROLS = "verify:completion-controls"
CONTROL_FILES = (
    "test_launch.py",
    "social/test_social.py",
    "social/test_x_sandbox.py",
    "services/test_ordinary_services.py",
    "social/test_inventory.py",
)
TASKS = {
    "verify:completion-desktop": "desktop",
    "verify:completion-productivity": "productivity",
    "verify:completion-social": "social",
    "verify:completion-services": "services",
    "release:completion-rehearsal": "rehearsal",
}
PRIVATE_ENV = {"HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
               "XDG_CACHE_HOME", "TMPDIR", "TMP", "TEMP"}
CF_ENCODING = "__CF_USER_TEXT_ENCODING"
CF_POISON = "fixture-ambient-encoding-poison"


class TaskGraph(unittest.TestCase):
    def test_literal_standalone_tasks_and_release_route(self):
        config = tomllib.loads((ROOT / "mise.toml").read_text())
        tasks = config["tasks"]
        self.assertEqual(config["tools"]["python"], "3.13.18")
        self.assertEqual(config["tools"]["odin"], "dev-2026-12")
        for name, scope in TASKS.items():
            with self.subTest(task=name):
                self.assertEqual(tasks[name], {
                    "depends": ["build:noko-check", CONTROLS],
                    "run": [f"python -IB tests/native_completion/launch.py {scope}"],
                })
                self.assertEqual(tasks["test"]["depends"].count(name), int(scope != "rehearsal"))
                other_tasks = [task for task, details in tasks.items() if task != name
                               and "tests/native_completion/launch.py " + scope in str(details.get("run", ""))]
                self.assertEqual(other_tasks, [])
        self.assertEqual(tasks["test"]["depends"].count("verify:completion-journeys"), 1)
        self.assertEqual(tasks["verify:completion-journeys"]["run"], "sh tests/native_completion/check.sh")
        self.assertEqual(tasks["test:release"]["env"], {MODE: "1"})
        self.assertEqual(tasks["test:release"]["run"], "mise run test")
        self.assertEqual(tasks["build:noko-check"]["depends"],
                         ["builds:prepare", "build:hako-sqlite", "build:http-tls"])

    def test_shared_controls_have_one_task_owner(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        command = f"python -IB {SUITE / 'controls.py'}"
        self.assertEqual(tasks[CONTROLS]["run"], command)
        owners = [name for name, details in tasks.items()
                  if str(SUITE / "controls.py") in str(details.get("run", ""))]
        self.assertEqual(owners, [CONTROLS])
        for details in tasks.values():
            for file in CONTROL_FILES:
                self.assertNotIn(str(SUITE / file), str(details.get("run", "")))


class ControlLauncher(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.launcher = self.root / "controls.py"
        shutil.copyfile(ROOT / SUITE / self.launcher.name, self.launcher)
        self.home = self.root / "home"
        self.home.mkdir()
        for file in CONTROL_FILES:
            path = self.root / file
            path.parent.mkdir(exist_ok=True)
            path.write_text(
                "import unittest\n"
                "class Passing(unittest.TestCase):\n"
                "    def test_pass(self):\n"
                f"        print({file!r})\n"
            )

    def invoke(self):
        return subprocess.run([PYTHON, "-IB", self.launcher], cwd=self.root, text=True,
                              env={"HOME": str(self.home), "PATH": SYSTEM, "LC_ALL": "C",
                                   "PYTHONPATH": "/poison", "PYTHONOPTIMIZE": "2"},
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=15)

    def test_every_required_suite_runs_once(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual([line for line in result.stdout.splitlines() if line in CONTROL_FILES],
                         list(CONTROL_FILES))

    def test_missing_suite_refuses_before_running_any_fixture(self):
        missing = CONTROL_FILES[-1]
        (self.root / missing).unlink()
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(f"missing required control suite: {missing}", result.stdout)
        self.assertNotIn("Running ", result.stdout)

    def test_empty_failed_or_skipped_suite_refuses(self):
        fixture = self.root / CONTROL_FILES[0]
        case = "import unittest\nclass Broken(unittest.TestCase):\n    def test_break(self):\n"
        for source, diagnostic in (
            ("# no cases\n", "no control cases"),
            (case + "        self.fail('fixture failed')\n", "all 1 control cases must pass"),
            (case + "        self.skipTest('fixture skipped')\n", "all 1 control cases must pass"),
        ):
            with self.subTest(source=source):
                fixture.write_text(source)
                result = self.invoke()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(diagnostic, result.stdout)
                self.assertIn(str(fixture), result.stdout)


RECORDER = r'''
import json
import os
from pathlib import Path
import shutil
import sys
import time
import tomllib

def record(name, argv):
    data = json.dumps({"name": name, "argv": argv, "env": dict(os.environ),
                       "cwd": os.getcwd(), "optimized": sys.flags.optimize}).encode() + b"\n"
    fd = os.open(log, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    try:
        assert os.write(fd, data) == len(data)
    finally:
        os.close(fd)

kind, *args = sys.argv[1:]
fault = (root / "fault").read_text().strip()
if kind == "sandbox":
    assert args[:2] == ["-p", "(version 1) (allow default) (deny network*)"]
    command, *args = args[2:]
    if command == "/usr/bin/git":
        assert args[-3:] == ["rev-parse", "--verify", "HEAD"]
        print((root / "head").read_text().strip())
    else:
        if command == str(root / "bin/raven"):
            record("resolver-argv", [command, *args])
        os.execv(command, [command, *args])
elif kind == "resolver":
    record(kind, args)
    assert args in (["home", "--project", str(root)], ["builds", "path", "--project", str(root)])
    action = args[0]
    external = Path((root / "configured").read_text())
    slot = root / ".raven"
    if fault == "interrupt-query":
        (root / "ready").touch()
        time.sleep(20)
        (root / "orphan").touch()
    if action == "home":
        if fault == "resolve-receipt-drift":
            with (root / "bin/.raven-bootstrap.json").open("ab") as stream:
                stream.write(b" ")
        if fault == "config-drift":
            config = Path(os.environ["HOME"]) / ".config/raven/config.toml"
            config.write_bytes(config.read_bytes() + b"\n")
        if fault == "resolve-absent-drift":
            slot.symlink_to(external)
        if fault == "resolve-link-drift":
            target = os.readlink(slot)
            replacement = root / "replacement-slot"
            replacement.symlink_to(target)
            replacement.replace(slot)
        if fault == "noisy-query":
            sys.stdout.buffer.write(b"debug\n")
        if fault == "large-query-stderr":
            sys.stderr.buffer.write(b"e" * 200000)
        if fault == "home-failure":
            print("resolver refused home", file=sys.stderr)
            sys.exit(47)
        override = root / "query-reply"
        if override.exists():
            sys.stdout.buffer.write(override.read_bytes())
        else:
            print(slot.resolve(strict=True) if os.path.lexists(slot) else external)
    else:
        if fault == "policy-query-failure":
            print("resolver refused policy", file=sys.stderr)
            sys.exit(48)
        if not os.environ.get("RAVEN_BUILD_ROOT"):
            base = Path(os.environ.get("XDG_CONFIG_HOME") or Path(os.environ["HOME"]) / ".config")
            config = base / "raven/config.toml"
            if config.is_file():
                build = tomllib.loads(config.read_text(encoding="utf-8")).get("build", {})
                if not isinstance(build, dict):
                    sys.exit(49)
                if "build-dir" in build:
                    value = build["build-dir"]
                    if (not isinstance(value, str) or not value.strip() or
                            not Path(value).is_absolute() or ".." in Path(value).parts or "{" in value):
                        sys.exit(49)
        print(external)
elif kind == "scope":
    record(args[0], args[1:])
    if fault == "scope-failure":
        sys.exit(31)
    if fault == "ordinary-drift":
        worker = Path(args[-1])
        other = worker.with_name("replacement")
        shutil.copy2(worker, other)
        other.replace(worker)
    if fault == "pair-directory-drift":
        parent = Path(args[-1]).parent
        displaced = parent.with_name("displaced")
        parent.rename(displaced)
        parent.mkdir()
        for name in ("noko", "noko-storage"):
            (displaced / name).rename(parent / name)
    if fault == "prepared-mode-drift":
        Path(args[-1]).parent.chmod(0o700)
    if fault == "output-directory-drift":
        output = Path(os.environ["RAVEN_OUTPUT_DIR"]).parent
        output.rename(output.with_name("displaced-output"))
        output.mkdir()
        (output / "sentinel").write_text("untouched")
    if fault == "worker-bytes-drift":
        with Path(args[-1]).open("ab") as worker:
            worker.write(b"changed")
    if fault == "worker-link-drift":
        worker = Path(args[-1])
        os.link(worker, worker.with_name("hardlink"))
    if fault == "evidence-drift":
        evidence = Path(os.environ["RAVEN_OUTPUT_DIR"])
        evidence.rename(evidence.with_name("displaced-evidence"))
        evidence.symlink_to(root.parent / "decoy")
    if fault == "receipt-drift":
        receipt = Path(os.environ["RAVEN_OUTPUT_DIR"]) / "receipt.jsonl"
        receipt.rename(receipt.with_name("held-receipt.jsonl"))
        receipt.symlink_to(root.parent / "decoy/sentinel")
    if fault == "log-drift":
        log_path = Path(os.environ["RAVEN_OUTPUT_DIR"]) / (args[0] + ".log")
        log_path.rename(log_path.with_name("held-command.log"))
        log_path.symlink_to(root.parent / "decoy/sentinel")
    if fault == "cleanup-drift":
        scratch = Path(os.environ["HOME"]).parent
        scratch.rename(scratch.with_name("displaced-scratch"))
        scratch.symlink_to(root.parent / "decoy")
    if fault == "private-mode-drift":
        Path(os.environ["RAVEN_OUTPUT_DIR"]).chmod(0o755)
    if fault == "bin-mode-drift":
        binaries, = Path(os.environ["RAVEN_OUTPUT_DIR"]).glob("bin.*")
        binaries.chmod(0o755)
    if fault == "interrupt":
        (root / "ready").touch()
        time.sleep(20)
        (root / "orphan").touch()
elif kind == "build":
    record(kind, args)
    assert args[0] == "build"
    out = Path(args[-1].removeprefix("-out:"))
    out.write_bytes(image)
    out.chmod(0o700)
    if fault == "build-failure":
        sys.exit(32)
    if fault == "bad-image":
        out.write_text("not Mach-O")
    if fault == "pre-export-drift" and out.name == "sibling":
        home = Path(os.environ["RAVEN_OUTPUT_DIR"]).parent
        home.chmod(0o700)
elif kind == "export":
    record(kind, args)
    assert args.count("--") == 1
    child = args[args.index("--") + 1:]
    assert args[args.index("--stage-driver") + 1] == child[-1]
    assert Path(child[-1]).read_bytes() == image
    if fault == "original-driver-replaced":
        path = root / "coordinator inputs" / "reviewed driver"
        other = path.with_name("replacement")
        shutil.copy2(path, other)
        other.replace(path)
    if fault == "frozen-driver-drift":
        path = Path(child[-1])
        path.chmod(0o700)
        path.write_bytes(image + b"changed")
    if fault == "approval-replaced":
        path, = approval_directory.glob("*.json")
        other = path.with_name("replacement")
        shutil.copy2(path, other)
        other.replace(path)
    if fault == "head-changed":
        (root / "head").write_text("b" * 40)
    if fault == "export-slot-drift":
        (root / ".raven").symlink_to(Path((root / "configured").read_text()))
    if fault in ("export-failure", "source-tree-changed", "toolchain-tree-changed", "compiler-refused"):
        print("recording exporter rejected " + fault)
        sys.exit(33)
'''


CHECK_LAUNCH_ENV = '''
# Seed the owner after Python startup so the marker is definitely in its ambient env.
os.environ[cf_encoding] = cf_poison
popen = subprocess.Popen

def checked_popen(argv, **kwargs):
    env = kwargs["env"]
    assert os.environ[cf_encoding] == cf_poison
    assert kwargs["stdin"] == subprocess.DEVNULL
    assert kwargs["cwd"] == launch.ROOT
    assert kwargs["process_group"] == 0
    if kwargs["stdout"] == subprocess.PIPE:
        assert kwargs["stderr"] == subprocess.PIPE
        assert argv[:4] == [launch.SANDBOX, "-p", launch.OFFLINE, str(launch.ROOT / "bin/raven")]
        assert argv[4:] in (["home", "--project", str(launch.ROOT)],
                            ["builds", "path", "--project", str(launch.ROOT)])
        expected = {"HOME": placement_env["HOME"], "PATH": placement_env["PATH"], "LC_ALL": "C"}
        for key in ("XDG_CONFIG_HOME", "RAVEN_BUILD_ROOT"):
            if key in os.environ:
                expected[key] = os.environ[key]
        assert env == expected, (argv, env, expected)
        return popen(argv, **kwargs)
    assert kwargs["stderr"] == subprocess.STDOUT
    log = Path(kwargs["stdout"].name)
    label = log.stem
    if label in ("placement", "delivery-export"):
        expected = placement_env
    elif label == "check-modes":
        expected = {"PATH": placement_env["PATH"], "LC_ALL": "C"}
        if os.environ.get("ODIN_CHECK_RELEASE") == "1":
            expected["ODIN_CHECK_RELEASE"] = "1"
    else:
        scratch = Path(env["HOME"]).parent
        assert scratch.parent == placement and scratch.name.startswith("run."), scratch
        expected = {
            "HOME": str(scratch / "home"), "XDG_CONFIG_HOME": str(scratch / "config"),
            "XDG_DATA_HOME": str(scratch / "data"), "XDG_STATE_HOME": str(scratch / "state"),
            "XDG_CACHE_HOME": str(scratch / "cache"), "TMPDIR": str(scratch / "tmp"),
            "TMP": str(scratch / "tmp"), "TEMP": str(scratch / "tmp"),
            "PATH": scope_path, "LC_ALL": "C", "ODIN_BUILD_ROOT": str(placement.parent),
            "RAVEN_OUTPUT_DIR": str(log.parent),
        }
        if os.environ.get("ODIN_CHECK_RELEASE") == "1":
            expected["ODIN_CHECK_RELEASE"] = "1"
        if label in ("entry-head", "handoff-head", "exit-head"):
            expected.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                            GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0")
    assert env == expected, (label, env, expected)
    return popen(argv, **kwargs)

subprocess.Popen = checked_popen

record_fingerprints = launch.record_fingerprints
def checked_fingerprints(owner, checked, name):
    record_fingerprints(owner, checked, name)
    if name == "prepared" and (launch.ROOT / "fault").read_text() == "pre-dispatch-drift":
        checked[-1][0].path.chmod(0o500)
launch.record_fingerprints = checked_fingerprints

import launch_custody

protected = launch_custody.HeldDir.protected
def checked_protected(held, **kwargs):
    if ((launch.ROOT / "fault").read_text() == "wrong-output-owner"
            and held.path == launch.ROOT / ".raven"):
        geteuid = os.geteuid
        os.geteuid = lambda: held.info.st_uid + 1
        try:
            return protected(held, **kwargs)
        finally:
            os.geteuid = geteuid
    return protected(held, **kwargs)
launch_custody.HeldDir.protected = checked_protected

mkdir = os.mkdir
def checked_mkdir(path, mode=0o777, *, dir_fd=None):
    if (dir_fd is not None and str(path).startswith("completion-")
            and (launch.ROOT / "fault").read_text() == "nonprivate-fresh-evidence"):
        previous = os.umask(0o022)
        try:
            return mkdir(path, 0o755, dir_fd=dir_fd)
        finally:
            os.umask(previous)
    return mkdir(path, mode, dir_fd=dir_fd)
os.mkdir = checked_mkdir
'''


class LaunchFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve(strict=True)
        self.root = self.tmp / "test checkout"
        self.root.mkdir()
        self.suite = self.root / SUITE
        (self.suite / "services").mkdir(parents=True)
        scripts = self.root / "scripts"
        scripts.mkdir()
        shutil.copyfile(ROOT / "scripts/check-modes.sh", scripts / "check-modes.sh")
        shutil.copyfile(ROOT / "scripts/check_modes.py", scripts / "check_modes.py")
        for file in ("launch.py", "launch_custody.py"):
            shutil.copyfile(ROOT / SUITE / file, self.suite / file)
        self.scratch = self.tmp / "build root"
        self.placement = self.scratch / (self.root.name + "-" + sha256(os.fsencode(self.root)).hexdigest()[:12])
        self.approvals = self.placement / "approvals"
        self.approvals.mkdir(parents=True, mode=0o700)
        self.scratch.chmod(0o755)
        self.placement.chmod(0o700)
        self.home = self.tmp / "original home"
        self.home.mkdir()
        self.compiler = self.tmp / "compiler with spaces"
        self.placement_env = {"HOME": str(self.home), "ODIN_BUILD_ROOT": str(self.scratch),
                              "PATH": SYSTEM, "LC_ALL": "C"}
        self.scope_path = f"{PYTHON.parent}:{self.compiler}:{SYSTEM}"
        self.compiler.mkdir()
        for name in ("base", "core"):
            (self.compiler / name).mkdir()
        self.clt = self.tmp / "CLT"
        self.sdk = self.clt / "SDKs/MacOSX26.0.sdk"
        self.sdk.mkdir(parents=True)
        for name in ("SDKSettings.json", "SDKSettings.plist"):
            (self.sdk / name).touch()
        archive = self.root / "vendor/hako/lib/libhako_sqlite.a"
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"!<arch>\n")
        tls = self.root / "vendor/odin-http-client/odin/tls"
        tls.mkdir(parents=True)
        (tls / "fixture.odin").write_text("package fixture\n")
        self.driver = self.root / "coordinator inputs/reviewed driver"
        self.driver.parent.mkdir()
        self.driver.write_bytes(ARM64)
        self.driver.chmod(0o700)
        self.spec = {
            "HEAD40": HEAD, "ODIN_ROOT": str(self.compiler), "CLT_SDK": str(self.sdk),
            "DRIVER": str(self.driver), "DRIVER_SHA256": sha256(ARM64).hexdigest(),
            "SOURCE_SHA256": "c" * 64, "TOOLCHAIN_SHA256": "d" * 64,
        }
        (self.root / "head").write_text(HEAD)
        self.fault("")
        self.recording = self.tmp / "recording.jsonl"
        recorder = self.tmp / "record.py"
        recorder.write_text("from pathlib import Path\n"
                            f"root = Path({str(self.root)!r})\nlog = {str(self.recording)!r}\n"
                            f"approval_directory = Path({str(self.approvals)!r})\nimage = {ARM64!r}\n"
                            + RECORDER)
        # Shell wrappers avoid a shebang with a spaced executable path.
        from shlex import quote
        run = f'exec {quote(str(PYTHON))} -IB {quote(str(recorder))}'
        sandbox = self.tmp / "sandbox-exec"
        self.executable(sandbox, f'#!/bin/sh\n{run} sandbox "$@"\n')
        self.resolver = self.root / "bin/raven"
        self.resolver.parent.mkdir()
        self.executable(self.resolver, f'#!/bin/sh\n{run} resolver "$@"\n')
        self.bootstrap_receipt = self.resolver.with_name(".raven-bootstrap.json")
        self.bootstrap_receipt.write_text(json.dumps({
            "checkout": str(self.root), "pin": RAVEN_PIN,
            "executable": sha256(self.resolver.read_bytes()).hexdigest(),
            "large_recipe": "x" * 17000,
        }))
        self.executable(self.compiler / "odin", f'#!/bin/sh\n{run} build "$@"\n')
        for scope in ("desktop", "productivity", "social", "services"):
            (self.suite / f"{scope}.sh").write_text(f'{run} scope {scope} "$@"\n')
        (self.suite / "services/export.py").write_text(
            f'import runpy, sys\nsys.argv[1:1] = ["export"]\nrunpy.run_path({str(recorder)!r})\n')
        # Record the placement environment, then use the project's actual
        # placement code with the fixture checkout as __file__'s root.
        (scripts / "odin_paths.py").write_text(
            "import json, os\n"
            f'with open({str(self.recording)!r}, "a") as log:\n'
            '    log.write(json.dumps({"name": "placement", "env": dict(os.environ)}) + "\\n")\n'
            + (ROOT / "scripts/odin_paths.py").read_text())
        self.bootstrap = self.suite / "bootstrap.py"
        self.bootstrap.write_text(
            "from pathlib import Path\nimport sys\n"
            "import os, subprocess\n"
            "sys.path.insert(0, str(Path(__file__).parent))\n"
            "import launch\n"
            f"launch.CLT = Path({str(self.clt)!r})\nlaunch.SANDBOX = {str(sandbox)!r}\n"
            f"placement_env = {self.placement_env!r}\nplacement = Path({str(self.placement)!r})\n"
            f"scope_path = {self.scope_path!r}\ncf_encoding = {CF_ENCODING!r}\ncf_poison = {CF_POISON!r}\n"
            + CHECK_LAUNCH_ENV + "sys.exit(launch.main(sys.argv[1:]))\n")
        self.output = self.root / ".raven"
        self.external = self.tmp / "prepared builds" / "prepared output"
        (self.root / "configured").write_text(str(self.external))
        self.prepared = {}
        for mode in ("check", "bin"):
            directory = self.root / ".raven" / mode
            directory.mkdir(parents=True)
            for name in ("noko", "noko-storage"):
                path = directory / name
                self.executable(path, f"#!/bin/sh\n# {name} {mode}\nexit 71\n")
                self.prepared[path] = (path.stat().st_ino, path.read_bytes())
            directory.chmod(0o755)
        self.output.chmod(0o755)
        self.env = {"HOME": str(self.home), "ODIN_BUILD_ROOT": str(self.scratch),
                    "PATH": str(self.compiler) + ":" + SYSTEM, "PYTHONPATH": "/fake/import",
                    "PYTHONOPTIMIZE": "2", "BASH_ENV": "/poison", "ENV": "/poison",
                    "SDKROOT": "/wrong/sdk", "ODIN_ROOT": "/wrong/odin", "ODIN_TEST_NAMES": "one",
                    "NOKO_FAKE_CREDENTIAL": "synthetic", "HTTPS_PROXY": "http://synthetic.invalid"}

    def executable(self, path, source):
        path.write_text(source)
        path.chmod(0o700)

    def fault(self, name):
        (self.root / "fault").write_text(name)

    def pin(self, spec=None, *, raw=None):
        if raw is None:
            raw = json.dumps(self.spec if spec is None else spec).encode()
        digest = sha256(raw).hexdigest()
        path = self.approvals / (digest + ".json")
        path.write_bytes(raw)
        path.chmod(0o600)
        return digest, path

    def start_args(self, scope, *extra):
        return [PYTHON, "-IB", self.bootstrap, scope, *extra]

    def invoke(self, scope, *extra, **env):
        return subprocess.run(self.start_args(scope, *extra), cwd=self.root, env={**self.env, **env},
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=35)

    def records(self, name):
        if not self.recording.exists():
            return []
        return [event for event in map(json.loads, self.recording.read_text().splitlines())
                if event["name"] == name]

    def python_environment(self, clean_env):
        if sys.platform != "darwin":
            return clean_env
        # Match the fixture interpreter, startup flags, cwd and clean input env.
        probe = subprocess.run([PYTHON, "-IB", "-c", "import json, os; print(json.dumps(dict(os.environ)))"],
                               cwd=self.root, env=clean_env, capture_output=True, timeout=10, check=True)
        observed = json.loads(probe.stdout)
        value = observed[CF_ENCODING]
        self.assertNotEqual(value, CF_POISON)
        expected = {**clean_env, CF_ENCODING: value}
        self.assertEqual(observed, expected)
        return expected

    def receipt(self, scope, status, evidence=None):
        if evidence is None:
            evidence, = self.output.glob(f"completion-{scope}.*")
        records = [json.loads(line) for line in (evidence / "receipt.jsonl").read_text().splitlines()]
        self.assertEqual(records[-1], {"exit": status})
        finished = [event for event in records if "command" in event and "exit" in event]
        started = [event for event in records if "argv" in event]
        self.assertEqual([event["log"] for event in started], [event["log"] for event in finished])
        for event in finished:
            self.assertTrue(Path(event["log"]).is_file())
            self.assertIsInstance(event["exit"], int)
            if "stderr" in event:
                self.assertTrue(Path(event["stderr"]).is_file())
        self.assertEqual([event["command"] for event in started[:2]], QUERY_LABELS)
        self.assertEqual(stat.S_IMODE(evidence.stat().st_mode), 0o700)
        self.assertFalse(list(evidence.glob("bin.*")))
        self.assertFalse(list(self.placement.glob("run.*")))
        return started

    def unchanged_pair(self):
        for path, expected in self.prepared.items():
            self.assertEqual((path.stat().st_ino, path.read_bytes()), expected)

    def layout(self, kind):
        slot = self.root / ".raven"
        if self.output == slot:
            self.external.parent.mkdir()
            self.external.parent.chmod(0o755)
            slot.rename(self.external)
            self.prepared = {self.external / path.relative_to(slot): data
                             for path, data in self.prepared.items()}
            self.output = self.external
        if slot.is_symlink():
            slot.unlink()
        if kind != "absent":
            slot.symlink_to(os.path.relpath(self.output, self.root) if kind == "relative" else self.output)
        return slot

    def config(self, raw, base=None):
        path = (base or self.home / ".config") / "raven/config.toml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(raw)
        return path

    def assert_before_evidence(self, result, status=1):
        self.assertEqual(result.returncode, status, result.stdout)
        self.assertFalse(list(self.output.glob("completion-*")))
        for scope in (*TASKS.values(), "build", "export", "placement"):
            self.assertFalse(self.records(scope))

    def test_external_layouts_dispatch_the_physical_pair_for_every_scope(self):
        for layout, output_mode, pair_mode in (("relative", 0o755, 0o755),
                                               ("absolute", 0o750, 0o700),
                                               ("absent", 0o700, 0o750)):
            slot = self.layout(layout)
            before = (slot.lstat().st_ino, os.readlink(slot)) if slot.is_symlink() else None
            self.output.chmod(output_mode)
            for folder in ("check", "bin"):
                (self.output / folder).chmod(pair_mode)
            for scope in ("desktop", "productivity", "social", "services"):
                with self.subTest(layout=layout, scope=scope):
                    variables = {"RAVEN_RUN_DIR": "/poison", "RAVEN_TOOL_PYTHON": "/poison"}
                    if scope in ("desktop", "services"):
                        variables["RAVEN_OUTPUT_DIR"] = str(self.external)
                    if scope in ("desktop", "social"):
                        variables[MODE] = "1" if scope == "desktop" else ""
                    result = self.invoke(scope, **variables)
                    self.assertEqual(result.returncode, 0, result.stdout)
                    event = self.records(scope)[-1]
                    folder = "bin" if variables.get(MODE) == "1" else "check"
                    pair = self.output / folder
                    self.assertEqual(event["argv"], (["--ordinary"] if scope == "services" else [])
                                     + [str(pair / name) for name in ("noko", "noko-storage")])
                    evidence = Path(event["env"]["RAVEN_OUTPUT_DIR"])
                    self.assertEqual(evidence.parent, self.external)
                    starts = self.receipt(scope, 0, evidence)
                    self.assertEqual([row["command"] for row in starts],
                                     QUERY_LABELS + ["placement", "check-modes", "entry-head",
                                                     scope, "exit-head"])
                    self.assertEqual([row["argv"][3:] for row in starts[:2]], [
                        [str(self.resolver), "home", "--project", str(self.root)],
                        [str(self.resolver), "builds", "path", "--project", str(self.root)],
                    ])
                    self.assertEqual(self.records("resolver-argv")[-2]["argv"], starts[0]["argv"][3:])
                    self.assertEqual(self.records("resolver-argv")[-1]["argv"], starts[1]["argv"][3:])
                    for query in self.records("resolver")[-2:]:
                        self.assertEqual(query["cwd"], str(self.root))
                        expected = self.python_environment(
                            {"HOME": str(self.home), "PATH": SYSTEM, "LC_ALL": "C"})
                        self.assertEqual({k: v for k, v in query["env"].items()
                                          if k not in {"PWD", "SHLVL", "_"}}, expected)
                    self.assertEqual(stat.S_IMODE(pair.stat().st_mode), pair_mode)
                    self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), output_mode)
                    after = (slot.lstat().st_ino, os.readlink(slot)) if slot.is_symlink() else None
                    self.assertEqual(after, before)
                    self.assertEqual(os.path.lexists(slot), before is not None)
                    self.unchanged_pair()
        self.assertFalse(self.records("export"))
        self.assertFalse(self.records("build"))

    def test_local_policy_uses_frozen_xdg_home_and_checks_unused_destination(self):
        self.config(b'[build]\nbuild-dir="/explicit"\n')
        relocated = self.tmp / "relocated config"
        self.config(b'[build]\nother = "configured"\n', relocated)
        result = self.invoke("desktop", XDG_CONFIG_HOME=str(relocated))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.receipt("desktop", 0)
        self.assertFalse(self.external.parent.exists())
        result = self.invoke("social", XDG_CONFIG_HOME="")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(list(self.output.glob("completion-social.*")))
        self.assertFalse(self.records("social"))
        self.assertEqual([row["argv"][0] for row in self.records("resolver")], ["home", "builds"] * 2)

    def test_local_policy_refuses_ambiguity_drift_and_explicit_defaults(self):
        for raw in (b'build = "other"', b"build = [", b"\xff", b"[build]\nbuild-dir = 1",
                    b'[build]\nbuild-dir = ""', b'[build]\nbuild-dir = "relative"',
                    b'[build]\nbuild-dir = "/malformed/{bad}"',
                    f"[build]\nbuild-dir = {json.dumps(str(self.external))}".encode()):
            with self.subTest(config=raw):
                self.config(raw)
                self.assert_before_evidence(self.invoke("desktop"), 49 if raw in (
                    b'build = "other"', b"[build]\nbuild-dir = 1", b'[build]\nbuild-dir = ""',
                    b'[build]\nbuild-dir = "relative"', b'[build]\nbuild-dir = "/malformed/{bad}"'
                ) else 1)
        config = self.config(b"[build]\n")
        config.chmod(0o000)
        self.assert_before_evidence(self.invoke("desktop"))
        config.unlink()
        config.symlink_to(config.with_name("missing"))
        self.assert_before_evidence(self.invoke("desktop"))
        config.unlink()
        self.config(b"[build]\n")
        self.fault("config-drift")
        self.assert_before_evidence(self.invoke("desktop"))
        self.fault("policy-query-failure")
        self.assert_before_evidence(self.invoke("desktop"), 48)
        self.fault("")
        self.assert_before_evidence(self.invoke("desktop", RAVEN_BUILD_ROOT=str(self.external.parent)))

    def test_explicit_build_parent_takes_precedence_for_external_output(self):
        self.layout("absent")
        self.config(b"\xff")
        result = self.invoke("services", RAVEN_BUILD_ROOT=str(self.external.parent))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.receipt("services", 0)
        self.assertEqual([event["env"]["RAVEN_BUILD_ROOT"] for event in self.records("resolver")],
                         [str(self.external.parent)] * 2)
        self.assertNotIn("RAVEN_BUILD_ROOT", self.records("services")[0]["env"])
        self.assertFalse(os.path.lexists(self.root / ".raven"))

    def test_resolver_binding_refuses_stale_or_aliased_inputs_without_fallback(self):
        for directory in (self.compiler, self.output):
            self.executable(directory / "raven", "#!/bin/sh\nexit 61\n")
        raw = self.bootstrap_receipt.read_bytes()
        initial = json.loads(raw)
        for changes in ({"checkout": str(self.tmp)}, {"pin": "b" * 40},
                        {"executable": "a" * 64}):
            self.bootstrap_receipt.write_text(json.dumps({**initial, **changes}))
            self.assert_before_evidence(self.invoke("desktop"))
        self.bootstrap_receipt.write_bytes(b'{"pin":"duplicate",' + raw[1:])
        self.assert_before_evidence(self.invoke("desktop"))
        self.bootstrap_receipt.write_bytes(raw)
        for path in (self.bootstrap_receipt, self.resolver):
            moved = path.with_suffix(".moved")
            path.rename(moved)
            self.assert_before_evidence(self.invoke("desktop"))
            path.symlink_to(moved)
            self.assert_before_evidence(self.invoke("desktop"))
            path.unlink()
            os.link(moved, path)
            self.assert_before_evidence(self.invoke("desktop"))
            path.unlink()
            moved.rename(path)
        self.assertFalse(self.records("resolver"))
        self.fault("resolve-receipt-drift")
        self.assert_before_evidence(self.invoke("desktop"))
        self.assertEqual([row["argv"][0] for row in self.records("resolver")], ["home"])

    def test_resolver_rejects_previous_raven_pin_before_query(self):
        self.fault("policy-query-failure")
        self.assert_before_evidence(self.invoke("desktop"), 48)
        queries = self.records("resolver")
        self.assertEqual([row["argv"][0] for row in queries], ["home", "builds"])

        receipt = json.loads(self.bootstrap_receipt.read_bytes())
        self.bootstrap_receipt.write_text(json.dumps(dict(receipt, pin=PREVIOUS_RAVEN_PIN)))
        self.assert_before_evidence(self.invoke("desktop"))
        self.assertEqual(self.records("resolver"), queries)

    def test_resolver_refusals_leave_no_evidence_and_report_exact_status(self):
        self.layout("absent")
        for raw in (b"", b"\n", b"relative\n", b"/missing\n", b"/invalid\xff\n", b"/a\0b\n",
                    b"/a\rb\n", b"/a\tb\n", b"/a\nb\n", os.fsencode(self.external) + b"/.\n",
                    os.fsencode(self.external) + b"/../prepared output\n", os.fsencode(self.external)):
            with self.subTest(reply=raw):
                (self.root / "query-reply").write_bytes(raw)
                self.assert_before_evidence(self.invoke("desktop"))
        (self.root / "query-reply").unlink()
        self.fault("noisy-query")
        self.assert_before_evidence(self.invoke("desktop"))
        self.fault("home-failure")
        failed = self.invoke("desktop")
        self.assert_before_evidence(failed, 47)
        self.assertIn(b"exit=47", failed.stdout)
        self.assertIn(b"resolver refused home", failed.stdout)
        self.assertFalse(os.path.lexists(self.root / ".raven"))

    def test_large_stderr_is_drained_and_never_used_as_path_data(self):
        self.fault("large-query-stderr")
        result = self.invoke("desktop")
        self.assertEqual(result.returncode, 0, result.stdout)
        query, *_ = self.receipt("desktop", 0)
        self.assertEqual(Path(query["stderr"]).read_bytes(), b"e" * 200000)
        self.assertEqual(Path(query["log"]).read_bytes(), os.fsencode(self.output) + b"\n")

    def test_assertion_decoys_and_indirect_links_cannot_supply_executables(self):
        slot = self.layout("relative")
        decoy = self.tmp / "decoy output"
        shutil.copytree(self.output, decoy)
        self.executable(decoy / "raven", "#!/bin/sh\nexit 61\n")
        self.executable(self.compiler / "raven", "#!/bin/sh\nexit 62\n")
        for value in ("", "relative", str(slot), str(decoy), str(self.output / "check")):
            self.assert_before_evidence(self.invoke("desktop", RAVEN_OUTPUT_DIR=value))
        for target in (decoy, self.tmp / "missing", slot):
            slot.unlink()
            slot.symlink_to(target)
            self.assertNotEqual(self.invoke("desktop").returncode, 0)
        slot.unlink()
        indirect = self.tmp / "indirect"
        indirect.symlink_to(self.output)
        slot.symlink_to(indirect)
        self.assert_before_evidence(self.invoke("desktop"))
        self.assertFalse(list(decoy.glob("completion-*")))
        self.assertEqual(len(self.records("desktop")), 0)

    def test_symlink_and_absence_snapshots_reject_changes_during_lookup(self):
        for layout, fault in (("relative", "resolve-link-drift"), ("absent", "resolve-absent-drift")):
            with self.subTest(layout=layout):
                self.layout(layout)
                self.fault(fault)
                self.assert_before_evidence(self.invoke("desktop"))

    def test_mode_shell_replies_are_exact(self):
        script = self.root / "scripts/check-modes.sh"
        source = script.read_text()
        with patch.dict(os.environ, {MODE: "1"}, clear=True):
            wrong_mode_path = check_modes.noko().relative_to(ROOT)
        for extra in (f"check_noko={wrong_mode_path}", "check_tool=speed",
                      "check_noko=.raven/check/../check/noko", "printf '\\n'"):
            with self.subTest(extra=extra):
                script.write_text(source + "\n" + extra + "\n")
                self.assertNotEqual(self.invoke("desktop").returncode, 0)
        self.assertFalse(self.records("desktop"))

    def test_unsafe_prepared_modes_and_ancestors_are_refused(self):
        self.layout("relative")
        for target in (self.output, self.output / "check"):
            for mode in (0o655, 0o775, 0o757):
                with self.subTest(target=target, mode=mode):
                    target.chmod(mode)
                    self.assertNotEqual(self.invoke("desktop").returncode, 0)
                    self.assertEqual(stat.S_IMODE(target.stat().st_mode), mode)
            target.chmod(0o755)
        self.output.parent.chmod(0o777)
        self.assertNotEqual(self.invoke("desktop").returncode, 0)
        self.assertFalse(self.records("desktop"))

    def test_prepared_root_with_extended_acl_is_refused(self):
        if sys.platform != "darwin":
            return
        import pwd

        self.layout("relative")
        account = pwd.getpwuid(os.geteuid()).pw_name
        subprocess.run(["/bin/chmod", "+a", f"user:{account} allow list", self.output], check=True)
        try:
            self.assert_before_evidence(self.invoke("desktop"))
        finally:
            subprocess.run(["/bin/chmod", "-N", self.output], check=True)

    def test_wrong_owner_and_nonprivate_fresh_evidence_refuse_before_placement(self):
        self.fault("wrong-output-owner")
        self.assert_before_evidence(self.invoke("desktop"))
        self.fault("nonprivate-fresh-evidence")
        result = self.invoke("desktop")
        self.assertEqual(result.returncode, 1, result.stdout)
        evidence, = self.output.glob("completion-desktop.*")
        self.assertEqual(stat.S_IMODE(evidence.stat().st_mode), 0o755)
        self.assertFalse((evidence / "receipt.jsonl").exists())
        self.assertFalse(self.records("placement"))
        self.assertFalse(self.records("desktop"))

    def test_ordinary_return_rechecks_mode_parent_even_if_both_inodes_survive(self):
        self.layout("relative")
        self.fault("pair-directory-drift")
        digest, _ = self.pin()
        result = self.invoke("services", **{MODE: "1", SELECTOR: digest})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(len(self.records("services")), 1)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))
        self.unchanged_pair()
        self.receipt("services", 1)

    def test_binding_drift_stops_handoffs_and_preserves_held_failure_logs(self):
        self.layout("relative")
        decoy = self.tmp / "decoy"
        decoy.mkdir()
        sentinel = decoy / "sentinel"
        sentinel.write_text("untouched")
        digest, _ = self.pin()
        folder = self.output / "bin"
        worker = folder / "noko-storage"
        for fault in ("pre-dispatch-drift", "prepared-mode-drift", "worker-bytes-drift",
                      "worker-link-drift", "private-mode-drift", "bin-mode-drift",
                      "cleanup-drift", "log-drift", "receipt-drift", "evidence-drift",
                      "output-directory-drift"):
            with self.subTest(fault=fault):
                self.fault(fault)
                before = set(self.output.glob("completion-services.*"))
                count = len(self.records("services"))
                result = self.invoke("services", **{MODE: "1", SELECTOR: digest})
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertEqual(len(self.records("services")) - count, int(fault != "pre-dispatch-drift"))
                self.assertFalse(self.records("build"))
                self.assertFalse(self.records("export"))
                self.assertEqual(sentinel.read_text(), "untouched")
                if fault in ("receipt-drift", "evidence-drift", "output-directory-drift"):
                    self.assertNotIn(b"Complete receipt", result.stdout)
                if fault == "output-directory-drift":
                    displaced = self.output.with_name("displaced-output")
                    self.assertEqual((self.output / "sentinel").read_text(), "untouched")
                    evidence = next(path for path in displaced.glob("completion-services.*")
                                    if self.output / path.name not in before)
                elif fault == "evidence-drift":
                    evidence = self.output / "displaced-evidence"
                else:
                    evidence, = set(self.output.glob("completion-services.*")) - before
                receipt = evidence / ("held-receipt.jsonl" if fault == "receipt-drift" else "receipt.jsonl")
                events = list(map(json.loads, receipt.read_text().splitlines()))
                self.assertEqual(events[-1], {"exit": 1})
                if fault == "pre-dispatch-drift":
                    worker.chmod(0o700)
                elif fault == "prepared-mode-drift":
                    folder.chmod(0o755)
                elif fault == "worker-bytes-drift":
                    worker.write_bytes(self.prepared[worker][1])
                elif fault == "worker-link-drift":
                    worker.with_name("hardlink").unlink()

    def test_drift_after_second_build_blocks_export(self):
        self.layout("absent")
        self.fault("pre-export-drift")
        digest, _ = self.pin()
        result = self.invoke("rehearsal", **{SELECTOR: digest})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(len(self.records("build")), 2)
        self.assertFalse(self.records("export"))
        self.assertFalse(os.path.lexists(self.root / ".raven"))
        self.receipt("rehearsal", 1)

    def test_absent_slot_appearing_during_export_prevents_success(self):
        self.layout("absent")
        self.fault("export-slot-drift")
        digest, _ = self.pin()
        result = self.invoke("rehearsal", **{SELECTOR: digest})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(len(self.records("export")), 1)
        self.assertNotIn(b"Complete receipt", result.stdout)
        labels = [row["command"] for row in self.receipt("rehearsal", 1)]
        self.assertNotIn("exit-head", labels)

    def test_all_ordinary_tasks_scrub_inputs_and_services_never_opens_approval(self):
        for scope in ("desktop", "productivity", "social", "services"):
            with self.subTest(scope=scope):
                result = self.invoke(scope, **{SELECTOR: "discard even malformed"})
                self.assertEqual(result.returncode, 0, result.stdout)
                scope_event, = self.records(scope)
                with patch.dict(os.environ, {}, clear=True):
                    cli = self.root / check_modes.noko().relative_to(ROOT)
                pair = [cli, cli.with_name("noko-storage")]
                self.assertEqual(scope_event["argv"], (["--ordinary"] if scope == "services" else [])
                                 + [str(item) for item in pair])
                env = scope_event["env"]
                keys = PRIVATE_ENV | {"PATH", "LC_ALL", "ODIN_BUILD_ROOT", "RAVEN_OUTPUT_DIR"}
                expected = self.python_environment({key: env[key] for key in keys})
                self.assertEqual({key: value for key, value in env.items() if key not in {"PWD", "SHLVL", "_"}},
                                 expected)
                self.assertEqual(env["PATH"], self.scope_path)
                self.assertEqual(env["LC_ALL"], "C")
                self.assertEqual(env["ODIN_BUILD_ROOT"], str(self.scratch))
                self.assertEqual(env["TMP"], env["TMPDIR"])
                self.assertEqual(env["TEMP"], env["TMPDIR"])
                self.assertEqual(Path(env["HOME"]).parent.parent, self.placement)
                self.assertEqual(scope_event["cwd"], str(self.root))
                self.assertEqual(scope_event["optimized"], 0)
                self.receipt(scope, 0)
        self.assertFalse(self.records("export"))
        self.assertFalse(self.records("build"))
        self.unchanged_pair()

    def test_release_services_and_rehearsal_have_exactly_one_frozen_export(self):
        digest, _ = self.pin()
        with patch.dict(os.environ, {MODE: "1"}, clear=True):
            release_cli = self.root / check_modes.noko().relative_to(ROOT)
        for scope, mode in (("services", "1"), ("rehearsal", "")):
            with self.subTest(scope=scope):
                with patch.dict(os.environ, {MODE: mode}, clear=True):
                    expected_flag = check_modes.tool()
                result = self.invoke(scope, **{SELECTOR: digest, MODE: mode})
                self.assertEqual(result.returncode, 0, result.stdout)
                launched = self.receipt(scope, 0)
                labels = [entry["command"] for entry in launched]
                self.assertEqual(labels, QUERY_LABELS + ["placement", "check-modes", "entry-head"]
                                 + (["services"] if scope == "services" else [])
                                 + ["command-build", "sibling-build", "handoff-head",
                                    "delivery-export", "exit-head"])
                event = self.records("export")[-1]
                argv = event["argv"]
                work, command, sibling, frozen = argv[-4:]
                self.assertEqual(Path(work).parent.parent, self.placement)
                self.assertEqual(Path(command).parent, Path(frozen).parent)
                self.assertEqual(Path(sibling).parent, Path(frozen).parent)
                self.assertEqual(Path(frozen).name, "stage-driver")
                self.assertNotEqual(Path(frozen), self.driver)
                self.assertEqual(argv, [
                    "--revision", HEAD, "--odin-root", str(self.compiler), "--sdk", str(self.sdk),
                    "--stage-driver", frozen, "--stage-driver-digest", self.spec["DRIVER_SHA256"],
                    "--source-digest", self.spec["SOURCE_SHA256"],
                    "--toolchain-digest", self.spec["TOOLCHAIN_SHA256"], "--",
                    str(PYTHON), "-IB", str(SUITE / "services/delivery.py"), work, command, sibling, frozen,
                ])
                expected = self.python_environment(self.placement_env)
                self.assertEqual(event["env"], expected)
                self.assertEqual(self.records("placement")[-1]["env"], expected)
                self.assertEqual(event["cwd"], str(self.root))
                self.assertEqual(event["optimized"], 0)
                for build, package, output in zip(self.records("build")[-2:],
                        ("odin/cmd/noko-desktop-delivery", "tests/desktop_delivery/command/sibling"),
                        (command, sibling)):
                    self.assertEqual(build["argv"], [
                        "build", package, expected_flag,
                        "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                        "-custom-attribute:raven_checked,raven_wrap", "-out:" + output,
                    ])
                    self.assertNotIn(SELECTOR, build["env"])
        services, = self.records("services")
        self.assertEqual(services["argv"],
                         ["--ordinary", str(release_cli), str(release_cli.with_name("noko-storage"))])
        self.assertEqual(services["env"][MODE], "1")
        self.assertEqual(len(self.records("export")), 2)
        self.assertEqual(len(self.records("build")), 4)
        self.unchanged_pair()

    def test_entry_rejects_filters_ambient_approval_and_bad_mode_before_children(self):
        with patch.dict(os.environ, {MODE: "1"}, clear=True):
            release_label = check_modes.last()
        for value in (release_label, "0"):
            with self.subTest(mode=value), patch.dict(os.environ, {MODE: value}, clear=True):
                with self.assertRaises(SystemExit) as rejected:
                    check_modes.release()
                self.assertEqual(rejected.exception.code, 2)
                result = self.invoke("social", **{MODE: value})
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(b"ODIN_CHECK_RELEASE must be 1, or unset or empty", result.stdout)
        for key, value in (("NOKO_SOCIAL_CASES", ""), ("NOKO_SOCIAL_CASES", "x-probe"),
                           ("NOKO_DELIVERY_SOURCE", ""), ("NOKO_COMPLETION_OTHER", "")):
            with self.subTest(key=key, value=value):
                self.assertNotEqual(self.invoke("social", **{key: value}).returncode, 0)
        self.assertNotEqual(self.invoke("services", "--observe").returncode, 0)
        self.assertNotEqual(self.invoke("services", **{MODE: "1"}).returncode, 0)
        self.assertNotEqual(self.invoke("rehearsal").returncode, 0)
        self.assertFalse(self.recording.exists())

    def test_wrong_python_and_missing_odin_refuse_without_fallback(self):
        runner = self.suite / "wrong_python.py"
        runner.write_text("import runpy, sys\nsys.version_info = (3, 13, 17)\n"
                          f"runpy.run_path({str(self.bootstrap)!r})\n")
        result = subprocess.run([PYTHON, "-IB", runner, "desktop"], cwd=self.root, env=self.env,
                                capture_output=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"Python 3.13.18", result.stderr)
        self.assertNotEqual(self.invoke("desktop", PATH=str(self.tmp / "missing")).returncode, 0)
        self.assertFalse(self.recording.exists())

    def test_missing_and_aliased_prepared_worker_refuse_before_scope(self):
        worker = self.root / ".raven/check/noko-storage"
        worker.unlink()
        self.assertNotEqual(self.invoke("desktop").returncode, 0)
        worker.symlink_to(worker.with_name("noko"))
        self.assertNotEqual(self.invoke("desktop").returncode, 0)
        worker.unlink()
        os.link(worker.with_name("noko"), worker)
        self.assertNotEqual(self.invoke("desktop").returncode, 0)
        self.assertFalse(self.records("desktop"))

    def test_all_manifest_fields_and_path_custody_are_mandatory(self):
        for key in self.spec:
            with self.subTest(missing=key):
                spec = {name: value for name, value in self.spec.items() if name != key}
                digest, _ = self.pin(spec)
                self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        for value in ("f" * 64, "0" * 64, "a" * 63, "A" * 64, "../rehearsal"):
            self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: value}).returncode, 0)
        for spec in ({**self.spec, "EXTRA": "x"}, {**self.spec, "CLT_SDK": None},
                     {**self.spec, "CLT_SDK": str(self.sdk) + "/."},
                     {**self.spec, "HEAD40": "b" * 40}, {**self.spec, "ODIN_ROOT": str(self.clt)},
                     {**self.spec, "DRIVER": str(self.driver) + "\n"}):
            digest, _ = self.pin(spec)
            self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        raw = json.dumps(self.spec).encode()
        for invalid in (b'{"HEAD40":"x",' + raw[1:], raw + b"\xff", raw + b"\n{}"):
            digest, _ = self.pin(raw=invalid)
            self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        digest, approved = self.pin()
        approved.chmod(0o640)
        self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        approved.chmod(0o600)
        alias = approved.with_suffix(".held")
        approved.rename(alias)
        approved.symlink_to(alias)
        self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        approved.unlink()
        alias.rename(approved)
        self.approvals.chmod(0o750)
        self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        self.approvals.chmod(0o700)
        self.driver.write_bytes(ARM64 + b"unexpected")
        self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        approved.write_bytes(raw + b" ")
        self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))

    def test_rehearsal_refuses_missing_prepared_hako_or_tls(self):
        digest, _ = self.pin()
        for path in (self.root / "vendor/hako/lib/libhako_sqlite.a",
                     self.root / "vendor/odin-http-client/odin/tls/fixture.odin"):
            raw = path.read_bytes()
            path.unlink()
            self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
            path.write_bytes(raw)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))

    def test_rehearsal_refuses_retired_hako_archive(self):
        digest, _ = self.pin()
        archive = self.root / "vendor/hako/lib/libhako_sqlite.a"
        retired = self.root / "vendor/hako/.raven/libhako_sqlite.a"
        retired.parent.mkdir()
        archive.rename(retired)
        result = self.invoke("rehearsal", **{SELECTOR: digest})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(os.fsencode(archive), result.stdout)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))

    def test_rehearsal_refuses_retired_tls(self):
        digest, _ = self.pin()
        tls = self.root / "vendor/odin-http-client/odin/tls"
        retired = self.root / "vendor/odin-http-client/.raven/tls"
        retired.parent.mkdir()
        tls.rename(retired)
        result = self.invoke("rehearsal", **{SELECTOR: digest})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(os.fsencode(tls), result.stdout)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))

    def test_ordinary_failure_or_identity_drift_stops_release(self):
        digest, _ = self.pin()
        for fault, status in (("scope-failure", 31), ("ordinary-drift", 1)):
            self.fault(fault)
            result = self.invoke("services", **{SELECTOR: digest, MODE: "1"})
            self.assertEqual(result.returncode, status, result.stdout)
        self.assertFalse(self.records("build"))
        self.assertFalse(self.records("export"))
        self.assertFalse(list(self.placement.glob("run.*")))

    def test_export_failures_and_postchecks_cannot_become_success(self):
        for fault in ("build-failure", "bad-image", "export-failure", "source-tree-changed",
                      "toolchain-tree-changed", "compiler-refused", "frozen-driver-drift",
                      "original-driver-replaced", "approval-replaced", "head-changed"):
            with self.subTest(fault=fault):
                (self.root / "head").write_text(HEAD)
                digest, _ = self.pin()
                self.fault(fault)
                before = len(self.records("export"))
                status = 32 if fault == "build-failure" else 33 if fault in (
                    "export-failure", "source-tree-changed", "toolchain-tree-changed", "compiler-refused") else 1
                result = self.invoke("rehearsal", **{SELECTOR: digest})
                self.assertEqual(result.returncode, status, result.stdout)
                self.assertEqual(len(self.records("export")) - before, int(fault not in (
                    "build-failure", "bad-image")))
                self.assertFalse(list(self.placement.glob("run.*")))
        self.fault("")
        (self.root / "head").write_text(HEAD)
        self.assertEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
        self.unchanged_pair()

    def test_two_owners_build_once_each_with_disjoint_outputs(self):
        digest, _ = self.pin()
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = [pool.submit(self.invoke, "rehearsal", **{SELECTOR: digest}) for _ in range(2)]
            for future in results:
                result = future.result()
                self.assertEqual(result.returncode, 0, result.stdout)
        first, second = self.records("export")
        self.assertNotEqual(Path(first["argv"][-1]).parent, Path(second["argv"][-1]).parent)
        self.assertNotEqual(first["argv"][-4], second["argv"][-4])
        builds = self.records("build")
        for export in (first, second):
            outputs = export["argv"][-3:-1]
            self.assertEqual([build["argv"][-1] for build in builds if build["argv"][-1][5:] in outputs],
                             ["-out:" + item for item in outputs])
        self.assertFalse(list(self.placement.glob("run.*")))
        self.unchanged_pair()

    def test_concurrent_external_owners_keep_the_absent_slot_and_disjoint_receipts(self):
        slot = self.layout("absent")
        with ThreadPoolExecutor(max_workers=2) as pool:
            owners = [pool.submit(self.invoke, "desktop") for _ in range(2)]
            for future in owners:
                result = future.result()
                self.assertEqual(result.returncode, 0, result.stdout)
        evidence = [Path(row["env"]["RAVEN_OUTPUT_DIR"]) for row in self.records("desktop")]
        self.assertEqual(len(set(evidence)), 2)
        for path in evidence:
            self.assertEqual(path.parent, self.external)
            self.receipt("desktop", 0, path)
        self.assertFalse(os.path.lexists(slot))
        self.unchanged_pair()

    def test_signal_reaps_scope_and_records_terminal_status(self):
        self.fault("interrupt")
        self.interrupt_owner()
        self.receipt("social", 143)
        self.unchanged_pair()

    def test_signal_reaps_query_without_creating_evidence(self):
        self.layout("absent")
        self.fault("interrupt-query")
        output = self.interrupt_owner()
        self.assertIn(b"raven-home", output)
        self.assertIn(b"exit=-15", output)
        self.assertFalse(list(self.output.glob("completion-*")))
        self.assertFalse(self.records("social"))
        self.assertFalse(os.path.lexists(self.root / ".raven"))

    def interrupt_owner(self):
        with subprocess.Popen(self.start_args("social"), cwd=self.root, env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
            try:
                deadline = time.monotonic() + 10
                while not (self.root / "ready").exists() and child.poll() is None:
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.02)
                child.send_signal(signal.SIGTERM)
                output, _ = child.communicate(timeout=10)
                self.assertEqual(child.returncode, 143, output)
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.communicate(timeout=10)
        self.assertFalse((self.root / "orphan").exists())
        return output


if __name__ == "__main__":
    unittest.main(verbosity=2)
