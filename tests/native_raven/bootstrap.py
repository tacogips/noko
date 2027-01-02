"""Offline integration controls for Noko's pinned Raven bootstrap."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from fnmatch import fnmatchcase
import hashlib
import json
import os
import platform
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "1527f16c09e639a89ab67aa9b432fdaf9ff3d124"
PREVIOUS_PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
PREVIOUS_BOOTSTRAP = "03ab3822e67d1c741022273e1c42e391ba9f0dd3"
STALE_PINS = (
    PREVIOUS_PIN,
    "34e8ab5e986db8e4a9298800ff6e6e4bdcc8a4a8",
    "ee1d3f79ef077415b4bff008fcad095c751739e8",
    "e0851f18809aa5d31da3bed1ff44919a016f90e5",
    "a93bc4b941bea01f0fa07d0e991bad1aad8beb4e",
)
OLD = "15dfed5a8bc4a1f932357a1de2b3c5ca445a7133"
FORMAL_PATTERNS = {
    "formal/*.odin": 36,
    "formal/veil_fixture*.json": 2,
    "formal/veil_testdata/*.json": 15,
}
COMPILER_PATTERNS = (
    "cli/*.odin",
    "ir/args/*.odin",
    "cli/raven-builds.md",
    "support/*.odin",
    "support/build_raven.py",
    *FORMAL_PATTERNS,
    "reuse/*.odin",
    "reuse/rule/*.odin",
    "ir/*.odin",
    "ir/cmd/*.odin",
    "ir/kernel/*.odin",
    "quint-odin/*.odin",
    "lean-odin/Audit.lean",
    "lean-odin/runtime.c",
    "tests/parity_native/spec/*.odin",
)
EMBEDDED_ONLY = {
    "formal/veil_testdata/README.md": "43ae13022336e4f7248bd944846f9d16679e3369",
    "formal/veil_testdata/coverage.qnt.txt": "7d8f7abc6bf0e29205f6a6075cb3659e79be4d66",
    "formal/veil_testdata/definedness.qnt.txt": "73c0f1367df356b1231764fe572cf3862fa3d40b",
    "formal/veil_testdata/reviewed.qnt.txt": "904efa4e02b33a628a28688a4157c4c3928eb32f",
    "formal/veil_testdata/simulated.qnt.txt": "bb4d11d389cc166daee7f2755feaee70491b68e6",
    "lean-odin/lean.odin": "3643a0259ad11a77cb003124900491fe154ccdac",
}
ALIASES = ("raven-ir", "raven-lean", "raven-quint")
IR_PACKAGE = "examples/gate_controller"
IR_SUMMARY = ("ok examples/gate_controller: package gate_controller, "
              "2 enums, 1 structs, 3 consts, 11 procs, 3 obligations\n")
INBOX_PACKAGE = "odin/cmd/noko"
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
AUTOMATIC_LIBRARY_REASON = "imports quint-odin but is no program; raven verify runs no odin test"

sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
from quint_version import pinned_quint_version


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


def entry_snapshot(path):
    info = path.lstat()
    content = os.readlink(path) if stat.S_ISLNK(info.st_mode) else digest(path)
    return (info.st_mode, info.st_dev, info.st_ino, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns, content)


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
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_ALLOW_PROTOCOL="file",
                        MISE_TRUSTED_CONFIG_PATHS=os.pathsep.join((str(self.base), str(ROOT))))
        self.bin = self.project / "bin"
        self.receipt = self.bin / ".raven-bootstrap.json"

    def command(self, *args, code=0, env=None, cwd=None, log=False, text=True):
        cwd = cwd or self.project
        result = subprocess.run(args, cwd=cwd, env=self.env if env is None else env,
                                text=text, capture_output=True, timeout=180)
        if log:
            print(f"{cwd}: {shlex.join(map(str, args))}\nexit {result.returncode}\n"
                  f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}", flush=True)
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
                 f'[tasks."build:raven"]\nsources = {json.dumps(sources)}\n'
                 'run = "python -B scripts/raven-setup.py build"\n')
        for name in ("builds:prepare", "noko:raven-bootstrap"):
            task = manifest["tasks"][name]
            tasks += f'[tasks."{name}"]\ndepends = {json.dumps(task["depends"])}\nrun = {json.dumps(task["run"])}\n'
        if runner:
            for name in ("scripts/migration/run_checks.py", "scripts/migration/run_workflow.py",
                         "scripts/migration/completion.py", "tests/parallel/pool.py"):
                dest = self.project / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / name, dest)
            tasks += """[tasks."verify:fixture"]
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
        vendor = self.project / "vendor/raven"
        declared = tomllib.loads((self.project / "mise.toml").read_text())["tasks"]["build:raven"]["sources"]
        self.assertEqual(declared, [f"vendor/raven/{pattern}" for pattern in COMPILER_PATTERNS])
        tree = self.command("git", "ls-tree", "-rz", "--name-only", PIN, cwd=vendor).stdout
        paths = [name.rpartition("/") for name in tree.rstrip("\0").split("\0")]
        tracked_sources = {}
        tracked_formal = {}
        # Match each leaf only within its exact tree directory.
        for pattern in COMPILER_PATTERNS:
            directory, _, leaf = pattern.rpartition("/")
            matches = [f"{parent}/{name}" for parent, _, name in paths
                       if parent == directory and fnmatchcase(name, leaf)]
            self.assertTrue(matches, pattern)
            names = {}
            for name in matches:
                blob = self.command("git", "cat-file", "blob", f"{PIN}:{name}", cwd=vendor, text=False).stdout
                names[name] = hashlib.sha256(blob).hexdigest()
            tracked_sources.update(names)
            if pattern in FORMAL_PATTERNS:
                self.assertEqual(len(matches), FORMAL_PATTERNS[pattern], pattern)
                tracked_formal.update(names)
        self.assertEqual(len(tracked_sources), 269)
        self.assertEqual(len(tracked_formal), 53)
        receipt_formal = {name: sha for name, sha in receipt["sources"].items()
                          if name.startswith("formal/")}
        self.assertEqual(receipt_formal, tracked_formal)
        self.assertEqual(receipt["sources"], tracked_sources)
        self.assertTrue(tracked_sources.keys().isdisjoint(EMBEDDED_ONLY))
        for name, object_id in EMBEDDED_ONLY.items():
            self.assertEqual(self.command("git", "rev-parse", f"{PIN}:{name}", cwd=vendor).stdout.strip(),
                             object_id)
            blob = self.command("git", "cat-file", "blob", object_id, cwd=vendor, text=False).stdout
            self.assertEqual((vendor / name).read_bytes(), blob)
        identity = self.command("git", "show", f"{PIN}:cli/reuse_identity.odin", cwd=vendor).stdout
        loaded = set(re.findall(r'\{"(cli/[^"]+)", #load\("[^"]+"\)\}', identity))
        directories = set(re.findall(r'#load_directory\("\.\./([^"]+)"\)', identity))
        self.assertEqual(len(loaded), 98)
        self.assertEqual(len(directories), 12)
        loaded.update(f"{parent}/{leaf}" for parent, _, leaf in paths if parent in directories)
        self.assertEqual(len(loaded), 275)
        self.assertEqual(loaded, tracked_sources.keys() | EMBEDDED_ONLY.keys())
        for alias in ALIASES:
            self.assertEqual(os.readlink(self.bin / alias), "raven")
            self.assertEqual(digest(self.bin / alias), receipt["executable"])
            self.command(self.bin / alias, "help")
        print(f"{self.project}: pin={PIN} binary={receipt['executable']} receipt={digest(self.receipt)}", flush=True)

    def record_compiles(self, *, worker_fixture=False):
        tools = self.base / "tools"
        tools.mkdir()
        real = shutil.which("odin")
        self.assertIsNotNone(real)
        record = self.base / "compiles.log"
        shim = tools / "odin"
        shim.write_text(f"#!{sys.executable}\n" + f"""
import os, sys
from pathlib import Path
args = sys.argv[1:]
if {worker_fixture!r} and args[0] in ('build', 'check'):
    import json
    sys.path.insert(0, {str(ROOT / "scripts")!r})
    import check_modes
    if args[:2] == ['build', 'ir/cmd']:
        modes = [i for i, arg in enumerate(args) if arg.startswith('-o:')]
        assert len(modes) == 1, args
        args[modes[0]] = check_modes.tool()
    with Path({str(record)!r}).open('a') as out:
        print(json.dumps(args), file=out)
elif args[0] == 'build':
    with Path({str(record)!r}).open('a') as out:
        print('build', file=out)
if args[0] == 'build' and os.environ.get('FAIL_THE_BUILD'):
    sys.exit(73)
os.execv({str(real)!r}, [{str(real)!r}, *args])
""")
        shim.chmod(0o700)
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]
        return record

    def worker_fixture(self):
        self.fixture()
        shutil.copytree(ROOT / IR_PACKAGE, self.project / IR_PACKAGE)
        self.env.pop("RAVEN_IR_NO_ODIN_CHECK", None)
        self.env.pop("NOKO_RAVEN_DIR", None)
        record = self.record_compiles(worker_fixture=True)
        self.setup("prepare")
        self.verifier = (self.project / ".raven").resolve(strict=True)
        self.worker = self.verifier / "raven-ir"
        self.stamp = self.verifier / "raven-ir.stamp"
        return record

    def assert_builds(self, record, *targets):
        commands = [json.loads(line) for line in record.read_text().splitlines()]
        builds = [command for command in commands if command[0] == "build"]
        self.assertEqual([args[1] for args in builds], list(targets))
        for args in builds:
            self.assertEqual([arg for arg in args if arg.startswith("-o:")], [check_modes.tool()])

    def assert_verifier(self):
        receipt = json.loads(self.receipt.read_text())
        self.assertEqual(digest(self.verifier / "raven"), receipt["executable"])
        self.assertTrue((self.verifier / "raven").stat().st_mode & stat.S_IXUSR)
        for alias in ALIASES[1:]:
            self.assertEqual(os.readlink(self.verifier / alias), "raven")
            self.command(self.verifier / alias, "help")

    def worker_pair(self):
        for path in (self.worker, self.stamp):
            info = path.lstat()
            self.assertTrue(stat.S_ISREG(info.st_mode))
            self.assertEqual(info.st_nlink, 1)
        self.assertTrue(self.worker.stat().st_mode & stat.S_IXUSR)
        return entry_snapshot(self.worker), entry_snapshot(self.stamp)

    def check_ir_round_trip(self):
        alias = self.command(self.bin / "raven-ir", "check", IR_PACKAGE)
        home = self.command(self.verifier / "raven", "ir", "check", IR_PACKAGE)
        self.assertEqual(alias.stdout, IR_SUMMARY)
        self.assertEqual(home.stdout, alias.stdout)

    def test_worker_slot_clean_bootstrap_and_reuse(self):
        record = self.worker_fixture()
        cli = str(self.project / "vendor/raven/cli")
        self.setup("verifier")
        self.assert_pinned()
        self.assert_verifier()
        initial_bin = manifest(self.bin)
        initial_home = manifest(self.verifier)
        self.assertEqual(set(initial_home) & {"raven-ir", "raven-ir.stamp"}, set())
        self.setup("verifier")
        self.assertEqual(manifest(self.bin), initial_bin)
        self.assertEqual(manifest(self.verifier), initial_home)
        self.assert_builds(record, cli)

        self.command(self.bin / "raven-ir", "build-worker")
        pair = self.worker_pair()
        self.command(self.bin / "raven-ir", "build-worker")
        self.assertEqual(self.worker_pair(), pair)
        complete = manifest(self.verifier)
        for _ in range(2):
            self.setup("verifier")
            self.assertEqual(self.worker_pair(), pair)
            self.assertEqual(manifest(self.verifier), complete)
            self.assertEqual(manifest(self.bin), initial_bin)
        self.assert_builds(record, cli, "ir/cmd")

    def install_sentinel(self, path):
        path.write_text("#!/bin/sh\ntouch executed-foreign\nexit 91\n")
        path.chmod(0o700)

    def test_worker_slot_migrates_legacy_link_and_survives_refresh(self):
        record = self.worker_fixture()
        cli = str(self.project / "vendor/raven/cli")
        self.setup("verifier")
        self.worker.symlink_to("raven")
        legacy = entry_snapshot(self.worker)
        self.setup("verifier")
        self.assertEqual(entry_snapshot(self.worker), legacy)
        self.install_sentinel(self.verifier / "raven")
        self.setup("verifier")
        self.assertEqual(entry_snapshot(self.worker), legacy)
        self.assert_builds(record, cli)
        self.assertFalse(os.path.lexists(self.stamp))

        # These are the two core extractions in the aggregate test body.
        source_digest = digest(self.project / IR_PACKAGE / "gate_controller.odin")
        verifier = entry_snapshot(self.verifier / "raven")
        for language, filename, prefix in (("quint", "gate.qnt", "//"), ("lean", "Gate.lean", "--")):
            output = f".raven/{filename}"
            self.command(self.bin / "raven-ir", f"extract-{language}", IR_PACKAGE, "-o", output)
            generated = (self.project / output).read_text()
            self.assertTrue(generated.startswith(f"{prefix} raven-ir extract-{language} (raven-ir/1 {language})\n"))
            self.assertIn(f"{prefix} source-file: gate_controller.odin sha256={source_digest}\n", generated)
        pair = self.worker_pair()
        self.assertNotEqual(pair[0][2], legacy[2])
        self.assertEqual(entry_snapshot(self.verifier / "raven"), verifier)
        self.assertNotEqual(pair[0][2], verifier[2])
        installed = manifest(self.verifier)
        for _ in range(2):
            self.setup("verifier")
            self.assertEqual(manifest(self.verifier), installed)
            self.assertEqual(self.worker_pair(), pair)
        self.check_ir_round_trip()
        self.assert_builds(record, cli, "ir/cmd")

        # Force both destinations to refresh even when Odin emits identical bytes.
        original_receipt = entry_snapshot(self.receipt)
        self.install_sentinel(self.bin / "raven")
        os.utime(self.bin / "raven", (2100000000, 2100000000))
        self.install_sentinel(self.verifier / "raven")
        stale_verifier = entry_snapshot(self.verifier / "raven")
        self.setup("verifier")
        self.assertNotEqual(entry_snapshot(self.receipt)[2], original_receipt[2])
        self.assertNotEqual(entry_snapshot(self.verifier / "raven")[2], stale_verifier[2])
        self.assert_verifier()
        self.assert_pinned()
        refreshed = manifest(self.verifier)
        pinned_bin = manifest(self.bin)
        self.setup("verifier")
        self.assertEqual(manifest(self.verifier), refreshed)
        self.assertEqual(manifest(self.bin), pinned_bin)
        self.assertEqual(self.worker_pair(), pair)
        self.assert_builds(record, cli, "ir/cmd", cli)

        self.setup("verifier", env=dict(self.env, NOKO_RAVEN_DIR=str(self.project / "vendor/raven")))
        self.assertEqual(manifest(self.bin), pinned_bin)
        self.assertEqual(self.worker_pair(), pair)
        self.setup("verifier")
        self.assert_verifier()
        self.check_ir_round_trip()
        self.assertEqual(manifest(self.bin), pinned_bin)
        self.assertEqual(self.worker_pair(), pair)
        self.assertFalse((self.project / "executed-foreign").exists())
        self.assert_builds(record, cli, "ir/cmd", cli, cli)
        checks = [json.loads(line) for line in record.read_text().splitlines() if line.startswith('["check"')]
        self.assertEqual([args[1] for args in checks], [IR_PACKAGE] * 6)

    @contextmanager
    def substitute(self, path, replacement):
        saved = self.base / "saved output"
        path.rename(saved)
        try:
            replacement(path)
            yield
        finally:
            if os.path.lexists(path):
                if stat.S_ISDIR(path.lstat().st_mode):
                    path.rmdir()
                else:
                    path.unlink()
            saved.rename(path)

    def test_worker_slot_refuses_unsafe_outputs_before_reuse_or_publication(self):
        record = self.worker_fixture()
        cli = str(self.project / "vendor/raven/cli")
        self.command(self.bin / "raven-ir", "build-worker")
        pair = self.worker_pair()
        self.assertFalse(os.path.lexists(self.verifier / "raven"))
        self.setup("verifier")
        self.assert_verifier()
        self.assertEqual(self.worker_pair(), pair)
        self.check_ir_round_trip()

        external = self.base / "external"
        external.mkdir()
        sentinel = external / "raven"
        self.install_sentinel(sentinel)
        stamp = self.stamp.read_bytes()
        src, compiler, binary = stamp.splitlines(keepends=True)
        foreign_entry = "foreign Raven output entry:"
        unsafe_worker = "unsafe Raven IR worker entry:"
        malformed = "malformed Raven IR worker stamp"
        mismatch = "Raven IR worker stamp does not match the executable"
        for force in (False, True):
            env = dict(self.env, NOKO_RAVEN_DIR=str(self.project / "vendor/raven")) if force else self.env

            def refuse(path, label, replacement, reason):
                with self.subTest(force=force, slot=path.name, replacement=label):
                    with self.substitute(path, replacement):
                        trees = (self.bin, self.verifier, external)
                        before = [manifest(tree) for tree in trees]
                        placement = {name: os.readlink(self.project / name)
                                     for name in (".raven", "_apalache-out")}
                        compiles = record.read_bytes()
                        self.assertIn(reason, self.setup("verifier", env=env, code=1).stderr)
                        self.assertEqual([manifest(tree) for tree in trees], before)
                        for name, target in placement.items():
                            self.assertEqual(os.readlink(self.project / name), target)
                        self.assertEqual(record.read_bytes(), compiles)
                        self.assertFalse((self.project / "executed-foreign").exists())

            for path in (self.worker, self.stamp):
                for target in ("wrong", "missing/path", "./raven", "raven",
                               self.verifier / "raven", sentinel):
                    refuse(path, str(target), lambda slot: slot.symlink_to(target),
                           f"{unsafe_worker} {path.name}")
                refuse(path, "hard link", lambda slot: os.link(sentinel, slot), f"{unsafe_worker} {path.name}")
                refuse(path, "directory", Path.mkdir, f"{unsafe_worker} {path.name}")
                refuse(path, "FIFO", os.mkfifo, f"{unsafe_worker} {path.name}")
                refuse(path, "missing", lambda slot: None, "incomplete Raven IR worker pair")

            refuse(self.worker, "non-executable", lambda slot: slot.write_bytes(b"foreign"),
                   f"{unsafe_worker} {self.worker.name}")
            refuse(self.worker, "empty executable", lambda slot: slot.touch(mode=0o700),
                   f"{unsafe_worker} {self.worker.name}")
            refuse(self.worker, "foreign executable", self.install_sentinel, mismatch)
            for label, content, reason in (
                ("foreign executable stamp", sentinel.read_bytes(), malformed),
                ("missing newline", stamp[:-1], malformed),
                ("reordered fields", compiler + src + binary, malformed),
                ("uppercase fingerprint", b"src=" + b"A" * 16 + b"\n" + compiler + binary, malformed),
                ("oversized stamp", stamp + b"x" * 128, malformed),
                ("wrong size", src + compiler + b"bin=1:" + binary.split(b":")[1], mismatch),
                ("wrong hash", src + compiler + binary.split(b":")[0] + b":" + b"0" * 16 + b"\n", mismatch),
            ):
                refuse(self.stamp, label, lambda slot: slot.write_bytes(content), reason)

            for name in ALIASES[1:]:
                refuse(self.verifier / name, "equivalent link", lambda slot: slot.symlink_to("./raven"),
                       f"{foreign_entry} {name}")
            refuse(self.verifier / "raven", "linked verifier", lambda slot: slot.symlink_to(sentinel),
                   f"{foreign_entry} raven")
            bin_ir = self.bin / "raven-ir"
            refuse(bin_ir, "wrong link", lambda slot: slot.symlink_to(sentinel), f"{foreign_entry} raven-ir")
            refuse(bin_ir, "worker binary", lambda slot: shutil.copy2(self.worker, slot),
                   f"{foreign_entry} raven-ir")
            for name in (".raven", "_apalache-out"):
                refuse(self.project / name, "wrong target", lambda slot: slot.symlink_to(external),
                       f"{name} conflicts with expected output")

        # Moving entries aside changes ctime, so capture the restored pair before reuse.
        restored = self.worker_pair()
        self.setup("verifier")
        self.assertEqual(self.worker_pair(), restored)
        self.assert_builds(record, cli, "ir/cmd")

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
        task_file = self.project / "mise.toml"
        declared = task_file.read_text()
        for warm in (True, False):
            saved = self.base / "saved-bin"
            if not warm:
                self.bin.rename(saved)
            try:
                ordered = [f"vendor/raven/{pattern}" for pattern in COMPILER_PATTERNS]
                changed_lists = {
                    pattern: [name for name in ordered if name != f"vendor/raven/{pattern}"]
                    for pattern in ("support/build_raven.py", *FORMAL_PATTERNS)
                }
                changed_lists["reordered"] = [ordered[1], ordered[0], *ordered[2:]]
                original_line = f"sources = {json.dumps(ordered)}"
                self.assertIn(original_line, declared)
                for change, sources in changed_lists.items():
                    with self.subTest(sources=change, warm=warm):
                        task_file.write_text(declared.replace(original_line, f"sources = {json.dumps(sources)}", 1))
                        refused = self.setup("build", code=1)
                        self.assertIn("Noko build:raven sources differ from pinned Raven", refused.stderr)
                        if warm:
                            self.assertEqual(manifest(self.bin), original)
                        else:
                            self.assertEqual(list(self.bin.iterdir()), [])
                        self.assertEqual(record.read_text().splitlines(), ["build"])
            finally:
                if not warm:
                    self.bin.rmdir()
                    saved.rename(self.bin)
        task_file.write_text(declared)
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

        builds = 4
        for revision in STALE_PINS:
            with self.subTest(stale_pin=revision):
                receipt = json.loads(self.receipt.read_text())
                self.receipt.write_text(json.dumps(dict(receipt, pin=revision)))
                for path in (raven, self.receipt):
                    os.utime(path, (2100000000, 2100000000))
                stale = manifest(self.bin)
                failed = self.setup("build", env=dict(self.env, FAIL_THE_BUILD="1"), code=1)
                self.assertIn("73", failed.stderr)
                self.assertEqual(manifest(self.bin), stale)
                builds += 1
                self.assertEqual(record.read_text().splitlines(), ["build"] * builds)
                self.setup("build")
                builds += 1
                self.assert_pinned()
                repaired = manifest(self.bin)
                self.setup("build")
                self.assertEqual(manifest(self.bin), repaired)
                self.assertEqual(record.read_text().splitlines(), ["build"] * builds)

        pinned_receipt = self.receipt.read_bytes()
        receipt = json.loads(pinned_receipt)
        for path in (
            "cli/apple_tools.odin",
            "cli/apple_tools_test.odin",
            "cli/verify_shared.odin",
            "cli/verify_shared_test.odin",
            "reuse/program_scan.odin",
            "reuse/rule/program.odin",
            "cli/refute_together.odin",
            "support/build_raven.py",
            "support/build_script_body.gen.odin",
            "formal/together.odin",
            "formal/together_model.odin",
            "formal/together_test.odin",
            "formal/veil_fixture.json",
            "formal/veil_fixture_typecheck.json",
            "formal/veil_testdata/joined-0.35.0.json",
            "formal/veil_testdata/joined-0.35.1.json",
            "formal/veil_testdata/joined-typecheck-0.35.1.json",
        ):
            with self.subTest(stale=path):
                sources = receipt["sources"]
                self.assertIn(path, sources)
                altered = {**sources, path: "0" * 64}
                self.receipt.write_text(json.dumps(dict(receipt, sources=altered)))
                stale = manifest(self.bin)
                failed = self.setup("build", env=dict(self.env, FAIL_THE_BUILD="1"), code=1)
                self.assertIn("73", failed.stderr)
                self.assertEqual(manifest(self.bin), stale)
                builds += 1
                self.assertEqual(record.read_text().splitlines(), ["build"] * builds)
        self.receipt.write_bytes(pinned_receipt)
        self.setup("build")
        self.assertEqual(record.read_text().splitlines(), ["build"] * builds)

    def test_embedded_inventory_refuses_hidden_changes_before_compile_or_reuse(self):
        self.fixture()
        record = self.record_compiles()
        self.setup("build")
        self.assert_pinned()
        vendor = self.project / "vendor/raven"
        publication = manifest(self.bin)
        excludes = self.base / "raven-excludes"
        excludes.write_text("*.extra\n")
        self.command("git", "config", "core.excludesFile", str(excludes), cwd=vendor)
        for name in EMBEDDED_ONLY:
            path = vendor / name
            original = path.read_bytes()
            sibling = path.with_name(f"{path.name}.extra")
            self.command("git", "update-index", "--assume-unchanged", "--", name, cwd=vendor)
            try:
                for mutation, reason in (
                    ("remove", "Raven embedded directory differs"),
                    ("replace", "Raven compiler input does not match the pinned tree"),
                    ("add-sibling", "Raven embedded directory differs"),
                ):
                    with self.subTest(path=name, mutation=mutation):
                        if mutation == "remove":
                            path.unlink()
                        elif mutation == "replace":
                            path.write_bytes(original + b"\nchanged\n")
                        else:
                            sibling.write_bytes(b"ignored extra input\n")
                        try:
                            self.assertEqual(self.command("git", "status", "--porcelain",
                                                          "--untracked-files=all", cwd=vendor).stdout, "")
                            for action in ("build", "verifier"):
                                failed = self.setup(action, code=1)
                                self.assertIn(reason, failed.stderr)
                                self.assertEqual(manifest(self.bin), publication)
                                self.assertEqual(record.read_text().splitlines(), ["build"])
                        finally:
                            if mutation == "add-sibling":
                                sibling.unlink()
                            else:
                                path.write_bytes(original)
            finally:
                self.command("git", "update-index", "--no-assume-unchanged", "--", name, cwd=vendor)
        # Matching declarations still have to come from the pinned Raven recipe.
        upstream = vendor / "mise.toml"
        local = self.project / "mise.toml"
        upstream_text, local_text = upstream.read_text(), local.read_text()
        self.command("git", "update-index", "--assume-unchanged", "--", "mise.toml", cwd=vendor)
        try:
            upstream.write_text(upstream_text.replace('"support/build_raven.py",', "", 1))
            local.write_text(local_text.replace('"vendor/raven/support/build_raven.py",', "", 1))
            self.assertNotEqual(upstream.read_text(), upstream_text)
            self.assertNotEqual(local.read_text(), local_text)
            self.assertEqual(self.command("git", "status", "--porcelain", cwd=vendor).stdout, "")
            for action in ("build", "verifier"):
                failed = self.setup(action, code=1)
                self.assertIn("Raven compiler input does not match the pinned tree", failed.stderr)
                self.assertIn(str(upstream), failed.stderr)
                self.assertEqual(manifest(self.bin), publication)
                self.assertEqual(record.read_text().splitlines(), ["build"])
        finally:
            upstream.write_text(upstream_text)
            local.write_text(local_text)
            self.command("git", "update-index", "--no-assume-unchanged", "--", "mise.toml", cwd=vendor)
        self.setup("build")
        self.assertEqual(manifest(self.bin), publication)
        self.assertEqual(record.read_text().splitlines(), ["build"])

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

    def test_previous_pin_upgrade_preserves_output(self):
        self.fixture()
        self.seed(PREVIOUS_PIN)
        script = self.project / "scripts/raven-setup.py"
        config = self.project / "mise.toml"
        updated_script = script.read_bytes()
        updated_config = config.read_text()
        previous_script = self.command("git", "show", f"{PREVIOUS_BOOTSTRAP}:scripts/raven-setup.py",
                                       cwd=ROOT).stdout
        previous_config = tomllib.loads(self.command("git", "show", f"{PREVIOUS_BOOTSTRAP}:mise.toml",
                                                   cwd=ROOT).stdout)
        new_sources = tomllib.loads(updated_config)["tasks"]["build:raven"]["sources"]
        old_sources = previous_config["tasks"]["build:raven"]["sources"]
        script.write_text(previous_script)
        config.write_text(updated_config.replace(json.dumps(new_sources), json.dumps(old_sources)))
        self.command("mise", "run", "noko:raven-bootstrap", log=True)
        self.assertEqual(json.loads(self.receipt.read_text())["pin"], PREVIOUS_PIN)
        active = self.project / ".raven"
        original = active.stat()
        sentinel = active / "user-output"
        sentinel.write_bytes(b"user output")
        old_binary = digest(active / "raven")
        script.write_bytes(updated_script)
        config.write_text(updated_config)
        self.command("git", "update-index", "--cacheinfo", f"160000,{PIN},vendor/raven")
        self.command("mise", "run", "noko:raven-bootstrap", log=True)
        self.assert_pinned()
        self.assertTrue(os.path.samestat(original, active.stat()))
        self.assertEqual(sentinel.read_bytes(), b"user output")
        self.assertNotEqual(old_binary, digest(active / "raven"))
        self.assertEqual(digest(active / "raven"), json.loads(self.receipt.read_text())["executable"])

    def test_adopts_direct_output_and_selects_verifier_without_links(self):
        self.fixture()
        self.seed(PIN)
        self.setup("build")
        executable = self.bin / "raven"
        home = Path(self.command(executable, "home", "--create").stdout.strip())
        original = home.stat()
        sentinel = home / "sentinel"
        sentinel.write_bytes(b"direct output")
        self.setup("prepare", log=True)
        self.assertTrue(os.path.samestat(original, home.stat()))
        self.assertEqual(sentinel.read_bytes(), b"direct output")
        for name, target in ((".raven", home), ("_apalache-out", home / "_apalache-out")):
            link = self.project / name
            self.assertTrue(link.is_symlink())
            self.assertTrue(link.samefile(target))

        self.command(executable, "builds", "unlink")
        self.setup("verifier", log=True)
        self.assertEqual(digest(home / "raven"), digest(executable))
        for name in (".raven", "_apalache-out"):
            self.assertFalse(os.path.lexists(self.project / name))

        env = dict(self.env)
        for name in ("RAVEN_OUTPUT_DIR", "NOKO_FORMAL_RAVEN"):
            env.pop(name, None)
        selected = self.command(sys.executable, "-B", "-c", """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import formal
formal.ROOT = Path.cwd()
print(formal.selected_raven()[0])
""", str(ROOT / "scripts/migration"), env=env)
        self.assertEqual(Path(selected.stdout.strip()), home / "raven")

        # M1 brings back the refusal in a disposable copy.
        original_script = (self.project / "scripts/raven-setup.py").read_text()
        anchor = "        elif os.path.lexists(dest):\n            # Raven can write to this checkout’s output before its links exist.\n            before[dest] = dest.stat()"
        self.assertEqual(original_script.count(anchor), 1)
        mutant = self.base / "refuse-direct-output.py"
        refusal = 'occupied Raven destination without a matching checkout link'
        mutant.write_text(original_script.replace(anchor, f'        elif os.path.lexists(dest):\n            raise ValueError(f"{refusal}: {{dest}}")'))
        rejected = self.command(sys.executable, "-B", "-c", """
import runpy
import sys
from pathlib import Path
sys.path.insert(0, str(Path.cwd() / "scripts"))
setup = runpy.run_path(sys.argv[1])
try:
    setup["placement"](Path(sys.argv[2]), Path.cwd(), prepare=True, local=True)
except ValueError as error:
    sys.exit(str(error))
""", mutant, executable, code=1, log=True)
        self.assertIn(refusal, rejected.stderr)
        self.assertTrue(os.path.samestat(original, home.stat()))
        self.assertEqual(sentinel.read_bytes(), b"direct output")

    def test_direct_output_refuses_symlink_and_file(self):
        self.fixture()
        self.seed(PIN)
        self.setup("build")
        destination = Path(self.command(self.bin / "raven", "builds", "path").stdout.strip())
        destination.parent.mkdir(parents=True, exist_ok=True)
        other = self.base / "outside"
        other.mkdir()
        (other / "sentinel").write_bytes(b"foreign")
        snapshot = manifest(other)
        destination.symlink_to(other, target_is_directory=True)
        link = entry_snapshot(destination)
        self.setup("prepare", code=1, log=True)
        self.assertEqual(entry_snapshot(destination), link)
        self.assertEqual(manifest(other), snapshot)
        destination.unlink()
        destination.write_bytes(b"file at the configured destination")
        file = entry_snapshot(destination)
        self.setup("prepare", code=1, log=True)
        self.assertEqual(entry_snapshot(destination), file)

    def test_mise_preserves_shared_cache_in_private_home(self):
        cache = self.base / "user cache"
        variables = {"RAVEN_LEAN_AUDIT_DIR": "lean-audit", "RAVEN_VERIFY_SLOT_DIR": "verify-slots",
                     "RAVEN_COMPILE_SLOT_DIR": "compile-slots"}
        env = {name: val for name, val in self.env.items() if name not in variables}
        env["NOKO_RAVEN_CACHE"] = str(cache)
        paths = lambda values: {name: values[name] for name in variables}
        expected = {name: str(cache / rel) for name, rel in variables.items()}
        first = self.command("mise", "env", "--json", cwd=ROOT, env=env)
        self.assertEqual(paths(json.loads(first.stdout)), expected)
        name = "RAVEN_LEAN_AUDIT_DIR"
        env[name] = expected[name] = str(self.base / "custom audit")
        second = self.command("mise", "env", "--json", cwd=ROOT, env=env)
        self.assertEqual(paths(json.loads(second.stdout)), expected)

    def test_parallel_program_store_and_sdk_memo(self):
        raven = ROOT / "bin/raven"
        env = dict(self.env, RAVEN_PROGRAM_STORE_MB="1", RAVEN_COMPILE_SLOTS="2")
        for name in ("RAVEN_COMPILE_SLOT_DIR", "RAVEN_OUTPUT_DIR"):
            env.pop(name, None)
        programs = []
        for i in range(4):
            package = self.project / f"hello{i}"
            package.mkdir()
            (package / "main.odin").write_text(
                f'package main\nimport "core:fmt"\nmain :: proc() {{ fmt.println({i}) }}\n')
            self.command("odin", "check", package, "-vet", env=env, log=True)
            programs.append(package)
        for round_number in range(2):
            def check_program(index):
                output = self.base / f"program-{round_number}-{index}"
                built = self.command(raven, "builds", "odin", "build", programs[index],
                                     check_modes.tool(), f"-out:{output}", env=env)
                self.assertNotIn("program store", built.stdout + built.stderr)
                result = self.command(output, env=env)
                self.assertEqual(result.stdout.strip(), str(index))
                return shlex.join(map(str, built.args)), built.returncode, result.stdout.strip()

            with ThreadPoolExecutor(max_workers=4) as group:
                for command, code, output in group.map(check_program, range(len(programs))):
                    print(f"{command}\nexit {code}; ran program with output {output}", flush=True)
        if platform.system() == "Darwin":
            apple = self.home / ".cache/raven/apple"
            memos = [entry for entry in apple.glob("*") if re.fullmatch("[a-f0-9]{64}", entry.name)]
            self.assertLessEqual(len(memos), 1)

    def pinned_lean(self):
        install = self.command("mise", "where", "github:leanprover/lean4", cwd=ROOT).stdout.strip()
        lean = Path(install) / "bin/lean"
        self.assertTrue(lean.is_absolute() and os.access(lean, os.X_OK), lean)
        return lean

    def test_proof_pass_is_shared_with_linked_worktree(self):
        raven = ROOT / "bin/raven"
        env = dict(self.env, RAVEN_TOOL_LEAN=str(self.pinned_lean()), RAVEN_VERIFY_FRESH="0")
        self.command("git", "init", "-q")
        (self.project / "Good.lean").write_text("theorem t : True := trivial\n")
        self.command("git", "add", "Good.lean")
        self.command("git", "-c", "user.name=Fixture", "-c", "user.email=raven@example.invalid",
                     "-c", f"core.hooksPath={os.devnull}", "commit", "-qm", "proof fixture")
        second = self.base / "second worktree"
        self.command("git", "worktree", "add", "-q", "--detach", second)
        first = self.command(raven, "verify", "--jobs", "1", "Good.lean", env=env, log=True)
        self.assertIn("raven verify: 1 ran, 0 reused", first.stdout.splitlines())
        replayed = self.command(raven, "verify", "--jobs", "1", "Good.lean", cwd=second, env=env, log=True)
        self.assertIn("raven verify: 0 ran, 1 reused", replayed.stdout.splitlines())
        listed = self.command(raven, "verify", "--list", cwd=second, env=env, log=True)
        self.assertIn(f"would reuse  proof Good.lean (passed in {self.project})", listed.stdout.splitlines())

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
                home = Path(self.command(executable, "home", "--create", cwd=project, env=env).stdout.strip())
                original = home.stat()
                (home / "sentinel").write_text("keep")
                self.assertIn("testpkg", self.command(*command, cwd=project, env=env).stdout)
                self.assertIn("testpkg", self.command(*command, cwd=project, env=env).stdout)
                output = project / ".raven"
                paired = project / "_apalache-out"
                self.assertTrue(output.is_symlink())
                self.assertTrue(os.path.samestat(original, output.stat()))
                self.assertEqual((output / "sentinel").read_text(), "keep")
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
        compiler = self.pinned_lean()
        env = dict(self.env, RAVEN_TOOL_LEAN=str(compiler),
                   RAVEN_TOOL_PYTHON3=str(trap), RAVEN_TOOL_PYTHON3_13=str(trap),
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
        self.command(compiler, "-c", compiled, source, env=env)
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

    def test_project_verify(self):
        env = dict(self.env)
        env.pop("NOKO_RAVEN_DIR", None)
        installed, active = ROOT / "bin/raven", ROOT / ".raven/raven"
        receipt = json.loads((ROOT / "bin/.raven-bootstrap.json").read_text())
        self.assertEqual(receipt["pin"], PIN)
        for executable in (installed, active):
            self.assertEqual(digest(executable), receipt["executable"])
            help_text = self.command(executable, "verify", "--help", env=env, log=True).stdout
            for option in ("[--list]", "[--jobs N]", "[PATH...]", "verify --starter"):
                self.assertIn(option, help_text)

        env["RAVEN_TOOL_LEAN"] = str(self.pinned_lean())
        self.command("git", "init", "-q", env=env)
        (self.project / "Good.lean").write_text("theorem t : True := trivial\n")
        # The private project starts with no store. Inspect the warm listing
        # without executing the proof again, including in a fresh CI job.
        listing_env = dict(env, RAVEN_VERIFY_FRESH="0")
        expected = ["proof        Good.lean", "raven verify: 1 part, 0 skipped, 0 unresolved"]
        cold = ["would run    proof Good.lean: no stored pass for these inputs",
                "raven verify: 1 would run, 0 would be reused"]
        warm = ["would reuse  proof Good.lean", "raven verify: 0 would run, 1 would be reused"]
        listed = self.command(installed, "verify", "--list", env=listing_env, log=True)
        self.assertEqual(listed.stdout.splitlines(), expected + cold)
        for name in (".raven", "_apalache-out"):
            self.assertFalse(os.path.lexists(self.project / name))
        self.assertFalse(Path(env["RAVEN_BUILD_ROOT"]).exists())

        checked = self.command(active, "verify", "--jobs", "1", "Good.lean", env=env, log=True)
        self.assertRegex(checked.stdout, r"(?m)^ok +proof Good\.lean \(")
        self.assertIn("raven verify: 1 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped",
                      checked.stdout.splitlines())

        self.assertIn("raven verify: 1 ran, 0 reused", checked.stdout.splitlines())

        (self.project / "Lost.lean").write_text("import Nowhere\ntheorem t : True := trivial\n")
        unresolved = "unresolved   Lost.lean: no directory resolves all its imports"
        listed = self.command(installed, "verify", "--list", env=listing_env, code=1, log=True)
        self.assertEqual(listed.stdout.splitlines(), [
            expected[0], unresolved, "raven verify: 1 part, 0 skipped, 1 unresolved", *warm,
        ])
        selected = self.command(installed, "verify", "--list", "Good.lean", env=listing_env, log=True)
        self.assertEqual(selected.stdout.splitlines(), expected + warm)
        refused = self.command(active, "verify", "--jobs", "1", "Lost.lean", env=env, code=1, log=True)
        self.assertEqual(refused.stdout.splitlines(), [
            unresolved, "raven verify: 0 parts, 0 skipped, 1 unresolved",
            "raven verify: 0 ran, 0 reused",
        ])
        self.assertIn("nothing to verify under Lost.lean", refused.stderr)

    def test_project_verify_explicit_receipt_replay(self):
        env = dict(self.env)
        env.pop("NOKO_RAVEN_DIR", None)
        installed, active = ROOT / "bin/raven", ROOT / ".raven/raven"
        receipt = json.loads((ROOT / "bin/.raven-bootstrap.json").read_text())
        self.assertEqual(receipt["pin"], PIN)
        self.assertEqual(receipt["checkout"], str(ROOT))
        for executable in (installed, active):
            self.assertEqual(digest(executable), receipt["executable"])

        for tool in ("odin", "quint"):
            executable = Path(self.command("mise", "which", tool, cwd=ROOT, env=env).stdout.strip())
            self.assertTrue(executable.is_absolute() and os.access(executable, os.X_OK), executable)
            env[f"RAVEN_TOOL_{tool.upper()}"] = str(executable)
        version = self.command(env["RAVEN_TOOL_QUINT"], "--version", env=env).stdout.strip()
        self.assertEqual(version, pinned_quint_version(ROOT))
        evaluator_root = Path(os.environ.get("QUINT_HOME") or Path.home() / ".quint")
        quint_home = self.home / ".quint"
        env["QUINT_HOME"] = str(quint_home)
        evaluators = sorted(evaluator_root.glob("rust-evaluator-v*"))
        self.assertTrue(evaluators, "The check HOME is missing the cached Quint Rust evaluator")
        for evaluator in evaluators:
            shutil.copytree(evaluator, quint_home / evaluator.name)

        model = "odin/webeditor/receipts.qnt"
        replay = "tests/web_editor/receipt_replay"
        trace = "tests/web_editor/receipt-crossed-project.itf.json"
        self.command("git", "init", "-q", env=env)
        for directory in ("odin/webeditor", replay):
            shutil.copytree(ROOT / directory, self.project / directory)
        shutil.copy2(ROOT / trace, self.project / trace)

        config_path = self.project / "raven.json"
        config = {"version": 1, "models": {model: {"steps": 40}}, "traces": {trace: replay}}
        config_path.write_text(json.dumps(config))
        refused = self.command(installed, "verify", "--list", trace, replay, env=env, code=2, log=True)
        self.assertEqual(refused.stderr.splitlines(), [
            f"raven: raven.json: {trace}: traces names no replay program: {replay}",
        ])

        simulation_note = 'note: 1 model was simulated only; "verify" in raven.json adds a model checker'
        listing_env = dict(env, RAVEN_VERIFY_FRESH="0")
        expected = [
            f"build        {replay}",
            f"model        {model} (simulate 1000x40, 10 runs)",
            f"replay       {replay} ({model})",
            f"replay       {replay} (1 checked-in trace)",
            "raven verify: 4 parts, 0 skipped, 0 unresolved",
            f"would run    build {replay}: no stored pass for these inputs",
            f"would run    model {model}: no stored pass for these inputs",
        ]
        summary = ["raven verify: 4 would run, 0 would be reused", simulation_note]
        config["replays"] = {replay: {"models": [model]}}
        config_path.write_text(json.dumps(config))
        listed = self.command(installed, "verify", "--list", trace, replay, env=listing_env, log=True)
        lines = listed.stdout.splitlines()
        self.assertEqual(lines[:7], expected)
        for index, kind in ((7, model), (10, "1 checked-in trace")):
            self.assertTrue(lines[index].startswith(f"would run    replay {replay} ({kind}):"))
            self.assertIn("cannot be reused: tests/web_editor/receipt_replay/main.odin uses core:os", lines[index])
        # Raven prints the manifest advice once per replay program.
        self.assertIn("if it reads only its traces, add", lines[8])
        self.assertEqual(json.loads(lines[9]),
                         {"version": 1, "replays": {replay: {"models": [model], "inputs": []}}})
        self.assertEqual(lines[11:], summary)

        # The replay reads only its ITF argv. Declare that for both trace parts.
        config["replays"][replay]["inputs"] = []
        config_path.write_text(json.dumps(config))
        listed = self.command(installed, "verify", "--list", trace, replay, env=listing_env, log=True)
        self.assertEqual(listed.stdout.splitlines(), expected + [
            f"would run    replay {replay} ({model}): no stored pass for these inputs",
            f"would run    replay {replay} (1 checked-in trace): no stored pass for these inputs",
            *summary,
        ])
        for path in (self.project / ".raven", self.project / "_apalache-out",
                     Path(env["RAVEN_BUILD_ROOT"])):
            self.assertFalse(os.path.lexists(path), path)

        checked = self.command(active, "verify", "--jobs", "1", trace, replay, env=env, log=True)
        for part in (f"build {replay}", f"model {model}", f"replay {replay} ({model})",
                     f"replay {replay} (1 checked-in trace)"):
            self.assertRegex(checked.stdout, rf"(?m)^ok +{re.escape(part)} \(\d+(?:\.\d+)? s\)$")
        self.assertEqual(checked.stdout.splitlines()[-3:], [
            "raven verify: 4 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped",
            "raven verify: 4 ran, 0 reused",
            simulation_note,
        ])

    def test_noko_project_inventory_refuses_unresolved_sources(self):
        # Keep the four unconfigured failure cases even once the checkout
        # has explicit routes. Use the original unresolved layout, including
        # a Lean oracle outside its import root.
        env = dict(self.env)
        env.pop("NOKO_RAVEN_DIR", None)
        self.command("git", "init", "-q", env=env)
        for name in ("odin/eventquery/graphql_events.qnt", "odin/agentquota/tests/expiry.itf.json",
                     "odin/agentquota/tests/Admission.lean"):
            source = name.replace("tests/Admission.lean", "proofs/Vectors/Admission.lean")
            target = self.project / name
            target.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / source, target)
        for name in ("odin/catalog/replay", "odin/agentquota/proofs"):
            shutil.copytree(ROOT / name, self.project / name)
        self.assertFalse(os.path.lexists(self.project / "raven.json"))
        listed = self.command(ROOT / ".raven/raven", "verify", "--list", env=env, code=1, log=True)
        self.assertRegex(listed.stdout, r"(?m)^raven verify: [1-9]\d* parts?, \d+ skipped, [1-9]\d* unresolved$")
        for finding in (
            "odin/eventquery/graphql_events.qnt: has init and step but no invariant safe. "
            "Set models.odin/eventquery/graphql_events.qnt.invariant in raven.json. Candidate to review: inv",
            "odin/catalog/replay: has no one state machine; say it under replays in raven.json",
            "odin/agentquota/tests: traces that no replay program is known for; say it under traces in raven.json",
            "odin/agentquota/tests/Admission.lean: no directory resolves all its imports",
        ):
            self.assertIn(f"unresolved   {finding}", listed.stdout.splitlines())

    def test_noko_automatic_library_routes_are_literal(self):
        with self.temporary_migration_path():
            import formal_group
            from formal_gates import DIRECT_ROUTES, LIBRARY_REASON, LIBRARY_ROUTES, RUNTIME_REPLAYS

            self.assertEqual(LIBRARY_ROUTES, LIBRARY_OWNERS)
            self.assertEqual(LIBRARY_REASON, AUTOMATIC_LIBRARY_REASON)
            self.assertNotIn(INBOX_PACKAGE, DIRECT_ROUTES)
            self.assertNotIn(INBOX_PACKAGE, RUNTIME_REPLAYS)
            config = formal_group.config_at(ROOT, True)
            self.assertNotIn(INBOX_PACKAGE, config.get("skip", {}))
            self.assertNotIn(INBOX_PACKAGE, config.get("replays", {}))
            traces = config.get("traces", {})
            self.assertNotIn(INBOX_PACKAGE, traces)
            self.assertNotIn(INBOX_PACKAGE, traces.values())

    def test_noko_configured_inventory_covers_the_repository(self):
        # A list is routing evidence, never a proof verdict. Exercise the
        # real manifest alongside the unconfigured negative control above.
        with self.temporary_migration_path():
            import formal_group
            from formal_gates import DIRECT_ROUTES, LIBRARY_ROUTES, MODELS, RUNTIME_REPLAYS
            env = dict(os.environ)
            env.pop("NOKO_RAVEN_DIR", None)
            result = self.command(ROOT / "bin/raven", "verify", "--list", ".", cwd=ROOT, env=env)
            log = self.base / "inventory.log"
            log.write_text(result.stdout)
            plan = formal_group.parse_list(log)
            config = formal_group.config_at(ROOT, True)
            formal_group.validate_plan(ROOT, config, plan, (".",), (".",))
            self.assertTrue(plan.native)
            self.assertEqual(set(plan.skipped), DIRECT_ROUTES.keys() | LIBRARY_ROUTES.keys())
            self.assertEqual(set(config["skip"]), DIRECT_ROUTES.keys())
            self.assertEqual({path: plan.skipped.get(path) for path in LIBRARY_OWNERS},
                             dict.fromkeys(LIBRARY_OWNERS, AUTOMATIC_LIBRARY_REASON))
            self.assertEqual([part.label for part in plan.parts.values()
                              if part.path == INBOX_PACKAGE and part.kind in {"build", "replay"}], [])
            sources = self.command("git", "ls-files", "-z", "*.lean", "*.qnt", cwd=ROOT, env=env)
            tracked = set(sources.stdout.rstrip("\0").split("\0"))
            found = {part.path for part in plan.parts.values() if part.kind in {"proof", "definitions", "model"}}
            self.assertFalse(tracked - found, sorted(tracked - found))
            for name, required in MODELS.items():
                self.assertEqual({**{k: required[k] for k in ("main", "init", "step", "samples")},
                                  **config["models"][name]}, required)
            self.assertEqual({part.path for part in plan.parts.values() if part.kind == "replay"
                              and "inputs" not in config["replays"].get(part.path, {})}, RUNTIME_REPLAYS)
            for label in (
                "model tests/google_service/intent.qnt (simulate 1000x24)",
                "proof odin/topicjobs/proofs/Jobs.lean",
                "check odin/topicjobs/capacity.qnt (legacy_safe: veil)",
                "refute odin/topicjobs/capacity.qnt (safe: simulator, then veil)",
                "check odin/topicjobs/image_limit.qnt (safe: veil)",
                "check odin/topicjobs/image_limit.qnt (legacy_safe: veil)",
                "refute odin/topicjobs/image_limit.qnt (safe: simulator, then veil)",
                "replay tests/topic_jobs/capacity_replay (odin/topicjobs/capacity.qnt)",
                "replay examples/counter_declarative (1 checked-in trace)",
                "replay examples/kv_lease (1 checked-in trace)",
                "replay odin/catalog/replay (odin/catalog/model.qnt)",
                "replay tests/task_command/run_replay (7 checked-in traces)",
                "replay tests/web_editor/receipt_replay (odin/webeditor/receipts.qnt)",
                "replay tests/web_editor/receipt_replay (1 checked-in trace)",
            ):
                self.assertIn(label, plan.parts)

    @contextmanager
    def temporary_migration_path(self):
        sys.path.insert(0, str(ROOT / "scripts/migration"))
        try:
            yield
        finally:
            sys.path.pop(0)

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
