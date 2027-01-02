"""Only a reviewed, mandatory native gate may own a project exclusion."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest

from formal_gates import DIRECT_ROUTES, LIBRARY_REASON, LIBRARY_ROUTES, RUNTIME_REPLAYS
from formal_group import Part, Plan, parse_list, validate_plan


ROOT = Path(__file__).resolve().parents[2]
INBOX_PACKAGE = "odin/cmd/noko"
INBOX_GATE = "verify:inboxproof"
AUTOMATIC_REASON = "imports quint-odin but is no program; raven verify runs no odin test"
LIBRARY_OWNERS = {
    "odin/cmd/noko": "verify:inboxproof",
    "odin/httpgrant": "verify:http-models",
    "odin/runhost": "test:runhost",
    "tests/taskproof/replay/authority": "verify:task-command-parity",
    "tests/taskproof/replay/history": "verify:task-command-parity",
    "tests/taskproof/replay/interrupt": "verify:task-command-parity",
    "tests/usage_route/replay": "test:usage-route",
    "tests/watchproof/witness": "test:runhost",
}
INBOX_TASK = {
    "description": "Verify Inbox reply and relay against the retained Raven corpus",
    "depends": ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"],
    "shell": ".raven/raven builds run -- sh -e -c",
    "run": "python -B tests/inboxproof/check.py",
}


class RouteTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.tasks = self.root / "mise.toml"
        self.tasks.write_text(
            '[tasks.test]\ndepends = ["verify:http-models", "test:cliargs"]\n'
            '[tasks."verify:http-models"]\nrun = "test-library"\n'
            '[tasks."test:cliargs"]\nrun = "test-refusal"\n')
        self.path = "odin/cliargs/tests/invalid/argv.itf.json"
        self.reason = "test:cliargs refuses this input"

    def validate(self, skips, declared, parts=(), *, native=True):
        plan = Plan({p.label: p for p in parts}, skips, set(), native=native)
        validate_plan(self.root, {"skip": declared}, plan, (".",), (".",))

    def test_library_notice_does_not_hide_nested_models(self):
        path = "odin/httpgrant"
        model = Part("model", path + "/grant.qnt")
        (self.root / path).mkdir(parents=True)
        (self.root / model.path).touch()
        self.validate({path: LIBRARY_REASON}, {}, [model])
        with self.assertRaisesRegex(ValueError, "overlaps"):
            self.validate({path: LIBRARY_REASON}, {}, [Part("build", path)])
        for name, reason in ((path, LIBRARY_REASON + "!"), ("odin/other", LIBRARY_REASON)):
            with self.assertRaisesRegex(ValueError, "unreviewed"):
                self.validate({name: reason}, {})

    def test_mandatory_owner_cannot_be_substituted_or_detached(self):
        config = {self.path: self.reason}
        self.validate(config, config)
        for path, reason in ((self.path, "verify:http-models calls another checker"),
                             ("other.itf.json", self.reason)):
            with self.assertRaisesRegex(ValueError, "unreviewed"):
                self.validate({path: reason}, {path: reason})
        self.tasks.write_text(self.tasks.read_text().replace(', "test:cliargs"', ''))
        with self.assertRaisesRegex(ValueError, "mandatory"):
            self.validate(config, config)

    def test_implicit_inputs_require_native_accounting_and_an_audited_program(self):
        for path in ("odin/topics/replay", "other/replay"):
            (self.root / path).mkdir(parents=True)
            replay = Part("replay", path)
            with self.assertRaisesRegex(ValueError, "unknown"):
                self.validate({}, {}, [replay], native=False)
            if path == "odin/topics/replay":
                self.validate({}, {}, [replay])
            else:
                with self.assertRaisesRegex(ValueError, "unknown"):
                    self.validate({}, {}, [replay])


class InboxRouteTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.manifest = (ROOT / "mise.toml").read_text()
        self.tasks = tomllib.loads(self.manifest)["tasks"]

    def test_exact_task_and_automatic_library_owners(self):
        self.assertEqual(self.tasks[INBOX_GATE], INBOX_TASK)
        depends = self.tasks["test"]["depends"]
        self.assertEqual(depends.count(INBOX_GATE), 1)
        self.assertEqual(depends[depends.index("verify:flowproof") + 1], INBOX_GATE)

        self.assertEqual(LIBRARY_ROUTES, LIBRARY_OWNERS)
        self.assertEqual(LIBRARY_REASON, AUTOMATIC_REASON)
        self.assertNotIn(INBOX_PACKAGE, DIRECT_ROUTES)
        self.assertNotIn(INBOX_PACKAGE, RUNTIME_REPLAYS)
        config = json.loads((ROOT / "raven.json").read_text())
        for section in ("skip", "replays", "traces"):
            with self.subTest(section=section):
                self.assertTrue(LIBRARY_OWNERS.keys().isdisjoint(config.get(section, {})))

    def test_library_notices_require_each_original_mandatory_owner(self):
        notices = dict.fromkeys(LIBRARY_OWNERS, AUTOMATIC_REASON)
        plan = Plan({}, notices, set())
        manifest = self.root / "mise.toml"
        manifest.write_text(self.manifest)
        validate_plan(self.root, {}, plan, (".",), (".",))
        for path, owner in LIBRARY_OWNERS.items():
            with self.subTest(path=path, owner=owner):
                edge = f', "{owner}"'
                self.assertIn(edge, self.manifest)
                manifest.write_text(self.manifest.replace(edge, "", 1))
                single = Plan({}, {path: AUTOMATIC_REASON}, set())
                with self.assertRaisesRegex(ValueError, f"mandatory direct gate: {path}: {owner}"):
                    validate_plan(self.root, {}, single, (".",), (".",))

        manifest.write_text(self.manifest.replace('run = "python -B tests/inboxproof/check.py"', 'run = ""', 1))
        with self.assertRaisesRegex(ValueError, "mandatory direct gate: odin/cmd/noko: verify:inboxproof"):
            validate_plan(self.root, {}, plan, (".",), (".",))
        manifest.write_text(self.manifest.replace('"verify:inboxproof"', '"verify:other-inbox"'))
        with self.assertRaisesRegex(ValueError, "mandatory direct gate: odin/cmd/noko: verify:inboxproof"):
            validate_plan(self.root, {}, plan, (".",), (".",))

        manifest.write_text(self.manifest)
        config = {"skip": {INBOX_PACKAGE: AUTOMATIC_REASON}}
        with self.assertRaisesRegex(ValueError, "unreviewed Raven exclusion"):
            validate_plan(self.root, config, plan, (".",), (".",))
        for kind in ("build", "replay"):
            with self.subTest(kind=kind):
                part = Part(kind, INBOX_PACKAGE)
                overlap = Plan({part.label: part}, notices, set())
                with self.assertRaisesRegex(ValueError, "overlaps a grouped part"):
                    validate_plan(self.root, {}, overlap, (".",), (".",))

    def test_notice_and_part_identity_with_offline_listings(self):
        notices = dict.fromkeys(LIBRARY_OWNERS, AUTOMATIC_REASON)
        notice_lines = [f"skipped {path}: {reason}" for path, reason in notices.items()]
        labels = [
            "model tests/inboxproof/reply.qnt (simulate 1000x60)",
            "model tests/inboxproof/relay.qnt (simulate 1000x60)",
            "model odin/httpgrant/grant.qnt (simulate 1000x60)",
            "proof odin/httpgrant/proofs/TurnLedger.lean",
        ]
        for name in ("tests/inboxproof/reply.qnt", "tests/inboxproof/relay.qnt",
                     "odin/httpgrant/grant.qnt", "odin/httpgrant/proofs/TurnLedger.lean"):
            source = self.root / name
            source.parent.mkdir(parents=True, exist_ok=True)
            source.touch()
        (self.root / "mise.toml").write_text(self.manifest)
        listing = self.root / "inventory.log"

        def check(parts, skips):
            totals = f"raven verify: {len(parts)} parts, {len(skips)} skipped, 0 unresolved"
            listing.write_text("\n".join([*parts, *skips, totals, ""]))
            plan = parse_list(listing)
            validate_plan(self.root, {}, plan, (".",), (".",))
            self.assertEqual(plan.skipped, notices)
            self.assertEqual(set(plan.parts), set(labels))

        check(labels, notice_lines)
        for notice in notice_lines:
            with self.subTest(removed=notice), self.assertRaises(AssertionError):
                check(labels, [line for line in notice_lines if line != notice])
        for skips, diagnostic in (
            ([*notice_lines, notice_lines[0]], "duplicate Raven skip"),
            ([notice_lines[0].replace(INBOX_PACKAGE, "odin/cmd/other"), *notice_lines[1:]],
             "unreviewed Raven exclusion"),
            ([notice_lines[0] + "!", *notice_lines[1:]], "unreviewed Raven exclusion"),
        ):
            with self.subTest(skips=skips), self.assertRaisesRegex(ValueError, diagnostic):
                check(labels, skips)

        # A missing nested part or an equal-count variant replacement can
        # have internally consistent totals and still differ in identity.
        for parts in (labels[:-1], [labels[0].replace("1000x60", "1000x59"), *labels[1:]]):
            with self.subTest(parts=parts), self.assertRaises(AssertionError):
                check(parts, notice_lines)
        (self.root / "odin/httpgrant/proofs/TurnLedger.lean").unlink()
        with self.assertRaisesRegex(ValueError, "missing Raven part input"):
            check(labels, notice_lines)

    def test_mise_propagates_a_failing_inbox_child(self):
        mise = shutil.which("mise")
        self.assertIsNotNone(mise, "mise is required to exercise the task entry point")
        task = self.tasks[INBOX_GATE]
        self.assertEqual(task, INBOX_TASK)
        edge = [name for name in self.tasks["test"]["depends"] if name == INBOX_GATE]
        self.assertEqual(edge, [INBOX_GATE])
        # Project the real task and its edge into a private mise project.
        # Stand-ins for prepared dependencies and builds run need no Raven.
        project = self.root / "project"
        project.mkdir()
        fields = "\n".join(f"{key} = {json.dumps(value)}" for key, value in task.items())
        prerequisites = "".join(f'[tasks."{name}"]\nrun = "true"\n' for name in task["depends"])
        (project / "mise.toml").write_text(
            f'[tasks.test]\ndepends = {json.dumps(edge)}\n'
            'run = "touch aggregate-$FIXTURE_INBOX_STATUS"\n'
            f'[tasks."{INBOX_GATE}"]\n{fields}\n{prerequisites}')
        shell = project / ".raven/raven"
        shell.parent.mkdir()
        driver = project / "tests/inboxproof/check.py"
        driver.parent.mkdir(parents=True)
        driver.write_text(
            "import os, sys\n"
            "from pathlib import Path\n"
            "if len(sys.argv) != 1 or not sys.flags.dont_write_bytecode:\n"
            "    raise SystemExit(91)\n"
            "status = int(os.environ['FIXTURE_INBOX_STATUS'])\n"
            "with Path(f'child-{status}').open('a') as receipt:\n"
            "    print(status, file=receipt)\n"
            "raise SystemExit(status)\n")
        shell.write_text(
            '#!/bin/sh\n[ "$#" -eq 7 ] && [ "$1 $2 $3 $4 $5 $6" = "builds run -- sh -e -c" ] || exit 90\n'
            'shift 3\nexec "$@"\n')
        shell.chmod(0o700)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "python").symlink_to(sys.executable)
        home = self.root / "home"
        home.mkdir()
        config = self.root / "config"
        config.mkdir()
        global_config = config / "config.toml"
        global_config.write_text("")
        system_config = config / "system.toml"
        system_config.write_text("")
        env = {
            "HOME": str(home), "PATH": os.pathsep.join([str(bin_dir), os.defpath]),
            # mise can resolve the account's config directory independently of HOME.
            "MISE_CONFIG_DIR": str(config),
            "MISE_GLOBAL_CONFIG_FILE": str(global_config),
            "MISE_SYSTEM_CONFIG_DIR": str(config),
            "MISE_SYSTEM_CONFIG_FILE": str(system_config),
            "MISE_DATA_DIR": str(self.root / "data"),
            "MISE_CACHE_DIR": str(self.root / "cache"),
            "MISE_STATE_DIR": str(self.root / "state"),
            "MISE_CEILING_PATHS": str(self.root),
            "MISE_OFFLINE": "1", "MISE_TRUSTED_CONFIG_PATHS": str(self.root),
            "TMPDIR": str(self.root), "TMP": str(self.root), "TEMP": str(self.root),
        }
        for status in (0, 37):
            with self.subTest(status=status):
                result = subprocess.run(
                    [mise, "run", "test"], cwd=project, env=dict(env, FIXTURE_INBOX_STATUS=str(status)),
                    capture_output=True, text=True, timeout=30,
                )
                diagnostic = (
                    f"mise run test exited {result.returncode} for child status {status}\n"
                    f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
                )
                self.assertEqual(result.returncode == 0, status == 0, diagnostic)
                receipt = project / f"child-{status}"
                self.assertTrue(receipt.is_file(), f"Missing child receipt {receipt}\n{diagnostic}")
                self.assertEqual(receipt.read_text(), f"{status}\n", diagnostic)
                self.assertEqual((project / f"aggregate-{status}").is_file(), status == 0, diagnostic)
