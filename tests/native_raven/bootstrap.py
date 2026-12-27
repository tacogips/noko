"""Offline integration controls for Noko's pinned Raven bootstrap."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "e76cd54ea06e16ae5833a13e4af3f0ca466cb51a"
OLD = "15dfed5a8bc4a1f932357a1de2b3c5ca445a7133"
ALIASES = ("raven-ir", "raven-lean", "raven-quint")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def manifest(root):
    result = {}
    for path in [root, *sorted(root.rglob("*"))]:
        info = path.lstat()
        value = (os.readlink(path) if stat.S_ISLNK(info.st_mode)
                 else digest(path) if stat.S_ISREG(info.st_mode) else None)
        result[str(path.relative_to(root))] = (info.st_mode, info.st_dev, info.st_ino, value)
    return result


class NativeBootstrap(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory(
            prefix="native raven ", dir=os.environ.get("TMPDIR") or ROOT / ".raven"))).resolve()
        self.project = self.base / "checkout with spaces"
        self.project.mkdir()
        self.home = self.base / "home"
        self.home.mkdir(mode=0o700)
        self.env = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "config"),
                        RAVEN_BUILD_ROOT=str(self.base / "output root"), TMPDIR=str(self.base),
                        TMP=str(self.base), TEMP=str(self.base), GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_ALLOW_PROTOCOL="file")
        self.bin = self.project / "bin"
        self.receipt = self.bin / ".raven-bootstrap.json"

    def command(self, *args, code=0, env=None, cwd=None):
        result = subprocess.run(args, cwd=cwd or self.project, env=self.env if env is None else env,
                                text=True, capture_output=True, timeout=180)
        details = []
        if result.returncode != code and self.project.exists():
            for log in self.project.glob(".raven/checks.*/*.log"):
                details.append(f"{log}:\n{log.read_text(errors='replace')}")
        if code is None:
            self.assertNotEqual(result.returncode, 0, f"{args} unexpectedly passed")
        else:
            self.assertEqual(result.returncode, code, f"{args}\n{result.stdout}\n{result.stderr}\n"
                             + "\n".join(details))
        return result

    def fixture(self, *, runner=False):
        scripts = self.project / "scripts"
        scripts.mkdir()
        for name in ("raven-setup.py", "check_modes.py", "odin_paths.py"):
            shutil.copy2(ROOT / "scripts" / name, scripts / name)
        (self.project / "vendor").mkdir()
        (self.project / "lean-odin").mkdir()
        shutil.copy2(ROOT / ".gitignore", self.project)
        (self.project / ".gitmodules").write_text(
            f'[submodule "vendor/raven"]\n path = vendor/raven\n url = {ROOT / "vendor/raven"}\n')
        manifest = tomllib.loads((ROOT / "mise.toml").read_text())
        tools = manifest["tools"]
        sources = manifest["tasks"]["build:raven"]["sources"]
        tasks = (f'[tools]\npython = {json.dumps(tools["python"])}\nodin = {json.dumps(tools["odin"])}\n'
                 f'[tasks."build:raven"]\nsources = {json.dumps(sources)}\n')
        if runner:
            for name in ("scripts/migration/run_checks.py", "scripts/migration/run_workflow.py",
                         "scripts/migration/completion.py", "tests/parallel/pool.py"):
                dest = self.project / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / name, dest)
            tasks += """run = "python -B scripts/raven-setup.py build"
[tasks."verify:fixture"]
depends = ["build:raven"]
run = 'test -f bin/.raven-bootstrap.json && test -n "$TMPDIR"'
[tasks."verify:failed-child"]
depends = ["build:raven"]
run = "echo fixture-child-failed; exit 37"
[tasks."build:failed"]
run = "echo fixture-build-failed; exit 38"
[tasks."verify:blocked"]
depends = ["build:failed"]
run = "echo should-not-run"
"""
        (self.project / "mise.toml").write_text(tasks)

    def seed(self, revision):
        self.command("git", "init", "-q")
        self.command("git", "add", "--", ".gitmodules")
        self.command("git", "update-index", "--add", "--cacheinfo", f"160000,{revision},vendor/raven")
        self.command("git", "submodule", "update", "--init", "--checkout", "vendor/raven")

    def setup(self, action, **options):
        return self.command(sys.executable, "-B", "scripts/raven-setup.py", action, **options)

    def assert_pinned(self):
        receipt = json.loads(self.receipt.read_text())
        self.assertEqual(receipt["pin"], PIN)
        self.assertEqual(receipt["checkout"], str(self.project))
        self.assertEqual(receipt["executable"], digest(self.bin / "raven"))
        self.assertEqual(self.command("git", "ls-files", "--stage", "vendor/raven").stdout.strip(),
                         f"160000 {PIN} 0\tvendor/raven")
        self.assertEqual(self.command("git", "rev-parse", "HEAD", cwd=self.project / "vendor/raven").stdout.strip(), PIN)
        self.assertEqual(self.command("git", "status", "--porcelain", cwd=self.project / "vendor/raven").stdout, "")
        for alias in ALIASES:
            self.assertEqual(os.readlink(self.bin / alias), "raven")
            self.assertEqual(digest(self.bin / alias), receipt["executable"])
            self.command(self.bin / alias, "help")
        print(f"{self.project}: pin={PIN} binary={receipt['executable']} receipt={digest(self.receipt)}", flush=True)

    def record_compiles(self):
        tools = self.base / "tools"
        tools.mkdir()
        real = shutil.which("odin")
        self.assertIsNotNone(real)
        record = self.base / "compiles.log"
        shim = tools / "odin"
        shim.write_text(f"#!{sys.executable}\n" + f"""
import os, sys
from pathlib import Path
if sys.argv[1] == 'build':
    with Path({str(record)!r}).open('a') as out:
        print('build', file=out)
    if os.environ.get('FAIL_THE_BUILD'):
        sys.exit(73)
os.execv({str(real)!r}, [{str(real)!r}, *sys.argv[1:]])
""")
        shim.chmod(0o700)
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]
        return record

    def test_generated_checkout_concurrent_reuse_stale_and_development(self):
        self.fixture()
        record = self.record_compiles()
        with ThreadPoolExecutor(max_workers=2) as threads:
            runs = list(threads.map(lambda _: self.setup("build"), range(2)))
        self.assertEqual(sum("Cloning into" in result.stderr for result in runs), 1)
        self.assertEqual(record.read_text().splitlines(), ["build"])
        self.assert_pinned()
        self.assertFalse(os.path.lexists(self.project / ".raven"))
        original = manifest(self.bin)
        self.setup("build")
        self.assertEqual(manifest(self.bin), original)
        self.assertEqual(record.read_text().splitlines(), ["build"])
        raven = self.bin / "raven"
        raven.write_text("#!/bin/sh\ntouch executed\nexit 42\n")
        os.utime(raven, (2100000000, 2100000000))
        stale = manifest(self.bin)
        self.assertIn("73", self.setup("prepare", env=dict(self.env, FAIL_THE_BUILD="1"), code=1).stderr)
        self.assertEqual(manifest(self.bin), stale)
        self.assertFalse(os.path.lexists(self.project / ".raven"))
        self.setup("prepare")
        self.assertEqual(record.read_text().splitlines(), ["build"] * 3)
        self.assertFalse((self.project / "executed").exists())
        self.assert_pinned()
        self.setup("verifier")
        self.assertEqual(digest(self.project / ".raven/raven"), digest(raven))
        pinned = manifest(self.bin)
        self.setup("verifier", env=dict(self.env, NOKO_RAVEN_DIR=str(self.project / "vendor/raven")))
        self.assertEqual(manifest(self.bin), pinned)
        self.setup("verifier")
        self.assertEqual(digest(self.project / ".raven/raven"), digest(raven))
        self.assertEqual(record.read_text().splitlines(), ["build"] * 4)
        print("bootstrap fixture: one initial compile, zero on reuse, one failed attempt, "
              "one stale rebuild and one explicit development compile", flush=True)

    def test_refuses_foreign_executable_aliases_and_receipt(self):
        self.fixture()
        self.setup("build")
        foreign = self.base / "outside bin"
        foreign.mkdir()
        sentinel = foreign / "raven"
        sentinel.write_text("#!/bin/sh\ntouch executed-foreign\nexit 91\n")
        sentinel.chmod(0o700)
        original = manifest(foreign)
        for name in ("raven", *ALIASES, self.receipt.name):
            with self.subTest(name=name):
                path = self.bin / name
                saved = self.base / "saved"
                path.rename(saved)
                path.symlink_to(sentinel)
                before = manifest(self.bin)
                self.assertIn("foreign Raven output", self.setup("build", code=1).stderr)
                self.assertEqual(manifest(self.bin), before)
                self.assertEqual(manifest(foreign), original)
                path.unlink()
                saved.rename(path)
        physical = self.base / "original bin"
        self.bin.rename(physical)
        self.bin.symlink_to(foreign)
        self.setup("build", code=1)
        self.assertEqual(manifest(foreign), original)
        self.assertFalse((self.project / "executed-foreign").exists())

    def test_existing_upgrade_and_refusal(self):
        self.fixture()
        self.seed(OLD)
        for name in ("Audit.lean", "runtime.c", "audit_axioms.py", "bindings.py"):
            (self.project / "lean-odin" / name).symlink_to(f"../vendor/raven/lean-odin/{name}")
        self.assertTrue((self.project / "lean-odin/bindings.py").is_file())
        self.assertIn("must be indexed", self.setup("build", code=1).stderr)
        self.command("git", "update-index", "--cacheinfo", f"160000,{PIN},vendor/raven")
        foreign = self.base / "external"
        foreign.mkdir()
        (foreign / "sentinel").write_text("keep")
        self.bin.mkdir(exist_ok=True)
        bad = self.bin / ALIASES[-1]
        bad.symlink_to(foreign / "sentinel")
        before = manifest(foreign)
        self.assertIn("foreign Raven output", self.setup("build", code=1).stderr)
        self.assertTrue((self.project / "lean-odin/bindings.py").is_file())
        self.assertEqual(manifest(foreign), before)
        bad.unlink()
        self.command("git", "submodule", "update", "--checkout", "vendor/raven")
        self.assertTrue((self.project / "lean-odin/bindings.py").is_symlink())
        self.assertFalse((self.project / "lean-odin/bindings.py").exists())
        self.setup("build")
        self.assert_pinned()
        vendor = self.project / "vendor/raven"
        (vendor / "cli/injected.odin").write_text("package main\n")
        output = manifest(self.bin)
        self.assertIn("local changes", self.setup("build", code=1).stderr)
        self.assertEqual(manifest(self.bin), output)
        (vendor / "cli/injected.odin").unlink()
        (vendor / "lean-odin/Audit.lean").unlink()
        self.assertIn("local changes", self.setup("build", code=1).stderr)
        self.assertEqual(manifest(foreign), before)

    def test_real_runner_and_snapshot(self):
        self.fixture(runner=True)
        self.setup("checkout")
        self.command("git", "add", "--", ".")
        self.command("git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                     "commit", "-qm", "fixture")
        command = (sys.executable, "-B", "scripts/migration/run_checks.py", "--jobs", "1")
        runner = (*command, "verify:fixture")
        self.env["MISE_TRUSTED_CONFIG_PATHS"] = str(self.project)
        self.env["NOKO_CHECK_SLOTS"] = str(self.base / "nested slots")
        report = self.base / "run.json"
        self.command(*runner, "--report", report)
        evidence = json.loads(report.read_text())
        self.assertEqual(evidence["runnerExit"], 0)
        for result in (evidence["results"]["verify:fixture"], evidence["buildResults"]["builds.log"]):
            self.assertEqual(result["exit"], 0)
            print(f'{result["log"]} exit={result["exit"]}\n{Path(result["log"]).read_text()}', flush=True)
        for task, row, message in (
            ("verify:failed-child", "verify:failed-child", "fixture-child-failed"),
            ("verify:blocked", "shared builds", "fixture-build-failed"),
        ):
            path = self.base / f'{task.replace(":", "-")}.json'
            completed = self.command(*command, task, "--report", path, code=None)
            failed = json.loads(path.read_text())
            self.assertEqual(failed["runnerExit"], completed.returncode)
            self.assertTrue(failed["finished"])
            result = failed["results"][row]
            self.assertEqual(result["outcome"], "failed")
            self.assertNotEqual(result["exit"], 0)
            text = Path(result["log"]).read_text()
            self.assertIn(message, text)
            self.assertNotIn("should-not-run", text)
            print(f'{result["log"]} exit={result["exit"]}\n{text}', flush=True)
        home = (self.project / ".raven").resolve()
        paired = self.project / "_apalache-out"
        original = manifest(home)
        external = self.base / "foreign"
        external.mkdir()
        (external / "sentinel").write_text("untouched")
        vendor_slot = self.project / "vendor/raven/.raven"
        vendor_slot.symlink_to(external)
        source_bin = manifest(self.bin)
        code = """
import shutil
import sys
from pathlib import Path
sys.path.insert(0, 'scripts/migration')
import completion
completion.COPIES = Path(sys.argv[1])
piece = {'id': 'fixture', 'checks': ['verify:fixture']}
target = completion.copy_checkout('copy with spaces'.replace(' ', '-'), piece)
marker = target / '.raven/completion/slice.json'
before = marker.stat().st_ino
assert not (target / 'vendor/raven/.raven').is_symlink()
assert completion.copy_checkout(target.name, piece) == target
assert marker.stat().st_ino == before
other = completion.copy_checkout('second-copy', piece)
shutil.copy2(marker, other / '.raven/completion/slice.json')
try:
    completion.copy_checkout('second-copy', piece)
except RuntimeError as error:
    assert 'marker does not match' in str(error), error
else:
    raise AssertionError('a marker copied from another snapshot was accepted')
blocked = completion.COPIES / 'occupied'
blocked.mkdir()
occupied = completion.configured_output(blocked)
blocked.rmdir()
occupied.mkdir(parents=True)
sentinel = occupied / 'sentinel'
sentinel.write_text('occupied')
try:
    completion.copy_checkout('occupied', piece)
except RuntimeError as error:
    assert 'occupied' in str(error), error
else:
    raise AssertionError('an occupied output without a marker was accepted')
assert sentinel.read_text() == 'occupied'
assert not (blocked / '.raven').is_symlink()
"""
        foreign_before = manifest(external)
        self.command(sys.executable, "-B", "-c", code, self.base / "copies")
        self.assertEqual(manifest(self.bin), source_bin)
        self.assertEqual(manifest(home), original)
        self.assertEqual(manifest(external), foreign_before)
        (external / "linked-lock").write_text("external lock sentinel")
        lock = home / "check-runner.lock"
        lock.unlink()
        lock.symlink_to(external / "linked-lock")
        denied = self.base / "unsafe-lock.json"
        self.assertFalse(self.command(*runner, "--report", denied, code=1).stdout)
        self.assertEqual((external / "linked-lock").read_text(), "external lock sentinel")
        lock.unlink()
        lock.touch(mode=0o600)
        original = manifest(home)
        foreign_before = manifest(external)
        head = self.command("git", "rev-parse", "HEAD").stdout.strip()
        (self.project / "mise.toml").write_text((self.project / "mise.toml").read_text() + "\n# dirty fixture\n")
        dirty = self.base / "dirty.json"
        self.command(*runner, "--integration", head, "--report", dirty, code=1)
        self.assertTrue(json.loads(dirty.read_text())["dirty"])
        self.assertEqual(manifest(home), original)
        self.command("git", "restore", "mise.toml")
        paired.unlink()
        paired.symlink_to(external)
        refusal = self.base / "refusal.json"
        self.command(*runner, "--report", refusal, code=1)
        self.assertFalse(json.loads(refusal.read_text())["finished"])
        self.assertEqual(manifest(home), original)
        self.assertEqual(manifest(external), foreign_before)

    def test_dependency_adapter_fails_closed_and_keeps_standalone_mode(self):
        adapter = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
        package = self.project / "testpkg"
        package.mkdir()
        (package / "example.odin").write_text("package testpkg\nfixture :: proc() -> int {return 7}\n")
        copied_adapter = self.project / adapter.relative_to(ROOT)
        copied_adapter.parent.mkdir(parents=True)
        shutil.copy2(adapter, copied_adapter)
        command = (sys.executable, "-B", copied_adapter, "testpkg")
        self.assertFalse((self.project / "scripts/check_modes.py").exists())
        self.command(*command, "--require", "testpkg")
        result = self.command(*command, "--forbid", "testpkg", code=1)
        self.assertIn("forbidden testpkg", result.stdout)
        metadata = self.project / ".gitmodules"
        metadata.write_text('[submodule "custom"]\n path = vendor/custom\n url = fixture/raven.git\n')
        result = self.command(*command, code=1)
        self.assertIn("initialize vendor/custom", result.stderr)
        metadata.unlink()
        self.fixture()
        self.setup("checkout")
        result = self.command(*command, code=1)
        self.assertIn("Invalid Raven home", result.stderr)
        shutil.rmtree(self.project / ".raven")
        self.setup("prepare")
        decoy = self.base / "decoys"
        decoy.mkdir()
        trap = decoy / "raven"
        trap.write_text("#!/bin/sh\ntouch executed-decoy\nexit 78\n")
        trap.chmod(0o700)
        self.command(*command, "--require", "testpkg", env=dict(self.env, PATH=str(decoy) + os.pathsep + self.env["PATH"]))
        self.assertFalse((self.project / "executed-decoy").exists())
        paired = self.project / "_apalache-out"
        paired.unlink()
        paired.symlink_to(decoy)
        before = manifest(decoy)
        self.assertIn("conflicts with expected output", self.command(*command, code=1).stderr)
        self.assertEqual(manifest(decoy), before)

    def test_copied_dependency_adapter_with_root_and_custom_raven(self):
        relative = Path(".agents/skills/odin-package-design/scripts/deps.py")
        decoy = self.base / "decoys"
        decoy.mkdir()
        trap = decoy / "raven"
        trap.write_text("#!/bin/sh\ntouch executed-decoy\nexit 78\n")
        trap.chmod(0o700)
        env = dict(self.env, PATH=str(decoy) + os.pathsep + self.env["PATH"])
        for layout in ("root", "custom"):
            with self.subTest(layout=layout):
                project = self.project / layout
                adapter = project / relative
                adapter.parent.mkdir(parents=True)
                shutil.copy2(ROOT / relative, adapter)
                package = project / "testpkg"
                package.mkdir()
                (package / "example.odin").write_text("package testpkg\n")
                source = project if layout == "root" else project / "vendor/custom"
                (source / "cli").mkdir(parents=True)
                shutil.copy2(ROOT / "vendor/raven/cli/main.odin", source / "cli/main.odin")
                if layout == "custom":
                    (project / ".gitmodules").write_text(
                        '[submodule "raven"]\n path = vendor/custom\n url = fixture/raven.git\n')
                command = (sys.executable, "-B", adapter, "testpkg", "--require", "testpkg")
                self.assertIn("physical executable", self.command(*command, cwd=project, env=env, code=1).stderr)
                self.assertFalse((project / ".raven").exists())
                executable = project / "bin/raven"
                executable.parent.mkdir()
                executable.symlink_to(trap)
                self.assertIn("physical executable", self.command(*command, cwd=project, env=env, code=1).stderr)
                executable.unlink()
                shutil.copy2(ROOT / "bin/raven", executable)
                self.assertIn("testpkg", self.command(*command, cwd=project, env=env).stdout)
                self.assertIn("testpkg", self.command(*command, cwd=project, env=env).stdout)
                output = project / ".raven"
                paired = project / "_apalache-out"
                self.assertTrue(output.is_symlink())
                self.assertTrue(paired.samefile(output / "_apalache-out"))
                paired.unlink()
                paired.symlink_to(decoy)
                before = manifest(output.resolve())
                self.assertIn("conflicts with expected output",
                              self.command(*command, cwd=project, env=env, code=1).stderr)
                self.assertEqual(manifest(output.resolve()), before)
                self.assertFalse((project / "executed-decoy").exists())

    def test_embedded_audit_and_bindings(self):
        lean = ROOT / "bin/raven-lean"
        trap = self.project / "unexpected-python"
        trap.write_text("#!/bin/sh\ntouch called-python\nexit 99\n")
        trap.chmod(0o700)
        env = dict(self.env, RAVEN_TOOL_PYTHON3=str(trap), RAVEN_TOOL_PYTHON3_13=str(trap),
                   RAVEN_TOOL_PYTHON=str(trap), RAVEN_LEAN_OLEAN=str(self.base / "olean"))
        source = self.project / "Identity.lean"
        source.write_text("@[export raven_identity]\ndef identity (n : UInt32) : UInt32 := n\n"
                          "theorem identity_eq (n : UInt32) : identity n = n := rfl\n")
        bad = self.project / "Bad.lean"
        bad.write_text("axiom privateAxiom : False\ntheorem forbidden : False := privateAxiom\n")
        for mode in ("prove", "audit"):
            self.command(lean, mode, source, env=env)
        for mode in ("axioms", "defs"):
            self.command(lean, "audit-file", mode, source, env=env)
            result = self.command(lean, "audit-file", mode, bad, env=env, code=1)
            self.assertIn("privateAxiom", result.stderr)
        exports = self.project / "exports.json"
        self.command(lean, "audit-file", "exports", source, exports, env=env)
        self.assertEqual([row["export"] for row in json.loads(exports.read_text())], ["raven_identity"])
        compiled = self.project / "Identity.c"
        self.command("lean", "-c", compiled, source, env=env)
        rendered = self.command(lean, "bindings-file", compiled, exports, "main", "fixture", env=env)
        self.assertIn("package main", rendered.stdout)
        self.assertIn("raven_identity", rendered.stdout)
        env.update(RAVEN_LEAN_OUT=str(self.base / "lean-out"),
                   RAVEN_LEAN_BINDINGS=str(self.base / "bindings.odin"))
        for proof, checked, package, lib in (
            ("proofs/Verified.lean", "lean-odin/lean.odin", "lean_odin", "raven"),
            ("odin/flowapi/proofs/Flowapi.lean", "odin/flowapi/lean_native/flowapi_raven.gen.odin",
             "main", "flowapi_raven"),
        ):
            fixture = self.project / proof
            fixture.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / proof, fixture)
            binding_env = dict(env, RAVEN_LEAN_PACKAGE=package, RAVEN_LEAN_LIB=lib)
            self.command(lean, "bindings", proof, env=binding_env)
            self.assertEqual(Path(env["RAVEN_LEAN_BINDINGS"]).read_bytes(), (ROOT / checked).read_bytes())
        self.assertFalse((self.project / "lean-odin").exists())
        self.assertFalse((self.project / "called-python").exists())

    def test_builds_run_replacements(self):
        # Execute the pin's identity-change cases against Noko's installed CLI too.
        import runpy
        checks = runpy.run_path(str(ROOT / "vendor/raven/tests/builds_run_edges.py"))
        changed = checks["changed_tree"]
        changed.__globals__["CLI"] = ROOT / "bin/raven"
        changed(self.base)

    def test_builds_run_status_and_retention(self):
        executable = ROOT / "bin/raven"
        code = """from pathlib import Path
import os, stat, sys
path = Path(os.environ['RAVEN_RUN_DIR'])
assert stat.S_IMODE(path.stat().st_mode) == 0o700 and not list(path.iterdir())
assert Path.cwd() == Path(sys.argv[1])
assert sys.argv[2] == 'preserve | argument'
assert os.environ['FIXTURE'] == 'unchanged'
print(path)
(path / 'sentinel').write_text('retained')
sys.exit(int(sys.argv[3]))
"""
        seen = set()
        for keep, status in (("0", 0), ("0", 0), ("1", 0), ("0", 37)):
            result = self.command(executable, "builds", "run", "--", sys.executable, "-B", "-c",
                                  code, self.project, "preserve | argument", str(status),
                                  env=dict(self.env, FIXTURE="unchanged", RAVEN_KEEP_TEST_SCRATCH=keep),
                                  code=status)
            scratch = Path(result.stdout.strip())
            self.assertNotIn(scratch, seen)
            seen.add(scratch)
            if keep == "1" or status:
                self.assertEqual((scratch / "sentinel").read_text(), "retained")
            else:
                self.assertFalse(scratch.exists())
            if status:
                self.assertIn(str(scratch), result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
