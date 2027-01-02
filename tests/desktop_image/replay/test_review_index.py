"""Exercise the review reader with local synthetic review documents."""
from copy import deepcopy
from dataclasses import replace
from hashlib import sha256
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import review_index
import check_modes
import review_schema_v1 as schema
from inventory import Input


CHECKED, SPEED = check_modes.given(("none", "speed"))


HERE = Path(__file__).resolve().parent
FIXTURE = HERE / "fixtures/review-v1-synthetic.json"


def wire(record):
    # Deliberately hash the actual whitespace and final LF.
    return (json.dumps(record, indent=2) + "\n").encode("utf-8")


class ReviewIndexTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name).resolve()
        escaped_root = json.dumps(str(root))[1:-1]
        self.bundle = json.loads(FIXTURE.read_text().replace("/synthetic-image-review", escaped_root))
        self.index = self.bundle["index"]
        self.records = self.bundle["records"]
        self.checkout = root / "checkout"
        self.checkout.mkdir()
        self.archive = root / "held/archive"
        self.archive.mkdir(parents=True)
        self.index_path = root / "review/index.json"
        self.index_path.parent.mkdir()
        compiler = Path(self.records["diagnostic"]["compiler"])
        compiler.parent.mkdir()
        compiler.write_bytes(b"synthetic compiler")
        compiler.chmod(0o700)
        # The legacy loader checks executability and the checkout version.
        version = self.records["builds"]["compilerVersion"]
        (self.checkout / "mise.toml").write_text(f'[tools]\nodin = "{version}"\n', encoding="utf-8")
        patcher = patch("check.HERE", self.checkout / schema.REPLAY_PACKAGE[1:])
        patcher.start()
        self.addCleanup(patcher.stop)

        image = self.checkout / schema.IMAGE_PACKAGE[1:]
        replay = self.checkout / schema.REPLAY_PACKAGE[1:]
        self.extra_source = image / "extra_test.odin"
        self.tracked = frozenset((
            image / "transition.odin", image / "types.odin", image / "mutants_test.odin", self.extra_source,
            replay / "main.odin", replay / "wire.odin", replay / "compare.odin", replay / "replay_test.odin",
        ))
        for mode, targets in self.records["builds"]["byMode"].items():
            image_closure = targets["desktopimageTests"]["dependencies"]["source_files"]
            image_closure[str(self.extra_source)] = sha256(b"synthetic extra test source").hexdigest()
            for target in ("replay", "replayTests"):
                sources = targets[target]["dependencies"]["source_files"]
                sources[str(image / "types.odin")] = image_closure[str(image / "types.odin")]
            self.records["diagnostic"]["dependencies"][mode] = deepcopy(targets["replay"]["dependencies"])
        self.modes = (CHECKED, SPEED)
        self.revision = self.index["revision"]
        self.raven = self.index["raven"]

    def write_record(self, name, raw):
        ref = self.index[name]
        Path(ref["path"]).write_bytes(raw)
        ref["sha256"] = sha256(raw).hexdigest()

    def write_index(self, raw=None):
        raw = wire(self.index) if raw is None else raw
        self.index_path.write_bytes(raw)
        return Input(self.index_path, sha256(raw).hexdigest())

    def write_bundle(self):
        for name, record in self.records.items():
            self.write_record(name, wire(record))
        return self.write_index()

    def load(self, index, **overrides):
        expected = dict(checkout=self.checkout, revision=self.revision, raven=self.raven,
                        modes=self.modes, archive=self.archive, tracked_sources=self.tracked)
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1" if SPEED in self.modes else ""}):
            return review_index.load_index(index, **(expected | overrides))

    def test_reads_and_retains_all_raw_marks_in_both_policies(self):
        for modes in ((CHECKED, SPEED), ("none",)):
            with self.subTest(modes=modes):
                self.modes = modes
                self.index["modes"] = list(modes)
                if modes == ("none",):
                    del self.records["diagnostic"]["dependencies"][SPEED]
                    del self.records["builds"]["byMode"][SPEED]
                    del self.records["rosters"]["byMode"][SPEED]
                pin = self.write_bundle()
                checked = self.load(pin)
                self.assertEqual(checked.index_mark.sha256, pin.sha256)
                self.assertEqual(tuple(checked.record_marks), schema.RECORDS)
                for name, mark in checked.record_marks.items():
                    self.assertEqual(mark.path, Path(self.index[name]["path"]))
                    self.assertEqual(mark.sha256, self.index[name]["sha256"])
                self.assertEqual(checked.records, self.records)
                checked.records["profile"].clear()
                self.assertEqual(checked.records, self.records)
                checked.recheck()

    def test_requires_independent_pins_for_index_and_every_record(self):
        pin = self.write_bundle()
        for bad in ("", "X" * 64, "0" * 64):
            with self.subTest(pin=bad), self.assertRaises(ValueError):
                self.load(Input(pin.path, bad))
        self.index_path.write_bytes(self.index_path.read_bytes() + b" ")
        with self.assertRaisesRegex(ValueError, "pinned input changed"):
            self.load(pin)
        for name in schema.RECORDS:
            with self.subTest(record=name), self.assertRaisesRegex(ValueError, "pinned input changed"):
                pin = self.write_bundle()
                path = Path(self.index[name]["path"])
                path.write_bytes(path.read_bytes() + b" ")
                self.load(pin)

    def test_checks_index_shape_and_identity_before_following_paths(self):
        self.index["diagnostic"]["path"] = str(self.index_path.parent / "missing.json")
        original = deepcopy(self.index)
        for key, value, message in (
            ("extra", 1, "^index$"),
            ("version", True, r"index\.version"),
            ("version", 2, r"index\.version"),
            ("revision", "3" * 40, r"index\.revision"),
            ("raven", "4" * 40, r"index\.raven"),
            ("modes", [SPEED, CHECKED], r"index\.modes"),
            ("modes", ["none"], r"index\.modes"),
            ("comparisons", original["builds"], "repeated review path"),
        ):
            with self.subTest(key=key, value=value), self.assertRaisesRegex(ValueError, message):
                self.index = {**original, key: value}
                self.load(self.write_index())
        self.index = original
        del self.index["comparisons"]
        with self.assertRaisesRegex(ValueError, "^index$"):
            self.load(self.write_index())

    def test_rejects_noncanonical_wire_data_before_schema(self):
        for raw, message in (
            (br'{"outer":{"version":1,"versi\u006fn":1}}', "duplicate JSON key"),
            (b'{"n":-0}', "noncanonical number"),
            (b'{"n":1.0}', "unexpected JSON number"),
            (b'{"n":1e0}', "unexpected JSON number"),
            (b'{"n":NaN}', "unexpected JSON number"),
            (b'{"n":9223372036854775808}', "outside signed 64-bit range"),
            (b'{"n":-9223372036854775809}', "outside signed 64-bit range"),
            (b'{"n":"\xff"}', "utf-8"),
            (b'{"n":' + b'[' * 32 + b'0' + b']' * 32 + b'}', "nesting limit"),
            (b'[]', "expected a JSON object"),
        ):
            with self.subTest(raw=raw), self.assertRaisesRegex(ValueError, message):
                self.load(self.write_index(raw))
        self.write_bundle()
        raw = wire(self.records["comparisons"]).replace(b'"version": 1', b'"version": 1, "version": 1')
        self.write_record("comparisons", raw)
        with self.assertRaisesRegex(ValueError, "duplicate JSON key"):
            self.load(self.write_index())

    def test_bounds_document_bytes_before_reading(self):
        pin = self.write_bundle()
        for path in (pin.path, Path(self.index["profile"]["path"])):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "invalid bounded regular file"):
                pin = self.write_bundle()
                with path.open("ab") as output:
                    output.truncate(schema.MAX_LOG + 1)
                self.load(pin)

    def test_rejects_missing_and_noncanonical_record_paths(self):
        pin = self.write_bundle()
        path = Path(self.index["profile"]["path"])
        path.unlink()
        with self.assertRaises(FileNotFoundError):
            self.load(pin)
        self.index["profile"]["path"] = f"{path.parent}/./{path.name}"
        with self.assertRaisesRegex(ValueError, r"index\.profile\.path"):
            self.load(self.write_index())

    def test_refuses_symlink_components_and_hard_linked_review_files(self):
        pin = self.write_bundle()
        profile = Path(self.index["profile"]["path"])
        moved = profile.with_suffix(".moved")
        profile.rename(moved)
        profile.symlink_to(moved)
        with self.assertRaisesRegex(ValueError, "invalid bounded regular file"):
            self.load(pin)
        profile.unlink()
        moved.rename(profile)
        alias = profile.parent.parent / "alias"
        alias.symlink_to(profile.parent, target_is_directory=True)
        self.index["profile"]["path"] = str(alias / profile.name)
        with self.assertRaises((OSError, ValueError)):
            self.load(self.write_index())
        self.index["profile"]["path"] = str(profile)
        for path in (profile, pin.path):
            with self.subTest(path=path):
                link = path.with_suffix(".linked")
                os.link(path, link)
                try:
                    with self.assertRaisesRegex(ValueError, "invalid bounded regular file"):
                        self.load(self.write_index())
                finally:
                    link.unlink()

    def test_refuses_review_file_owned_by_another_user(self):
        pin = self.write_bundle()
        other = os.geteuid() + 1
        with patch("review_index.os.geteuid", return_value=other):
            with self.assertRaisesRegex(ValueError, "review file belongs to another user"):
                self.load(pin)

    def test_refuses_reused_identity_with_different_path_spellings(self):
        # Cover the identity guard on filesystems where different spellings
        # can resolve to one singly linked file.
        pin = self.write_bundle()
        checked = self.load(pin)
        diagnostic, profile = checked.record_marks["diagnostic"], checked.record_marks["profile"]
        read_record = review_index._read_record

        def reused(ref, name, excluded_roots):
            mark, body = read_record(ref, name, excluded_roots)
            return (replace(profile, identity=diagnostic.identity) if name == "profile" else mark), body

        with patch.object(review_index, "_read_record", side_effect=reused):
            with self.assertRaisesRegex(ValueError, "reused review file identity"):
                self.load(pin)

    def test_refuses_diagnostic_replaced_between_validation_reads(self):
        from check import load_review

        pin = self.write_bundle()
        diagnostic = Path(self.index["diagnostic"]["path"])

        def replace_diagnostic(*args):
            replacement = diagnostic.with_suffix(".replacement")
            replacement.write_bytes(diagnostic.read_bytes())
            replacement.replace(diagnostic)
            return load_review(*args)

        with patch("check.load_review", side_effect=replace_diagnostic):
            with self.assertRaisesRegex(ValueError, "file changed between validation reads"):
                self.load(pin)

    def test_refuses_compiler_version_different_from_checkout_pin(self):
        self.records["builds"]["compilerVersion"] = "dev-0000-00"
        with self.assertRaisesRegex(ValueError, "builds.compilerVersion"):
            self.load(self.write_bundle())

    def test_refuses_wrong_archive_vector_and_subordinate_identity(self):
        alternate = self.archive.with_name("alternate")
        alternate.mkdir()
        with self.assertRaisesRegex(ValueError, r"diagnostic\.archive"):
            self.load(self.write_bundle(), archive=alternate)
        diagnostic = self.records["diagnostic"]
        diagnostic["vectorSha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, r"diagnostic\.vectorSha256"):
            self.load(self.write_bundle())
        diagnostic["vectorSha256"] = schema.VECTOR_SHA
        self.records["transcripts"]["raven"] = "3" * 40
        with self.assertRaisesRegex(ValueError, r"transcripts\.raven"):
            self.load(self.write_bundle())

    def test_refuses_empty_closure_missing_link_and_omitted_package_source(self):
        targets = self.records["builds"]["byMode"]["none"]
        original = deepcopy(targets)
        target = targets["desktopimageTests"]
        del target["link"]
        with self.assertRaisesRegex(ValueError, r"builds\.none\.desktopimageTests"):
            self.load(self.write_bundle())
        targets.update(deepcopy(original))
        targets["desktopimageTests"]["dependencies"]["source_files"].clear()
        with self.assertRaisesRegex(ValueError, r"desktopimageTests\.dependencies\.source_files"):
            self.load(self.write_bundle())
        targets.update(deepcopy(original))
        del targets["desktopimageTests"]["dependencies"]["source_files"][str(self.extra_source)]
        with self.assertRaisesRegex(ValueError, "tracked package sources differ"):
            self.load(self.write_bundle())

    def test_refuses_conflicting_metadata_and_pins(self):
        lane = self.records["profile"]["lanes"]["random"]
        prior = deepcopy(lane)
        lane["metadata"]["timestamp"] = lane["generated"]["timestamp"]["held"]
        with self.assertRaisesRegex(ValueError, r"profile\.lanes\.random\.generated"):
            self.load(self.write_bundle())
        lane.clear()
        lane.update(deepcopy(prior))
        lane["currentSample"]["sha256"] = lane["heldSample"]["sha256"]
        self.assertNotEqual(lane["generated"]["timestamp"]["held"], lane["generated"]["timestamp"]["current"])
        with self.assertRaisesRegex(ValueError, "same sample bytes"):
            self.load(self.write_bundle())
        lane.update(prior)
        # Pin the same input path with a different digest in another record.
        self.records["comparisons"]["grouped"] = {**lane["heldSample"], "sha256": "0" * 64}
        with self.assertRaisesRegex(ValueError, "conflicting pin"):
            self.load(self.write_bundle())

    def test_keeps_legacy_diagnostic_closure_requirement(self):
        for mode in self.modes:
            for closure in (self.records["diagnostic"]["dependencies"][mode],
                            self.records["builds"]["byMode"][mode]["replay"]["dependencies"]):
                sources = closure["source_files"]
                vendor, = (path for path in sources if "/vendor/raven/quint-odin/" in path)
                del sources[vendor]
        with self.assertRaisesRegex(ValueError, "incomplete reviewed Odin closure"):
            self.load(self.write_bundle())

    def test_refuses_foreign_probe_source_and_symlinked_archive(self):
        ref = self.records["rosters"]["probeSource"]
        source = ref["path"]
        ref["path"] = str(self.checkout.parent / "elsewhere/probes.py")
        with self.assertRaisesRegex(ValueError, r"rosters\.probeSource\.path"):
            self.load(self.write_bundle())
        ref["path"] = source
        alias = self.archive.with_name("alias")
        alias.symlink_to(self.archive, target_is_directory=True)
        self.records["diagnostic"]["archive"] = str(alias)
        with self.assertRaisesRegex(ValueError, "canonical absolute operand"):
            self.load(self.write_bundle(), archive=alias)

    def test_recheck_refuses_same_byte_replacement(self):
        checked = self.load(self.write_bundle())
        mark = checked.record_marks["rosters"]
        replacement = mark.path.with_suffix(".replacement")
        replacement.write_bytes(mark.path.read_bytes())
        replacement.replace(mark.path)
        with self.assertRaisesRegex(ValueError, "evidence identity changed"):
            checked.recheck()
