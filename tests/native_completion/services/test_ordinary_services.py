"""Offline controls for the real services entry using recording fixture tools."""

import ast
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402

SERVICE = Path("tests/native_completion/services")
PACKAGES = (
    "odin/quotaquery/consumer", "odin/quotaquery/local/consumer",
    "odin/cmd/noko/subscriptionargs/consumer", "odin/cmd/noko", "odin/webcli",
    "odin/desktopdelivery", "odin/desktopdelivery/local",
    "tests/desktop_delivery/core", "tests/desktop_delivery/dry", "tests/desktop_delivery/install",
)
COMPILER_TESTS = tuple("deliverylocal." + name for name in (
    "provenance_observation_refuses_inconsistent_or_extra_metadata",
    "install_record_metadata_is_canonical_and_legacy_implies_absence",
    "pinned_compiler_version_matches_exact_bytes",
    "compiler_version_echo_requires_exact_absolute_executable_bytes",
    "build_gates_roles_on_captured_compiler_version",
    "build_accepts_quoted_compiler_echo_from_a_spaced_path",
    "build_refuses_spoofed_or_malformed_compiler_echoes_before_roles",
))
DELIVERY = {
    "NOKO_DELIVERY_SOURCE": "/synthetic source",
    "NOKO_DELIVERY_TOOLCHAIN": "/synthetic toolchain",
    "NOKO_DELIVERY_REVISION": "a" * 40,
    "NOKO_DELIVERY_SOURCE_DIGEST": "b" * 64,
    "NOKO_DELIVERY_TOOLCHAIN_DIGEST": "c" * 64,
}
SCOPE_KEYS = {
    "PATH", "LC_ALL", "ODIN_BUILD_ROOT", "RAVEN_OUTPUT_DIR", "HOME", "TMPDIR", "TMP", "TEMP",
    "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
}

RECORDER = r'''
import json
import os
from pathlib import Path
import stat
import sys

root = Path(__file__).parent
fault = (root / "fault").read_text()
role, *args = sys.argv[1:]
with (root / "calls").open("a") as calls:
    calls.write(json.dumps([role, args, dict(os.environ), sys.flags.optimize]) + "\n")

if role == "odin":
    output = Path(next(arg[5:] for arg in args if arg.startswith("-out:")))
    binary_role = "quota-consumer" if output.name == "quota-discovery" else "unit"
    output.write_text((root / (binary_role + "-stub")).read_text())
    if fault == "failed-producer" and output.name == "quota-catalog":
        raise SystemExit(41)
    if fault != "non-executable" or output.name != "quota-catalog":
        output.chmod(0o700)
elif role == "unit":
    names = args[0].removeprefix("-tests:").split(",")
    count = len(names)
    if names[0].startswith("deliverylocal."):
        if fault == "wrong-name":
            names[-1] = "deliverylocal.other"
        if fault == "missing-name":
            names.pop()
        if fault == "duplicate-name":
            names[-1] = names[0]
        if fault == "wrong-count":
            count -= 1
        if fault == "no-transcript":
            raise SystemExit(0)
    for index, name in enumerate(names):
        print(f"Test #{index} {name} changed state to Successful.")
    print(f"Finished {count} tests in 1ms. All tests were successful.")
    if fault == "failed-unit" and names[0].startswith("deliverylocal."):
        raise SystemExit(42)
elif role == "quota" and args[0] == "cli" and fault == "changed-catalog":
    catalog = Path(args[-1])
    catalog.chmod(stat.S_IRWXU)
    catalog.write_text("changed")
elif role == "serve" and fault == "failed-serve":
    raise SystemExit(45)
elif role == "typed" and fault == "failed-typed":
    raise SystemExit(43)
elif role == "delivery" and fault == "failed-delivery":
    raise SystemExit(44)
'''


def exporter_names():
    source = ast.parse((HERE / "test_export.py").read_text())
    case = next(node for node in source.body if isinstance(node, ast.ClassDef) and node.name == "ExportTests")
    return [node.name for node in case.body if isinstance(node, ast.FunctionDef) and node.name.startswith("test_")]


class OrdinaryServices(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="ordinary services "))).resolve()
        self.service = self.root / SERVICE
        for name in ("services.sh", "services/ordinary.py", "services/odin-tests.txt"):
            self.copy(Path("tests/native_completion") / name)
        for name in ("scripts/check-modes.sh", "scripts/odin_paths.py", "tests/native_tests.py"):
            self.copy(Path(name))

        tools = self.root / "tools with spaces"
        tools.mkdir()
        interpreter = shlex.quote(str(Path(sys.executable).resolve(strict=True)))
        recorder = self.root / "record.py"
        recorder.write_text(RECORDER)
        recorder_arg = shlex.quote(str(recorder))

        def stub(path, role):
            self.executable(path, f'#!/bin/sh\nexec {interpreter} -IB {recorder_arg} {role} "$@"\n')

        self.executable(tools / "python3", f'#!/bin/sh\nexec {interpreter} "$@"\n')
        stub(tools / "odin", "odin")
        for role in ("unit", "quota-consumer"):
            stub(self.root / (role + "-stub"), role)

        # Redirect only the unavailable host sandbox executable in the private
        # copy. Record its argv and run the fixture command without Seatbelt.
        # The coordinator exercises the real Seatbelt policies in acceptance.
        sandbox = tools / "sandbox fixture"
        self.executable(sandbox, f'#!/bin/sh\n{interpreter} -IB {recorder_arg} sandbox "$@" || exit $?\n'
                        'test "$1" = -p || exit 98\nshift 2\nexec "$@"\n')
        script = self.service.with_suffix(".sh")
        script.write_text(script.read_text().replace("/usr/bin/sandbox-exec", shlex.quote(str(sandbox))))

        for file, role in ((SERVICE / "quota.py", "quota"), (SERVICE / "typed.py", "typed"),
                           (SERVICE / "delivery.py", "delivery"), (Path("tests/quotaquery/service.py"), "serve")):
            dest = self.root / file
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(f"import runpy, sys\nsys.argv[1:1] = [{role!r}]\n"
                            f"runpy.run_path({str(recorder)!r}, run_name='__main__')\n")

        self.names = exporter_names()
        self.assertEqual(len(self.names), 26)
        self.export_fixture(self.names)
        self.cli, self.worker = (self.root / "prepared pair" / name for name in ("noko", "noko-storage"))
        for path in (self.cli, self.worker):
            self.executable(path, "#!/bin/sh\nexit 97\n")
        self.evidence = self.root / ".raven" / "scope owner"
        self.evidence.mkdir(parents=True, mode=0o700)
        self.home = self.root / "private home"
        self.home.mkdir(mode=0o700)
        self.environment = {
            "PATH": f"{tools}:/usr/bin:/bin",
            "HOME": str(self.home),
            "ODIN_BUILD_ROOT": str(self.root / "private builds"),
            "RAVEN_OUTPUT_DIR": str(self.evidence),
            "PYTHONOPTIMIZE": "2",
            "PYTHONPATH": "/poison",
            "PYTHONHOME": "/poison",
            "ODIN_ROOT": "/poison",
            "SDKROOT": "/poison",
            "HTTPS_PROXY": "http://poison.invalid",
            "NOKO_COMPLETION_APPROVAL_SHA256": "synthetic-selector",
            "ODIN_TEST_NAMES": "poison.name",
        }

    def copy(self, path):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / path, self.root / path)

    @staticmethod
    def executable(path, source):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source)
        path.chmod(0o700)

    def export_fixture(self, names, *, decorated="", fake_success=False):
        methods = []
        for name in names:
            if name == names[-1] and decorated:
                methods.append(f"    {decorated}\n")
            body = "self.fail('fixture')" if decorated.endswith("expectedFailure") else "pass"
            methods.append(f"    def {name}(self): {body}\n")
        hook = "    def run(self, result): result.testsRun += 1\n" if fake_success else ""
        (self.service / "test_export.py").write_text("import unittest\nclass ExportTests(unittest.TestCase):\n"
                                                    + hook + "".join(methods))

    def invoke(self, *, ordinary=True, extra=(), fault="", env=None):
        (self.root / "fault").write_text(fault)
        (self.root / "calls").write_text("")
        before = set(self.evidence.iterdir())
        prepared = [(p.stat().st_ino, p.read_bytes()) for p in (self.cli, self.worker)]
        args = ["--ordinary"] if ordinary else []
        result = subprocess.run(
            ["/bin/sh", "-eu", SERVICE.with_suffix(".sh"), *args, self.cli, self.worker, *extra],
            cwd=self.root, env={**self.environment, **(env or {})},
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120,
        )
        calls = [json.loads(line) for line in (self.root / "calls").read_text().splitlines()]
        self.assertEqual(prepared, [(p.stat().st_ino, p.read_bytes()) for p in (self.cli, self.worker)])
        self.assertEqual(list((self.root / "private builds").glob("*/run.*")), [])
        outputs = set(self.evidence.iterdir()) - before
        if outputs:
            output, = outputs
            self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o700)
            self.assertEqual(int((output / "exit-status").read_text()), result.returncode)
            for log in (output / "logs").glob("*.log"):
                self.assertRegex(log.read_text(), r"\nExit status: [0-9]+\n\Z")
            self.assertEqual((output / "artifacts").exists(), result.returncode != 0)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result, calls

    def assert_gate_tail(self, result, *gates, absent=()):
        lines = result.stdout.splitlines()
        headings = [line for line in lines
                    if line.startswith("Native services ") and not line.startswith("Native services exit ")]
        logs = [Path(line.removeprefix("Complete log: ")) for line in lines if line.startswith("Complete log: ")]
        self.assertEqual(headings[-len(gates):], [f"Native services {stem}" for stem, _ in gates], result.stdout)
        self.assertGreaterEqual(len(logs), len(gates), result.stdout)
        log_dir = logs[-1].parent
        self.assertEqual(log_dir.parent.parent, self.evidence)
        self.assertEqual(log_dir.name, "logs")
        self.assertEqual(logs[-len(gates):], [log_dir / f"{stem}.log" for stem, _ in gates], result.stdout)
        for stem, status in gates:
            log = log_dir / f"{stem}.log"
            self.assertTrue(log.read_text().endswith(f"\nExit status: {status}\n"), str(log))
        for stem in absent:
            self.assertNotIn(f"Native services {stem}", lines)
            log = log_dir / f"{stem}.log"
            self.assertNotIn(log, logs)
            self.assertFalse(log.exists(), str(log))

    def test_ordinary_modes_keep_all_service_controls_without_delivery(self):
        for release in (None, "", "1"):
            with self.subTest(release=release):
                selector = {} if release is None else {"ODIN_CHECK_RELEASE": release}
                with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": release or ""}):
                    modes = check_modes.select(("none", "speed"))
                    tool_flag = check_modes.tool()
                self.assertEqual(tool_flag, f"-o:{modes[-1]}")
                result, calls = self.invoke(env={**DELIVERY, **selector})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("Matched all 26 named offline exporter fixtures.", result.stdout)
                self.assertIn("Approved delivery remains outstanding.", result.stdout)
                builds = [args for role, args, _, _ in calls if role == "odin"]
                self.assertEqual(len(builds), len(PACKAGES) * (2 if release == "1" else 1) + 2)
                self.assertEqual([(args[1], args[2]) for args in builds],
                                 [(package, f"-o:{mode}") for mode in modes for package in PACKAGES]
                                 + [(package, tool_flag) for package in
                                    ("tests/quotaquery/consumer", "tests/quotaquery/service_fixture")])
                for args in builds:
                    self.assertEqual([flag for flag in args if flag.startswith("-o:")], [args[2]])
                    self.assertIn("-debug", args)
                    self.assertTrue({"-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"}
                                    <= set(args))
                    if args[1] in PACKAGES:
                        self.assertTrue({"-build-mode:test", "-define:ODIN_TEST_THREADS=1",
                                         "-define:ODIN_TEST_LOG_STATE_CHANGES=true",
                                         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"} <= set(args))
                        self.assertEqual("-vet-packages:main" in args, args[1] == "odin/cmd/noko")
                selected = [args for role, args, _, _ in calls if role == "unit"]
                self.assertEqual(len(selected), len(PACKAGES) * len(modes))
                self.assertEqual([tuple(args[0].removeprefix("-tests:").split(",")) for args in selected
                                  if args[0].startswith("-tests:deliverylocal.")], [COMPILER_TESTS] * len(modes))
                journeys = [(role, args) for role, args, _, _ in calls
                            if role in ("quota-consumer", "quota", "serve", "typed", "delivery")]
                self.assertEqual([role for role, _ in journeys],
                                 ["quota-consumer", "quota", "quota", "serve", "typed"])
                self.assertEqual(journeys[1][1], ["discovery", str(self.cli), str(self.service / "8d5ef35f.json")])
                self.assertEqual(journeys[2][1][0], "cli")
                self.assertEqual(journeys[2][1][-1], journeys[3][1][-1])
                self.assertEqual(journeys[4][1][-1], str(self.cli))
                sandboxes = [args for role, args, _, _ in calls if role == "sandbox"]
                self.assertEqual(sum("(deny network*)" in args[1] for args in sandboxes), len(sandboxes))
                self.assertEqual(sum("localhost:*" in args[1] for args in sandboxes), 1)
                self.assertEqual(sum(args[-1] == "export-fixtures" and "-IB" in args for args in sandboxes), 1)
                for _, _, env, optimized in calls:
                    # The shell stubs and host Python can add bookkeeping keys
                    # after the entry has supplied the minimal environment.
                    self.assertEqual(set(env) - {"__CF_USER_TEXT_ENCODING", "PWD", "SHLVL", "_"},
                                     SCOPE_KEYS | ({"ODIN_CHECK_RELEASE"} if release else set()))
                    self.assertEqual(optimized, 0)
                    self.assertEqual(env["LC_ALL"], "C")
                    self.assertNotEqual(env["HOME"], str(self.home))
                    self.assertEqual(Path(env["HOME"]).parent, Path(env["TMPDIR"]))
                    self.assertEqual(Path(env["RAVEN_OUTPUT_DIR"]).parent, self.evidence)

    def test_invalid_mode_and_extra_arguments_stop_before_children(self):
        for options in ({"env": {"ODIN_CHECK_RELEASE": "0"}}, {"extra": ("unexpected",)},
                        {"ordinary": False, "extra": ("--ordinary",)}):
            with self.subTest(options=options):
                result, calls = self.invoke(**options)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(calls, [])
        result, calls = self.invoke(env={"RAVEN_OUTPUT_DIR": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])

    def test_legacy_full_entry_requires_every_delivery_input_and_child(self):
        for key in DELIVERY:
            with self.subTest(missing=key):
                for absent in ({k: v for k, v in DELIVERY.items() if k != key}, {**DELIVERY, key: ""}):
                    result, calls = self.invoke(ordinary=False, env=absent)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(key, result.stderr)
                    self.assertEqual(calls, [])
        result, calls = self.invoke(ordinary=False, env=DELIVERY, fault="failed-delivery")
        self.assertEqual(result.returncode, 44, result.stdout + result.stderr)
        builds = [args[1] for role, args, _, _ in calls if role == "odin"]
        self.assertEqual(builds[-3:], ["odin/cmd/noko-desktop-delivery", "tests/desktop_delivery/command/sibling",
                                       "tests/desktop_delivery/build_stage"])
        delivery = [(args, env) for role, args, env, _ in calls if role == "delivery"]
        (args, env), = delivery
        self.assertEqual([Path(arg).name for arg in args],
                         ["delivery", "delivery-command", "delivery-sibling", "delivery-stage"])
        self.assertEqual({key: env[key] for key in DELIVERY}, DELIVERY)
        for role, _, received, _ in calls:
            if role != "delivery":
                self.assertTrue(DELIVERY.keys().isdisjoint(received))
        self.assertNotIn("Approved delivery remains outstanding.", result.stdout)
        result, calls = self.invoke(ordinary=False, env=DELIVERY)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sum(role == "delivery" for role, *_ in calls), 1)

    def test_export_fixture_membership_and_terminal_success_are_mandatory(self):
        for names, options in (
            (self.names[:-1], {}),
            ([*self.names[:-1], "test_substitute_at_equal_count"], {}),
            ([*self.names, "test_extra"], {}),
            (self.names, {"decorated": "@unittest.skip('fixture')"}),
            (self.names, {"decorated": "@unittest.expectedFailure"}),
            (self.names, {"fake_success": True}),
        ):
            with self.subTest(count=len(names), options=options):
                self.export_fixture(names, **options)
                result, _ = self.invoke()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assert_gate_tail(result, ("typed-provider", 0), ("exporter-fixtures", 1))
                self.assertNotIn("Approved delivery remains outstanding.", result.stdout)

    def test_compiler_transcript_mutations_fail_before_quota(self):
        for fault in ("wrong-name", "missing-name", "duplicate-name", "wrong-count", "no-transcript", "failed-unit"):
            with self.subTest(fault=fault):
                result, calls = self.invoke(fault=fault)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assert_gate_tail(result, ("tests-odin-desktopdelivery-local-none-seal", 0),
                                      ("tests-odin-desktopdelivery-local-none", 1))
                self.assertNotIn("quota", [role for role, *_ in calls])

    def test_missing_or_changed_plan_fails_before_builds(self):
        plan = self.service / "odin-tests.txt"
        original = plan.read_text()
        for mutant in ("\n".join(line for line in original.splitlines()
                                 if not line.startswith("odin/desktopdelivery/local ")) + "\n",
                       original.replace("odin/desktopdelivery/local 7 ", "odin/desktopdelivery/local 6 "),
                       original.replace(COMPILER_TESTS[-1], "deliverylocal.substitute_at_equal_count"),
                       original.rstrip("\n")):
            with self.subTest():
                plan.write_text(mutant)
                result, calls = self.invoke()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(calls, [])

    def test_producer_and_consumer_failures_stop_later_ordinary_work(self):
        for fault, code, last_pass, failed_gate, next_role, absent_logs in (
            ("failed-producer", 41, "quota-discovery-seal", "quota-catalog-build",
             "quota-consumer", ("quota-catalog-seal", "quota-consumer")),
            ("non-executable", 1, "quota-catalog-build", "quota-catalog-seal",
             "quota-consumer", ("quota-consumer",)),
            ("changed-catalog", 1, "quota-cli", "quota-catalog-before-serve",
             "serve", ("quota-serve",)),
            ("failed-serve", 45, "quota-catalog-before-serve", "quota-serve",
             "typed", ("typed-provider",)),
        ):
            with self.subTest(fault=fault):
                result, calls = self.invoke(fault=fault)
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                self.assertNotIn(next_role, [role for role, *_ in calls])
                self.assert_gate_tail(result, (last_pass, 0), (failed_gate, code), absent=absent_logs)
        result, _ = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_failed_typed_provider_never_dispatches_exporter(self):
        result, calls = self.invoke(fault="failed-typed")
        self.assertEqual(result.returncode, 43, result.stdout + result.stderr)
        self.assertEqual([role for role, *_ in calls][-1:], ["typed"])
        self.assertFalse(any(role == "sandbox" and args[-1:] == ["export-fixtures"]
                             for role, args, _, _ in calls))
        self.assert_gate_tail(result, ("quota-serve", 0), ("typed-provider", 43),
                              absent=("exporter-fixtures",))


if __name__ == "__main__":
    unittest.main()
