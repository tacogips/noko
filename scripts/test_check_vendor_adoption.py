"""Exercise the tracked consumer scan with generated changes to pinned fixtures."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import check_vendor_adoption as adoption


DELIVERY = "odin/desktopdelivery/local/build_darwin_test.odin"
OFFLINE_READER = "tests/desktop_image_seed_v1/check.py"


class HistoricalWitnessTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.tracked = list(adoption.HISTORICAL_WITNESSES)
        for name in self.tracked:
            self.write(name, (adoption.ROOT / name).read_bytes())
        self.tracked.append("consumer.odin")
        self.write("consumer.odin", b'foreign import sqlite "vendor/hako/lib/libhako_sqlite.a"\n')
        self.archive = self.root / "vendor/hako/lib/libhako_sqlite.a"
        self.retired = f"vendor/hako/{adoption.OLD_DIR}".encode()

    def write(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def replace(self, name, old, new):
        data = (self.root / name).read_bytes()
        self.assertEqual(data.count(old), 1)
        self.write(name, data.replace(old, new))

    def scan(self):
        tracked = "\0".join(self.tracked) + "\0"
        with (
            patch.object(adoption, "ROOT", self.root),
            patch.object(adoption, "VENDOR", self.root / "vendor"),
            patch.object(adoption, "archive_path", return_value=self.archive),
            patch.object(adoption, "git", return_value=tracked) as git,
            redirect_stdout(io.StringIO()),
        ):
            imports = adoption.check_consumers()
        git.assert_called_once_with("ls-files", "-z")
        return imports

    def test_exact_witnesses_are_accepted_with_current_archive(self):
        self.assertEqual(self.scan(), 1)

    def test_moved_file_is_refused(self):
        moved = str(Path(DELIVERY).with_name("moved_darwin_test.odin"))
        (self.root / DELIVERY).rename(self.root / moved)
        self.tracked[self.tracked.index(DELIVERY)] = moved
        with self.assertRaisesRegex(ValueError, r"moved_darwin_test\.odin:\d+:\d+: retired vendor build path"):
            self.scan()

    def test_symlink_cannot_keep_moved_file_at_pinned_path(self):
        path = self.root / DELIVERY
        moved = path.rename(path.with_name("moved_darwin_test.odin"))
        path.symlink_to(moved.name)
        with self.assertRaisesRegex(ValueError, "historical vendor witness must remain at its pinned path"):
            self.scan()

    def test_missing_tracked_witness_is_refused(self):
        self.tracked.remove(OFFLINE_READER)
        with self.assertRaisesRegex(ValueError, r"missing tracked historical vendor witnesses: .*seed_v1/check\.py"):
            self.scan()

    def test_missing_occurrence_is_refused(self):
        self.replace(DELIVERY, self.retired, b"vendor/hako/lib")
        with self.assertRaisesRegex(ValueError, "missing historical vendor path occurrence"):
            self.scan()

    def test_extra_occurrence_on_pinned_line_is_refused(self):
        line_tail = b'if retired_hako else "source/vendor/hako/lib"'
        self.replace(DELIVERY, line_tail, line_tail + b" // " + self.retired)
        with self.assertRaisesRegex(ValueError, r"build_darwin_test\.odin:95:\d+: retired vendor build path"):
            self.scan()

    def test_occurrence_on_wrong_line_is_refused(self):
        self.replace(DELIVERY, b'\thako_directory := "', b'\n\thako_directory := "')
        with self.assertRaisesRegex(ValueError, r"build_darwin_test\.odin:96:28: retired vendor build path"):
            self.scan()

    def test_wrong_tag_is_refused_at_same_occurrence(self):
        self.replace(OFFLINE_READER, b'b"hako-sqlite"', b'b"hako-legacy"')
        with self.assertRaisesRegex(ValueError, "historical vendor witness bytes changed"):
            self.scan()

    def test_mutated_path_is_refused_at_same_occurrence(self):
        self.replace(DELIVERY, self.retired + b'"', self.retired + b'-other"')
        with self.assertRaisesRegex(ValueError, "historical vendor witness bytes changed"):
            self.scan()

    def test_line_endings_are_part_of_pinned_bytes(self):
        data = (self.root / OFFLINE_READER).read_bytes()
        self.write(OFFLINE_READER, data.replace(b"\n", b"\r\n"))
        with self.assertRaisesRegex(ValueError, "historical vendor witness bytes changed"):
            self.scan()

    def test_active_use_at_original_occurrence_is_refused(self):
        self.replace(DELIVERY, b'if retired_hako else', b'if true else')
        with self.assertRaisesRegex(ValueError, "historical vendor witness bytes changed"):
            self.scan()

    def test_active_use_outside_pinned_file_is_refused(self):
        self.tracked.append("active.py")
        self.write("active.py", b'load_archive("' + self.retired + b'/libhako_sqlite.a")\n')
        with self.assertRaisesRegex(ValueError, r"active\.py:1:\d+: retired vendor build path"):
            self.scan()

    def test_foreign_import_in_pinned_file_is_refused_by_import_scan(self):
        path = self.root / DELIVERY
        self.write(DELIVERY, path.read_bytes() + b'\nforeign import other "../../../vendor/hako/lib/other.a"\n')
        with self.assertRaisesRegex(ValueError, r"foreign import .*other\.a must name vendor/hako/lib/libhako_sqlite\.a"):
            self.scan()


if __name__ == "__main__":
    unittest.main()
