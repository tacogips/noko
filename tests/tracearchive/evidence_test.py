"""Offline receipt controls using the archive's own command and validation paths."""

from contextlib import contextmanager
import os
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from unittest.mock import patch

from archive import Failure
from check import codegen, lean_build, proof_control, shrink_command
from native import HELPER, PIN, PROOF, RATE, RATE_FILES, Run, digest, write_json


SOURCE = """def consume := if cost ≤ s.tokens then a else b
-- PROOFS
theorem consume_inv := by
  have hc' := UInt32.le_iff_toNat_le.1 hc
theorem consume_accepts := by
  · rename_i hn; exact absurd h hn
theorem consume_rejects := by
  · rename_i hc; exact absurd hc h
"""

MUTATE = """from pathlib import Path
import sys
source = Path('proofs/RateLimiter.lean').read_text()
assert sys.argv[1] == 'lean-full'
Path(sys.argv[2]).write_text(source.replace('if cost ≤ s.tokens then', 'if cost < s.tokens then', 1))
"""

ENGINE = r"""
from pathlib import Path
import os
import shlex
import sys

args = sys.argv[1:]
assert 'ARCHIVE_TEST_CREDENTIAL' not in os.environ
if args == ['home']:
    print(Path(__file__).parent / 'output-link')
elif args[:2] == ['quint', 'check-codegen']:
    if os.environ.get('FAKE_OPTION') == 'drift':
        path = Path(args[2])
        path.write_bytes(path.read_bytes() + b'changed')
    print('generated files are current')
    print('checked imports', file=sys.stderr)
elif args[:2] == ['lean', 'build']:
    out = Path(os.environ['RAVEN_LEAN_OUT']).resolve()
    binary = Path(os.environ['RAVEN_LEAN_BIN'])
    lib = out / ('libraven_rl.dylib' if sys.platform == 'darwin' else 'libraven_rl.so')
    lib.write_bytes(b'synthetic library\0' + Path(args[2]).read_bytes())
    loaded = lib
    if os.environ.get('FAKE_OPTION') == 'wrong-library':
        loaded = out.parent / lib.name
        loaded.write_bytes(lib.read_bytes())
    report = f'dyld[123]: {loaded}' if sys.platform == 'darwin' else f'123: calling init: {loaded}'
    binary.write_text('#!/bin/sh\nprintf "%s\\n" ' + shlex.quote(report) + ' >&2\n')
    binary.chmod(0o755)
    print('build completed')
elif args[:2] == ['lean', 'prove']:
    if Path(args[2]).name == 'MutantFull.lean':
        errors = {
            "have hc'": ('hc', 'cost < s.tokens', '?m.1 ≤ ?m.2', 'UInt32.le_iff_toNat_le.mp hc'),
            'absurd h hn': ('hn', '¬cost < s.tokens', '¬cost ≤ s.tokens', 'absurd h hn'),
            'absurd hc h': ('h', '¬cost ≤ s.tokens', '¬cost < s.tokens', 'absurd hc h'),
        }
        for number, line in enumerate(Path(args[2]).read_text().splitlines(), 1):
            for anchor, parts in errors.items():
                if anchor in line:
                    term, given, wanted, app = parts
                    print(f'{args[2]}:{number}:12: error: Application type mismatch: The argument\n'
                          f'  {term}\nhas type\n  {given}\nbut is expected to have type\n'
                          f'  {wanted}\nin the application\n  {app}')
        if os.environ.get('FAKE_OPTION') == 'extra-error':
            print(f'{args[2]}:2:3: error: unknown module prefix', file=sys.stderr)
        sys.exit(1)
    print('kernel replay and axiom audit passed')
elif args[:2] == ['quint', 'shrink']:
    trace, output, flag, runner = args[2:]
    assert flag == '--runner'
    if not Path(runner).exists():
        print('missing runner', file=sys.stderr)
        sys.exit(1)
    Path(output).write_bytes(Path(trace).read_bytes())
    print('wrote witness')
else:
    sys.exit('unexpected fake command')
"""


class EvidenceTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        for name in ("bin", "odin-temp", "lean/lib/lean", "odin/core", "output"):
            (self.root / name).mkdir(parents=True)
        (self.root / "output-link").symlink_to(self.root / "output")
        engine = self.root / "engine.py"
        engine.write_text(ENGINE, encoding="utf-8")
        self.raven = self.root / "bin/raven"
        self.raven.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} -B {shlex.quote(str(engine))} "$@"\n')
        self.raven.chmod(0o700)
        write_json(self.root / "bin/.raven-bootstrap.json",
                   {"pin": PIN, "checkout": str(self.root), "executable": digest(self.raven)})
        self.trace = self.root / "trace.itf.json"
        self.trace.write_bytes(b'{"states":[{}]}\n')
        self.quint = self.root / "bin/quint"
        self.quint.write_bytes(b"fake Quint identity")
        self.imported = self.root / "lean/lib/lean/Init.olean"
        self.imported.write_bytes(b"fake Std object")
        self.sources = dict.fromkeys(RATE_FILES, b"fake package source")
        self.sources[PROOF] = SOURCE.encode()
        self.sources[HELPER] = MUTATE.encode()

    @contextmanager
    def archive(self, *, output=True, fresh="", option=""):
        env = {"PATH": os.defpath, "ARCHIVE_TEST_CREDENTIAL": "synthetic-secret",
               "RAVEN_VERIFY_FRESH": fresh}
        if output:
            env["RAVEN_OUTPUT_DIR"] = str(self.root / "output-link")
        with patch.dict(os.environ, env, clear=True):
            run = Run(self.root / "odin-temp", self.root)
            status = 1
            try:
                run.prepare()
                self.assertTrue(run.evidence.is_relative_to(self.root / "output"))
                run.versions = {"lean": "fake Lean", "quint": "fake Quint"}
                run.python = Path(sys.executable).resolve()
                run.lean = run.leanc = run.odin = self.raven
                run.quint = self.quint
                run.lean_prefix = self.root / "lean"
                run.odin_root = self.root / "odin"
                run.compiler_tools = ()
                run.host = {"system": sys.platform}
                run.sources = self.sources
                run.quint_files = ()
                if option:
                    run.env["FAKE_OPTION"] = option
                yield run
                status = 0
            finally:
                run.finish(status, "fixture failure" if status else None)

    def test_codegen_uses_intact_origin_across_invocations_and_rejects_drift(self):
        def check(run):
            result = codegen(run, "codegen", run.tree("codegen", RATE_FILES), RATE)
            self.assertEqual(result.stdout, b"generated files are current\n")
            self.assertEqual(result.stderr, b"checked imports\n")
            return result.directory

        with self.archive(output=False) as run:
            origin = check(run)
            key = run.receipts_used[-1]["key"]
            self.assertEqual(run.receipts_used[-1]["disposition"], "executed")
        with self.archive() as run:
            self.assertEqual(check(run), origin)
            self.assertEqual(run.receipts_used[-1]["key"], key)
            self.assertEqual(run.receipts_used[-1]["disposition"], "reused")
        (origin / "stderr").unlink()
        with self.archive() as run:
            repaired = check(run)
            self.assertNotEqual(repaired, origin)
            self.assertEqual(run.receipts_used[-1]["key"], key)
        self.sources[f"{RATE}/rate_limiter_types.gen.odin"] = b"updated generated input"
        with self.archive() as run:
            self.assertNotEqual(check(run), repaired)
            self.assertNotEqual(run.receipts_used[-1]["key"], key)
        self.quint.write_bytes(b"edited tool")
        with self.archive() as run:
            self.assertNotEqual(check(run), repaired)
            changed_key = run.receipts_used[-1]["key"]
            self.assertNotEqual(changed_key, key)
        with self.archive(fresh="1") as run:
            self.assertNotEqual(check(run), repaired)
            self.assertEqual(run.receipts_used[-1]["key"], changed_key)
            self.assertEqual(run.receipts_used[-1]["disposition"], "executed")
        with self.archive(option="drift") as run:
            with self.assertRaisesRegex(Failure, "inputs drifted"):
                check(run)
            self.assertFalse(run.receipts_used)
            self.assertTrue(list(run.evidence.glob("*-codegen/result.json")))

    @unittest.skipUnless(sys.platform == "darwin" or sys.platform.startswith("linux"), "loader platform")
    def test_build_restores_both_products_and_reprobes_library(self):
        def build(run):
            cwd = run.tree("limiter", RATE_FILES)
            binary, library = lean_build(run, "limiter", cwd, PROOF, self.trace)
            self.assertTrue(os.access(binary, os.X_OK))
            self.assertEqual(len(list(run.evidence.glob("*-limiter-loader/library.json"))), 1)
            return binary.read_bytes(), library.name, library.read_bytes()

        with self.archive() as run:
            expected = build(run)
            first = run.receipts_used[-1]
        with self.archive() as run:
            self.assertEqual(build(run), expected)
            self.assertEqual(run.receipts_used[-1]["log"], first["log"])
            self.assertEqual(run.receipts_used[-1]["disposition"], "reused")
        (Path(first["log"]) / expected[1]).write_bytes(b"damaged")
        with self.archive() as run:
            self.assertEqual(build(run), expected)
            self.assertEqual(run.receipts_used[-1]["key"], first["key"])
            self.assertEqual(run.receipts_used[-1]["disposition"], "executed")
        self.imported.write_bytes(b"changed transitive Lean object")
        with self.archive() as run:
            self.assertEqual(build(run), expected)
            self.assertNotEqual(run.receipts_used[-1]["key"], first["key"])
        with self.archive(option="wrong-library") as run:
            with self.assertRaisesRegex(Failure, "loaded a different"):
                build(run)
            self.assertFalse(run.receipts_used)

    def test_shrink_requires_intact_witness_and_runner_input(self):
        def shrink(run, data=b"runner"):
            runner = run.work / "runner"
            runner.write_bytes(data)
            output = run.work / "short.itf.json"
            result = shrink_command(run, "shrink", self.trace, output, runner,
                                    lambda _: self.assertEqual(output.read_bytes(), self.trace.read_bytes()))
            return result.directory

        with self.archive() as run:
            origin = shrink(run)
            key = run.receipts_used[-1]["key"]
        with self.archive() as run:
            self.assertEqual(shrink(run), origin)
        (origin / "witness.itf.json").unlink()
        with self.archive() as run:
            self.assertNotEqual(shrink(run), origin)
            self.assertEqual(run.receipts_used[-1]["key"], key)
        with self.archive() as run:
            shrink(run, b"changed runner")
            self.assertNotEqual(run.receipts_used[-1]["key"], key)
            rejected = run.work / "rejected.itf.json"
            result = shrink_command(run, "refuse", self.trace, rejected, run.work / "missing",
                                    lambda refusal: self.assertEqual(refusal.status, 1),
                                    refusal=True, missing=True)
            self.assertFalse(rejected.exists())
            self.assertEqual(result.stderr, b"missing runner\n")

    def test_proof_control_reuses_only_qualified_compiler_refusal(self):
        def prove(run):
            tree = run.tree("limiter", RATE_FILES)
            proof_control(run, tree, SOURCE, "if cost ≤ s.tokens then", "if cost < s.tokens then")

        with self.archive() as run:
            prove(run)
            self.assertEqual([row["exit"] for row in run.receipts_used], [0, 1])
            origin = run.receipts_used[-1]["log"]
        with self.archive() as run:
            prove(run)
            self.assertEqual([row["disposition"] for row in run.receipts_used], ["reused", "reused"])
        (Path(origin) / "stdout").write_bytes(b"setup failed\n")
        with self.archive() as run:
            prove(run)
            self.assertEqual([row["disposition"] for row in run.receipts_used], ["reused", "executed"])
        with self.archive(option="extra-error") as run:
            with self.assertRaisesRegex(Failure, "unrelated Lean diagnostic"):
                prove(run)
            self.assertEqual([row["exit"] for row in run.receipts_used], [0])
            self.assertTrue(list(run.evidence.glob("*-rate-lean-proof-mutant/result.json")))
