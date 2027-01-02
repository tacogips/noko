"""Offline coverage for GC test inventory discovery and runner verdicts."""
import ast
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/gcsweep"))
from sweep_tests import REQUIRED, Rejected, discover, verdict  # noqa: E402


SUITES = (
    ("pure", "odin/gcsweep", "gcsweep", ()),
    ("reader", "odin/gcsweep/local", "gcsweep_local", ("-define:GCSWEEP_FAULTS=true",)),
    ("native", "odin/gcsweep/remove", "gcsweep_remove", ("-define:GCDELETE_FAULTS=true",)),
    ("reserved", "odin/cmd/noko", "main", ()),
)
TEST = "@(test)\nexample :: proc(t: ^testing.T) {}\n"
HEADER = "#+test\npackage gcsweep\n"
DATE = " --- [2026-01-01 00:00:00] "
FIXTURE_NAMES = ("gcsweep.first", "gcsweep.second")


def event(ident, name, state):
    return f"[INFO ]{DATE}Test #{ident} {name} changed state to {state}.\n"


def completed(ident, name):
    return event(ident, name, "Running") + event(ident, name, "Successful")


def successful(names):
    states = "".join(completed(ident, name) for ident, name in enumerate(names, 1))
    size = len(names)
    summary = ("1 test in 1ms. The test was successful." if size == 1 else
               f"{size} tests in 1ms. All tests were successful.")
    return f"[INFO ]{DATE}Starting test runner with 1 thread.\n{states}Finished {summary}\n"


def copies(profile, directory):
    package = ROOT / directory
    paths = [package / "service_serve_test.odin"] if profile == "reserved" else package.glob("*.odin")
    return {path.name: path.read_text(encoding="utf-8") for path in paths}


class Names(unittest.TestCase):
    def test_real_packages_and_every_mandatory_declaration(self):
        for profile, directory, _, defines in SUITES:
            sources = copies(profile, directory)
            baseline = discover(ROOT, profile, defines)
            self.assertEqual(baseline, discover(ROOT, profile, defines, sources=sources))
            if profile == "reserved":
                self.assertEqual(baseline, ("main.service_reserved_keeps_the_gc_command",
                                            "main.service_serve_reserved_names_have_no_repeats"))
            else:
                self.assertEqual(baseline, tuple(sorted(set(baseline))))
            for qualified in REQUIRED[profile]:
                name = qualified.split(".")[1]
                pattern = re.compile(
                    rf"^([ \t]*)@\(test\)\n\1{re.escape(name)} :: proc[^\n]*\n.*?^\1}}[ \t]*\n?",
                    re.M | re.S,
                )
                matches = [(file, match) for file, source in sources.items() for match in pattern.finditer(source)]
                with self.subTest(profile=profile, missing=qualified):
                    self.assertEqual(len(matches), 1)
                    file, match = matches[0]
                    original = sources[file]
                    renamed = match[0].replace(f"{name} :: proc", "replacement_example :: proc", 1)
                    self.assertNotEqual(renamed, match[0])
                    for replacement in ("", renamed):
                        changed = {**sources, file: original[:match.start()] + replacement + original[match.end():]}
                        with self.assertRaisesRegex(Rejected, rf"missing required test names: .*{re.escape(qualified)}"):
                            discover(ROOT, profile, defines, sources=changed)

    def test_additions_and_old_runner_roster(self):
        for profile, directory, package, defines in SUITES:
            if profile == "reserved":
                continue
            with self.subTest(profile=profile):
                sources = copies(profile, directory)
                prior = discover(ROOT, profile, defines, sources=sources)
                existing = next(file for file in sorted(sources) if "#+test" in sources[file])
                sources[existing] += "\n" + TEST.replace("example", "additional_existing")
                sources["additional_darwin_test.odin"] = (
                    f"#+test\n#+build darwin\npackage {package}\n" + TEST.replace("example", "additional_file")
                )
                sources["ignored/hidden_test.odin"] = f"#+test\npackage {package}\n" + TEST
                names = discover(ROOT, profile, defines, sources=sources)
                self.assertEqual(names, tuple(sorted((*prior, f"{package}.additional_existing",
                                                      f"{package}.additional_file"))))
                self.assertEqual(len(names), len(prior) + 2)
                verdict(0, successful(names[::-1]), names)
                with self.assertRaisesRegex(Rejected, "incorrect test summary"):
                    verdict(0, successful(prior), names)

    def test_direct_file_discovery_and_read_error(self):
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            directory = root / "odin/gcsweep"
            (directory / "nested").mkdir(parents=True)
            (directory / "nested/ignored.odin").write_text("ignored", encoding="utf-8")
            (directory / "example.odin").write_text(HEADER + TEST, encoding="utf-8")
            options = {"required": {"pure": ("gcsweep.example",)}}
            self.assertEqual(discover(root, "pure", (), **options), ("gcsweep.example",))
            (directory / "unreadable.odin").write_bytes(b"\xff")
            with self.assertRaisesRegex(Rejected, "cannot read Odin sources"):
                discover(root, "pure", (), **options)

    def test_bad_required_names(self):
        for required, reason in (
            ({}, "missing required test names"),
            ({"pure": ()}, "invalid required test names"),
            ({"pure": ("",)}, "invalid required test names"),
            ({"pure": ("gcsweep.bad-name",)}, "invalid required test names"),
            ({"pure": ("main.example",)}, "invalid required test names"),
            ({"pure": ("gcsweep.example",) * 2}, "repeated required test names"),
        ):
            with self.subTest(required=required), self.assertRaisesRegex(Rejected, reason):
                discover(ROOT, "pure", (), required=required, sources={"example.odin": HEADER + TEST})

    def test_lexical_noise_and_helper_conditions(self):
        source = HEADER + r'''
// @(test) invalid } #+test
/* outer /* @(test) */ comment } */
text :: "escaped \" @(test) {"
rune :: '\''
raw :: `@(test)
package wrong #+build linux {
`
when HELPER_DISABLED {
    hidden :: proc() {}
}
  @ /* attribute */ ( // continued
      test )
  example /* name */ :: proc ( t : ^testing . T ) {
      when !FAULTS {}
  }
'''
        sources = {"example_test.odin": source, "helper_test.odin": HEADER + "helper :: proc() {}\n"}
        self.assertEqual(discover(ROOT, "pure", (), required={"pure": ("gcsweep.example",)}, sources=sources),
                         ("gcsweep.example",))

    def test_fault_membership(self):
        for profile, _, package, defines in SUITES[1:3]:
            key = defines[0].split(":")[1].split("=")[0]
            source = f"#+test\npackage {package}\nwhen FAULTS {{\n    " + TEST.replace("\n", "\n    ") + "}\n"
            binding = f"package {package}\nFAULTS :: #config({key}, false)\n"
            sources = {"example.odin": source, "types.odin": binding}
            required = {profile: (f"{package}.example",)}
            with self.subTest(profile=profile):
                self.assertEqual(discover(ROOT, profile, defines, required=required, sources=sources),
                                 required[profile])
                for flags in ((), (defines[0].replace("true", "false"),), (*defines, *defines),
                              (*defines, f"-define:{key}=false"), ("-define:UNKNOWN=true",)):
                    with self.assertRaisesRegex(Rejected, "expected membership defines"):
                        discover(ROOT, profile, flags, required=required, sources=sources)
                for changed in (binding.replace(key, "WRONG_KEY"), binding.replace("false", "true"),
                                binding.replace("FAULTS ::", "FAULTS :: !")):
                    with self.assertRaisesRegex(Rejected, "expected FAULTS :: #config"):
                        discover(ROOT, profile, defines, required=required, sources={**sources, "types.odin": changed})
                for changed in ({"example.odin": source}, {**sources, "duplicate.odin": binding}):
                    with self.assertRaisesRegex(Rejected, "expected one FAULTS binding"):
                        discover(ROOT, profile, defines, required=required, sources=changed)
                for changed in (source.replace("when FAULTS", "when !FAULTS"),
                                source.replace("when FAULTS", "when UNKNOWN"),
                                source.replace("when FAULTS", "when UNKNOWN {\nwhen FAULTS") + "}\n",
                                source + "else {}\n", source.replace("when FAULTS", "when OTHER {} else when FAULTS"),
                                f"#+test\npackage {package}\nwhen FAULTS do\n" + TEST):
                    with self.assertRaisesRegex(Rejected, "unsupported test scope"):
                        discover(ROOT, profile, defines, required=required, sources={**sources, "example.odin": changed})

    def test_source_refusals(self):
        for source, reason in (
            ("", "missing or ambiguous package header"),
            (HEADER + "package another\n" + TEST, "missing or ambiguous package header"),
            (HEADER.replace("gcsweep", "wrong") + TEST, "expected package gcsweep"),
            (HEADER, "empty test inventory"),
            ("package gcsweep\n" + TEST, "missing #\\+test"),
            ("/* #+test */\npackage gcsweep\n" + TEST, "missing #\\+test"),
            ("#+build darwin,linux\n" + HEADER + TEST, "unsupported file tag or build selector"),
            ("#+ignore\n" + HEADER + TEST, "unsupported file tag or build selector"),
            (HEADER + "@(test)\nhelper :: 0\n" + TEST, "expected a test procedure"),
            (HEADER + "@(test)\n", "expected a test procedure"),
            (HEADER + "@(test)\n" + TEST, "unsupported or stacked test attribute"),
            (HEADER + '@(private = "file")\n' + TEST, "unsupported or stacked test attribute"),
            (HEADER + TEST.replace("(test)", "(test, test)"), "unsupported or stacked test attribute"),
            (HEADER + TEST.replace("(test)", "(test = true)"), "unsupported or stacked test attribute"),
            (HEADER + TEST.replace("(test)", "test"), "unsupported attribute"),
            (HEADER + TEST.replace("^testing.T", "testing.T"), "expected a test procedure"),
            (HEADER + TEST.replace(" {}", " ---"), "expected a test procedure"),
            (HEADER + "helper :: proc() {\n" + TEST + "}\n", "unsupported test scope"),
            (HEADER + TEST + TEST, "duplicate test declaration gcsweep.example"),
            (HEADER + TEST + "/* broken /* nested */", "unterminated block comment"),
            (HEADER + TEST + "*/\n", "unmatched block comment closer"),
            (HEADER + TEST + 'text :: "broken\n', "unterminated literal"),
            (HEADER + TEST + "rune :: 'broken\n", "unterminated literal"),
            (HEADER + TEST + "raw :: `broken\n", "unterminated literal"),
            (HEADER + TEST + "wrong :: (]\n", "unbalanced delimiters"),
            (HEADER + TEST.replace("{}", "{"), "unbalanced delimiters"),
        ):
            with self.subTest(source=source), self.assertRaisesRegex(Rejected, reason):
                discover(ROOT, "pure", (), required={"pure": ("gcsweep.example",)}, sources={"example.odin": source})
        options = {"required": {"pure": ("gcsweep.example",)}}
        for filename in ("example_linux_test.odin", "example_darwin_arm64_test.odin", ".example.odin", "_example.odin"):
            with self.subTest(filename=filename), self.assertRaisesRegex(Rejected, "unsupported file target selector"):
                discover(ROOT, "pure", (), sources={filename: HEADER + TEST}, **options)
        with self.assertRaisesRegex(Rejected, "second.odin:3: duplicate test declaration gcsweep.example"):
            discover(ROOT, "pure", (), sources={"first.odin": HEADER + TEST, "second.odin": HEADER + TEST}, **options)


class Verdict(unittest.TestCase):
    def test_reserved_gate_separates_build_and_runner_output(self):
        path = ROOT / "odin/gcsweep/check.py"
        body = ast.parse(path.read_text(encoding="utf-8"), filename=str(path)).body
        assignments = {node.targets[0].id: index for index, node in enumerate(body)
                       if isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name)}
        functions = [node for node in body if isinstance(node, ast.FunctionDef) and node.name in {"run", "suite"}]
        # Execute the gate's reserved block with its real supervision and verdict callers.
        reserved = body[assignments["reserved"]:assignments["traces"]]
        flags = [body[assignments[name]] for name in ("RESERVED_DEFINES", "test_flags")]
        code = compile(ast.Module(body=[*flags, *functions, *reserved], type_ignores=[]), str(path), "exec")

        names = discover(ROOT, "reserved", ())
        run_dir = ROOT / "offline-reserved-fixture"
        binary = run_dir / "reserved"
        build_log = run_dir / "01-unit-reserved-word-build.log"
        runner_log = run_dir / "02-unit-reserved-word.log"
        limit = 123
        build = ["odin", "build", ROOT / "odin/cmd/noko", "-build-mode:test", "-o:none", "-vet",
                 "-vet-packages:main", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                 "-define:ODIN_TEST_LOG_STATE_CHANGES=true", f"-define:ODIN_TEST_NAMES={','.join(names)}",
                 f"-out:{binary}"]
        expected_calls = [call(build, build_log, cwd=ROOT, env=None, limit=limit),
                          call([binary], runner_log, cwd=ROOT, env=None, limit=limit)]
        diagnostic = "fixture.odin(1:1) Warning: compiler diagnostic\nld: warning: linker diagnostic\n"
        clean = successful(names)
        malformed = diagnostic + clean
        built = (0, diagnostic, None)
        for scenario, results, refusal, verdict_calls in (
            ("noisy build", [built, (0, clean, None)], None, [call(0, clean, names)]),
            ("build exit", [(1, diagnostic, None)], "unit-reserved-word-build failed", []),
            ("runner exit", [built, (1, clean, None)], "unit-reserved-word failed", []),
            ("build supervision", [(0, diagnostic, "timed out")], "unit-reserved-word-build failed", []),
            ("runner supervision", [built, (0, clean, "timed out")], "unit-reserved-word failed", []),
            ("malformed runner", [built, (0, malformed, None)], "unit-reserved-word: unexpected runner output",
             [call(0, malformed, names)]),
        ):
            with self.subTest(scenario=scenario):
                supervise = Mock(side_effect=results)
                check_verdict = Mock(wraps=verdict)
                namespace = {"ROOT": ROOT, "RUN": run_dir, "COUNTER": [0], "names_reserved": names,
                             "check_modes": SimpleNamespace(plain=lambda: ["-o:none"]),
                             "noko_children": SimpleNamespace(supervise=supervise, CHILD_LIMIT=limit),
                             "verdict": check_verdict, "Rejected": Rejected, "sys": sys, "print": Mock()}
                if refusal is None:
                    exec(code, namespace)
                else:
                    with self.assertRaisesRegex(SystemExit, refusal):
                        exec(code, namespace)
                self.assertEqual(supervise.call_args_list, expected_calls[:len(results)])
                self.assertEqual(check_verdict.call_args_list, verdict_calls)

    def test_clean_reordered_and_singleton(self):
        verdict(0, successful(FIXTURE_NAMES[::-1]), FIXTURE_NAMES)
        verdict(0, successful(FIXTURE_NAMES[:1]), FIXTURE_NAMES[:1])

    def test_refused_logs(self):
        first, second = FIXTURE_NAMES
        clean = successful(FIXTURE_NAMES)
        one, two = completed(1, first), completed(2, second)
        for bad, reason in (
            (clean.replace(two, ""), "selected tests did not complete"),
            (clean.replace(second, "gcsweep.replacement"), "unexpected running test"),
            (clean.replace(second, first), "unexpected running test"),
            (clean.replace(two, two + completed(3, "gcsweep.extra")), "unexpected running test"),
            (clean.replace("Test #2", "Test #1"), "unexpected running test"),
            (clean.replace(event(2, second, "Successful"), event(3, second, "Successful")), "unexpected terminal"),
            (clean.replace(one + two, event(1, first, "Running") + two + event(1, first, "Successful")),
             "unexpected running test"),
            (clean.replace(event(1, first, "Running"), ""), "unexpected terminal"),
            (clean.replace(event(2, second, "Successful"), ""), "selected tests did not complete"),
            (clean.replace("Successful.", "Failed.", 1), "unexpected terminal"),
            ("[WARN ] unknown test name\n" + clean, "unexpected runner output"),
            ("unexpected diagnostic\n" + clean, "unexpected runner output"),
            (clean.replace("Finished", '"Finished').rstrip() + '"\n', "expected one canonical Finished record"),
            (clean + clean[clean.index("Finished"):], "expected one canonical Finished record"),
            (clean + "Finished 1 test in 1ms. The test failed.\n", "expected one canonical Finished record"),
            (clean.replace("Finished 2", "Finished 3"), "incorrect test summary"),
            (clean + "trailing noise\n", "extra output after successful verdict"),
            (clean.rstrip("\n"), "incomplete capture"),
        ):
            with self.subTest(reason=reason, output=bad), self.assertRaisesRegex(Rejected, reason):
                verdict(0, bad, FIXTURE_NAMES)
        with self.assertRaisesRegex(Rejected, "wrong test process exit"):
            verdict(1, clean, FIXTURE_NAMES)

    def test_existing_deletion_verdict_controls_in_isolation(self):
        path = ROOT / "odin/gcsweep/remove/check.py"
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        controls, = (node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "verdict_controls")
        namespace = {"verdict": verdict, "Rejected": Rejected}
        exec(compile(ast.Module(body=[controls], type_ignores=[]), str(path), "exec"), namespace)
        namespace["verdict_controls"]()


if __name__ == "__main__":
    unittest.main()
