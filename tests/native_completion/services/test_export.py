"""Focused tests for the offline delivery exporter."""

from contextlib import contextmanager, redirect_stdout
import hashlib
from io import StringIO
import json
import os
from pathlib import Path
import struct
from subprocess import CompletedProcess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import export


VALGRIND = "core/sys/valgrind"
VALGRIND_MEMBERS = {
    f"{name}.odin": (f"#+build amd64\npackage sys_valgrind\n\n"
                    f'import "base:intrinsics"\n\n{name}_fixture :: 1\n').encode()
    for name in ("callgrind", "helgrind", "memcheck", "valgrind")
}
NIGHTLY_VERSIONS = (
    b"odin version dev-2026-12-nightly\n",
    b"odin version dev-2026-12-nightly:709b1cf\n",
    b"odin version dev-2026-12-nightly:abcdef0\n",
    b"odin version dev-2026-12-nightly:abcdef01\n",
    b"odin version dev-2026-12-nightly:0123456789abcdef0123456789abcdef01234567\n",
)


class ExportTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(directory).resolve()

    def write(self, relative, data):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_odinpins_and_literals(self):
        data = b"""
// import "wrong/line"
/* comment /* import "wrong/nested" */ import "wrong/block" */
package test
import tcp "core:net"
import "base:runtime"
foreign import frameworks {"system:AppKit.framework", "system:c"}
foreign import archive "../../../vendor/hako/.raven/libhako_sqlite.a"
text :: `import "wrong/raw"`
escaped :: "import \\"wrong/interpreted\\""
asset :: #load("assets/hello world.txt", string)
"""
        self.assertEqual(list(export.references(data)), [
            ("package", "core:net"),
            ("package", "base:runtime"),
            ("foreign", "system:AppKit.framework"),
            ("foreign", "system:c"),
            ("foreign", "../../../vendor/hako/.raven/libhako_sqlite.a"),
            ("file", "assets/hello world.txt"),
        ])
        with self.assertRaisesRegex(export.ExportError, "literal"):
            list(export.references(b"data :: #load(UNREVIEWED_PATH)"))

    def test_darwin_arm64_file_selection(self):
        self.assertTrue(export.platform_file("start_darwin_arm64.odin", b"#+build darwin, linux arm64\n"))
        self.assertTrue(export.platform_file("start.odin", b"#+build darwin:default\n#+build !amd64\n"))
        for name in ("start_darwin_amd64.odin", "start_linux.odin", "start_test.odin"):
            with self.subTest(name=name):
                self.assertFalse(export.platform_file(name, b""))
        self.assertFalse(export.platform_file("start.odin", b"#+build !darwin\n"))

    def test_only_compiler_intrinsics_can_be_documentation_only(self):
        path = "base/intrinsics/intrinsics.odin"
        body = b"// Documentation\n#+build ignore\npackage intrinsics\n"
        self.assertFalse(export.platform_file("intrinsics.odin", body))
        self.assertTrue(export.intrinsic_declarations("compiler", path, body))
        self.assertFalse(export.intrinsic_declarations("source", path, body))
        self.assertFalse(export.intrinsic_declarations("compiler", "base/runtime/runtime.odin", body))
        for bad in (b"", body.replace(b"ignore", b"linux"), body.replace(b"intrinsics", b"other")):
            self.assertFalse(export.intrinsic_declarations("compiler", path, bad))

    def compiler_inputs_with_valgrind(self, members, *, package=VALGRIND, tree="compiler"):
        fixture = Path(self.enterContext(tempfile.TemporaryDirectory(dir=self.root)))
        prefix = fixture.relative_to(self.root)
        origin = fixture / "checkout"
        compiler = fixture / "odin"
        self.write(prefix / "checkout/VERSION", b"0.0.0\n")
        for role in export.ROLES:
            self.write(prefix / "checkout" / role / "main.odin", b'package main\nimport "core:sync"\n')
        for vendor in ("emaki", "soko"):
            self.write(prefix / "checkout" / "vendor" / vendor / "pkg/pkg.odin", b"package pkg\n")
        sync = "package sync\n"
        if tree == "compiler":
            sync += f'import "core:{package.removeprefix("core/")}"\n'
        self.write(prefix / "odin/core/sync/sync.odin", sync.encode())
        for name in ("builtin", "runtime"):
            self.write(prefix / "odin/base" / name / "main.odin", f"package {name}\n".encode())
        self.write(prefix / "odin/base/intrinsics/intrinsics.odin", b"#+build ignore\npackage intrinsics\n")
        if tree == "source":
            self.write(prefix / "checkout" / export.ROLES[0] / "main.odin",
                       b'package main\nimport "../../../core/sys/valgrind"\n')
        package_dir = (compiler if tree == "compiler" else origin) / package
        package_dir.mkdir(parents=True)
        for name, data in members.items():
            (package_dir / name).write_bytes(data)
        hako = self.write(prefix / "libhako_sqlite.a", b"!<arch>\n")
        tls = self.write(prefix / "tls/tls.odin",
                         b'package tls\nimport "../../../emaki/pkg"\nimport "../../../soko/pkg"\n').parent
        tracked = MagicMock()
        tracked.entries = {f"vendor/{name}": export.GitEntry(b"160000", "1" * 40)
                           for name in ("emaki", "hako", "odin-http-client")}
        tracked.files.side_effect = lambda relative: [
            path.relative_to(origin).as_posix() for path in (origin / relative).iterdir()]
        tracked.export.side_effect = lambda relative, target: export.copy_file(origin / relative, target)
        return export.CompilerInputs(tracked, fixture / "source", compiler, fixture / "toolchain", hako, tls)

    def test_stage_keeps_original_valgrind_files_in_toolchain(self):
        inputs = self.compiler_inputs_with_valgrind(VALGRIND_MEMBERS)
        inputs.stage()
        staged = inputs.roots["compiler"] / VALGRIND
        self.assertEqual({path.name: path.read_bytes() for path in staged.iterdir()}, VALGRIND_MEMBERS)
        self.assertFalse((inputs.roots["source"] / VALGRIND).exists())

    def test_stage_refuses_changed_valgrind_membership(self):
        missing = VALGRIND_MEMBERS.copy()
        del missing["memcheck.odin"]
        for members in ({}, missing, {**VALGRIND_MEMBERS, "invented.odin": VALGRIND_MEMBERS["memcheck.odin"]}):
            with self.subTest(members=members.keys()):
                inputs = self.compiler_inputs_with_valgrind(members)
                with self.assertRaisesRegex(export.ExportError, "unexpected compiler package membership"):
                    inputs.stage()

    def test_stage_refuses_changed_valgrind_declaration_or_constraint(self):
        body = VALGRIND_MEMBERS["memcheck.odin"]
        for data in (b"", body.replace(b"sys_valgrind", b"other"),
                     body.replace(b"amd64", b"linux"), body.replace(b"amd64", b"amd64, arm64"),
                     body.replace(b"amd64", b"amd64\n#+build darwin"), body + b"\n#+build linux\n"):
            with self.subTest(header=data.splitlines()[:3]):
                inputs = self.compiler_inputs_with_valgrind({**VALGRIND_MEMBERS, "memcheck.odin": data})
                with self.assertRaisesRegex(export.ExportError,
                                            "unexpected compiler package declaration or build constraint"):
                    inputs.stage()

    def test_stage_refuses_inactive_lookalikes(self):
        for tree, package in (("source", VALGRIND), ("compiler", "core/sys/other")):
            with self.subTest(tree=tree, package=package):
                inputs = self.compiler_inputs_with_valgrind(VALGRIND_MEMBERS, package=package, tree=tree)
                with self.assertRaisesRegex(export.ExportError, f"no Darwin arm64 sources for package: {package}"):
                    inputs.stage()

    def test_copy_verifies_blob_and_materializes_regular_file(self):
        data = b"prepared"
        origin = self.write("origin", data)
        output = self.root / "export" / "copy"
        blob = hashlib.sha1(b"blob 8\0" + data).hexdigest()
        export.copy_file(origin, output, expected=blob, git_blob=True)
        self.assertEqual(output.read_bytes(), data)
        self.assertNotEqual(output.stat().st_ino, origin.stat().st_ino)
        self.assertEqual(output.stat().st_mode & 0o777, 0o600)
        alias = self.root / "alias"
        alias.symlink_to(origin)
        with self.assertRaisesRegex(export.ExportError, "alias"):
            export.copy_file(alias, self.root / "other")
        with self.assertRaisesRegex(export.ExportError, "pin mismatch"):
            export.copy_file(origin, self.root / "bad", expected="a" * 64)

    def test_sdk_aliases_and_transitive_install_names(self):
        sdk = self.root / "SDK"
        lib = self.write("SDK/usr/lib/libMain.A.tbd", rb"""
install-name: /usr/lib/libMain.A.dylib
reexported-libraries: ['\/System\/Library\/Frameworks\/Example.framework\/Versions\/A\/Example']
""")
        (lib.parent / "libMain.tbd").symlink_to(lib.name)
        framework = self.write("SDK/System/Library/Frameworks/Example.framework/Versions/A/Example.tbd",
                               b"install-name: /usr/lib/libSystem.B.dylib")
        system = self.write("SDK/usr/lib/libSystem.B.tbd", b"system")
        self.write("SDK/usr/lib/libUnused.tbd", b"unused")
        self.assertEqual(dict(export.sdk_members(sdk, {"Main"})), {
            "usr/lib/libMain.tbd": lib,
            "usr/lib/libMain.A.tbd": lib,
            "System/Library/Frameworks/Example.framework/Versions/A/Example.tbd": framework,
            "usr/lib/libSystem.B.tbd": system,
        })
        outside = self.write("outside.tbd", b"not an SDK member")
        (sdk / "usr/lib/libEscape.tbd").symlink_to(outside)
        with self.assertRaisesRegex(export.ExportError, "escapes"):
            list(export.sdk_members(sdk, {"Escape"}))

    def stage_sdk_with_implicit_libraries(self, *, include_math):
        clt = self.root / "CLT"
        sdk = clt / "SDKs/MacOSX26.0.sdk"
        self.write(sdk / "SDKSettings.json", json.dumps({
            "SupportedTargets": {"macosx": {"Archs": ["arm64"], "ValidDeploymentTargets": ["14.0"]}},
        }).encode())
        self.write(sdk / "SDKSettings.plist", b"<plist/>")
        # The canonical entry must come from alias resolution.
        canonical = self.write(sdk / "usr/lib/libSystem.B.tbd", b"system")
        (canonical.parent / "libSystem.tbd").symlink_to(canonical.name)
        (canonical.parent / "libc.tbd").symlink_to("libSystem.tbd")
        if include_math:
            (canonical.parent / "libm.tbd").symlink_to("libSystem.tbd")
        self.write(sdk / "usr/lib/libUnused.tbd", b"unused")
        toolchain = self.root / "toolchain"
        inputs = export.CompilerInputs(None, self.root / "source", self.root / "odin", toolchain, None, None)
        target = toolchain / "sdk"
        # The temporary fixture cannot satisfy Apple installation ownership.
        with (patch.object(export, "CLT", clt),
              patch.object(export, "apple_path", side_effect=lambda path: path.resolve(strict=True))):
            export.stage_sdk(sdk, target, inputs.system)
        return target / "usr/lib", canonical

    def test_stage_sdk_copies_implicit_library_aliases_and_canonical_stub(self):
        staged, canonical = self.stage_sdk_with_implicit_libraries(include_math=True)
        self.assertEqual({path.name for path in staged.iterdir()},
                         {"libc.tbd", "libm.tbd", "libSystem.tbd", "libSystem.B.tbd"})
        inodes = {canonical.stat().st_ino}
        for path in staged.iterdir():
            self.assertFalse(path.is_symlink())
            self.assertEqual(path.read_bytes(), canonical.read_bytes())
            inodes.add(path.stat().st_ino)
        self.assertEqual(len(inodes), 5)

    def test_stage_sdk_refuses_missing_implicit_math_stub(self):
        with self.assertRaisesRegex(export.ExportError, r"^SDK is missing linker stub for m$"):
            self.stage_sdk_with_implicit_libraries(include_math=False)

    def test_wrong_head_and_soko_gitlink_close_preflight(self):
        head = "1" * 40
        with patch.object(export.TrackedSource, "git", return_value=b"/different\n"):
            with self.assertRaisesRegex(export.ExportError, "expected a checkout"):
                export.TrackedSource(self.root, head, {})
        with patch.object(export.TrackedSource, "git",
                          side_effect=[os.fsencode(self.root) + b"\n", b"2" * 40 + b"\n"]):
            with self.assertRaisesRegex(export.ExportError, "must be at"):
                export.TrackedSource(self.root, head, {})
        listing = b"160000 commit " + b"3" * 40 + b"\tvendor/soko\0"
        with patch.object(export.TrackedSource, "git",
                          side_effect=[os.fsencode(self.root) + b"\n", head.encode() + b"\n", b"", listing]):
            with self.assertRaisesRegex(export.ExportError, "vendor/soko gitlink"):
                export.TrackedSource(self.root, head, {})

    def test_emaki_gekko_uses_pinned_sources_without_copying_aliases(self):
        alias, sub = export.EMAKI_GEKKO, export.GEKKO_SUBMODULE
        link = self.root / alias
        link.parent.mkdir(parents=True)
        link.symlink_to("../vendor/gekko")
        member = "/window/widget.odin"
        data = b"package window\n"
        self.write(sub + member, data)
        def blob(body):
            return hashlib.sha1(b"blob %d\0" % len(body) + body).hexdigest()

        tree = export.TrackedSource.__new__(export.TrackedSource)
        tree.root = self.root
        tree.entries = {alias: export.GitEntry(b"120000", blob(b"../vendor/gekko")),
                        sub: export.GitEntry(b"160000", "4" * 40),
                        sub + member: export.GitEntry(b"100644", blob(data))}
        tree.children = {sub + "/window": [sub + member]}
        tree.revisions = {}
        target = self.root / "out" / (alias + member)
        with patch.object(tree, "add_repo") as checkout:
            self.assertEqual(tree.files(alias + "/window"), [alias + member])
            checkout.assert_called_once_with(sub, "4" * 40)
            tree.revisions[sub] = "4" * 40
            tree.export(alias + member, target)
            self.assertEqual(target.resolve(), target)
            self.assertEqual(target.read_bytes(), data)
            del tree.entries[sub]
            with self.assertRaisesRegex(export.ExportError, "gitlink"):
                tree.files(alias + "/window")
            link.unlink()
            link.symlink_to("../../gekko")
            with self.assertRaisesRegex(export.ExportError, "alias"):
                tree.files(alias + "/window")

    def test_child_requires_reviewed_pins_and_absolute_argv(self):
        base = ["--revision", "1" * 40, "--odin-root", "/compiler", "--sdk", "/sdk",
                "--stage-driver", "/driver", "--stage-driver-digest", "a" * 64]
        with self.assertRaisesRegex(export.ExportError, "both reviewed"):
            export.parse_args([*base, "--", "/usr/bin/true"])
        pins = ["--source-digest", "b" * 64, "--toolchain-digest", "c" * 64]
        args = export.parse_args([*base, *pins, "--", "/path with spaces/python", "-IB", "something"])
        self.assertEqual(args.child, ["/path with spaces/python", "-IB", "something"])
        with self.assertRaisesRegex(export.ExportError, "absolute path"):
            export.parse_args([*base, *pins, "--", "python", "something"])
        with self.assertRaisesRegex(export.ExportError, "no child"):
            export.parse_args([*base, "--observe", "--", "/usr/bin/true"])

    def test_child_sandbox_and_existing_delivery_gate(self):
        env = {"HOME": "/private/synthetic"}
        child = MagicMock()
        child.__enter__.return_value = child
        child.wait.return_value = 17
        driver = self.root / "driver"
        with patch.object(export.subprocess, "Popen", return_value=child) as launch:
            self.assertEqual(export.run_child(["/usr/bin/true"], env, self.root, driver), 17)
            self.assertEqual(launch.call_args.args[0], [*export.SANDBOX, "/usr/bin/true"])
            delivery = [sys.executable, "-IB", str(export.DELIVERY), "work", "cmd", "sibling", str(driver)]
            self.assertEqual(export.run_child(delivery, env, self.root, driver), 17)
            self.assertEqual(launch.call_args.args[0], delivery)
            delivery[6] = str(self.root / "other")
            launch.reset_mock()
            with self.assertRaisesRegex(export.ExportError, "supplied stage driver"):
                export.run_child(delivery, env, self.root, driver)
            launch.assert_not_called()

    def test_handoff_fails_before_launch_when_snapshot_pin_differs(self):
        arm = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" + bytes(24)
        driver = self.write("coordinator-driver", arm)
        args = SimpleNamespace(stage_driver=driver, stage_driver_digest=hashlib.sha256(arm).hexdigest(),
                               revision="1" * 40, odin_root=self.root, hako=driver, tls=self.root,
                               sdk=self.root, observe=False, source_digest="a" * 64,
                               toolchain_digest="b" * 64, child=["/usr/bin/true"])
        for tree, mismatch in (("source", ("c" * 64, "b" * 64)),
                               ("toolchain", ("a" * 64, "c" * 64))):
            with self.subTest(tree=tree):
                run = self.root / tree
                run.mkdir()
                with (patch.object(export, "TrackedSource"), patch.object(export, "CompilerInputs"),
                      patch.object(export, "stage_compiler"), patch.object(export, "stage_sdk"),
                      patch.object(export, "snapshot", side_effect=mismatch),
                      patch.object(export, "run_probe") as probe, patch.object(export, "run_child") as child):
                    with self.assertRaisesRegex(export.ExportError, f"{tree} snapshot differs"):
                        export.handoff(args, run, self.root)
                    probe.assert_not_called()
                    child.assert_not_called()

    def test_pinned_version_byte_grammar(self):
        accepted = (
            b"odin version dev-2026-12\n",
            b"odin version dev-2026-12:\n",
            b"odin version dev-2026-12:legacy\n",
            b"odin version dev-2026-12 \n",
            b"odin version dev-2026-12 legacy\n",
            b"odin version dev-2026-12:\x00\xff\r\t\n",
            b"odin version dev-2026-12 \x00\xff\r\t\n",
            *NIGHTLY_VERSIONS,
        )
        rejected = (
            b"", b"odin version dev-2026-12", b"odin version dev-2026-12\r\n",
            b"odin version dev-2026-12\tlegacy\n", b"odin version dev-2026-12x\n",
            b"odin version dev-2026-12\n\n", b"odin version dev-2026-12:old\nextra\n",
            b"odin version dev-2026-12 old\nextra\n",
            b"odin version dev-2026-12-nightly:\n",
            b"odin version dev-2026-12-nightly:abcdef\n",
            b"odin version dev-2026-12-nightly:0123456789abcdef0123456789abcdef012345678\n",
            b"odin version dev-2026-12-nightly:Abcdef0\n",
            b"odin version dev-2026-12-nightly:abcdefg\n",
            b"odin version dev-2026-12-nightly:abcdef\xff\n",
            b"odin version dev-2026-12-nightly:abcdef:\n",
            b"odin version dev-2026-12-nightly abcdef0\n",
            b"odin version dev-2026-11-nightly:abcdef0\n",
            b"odin version dev-2025-12-nightly:abcdef0\n",
            b"odin version dev-2026-12-Nightly\n",
            b"odin version dev-2026-12-nightly-extra\n",
            b"odin version dev-2026-12-nigh\ntly\n",
            b"odin version dev-2026-12-nightly:abc\ndef0\n",
            *(line[:-1] + tail for line in NIGHTLY_VERSIONS[:2] for tail in
              (b" \n", b"\t\n", b"\0\n", b"\r\n", b"", b"\n\n", b"\nextra\n", b"\nextra")),
        )
        for expected, outputs in ((True, accepted), (False, rejected)):
            for output in outputs:
                with self.subTest(output=output):
                    self.assertIs(export._has_pinned_version(output), expected)

    def test_version_echo_requires_the_exact_absolute_executable_bytes(self):
        exe = b"/staged compiler \xff/odin"
        for tail in (b" version dev-2026-12:\x00\xff\r\t\n",
                     b" version dev-2026-12-nightly:709b1cf\n"):
            with self.subTest(tail=tail):
                self.assertFalse(export._has_pinned_version(exe + tail))
                self.assertTrue(export._has_invoked_compiler_version(exe + tail, exe))
                for invalid in (b"./odin", b"/stage\0/odin", b"/stage\n/odin",
                                b"/stage/ODIN", b"/stage/odin-extra"):
                    self.assertFalse(export._has_invoked_compiler_version(invalid + tail, invalid))

    @contextmanager
    def handoff_fixture(self, stdout, *, mutated=False, status=0, stderr=b"", observe=False,
                        run_prefix=None):
        with tempfile.TemporaryDirectory(prefix=run_prefix, dir=self.root) as directory:
            run = Path(directory)
            prefix = run.relative_to(self.root)
            arm = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" + bytes(24)
            driver = self.write(prefix / "driver", arm + b"snapshot-driver")
            image = self.write(prefix / "compiler/odin", arm + (b"changed" if mutated else b""))
            for library in export.LIBRARIES:
                self.write(prefix / "compiler" / library, arm)
            # Stand in for the snapshot driver. Bind the fixture toolchain pin
            # to the staged compiler bytes, independently of its version response.
            source_pin = "a" * 64
            toolchain_pin = hashlib.sha256(arm).hexdigest()
            args = SimpleNamespace(stage_driver=driver, stage_driver_digest=hashlib.sha256(driver.read_bytes()).hexdigest(),
                                   revision="1" * 40, odin_root=image.parent, hako=driver, tls=run,
                                   sdk=run, observe=observe, source_digest=None if observe else source_pin,
                                   toolchain_digest=None if observe else toolchain_pin,
                                   child=[] if observe else ["/usr/bin/true"])

            def compiler_version(executable, verb, **kwargs):
                output = stdout(os.fsencode(executable)) if callable(stdout) else stdout
                return CompletedProcess([executable, verb], status, output, stderr)

            version = MagicMock(side_effect=compiler_version)

            def probe(command, **kwargs):
                self.assertEqual(command[:len(export.SANDBOX)], list(export.SANDBOX))
                executable, verb, *operands = command[len(export.SANDBOX):]
                if verb == "snapshot":
                    self.assertEqual(executable, run / "snapshot-driver")
                    tree, = operands
                    if tree == run / "source":
                        pin = source_pin
                    else:
                        self.assertEqual(tree, run / "toolchain")
                        pin = hashlib.sha256((tree / "odin").read_bytes()).hexdigest()
                    return CompletedProcess(command, 0, pin.encode("ascii") + b"\n", b"")
                return version(executable, verb, *operands, **kwargs)

            with (patch.object(export, "TrackedSource"), patch.object(export, "CompilerInputs"),
                  patch.object(export, "stage_sdk"), patch.object(export, "apple_link_manifest", return_value=b"{}\n"),
                  patch.object(export.subprocess, "run", side_effect=probe) as subprocess_run,
                  patch.object(export, "run_child", return_value=0) as child):
                yield args, run, version, child, subprocess_run

    def test_handoff_probes_the_pinned_compiler_and_launches_for_each_nightly_version(self):
        for output in NIGHTLY_VERSIONS:
            with self.subTest(output=output), self.handoff_fixture(output) as (args, run, version, child, probes):
                self.assertEqual(export.handoff(args, run, self.root), 0)
                toolchain = run / "toolchain"
                version.assert_called_once()
                self.assertEqual(version.call_args.args, (toolchain / "odin", "version"))
                self.assertEqual(version.call_args.kwargs["cwd"], run)
                self.assertEqual(version.call_args.kwargs["timeout"], 30)
                self.assertEqual(version.call_args.kwargs["env"]["ODIN_ROOT"], str(toolchain))
                verbs = [call.args[0][len(export.SANDBOX) + 1] for call in probes.call_args_list]
                self.assertEqual(verbs, ["snapshot", "snapshot", "version", "snapshot", "snapshot"])
                child.assert_called_once()
                argv, env, cwd, driver = child.call_args.args
                self.assertEqual((argv, cwd, driver), (args.child, self.root, args.stage_driver))
                self.assertEqual(env["NOKO_DELIVERY_SOURCE_DIGEST"], args.source_digest)
                self.assertEqual(env["NOKO_DELIVERY_TOOLCHAIN_DIGEST"], args.toolchain_digest)

    def test_handoff_accepts_the_sandboxed_compiler_argument_as_version_prefix(self):
        for line in (b"odin version dev-2026-12 legacy\n", *NIGHTLY_VERSIONS):
            with (self.subTest(line=line),
                  self.handoff_fixture(lambda exe: exe + line[len(b"odin"):], run_prefix="staged run ")
                  as (args, run, version, child, probes)):
                exe = run / "toolchain/odin"
                self.assertIn(b" ", os.fsencode(exe))
                self.assertEqual(export.handoff(args, run, self.root), 0)
                version.assert_called_once()
                self.assertEqual(probes.call_args_list[2].args[0], [*export.SANDBOX, exe, "version"])
                self.assertEqual(probes.call_count, 5)
                child.assert_called_once()

    def test_handoff_rejects_unbound_or_malformed_version_echoes(self):
        tail = b" version dev-2026-12-nightly:709b1cf\n"
        for name, response in (
            ("relative", lambda exe: b"./odin" + tail),
            ("alias", lambda exe: exe[:-len(b"odin")] + b"./odin" + tail),
            ("inserted byte", lambda exe: exe + b"x" + tail),
            ("missing byte", lambda exe: exe[:-1] + tail),
            ("extra prefix", lambda exe: b"x" + exe + tail),
            ("wrong separator", lambda exe: exe + b"\t" + tail[1:]),
            ("malformed nightly", lambda exe: exe + b" version dev-2026-12-nightly:709b1c\n"),
            ("extra line", lambda exe: exe + tail + b"extra\n"),
        ):
            with (self.subTest(name=name),
                  self.handoff_fixture(response) as (args, run, version, child, _)):
                with self.assertRaisesRegex(export.ExportError, "expected the pinned Odin"):
                    export.handoff(args, run, self.root)
                version.assert_called_once()
                child.assert_not_called()

    def test_handoff_rejects_an_echo_from_an_identical_compiler_in_another_staged_root(self):
        tail = b" version dev-2026-12-nightly:709b1cf\n"
        with self.handoff_fixture(lambda exe: exe + tail) as (first, first_run, _, first_child, _):
            self.assertEqual(export.handoff(first, first_run, self.root), 0)
            first_child.assert_called_once()
            other = first_run / "toolchain/odin"
            with self.handoff_fixture(os.fsencode(other) + tail) as (args, run, version, child, _):
                exe = run / "toolchain/odin"
                self.assertNotEqual(other, exe)
                with self.assertRaisesRegex(export.ExportError, "expected the pinned Odin"):
                    export.handoff(args, run, self.root)
                self.assertEqual(other.read_bytes(), exe.read_bytes())
                self.assertEqual(first.toolchain_digest, args.toolchain_digest)
                version.assert_called_once()
                self.assertEqual(version.call_args.args, (exe, "version"))
                child.assert_not_called()

    def test_handoff_rejects_changed_compiler_bytes_before_same_version_can_be_probed(self):
        with self.handoff_fixture(NIGHTLY_VERSIONS[1], mutated=True) as (args, run, version, child, _):
            with self.assertRaisesRegex(export.ExportError, "toolchain snapshot differs"):
                export.handoff(args, run, self.root)
            version.assert_not_called()
            child.assert_not_called()

    def test_handoff_observes_without_a_version_probe_or_delivery_child(self):
        with self.handoff_fixture(NIGHTLY_VERSIONS[1], observe=True) as (args, run, version, child, probes):
            with redirect_stdout(StringIO()) as output:
                self.assertEqual(export.handoff(args, run, self.root), 0)
            self.assertEqual(json.loads(output.getvalue()), {
                "revision": args.revision, "source_digest": "a" * 64,
                "toolchain_digest": hashlib.sha256((run / "toolchain/odin").read_bytes()).hexdigest(),
                "apple_link_tools": {},
            })
            self.assertEqual(probes.call_count, 2)
            version.assert_not_called()
            child.assert_not_called()

    def test_handoff_refuses_failed_noisy_or_malformed_version_probes(self):
        for status, stderr, stdout, message in (
            (7, b"", NIGHTLY_VERSIONS[1], "version exited 7:"),
            (0, b"diagnostic\n", NIGHTLY_VERSIONS[1], "version exited 0: diagnostic"),
            (0, b"", b"odin version dev-2026-12-nightly:709b1cf\x00\n", "expected the pinned Odin"),
        ):
            with (self.subTest(status=status, stderr=stderr, stdout=stdout),
                  self.handoff_fixture(stdout, status=status, stderr=stderr) as (args, run, version, child, _)):
                with self.assertRaisesRegex(export.ExportError, message):
                    export.handoff(args, run, self.root)
                version.assert_called_once()
                child.assert_not_called()

    def test_arm64_probe_refuses_wrong_slice(self):
        arm = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" + bytes(24)
        intel = b"\xcf\xfa\xed\xfe\x07\x00\x00\x01" + bytes(24)
        self.assertTrue(export.arm64_image(self.write("arm64", arm)))
        self.assertFalse(export.arm64_image(self.write("intel", intel)))
        fat = struct.pack(">7I", 0xCAFEBABE, 1, 0x0100000C, 0, 28, len(arm), 0)
        self.assertTrue(export.arm64_image(self.write("universal", fat + arm)))
        self.assertFalse(export.arm64_image(self.write("mislabelled", fat + intel)))


if __name__ == "__main__":
    unittest.main()
