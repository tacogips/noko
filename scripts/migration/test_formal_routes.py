"""Only a reviewed, mandatory native gate may own a project exclusion."""
from pathlib import Path
import tempfile
import unittest

from formal_gates import LIBRARY_REASON
from formal_group import Part, Plan, validate_plan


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
