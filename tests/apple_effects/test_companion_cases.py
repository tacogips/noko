"""Targeted offline controls for the Apple companion runner."""

from contextlib import ExitStack
import io
import json
import os
from pathlib import Path
import platform
import pwd
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import companion_cases as companion


class CompanionCases(unittest.TestCase):
    def setUp(self):
        home = pwd.getpwuid(os.getuid()).pw_dir
        companion.live_directory(home)
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="apple controls ", dir=home)))
        old_mask = os.umask(0o077)
        self.addCleanup(os.umask, old_mask)
        self.log = io.BytesIO()

    def tar(self, entries):
        archive = self.root / "sample.tar.gz"
        with tarfile.open(archive, "w:gz") as stream:
            for name, kind, mode in entries:
                info = tarfile.TarInfo(name)
                info.type, info.mode = kind, mode
                if info.isreg():
                    info.size = 4
                    stream.addfile(info, io.BytesIO(b"test"))
                else:
                    info.linkname = "/outside/mirror" if info.issym() or info.islnk() else ""
                    stream.addfile(info)
        return archive

    def test_verified_inventory_and_exact_aliases(self):
        archive = self.tar([
            ("python", tarfile.DIRTYPE, 0o777),
            (f"python/{companion.PYTHON}", tarfile.REGTYPE, 0o755),
            (f"python/{companion.LIBPYTHON}", tarfile.REGTYPE, 0o644),
            (f"python/{companion.STDLIB}/encodings/__init__.py", tarfile.REGTYPE, 0o644),
            *((f"python/{alias}", tarfile.SYMTYPE, 0o777) for alias in sorted(companion.ALIASES)),
        ])
        mirror = self.root / "offline mirror" / companion.PIN
        inventory, omitted = companion.unpack(archive, mirror)
        self.assertEqual(omitted, companion.ALIASES)
        self.assertFalse(any(os.path.lexists(mirror / alias) for alias in omitted))
        companion.verify_mirror(mirror, inventory)
        (mirror / companion.LIBPYTHON).write_bytes(b"changed")
        with self.assertRaisesRegex(companion.Refusal, "mirror file changed"):
            companion.verify_mirror(mirror, inventory)

    def test_rejects_traversal_unlisted_links_duplicates_and_alias_substitution(self):
        cases = (
            ([("python/../escape", tarfile.REGTYPE, 0o644)], "unsafe archive member"),
            ([("python/lib/link", tarfile.SYMTYPE, 0o777)], "unsupported archive member"),
            ([("python/lib/hard", tarfile.LNKTYPE, 0o644)], "unsupported archive member"),
            ([("python/bin/python3", tarfile.REGTYPE, 0o755)], "expected a symbolic alias"),
            ([("python/lib", tarfile.DIRTYPE, 0o755)] * 2, "duplicate archive member"),
        )
        for index, (entries, refusal) in enumerate(cases):
            with self.subTest(refusal=refusal):
                with self.assertRaisesRegex(companion.Refusal, refusal):
                    companion.unpack(self.tar(entries), self.root / str(index))
        self.assertFalse((self.root / "escape").exists())

    def test_loader_resolves_inherited_runpath_and_rejects_missing_and_escaping_loads(self):
        prefix = self.root / "offline mirror"
        python = prefix / companion.PYTHON
        lib = prefix / "lib/libtest.dylib"
        dependency = prefix / "lib/libdependency.dylib"
        extension = prefix / "lib/python3.13/lib-dynload/test.so"
        for path in (python, lib, dependency, extension):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        loads, paths = companion.load_commands(
            "Load command 0\n          cmd LC_RPATH\n      cmdsize 32\n"
            "         path @executable_path/../lib (offset 12)\n"
            "Load command 1\n          cmd LC_LOAD_DYLIB\n      cmdsize 56\n"
            "         name @rpath/libtest.dylib (offset 24)\n", python)
        images = {python: (loads, paths), lib: (["@rpath/libdependency.dylib"], []),
                  dependency: ([], []), extension: (["@rpath/libtest.dylib"], [])}
        companion.verify_loads(prefix, images, self.log)
        self.assertIn(os.fsencode(dependency), self.log.getvalue())
        for load, reason in (("@rpath/missing.dylib", "unresolved Mach-O load"),
                             ("@loader_path/../../../../outside.dylib", "escaping Mach-O loader path")):
            with self.subTest(load=load):
                images[lib] = ([load], [])
                with self.assertRaisesRegex(companion.Refusal, reason):
                    companion.verify_loads(prefix, images, self.log)

    def test_evidence_external_ancestry_and_physical_live_path_controls(self):
        external = self.root / "external volume"
        external.mkdir()
        assigned = external / "assigned"
        assigned.mkdir()
        for mode in (0o775, 0o1777):
            external.chmod(mode)
            with self.assertRaisesRegex(companion.Refusal, "unsafe live directory"):
                companion.live_directory(assigned, private=True)
        alias = self.root / "linked run"
        alias.symlink_to(assigned)
        with self.assertRaisesRegex(companion.Refusal, "unsafe live directory"):
            companion.live_directory(alias, private=True)
        with patch.dict(os.environ, RAVEN_RUN_DIR=str(alias)):
            evidence, expected_run = companion.evidence_directory(str(alias / "companion"))
            self.assertEqual((evidence, expected_run), (assigned / "companion", assigned))
            with self.assertRaisesRegex(companion.Refusal, "outside RAVEN_RUN_DIR"):
                companion.evidence_directory(str(self.root / "outside"))

    def test_copies_only_regular_named_evidence_and_reports_partial_results(self):
        live = self.root / "install"
        case = live / "bootstrap"
        case.mkdir(parents=True)
        (case / "attempts.jsonl").write_bytes(b'{"status":1}\n')
        (case / "handoff.json").symlink_to(case / "attempts.jsonl")
        (case / "attachment.key").write_bytes(b"fixture key")
        dest = self.root / "receipt"
        missing = companion.copy_records(live, dest, companion.INSTALL_EVIDENCE, self.log)
        self.assertEqual(missing, ["bootstrap/bootstrap.json", "bootstrap/handoff.json"])
        self.assertEqual(list((dest / "bootstrap").iterdir()), [dest / "bootstrap/attempts.jsonl"])
        self.assertEqual((dest / "bootstrap/attempts.jsonl").read_bytes(), b'{"status":1}\n')

    def test_private_layout_ignores_inherited_build_root_and_cleans_after_failure(self):
        sentinel = self.root / "unsafe build root"
        sentinel.mkdir()
        sentinel.chmod(0o775)
        marker = sentinel / "sentinel"
        marker.write_bytes(b"untouched")
        outer_env = dict(companion.SYSTEM_ENV, HOME=str(self.root))
        runs = set()
        for inherited in (None, "", str(sentinel), str(self.root)):
            with self.subTest(inherited=inherited), patch.dict(os.environ):
                if inherited is None:
                    os.environ.pop("ODIN_BUILD_ROOT", None)
                else:
                    os.environ["ODIN_BUILD_ROOT"] = inherited
                with self.assertRaisesRegex(RuntimeError, "simulated suite failure"), ExitStack() as scratch:
                    run = companion.live_run(scratch, self.log, outer_env)
                    top = run.parents[1]
                    self.assertEqual(top.parent, Path(pwd.getpwuid(os.getuid()).pw_dir))
                    self.assertNotIn(run, runs)
                    runs.add(run)
                    self.assertEqual(companion.private_environment(run)["TMPDIR"], str(run))
                    raise RuntimeError("simulated suite failure")
                self.assertFalse(os.path.lexists(top))
                self.assertEqual(os.environ.get("ODIN_BUILD_ROOT"), inherited)
                self.assertEqual(marker.read_bytes(), b"untouched")

    def test_cli_refuses_missing_or_altered_archive_and_missing_selected_binary_before_launch(self):
        self.assertEqual((sys.platform, platform.machine()), ("darwin", "arm64"))
        assigned = self.root / "assigned"
        fixture = assigned / "fixture-bin"
        app = fixture / "NokoAppleNotifier.app/Contents/MacOS"
        app.mkdir(parents=True)
        shipped = self.root / "selected-noko"
        opposite = self.root / "stale-noko"
        for path in (fixture / "noko", app / "NokoAppleNotifier", shipped, opposite):
            path.write_text("must not execute\n")
            path.chmod(0o700)
        archive_dir = self.root / "archives"
        archive_dir.mkdir(mode=0o700)
        archive = archive_dir / companion.ARCHIVE
        env = dict(companion.SYSTEM_ENV, RAVEN_RUN_DIR=str(assigned),
                   NOKO_APPLE_TEST_PYTHON_ARCHIVE=str(archive), HOME=str(self.root))

        def refuse(label, phase):
            evidence = assigned / label
            result = subprocess.run([sys.executable, "-B", companion.HERE / "companion_cases.py", evidence,
                                     "--fixture-bin", fixture, "--shipped", shipped], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1, result.stderr)
            records = [json.loads(line) for line in (evidence / "companion.log").read_bytes().splitlines()]
            self.assertEqual(records[-1], {"event": "runner exit", "status": 1})
            self.assertTrue(any(record.get("phase") == phase and record["event"] == "failure" for record in records))
            self.assertFalse(any(record["event"] == "suite exit" for record in records))
            return records, result.stderr

        _, diagnostic = refuse("missing-archive", "archive verification")
        self.assertIn(companion.SHA256, diagnostic)
        archive.write_bytes(b"altered gzip bytes")
        records, diagnostic = refuse("altered-archive", "archive verification")
        self.assertIn("SHA-256 mismatch", diagnostic)
        self.assertTrue(any(record["event"] == "archive digest" for record in records))
        archive.unlink()
        archive.symlink_to(opposite)
        refuse("linked-archive", "archive verification")
        shipped.unlink()
        refuse("missing-selected", "native inputs")
        self.assertTrue(opposite.is_file())


if __name__ == "__main__":
    unittest.main()
