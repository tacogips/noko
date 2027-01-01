"""Planted files for scripts/control_rule.py and the contract of scripts/fault_controls.py."""
import ast
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "scripts"))
import control_rule

SWITCHES = {"DEMO_MUTANT"}
ODIN = ('package demo\nDEMO_MUTANT :: #config(DEMO_MUTANT, "")\n'
        'f :: proc() -> bool {return DEMO_MUTANT == "skip"}\n')
HEAD = "import check_modes\nimport fault_controls\n"
BUILD = 'run(["odin", "test", "x", "-define:DEMO_MUTANT=skip"])\n'
BAD = {
    "define": "def main():\n    " + BUILD,
    "table": 'MUTANTS = {"a": 1}\ndef main():\n    for name in MUTANTS:\n        run(name)\n',
    "edit": 'def main():\n    text = P("a.odin").read_text()\n    P("w/a.odin").write_text(text.replace("<", "<="))\n',
    "sub": 'def main():\n    text = P("a.qnt").read_text()\n    P("w/a.qnt").write_text(re.sub("<", "<=", text))\n',
    "claim": 'def main():\n    base = P("a.lean").read_text().replace("end A\\n", "")\n'
             '    P("w/a.lean").write_text(base + "theorem no : 1 = 2 := by decide\\nend A\\n")\n',
    "editor": "def change(path, old, new):\n    path.write_text(path.read_text().replace(old, new))\n\n"
              "def main():\n    change(P('w/a.odin'), 'x', 'y')\n",
    "wrong_branch": HEAD + 'def main():\n    if check_modes.controls():\n        pass\n    else:\n        ' + BUILD,
    "after_block": HEAD + 'def main():\n    if check_modes.controls():\n        pass\n    ' + BUILD,
    "asked_or": HEAD + 'def main():\n    if check_modes.controls() or True:\n        ' + BUILD,
    "one_caller": HEAD + 'def fault():\n    ' + BUILD + 'def main():\n    if check_modes.controls():\n        fault()\n    fault()\n',
    "loop_else": HEAD + 'for name in ["skip"] if check_modes.controls() else ():\n    pass\nelse:\n    ' + BUILD,
    "loop_has_clean_entry": HEAD + 'for name in ["skip"] if check_modes.controls() else ["clean"]:\n    ' + BUILD,
    "decorator": HEAD + '@test(check_modes.controls())\ndef do_work():\n    ' + BUILD,
    "renamed_table": HEAD + 'CASES = ["skip"]\nif fault_controls.wanted("t", fault_controls.defines("DEMO_MUTANT", CASES, "demo")):\n'
                     '    pass\nfor name in CASES:\n    run(name)\n',
    "renamed_rows": HEAD + 'CASES = [("a", "x")]\nfaults = fault_controls.wanted("t", [(n, "a.odin", o) for n, o in CASES])\n'
                    'for name in CASES:\n    run(name)\n',
    "outer_name": HEAD + 'def build():\n    ' + BUILD + 'def other():\n    def build():\n        pass\n'
                  'def main():\n    build()\nmain()\nother()\n',
    "other_mark": HEAD + 'MUTANTS = ["skip"]\n@functools.cache\ndef judge():\n    for name in MUTANTS:\n        run(name)\njudge()\n',
    "adapt_mutant": HEAD + 'def mutant():\n    fault_controls.adapt("w/a.odin", "<", "<=")\n',
}
GOOD = {
    "block": HEAD + 'def main():\n    if fault_controls.wanted("t", ROWS):\n        ' + BUILD,
    "name": HEAD + 'def main():\n    faults = fault_controls.wanted("t", ROWS)\n    if faults:\n        ' + BUILD,
    "early_exit": HEAD + 'def main():\n    if not fault_controls.wanted("t", ROWS):\n        return\n    ' + BUILD,
    "callers": HEAD + 'def fault():\n    ' + BUILD + 'def main():\n    if check_modes.controls():\n        fault()\n',
    "builder": HEAD + 'def build(mutant=""):\n    if mutant:\n        flag = f"-define:DEMO_MUTANT={mutant}"\n\n'
               'def main():\n    build()\n    if check_modes.controls():\n        build("skip")\n',
    "empty_loop": HEAD + 'for name in ["skip"] if check_modes.controls() else ():\n    ' + BUILD,
    "short_circuit": HEAD + 'check_modes.controls() and ' + BUILD,
    "adapt": HEAD + 'def observe():\n    fault_controls.adapt("w/a.odin", "x", "y")\n',
    "rows": HEAD + 'MUTANTS = ["skip"]\nfaults = fault_controls.wanted("t", fault_controls.defines("DEMO_MUTANT", '
            'MUTANTS, "demo"))\nfor name in MUTANTS if faults else ():\n    run(name)\n',
    "audit": 'def main():\n    text = P("a.lean").read_text()\n'
             '    P("w/a.lean").write_text(text.replace("end A", "#print axioms t\\nend A"))\n',
    "inner_name": HEAD + 'def build():\n    ' + BUILD + 'def stub():\n    def build():\n        pass\n    build()\n'
                  'stub()\nif check_modes.controls():\n    build()\n',
    "rehearsal": HEAD + 'MUTANTS = ["skip"]\n@fault_controls.rehearsal\ndef judge():\n    for name in MUTANTS:\n'
                 '        verdict(name)\njudge()\n',
    "json": 'def main():\n    text = P("a.qnt").read_text()\n    trace = json.loads(P(text.replace(A, B)).read_text())\n'
            '    P("w/b").write_text(json.dumps(trace))\n',
    "input": 'def main():\n    text = P("trace.json").read_text()\n    P("w/trace.json").write_text(text.replace("1", "2"))\n',
}
GUARD = 'if [ -n "$check_controls" ]; then\n'
SHELL_BAD = {"define": "odin build x -define:DEMO_MUTANT=skip\n", "sed": 'sed "s/</<=/" a.qnt > "$work/mutant.qnt"\n',
             "else": GUARD + "true\nelse\nodin build x -define:DEMO_MUTANT=skip\nfi\n",
             "after": GUARD + "true\nfi\nodin build x -define:DEMO_MUTANT=skip\n"}
SHELL_GOOD = {"guard": GUARD + 'for m in skip; do\nodin build x -define:DEMO_MUTANT="$m"\ndone\nfi\n'}


def found(text, name="check.py"):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        (root / "demo.odin").write_text(ODIN)
        (root / name).write_text(text)
        return control_rule.scan(root, ["demo.odin", name])[0]


class Rule(unittest.TestCase):
    def test_notices_name_mise_tasks(self):
        root = HERE.parents[1]
        tasks = tomllib.loads((root / "mise.toml").read_text())["tasks"]
        paths = subprocess.check_output(["git", "ls-files", "-z", "*.py"], cwd=root).split(b"\0")
        missing = []
        for name in map(os.fsdecode, filter(None, paths)):
            if name.startswith(("tests/check_modes/", "vendor/")):
                continue
            for node in ast.walk(ast.parse((root / name).read_bytes())):
                if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                        and node.func.attr == "wanted" and node.args
                        and isinstance(node.args[0], ast.Constant)
                        and isinstance(node.args[0].value, str) and node.args[0].value not in tasks):
                    missing.append((name, node.lineno, node.args[0].value))
        self.assertEqual(missing, [])

    def test_python(self):
        self.assertEqual({name for name, text in BAD.items() if not found(text)}, set())
        self.assertEqual({name: found(text) for name, text in GOOD.items() if found(text)}, {})

    def test_module_function_and_attribute_with_same_name(self):
        guarded = HEAD + "def kill():\n    " + BUILD + (
            "if check_modes.controls():\n    kill()\nprocess.kill()\n")
        self.assertEqual(found(guarded), [])
        self.assertTrue(found(guarded + "kill()\n"))

    def test_caller_in_another_file(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "demo.odin").write_text(ODIN)
            (root / "faults.py").write_text("def fault():\n    " + BUILD)
            files = ["demo.odin", "faults.py", "user.py"]
            for guard, count in (("if True:", 1), ("if check_modes.controls():", 0)):
                (root / "user.py").write_text(f"import check_modes\nimport faults\n{guard}\n    faults.fault()\n")
                self.assertEqual(len(control_rule.scan(root, files)[0]), count, guard)

    def test_same_module_name_below_the_caller(self):
        """`import faults` means the file below the importing folder, not one elsewhere."""
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "demo.odin").write_text(ODIN)
            for name in ("far", "near/tests"):
                (root / name).mkdir(parents=True)
            (root / "far/faults.py").write_text("def fault():\n    " + BUILD + HEAD
                                                + "if check_modes.controls():\n    fault()\n")
            (root / "near/tests/faults.py").write_text("def fault():\n    pass\n")
            (root / "near/user.py").write_text("import faults\nfaults.fault()\n")
            files = ["demo.odin", "far/faults.py", "near/tests/faults.py", "near/user.py"]
            self.assertEqual(control_rule.scan(root, files)[0], [])
            (root / "near/tests/faults.py").write_text("def fault():\n    " + BUILD)
            self.assertEqual([item[0] for item in control_rule.scan(root, files)[0]], ["near/tests/faults.py"])

    def test_shell(self):
        for cases, count in ((SHELL_BAD, 1), (SHELL_GOOD, 0)):
            for name, text in cases.items():
                self.assertEqual(len(control_rule.scan_shell(name, text, SWITCHES)), count, name)


    def test_real_commands(self):
        for text, count in (("set -eu\npython -B tests/x/check.py\n", 1), ("python -B tests/x/mutants.py\n", 0),
                            (GUARD + "odin build x\nfi\n", 0), (GUARD + "true\nelse\nodin test x\nfi\n", 1),
                            ("set -eu\nmkdir -p a\n", 0)):
            self.assertEqual(control_rule.real_commands(text), count, text)


class Rehearsal(unittest.TestCase):
    def ask(self, body, after="print('done')"):
        code = ("import os, subprocess, sys, threading\nimport fault_controls as f\n@f.rehearsal\ndef judge():\n    "
                + body + "\njudge()\n" + after)
        return subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True, timeout=1800,
                              env={**os.environ, "PYTHONPATH": sys.path[0]})

    def test_no_process_starts(self):
        true = "subprocess.run(['/usr/bin/true'])"
        for body in (true, "os.system('true')", "os.posix_spawn('/usr/bin/true', ['true'], {})",
                     "os.spawnv(os.P_WAIT, '/usr/bin/true', ['true'])",
                     f"try:\n        {true}\n    except BaseException:\n        pass",
                     f"t = threading.Thread(target=lambda: {true})\n    t.start(); t.join()"):
            with self.subTest(body):
                done = self.ask(body)
                self.assertEqual((done.returncode, done.stdout), (1, ""), done.stderr)
                self.assertIn("judge is a rehearsal but started a process", done.stderr)

    def test_refused_process_has_no_effect(self):
        with tempfile.TemporaryDirectory() as folder:
            made = Path(folder) / "made"
            self.assertEqual(self.ask(f"subprocess.run(['/usr/bin/touch', {str(made)!r}])").returncode, 1)
            self.assertFalse(made.exists())

    def test_judgement_and_later_processes_run(self):
        done = self.ask("assert 1 + 1 == 2", "subprocess.run(['/usr/bin/true'], check=True); print('done')")
        self.assertEqual((done.returncode, done.stdout), (0, "done\n"), done.stderr)

    def test_failure_and_result(self):
        self.assertIn("AssertionError: wrong", self.ask("raise AssertionError('wrong')").stderr)
        done = self.ask("return 'w/mutant.odin'")
        self.assertEqual((done.returncode, done.stdout), (1, ""))
        self.assertIn("must return nothing", done.stderr)


class Anchors(unittest.TestCase):
    def ask(self, rows, **given):
        """(exit status, output) of wanted() in a process of its own."""
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "f.odin").write_text("ab ab b")
            (Path(folder) / "p").mkdir()
            (Path(folder) / "p/a.odin").write_text(ODIN)
            (Path(folder) / "p/a_test.odin").write_text('x := "only_in_test"')
            code = ("import fault_controls as f\ntry:\n    print('ran' if f.wanted('verify:x', eval(" + repr(rows)
                    + "), " + repr(folder) + ") else 'off')\nexcept f.AnchorError as e:\n    print(e); raise SystemExit(1)")
            clean = {k: v for k, v in os.environ.items() if not k.startswith("ODIN_CHECK_")}
            done = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True,
                                  env={**clean, **given, "PYTHONPATH": sys.path[0]}, timeout=1800)
            return done.returncode, done.stdout + done.stderr

    def test_rows(self):
        for row, good in (("'ab', 2", True), ("'ab'", False), ("'b', 3", True), ("'zz'", False), ("'b', 0", True),
                          ("'zz', 0", False), ("''", False), ("'b', -1", False), ("('ab', 'ab ab'), 0", True)):
            status, output = self.ask(f"[('n', 'f.odin', {row})]")
            self.assertEqual(status, 0 if good else 1, (row, output))
        for rows in ("[]", "[('n', 'gone.odin', 'a')]", "[('n','f.odin','ab ab'), ('n','f.odin','ab ab')]"):
            self.assertEqual(self.ask(rows)[0], 1, rows)

    def test_defines(self):
        for name, folder, good in (("skip", "p", True), ("only_in_test", "p", False), ("gone", "p", False)):
            self.assertEqual(self.ask(f"f.defines('DEMO_MUTANT', ['{name}'], '{folder}')")[0], 0 if good else 1, name)

    def test_stale_anchor_fails_before_skipping(self):
        row = "[('n', 'f.odin', 'removed')]"
        for enabled in ("", "1"):
            with self.subTest(controls=enabled):
                self.assertEqual(self.ask(row, ODIN_CHECK_CONTROLS=enabled),
                                 (1, "fault control n: 'removed' occurs 0 times in f.odin, expected 1 times\n"))

    def test_notice(self):
        row = "[('n', 'f.odin', 'ab ab')]"
        self.assertEqual(self.ask(row), (0, "verify:x: 1 fault controls left out; run them with "
                                            "ODIN_CHECK_CONTROLS=1 mise run verify:x\noff\n"))
        self.assertEqual(self.ask(row, ODIN_CHECK_CONTROLS="1"), (0, "ran\n"))
        self.assertEqual(self.ask(row, ODIN_CHECK_RELEASE="1"), (0, "ran\n"))


if __name__ == "__main__":
    unittest.main()
