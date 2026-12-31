"""Offline controls for the literal tasks and their foreground owner."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import signal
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
        os.execv(command, [command, *args])
elif kind == "scope":
    record(args[0], args[1:])
    if fault == "scope-failure":
        sys.exit(31)
    if fault == "ordinary-drift":
        worker = Path(args[-1])
        other = worker.with_name("replacement")
        shutil.copy2(worker, other)
        other.replace(worker)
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
        for file in ("launch.py", "launch_custody.py"):
            shutil.copyfile(ROOT / SUITE / file, self.suite / file)
        self.scratch = self.tmp / "build root"
        self.placement = self.scratch / (self.root.name + "-" + sha256(os.fsencode(self.root)).hexdigest()[:12])
        self.approvals = self.placement / "approvals"
        self.approvals.mkdir(parents=True, mode=0o700)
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
        archive = self.root / "vendor/hako/.raven/libhako_sqlite.a"
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"!<arch>\n")
        tls = self.root / "vendor/odin-http-client/.raven/tls"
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
        self.prepared = {}
        for mode in ("check", "bin"):
            directory = self.root / ".raven" / mode
            directory.mkdir(parents=True)
            for name in ("noko", "noko-storage"):
                path = directory / name
                self.executable(path, f"#!/bin/sh\n# {name} {mode}\nexit 71\n")
                self.prepared[path] = (path.stat().st_ino, path.read_bytes())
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

    def receipt(self, scope, status):
        evidence, = (self.root / ".raven").glob(f"completion-{scope}.*")
        records = [json.loads(line) for line in (evidence / "receipt.jsonl").read_text().splitlines()]
        self.assertEqual(records[-1], {"exit": status})
        finished = [event for event in records if "command" in event and "exit" in event]
        started = [event for event in records if "argv" in event]
        self.assertEqual([event["log"] for event in started], [event["log"] for event in finished])
        for event in finished:
            self.assertTrue(Path(event["log"]).is_file())
            self.assertIsInstance(event["exit"], int)
        self.assertFalse(list(evidence.glob("bin.*")))
        self.assertFalse(list(self.placement.glob("run.*")))
        return started

    def unchanged_pair(self):
        for path, expected in self.prepared.items():
            self.assertEqual((path.stat().st_ino, path.read_bytes()), expected)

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
                self.assertEqual(labels, ["placement", "check-modes", "entry-head"]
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
        for path in (self.root / "vendor/hako/.raven/libhako_sqlite.a",
                     self.root / "vendor/odin-http-client/.raven/tls/fixture.odin"):
            raw = path.read_bytes()
            path.unlink()
            self.assertNotEqual(self.invoke("rehearsal", **{SELECTOR: digest}).returncode, 0)
            path.write_bytes(raw)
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

    def test_signal_reaps_scope_and_records_terminal_status(self):
        self.fault("interrupt")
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
        self.receipt("social", 143)
        self.unchanged_pair()


if __name__ == "__main__":
    unittest.main(verbosity=2)
