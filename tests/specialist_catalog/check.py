"""Gate of verify:specialist-catalog (docs/migration/noko-specialist-catalog.md).

Run through `.raven/raven builds run -- python -B tests/specialist_catalog/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage runs in the foreground and
keeps a complete log. CLI cases use real noko executables, real catalog
authoring commands and synthetic fixtures below
the run directory, or below the per-user temporary directory when an ancestor of
the run directory is writable by others. Cancellation
and allocation faults are injected only by the native Odin tests.
"""
import atexit
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import fcntl
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.environ["RAVEN_RUN_DIR"]).resolve() / "specialist-catalog"
RUN.mkdir(mode=0o700)
TMP = RUN / "tmp"
TMP.mkdir(mode=0o700)
os.environ.update(TMPDIR=str(TMP), TMP=str(TMP), TEMP=str(TMP))
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = "odin/specialistcatalog"
NATIVE_TESTS = 7
COUNT = [0]


def ancestors_private(path):
    """The rule the CLI applies to a private root: no ancestor others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def private_scratch():
    """Fixture scratch below the Raven run directory when the CLI accepts private
    roots there, else the same checkout-hashed layout below the per-user temporary
    directory. Only the new run directory is removed at exit."""
    base = RUN
    if not ancestors_private(base / "x"):
        user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                                  stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
        env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
        root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env,
                              cwd=ROOT, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60)
        base = Path(root.stdout.decode().strip())
    if not ancestors_private(base / "x"):
        sys.exit(f"no private scratch base for fixtures: {base} has an ancestor others can write")
    path = Path(tempfile.mkdtemp(prefix="run.", dir=base)).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    print(f"fixtures: {path}", flush=True)
    return path


FIXTURES = private_scratch()


def run(label, cmd, expect=0, timeout=900):
    COUNT[0] += 1
    log = RUN / f"{COUNT[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    result = subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    out = result.stdout + result.stderr
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {result.returncode}]\n".encode())
    passed = result.returncode == expect if expect is not None else result.returncode != 0
    print(f"{'ok  ' if passed else 'FAIL'} {label}: exit {result.returncode} log: {log}", flush=True)
    if not passed:
        sys.exit(out.decode("utf-8", "replace")[-6000:] + f"\n{label} failed, complete log {log}")
    return out.decode("utf-8", "replace")


class Fixture:
    """One private working directory with its own catalog and environment."""

    def __init__(self, name, binary, init=True, store="state"):
        self.binary = str(binary)
        self.job = FIXTURES / name
        self.wd = self.job / "wd"
        self.private = self.wd / ".noko"
        self.config = self.private / "config"
        self.store = self.wd / store
        self.project = self.job / "project"
        self.other = self.job / "cwd"
        self.home = self.job / "home"
        for directory in (self.job, self.wd, self.project, self.other, self.home):
            directory.mkdir(mode=0o700)
        self.env = {"PATH": os.environ["PATH"], "TMPDIR": str(FIXTURES), "HOME": str(self.home),
                    "XDG_CONFIG_HOME": str(self.home / ".config")}
        # Ambient catalog settings that specialist commands must never follow.
        self.hostile = dict(self.env, NOKO_CATALOG_CONFIG=str(self.other), NOKO_CATALOG_STORE=str(self.other))
        self.serial = 0
        if init:
            for directory in (self.private, self.config, self.store):
                directory.mkdir(mode=0o700)
            self.catalog("init")

    def catalog(self, *args):
        env = dict(self.env, NOKO_CATALOG_CONFIG=str(self.config), NOKO_CATALOG_STORE=str(self.store),
                   NOKO_CATALOG_PROJECT=str(self.project))
        result = subprocess.run([self.binary, "workflow", "catalog", *args], cwd=self.project, env=env,
                                capture_output=True, timeout=60)
        assert result.returncode == 0, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    def change(self, verb, *args):
        self.serial += 1
        out = self.catalog(verb, *args, "--request", f"{self.serial:032x}", "--reason", "gate")
        return json.loads(out)["snapshots"][0]

    def source(self, name, data):
        path = self.project / name
        path.write_bytes(data)
        os.chmod(path, 0o600)
        return name

    def add(self, ident, text="a"):
        return self.change("import", ident, self.source(f"{ident}.json", definition(ident, text)))

    def call(self, *args, code=0, cwd=None, preexec=None):
        result = subprocess.run([self.binary, "specialist", *args], cwd=cwd or self.wd, env=self.hostile,
                                capture_output=True, timeout=60, preexec_fn=preexec)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        if code != 0:
            assert result.stdout == b"", (args, result.stdout)
            assert b"noko:" in result.stderr, (args, result.stderr)
        return result.stdout if code == 0 else result.stderr

    def published(self):
        path = self.private / "specialist-catalog.json"
        return path.read_bytes() if path.exists() else None

    def staging(self):
        return [p.name for p in self.private.iterdir() if p.name.startswith(".specialist-catalog.")]

    def database(self, statement):
        with sqlite3.connect(self.store / "catalog.sqlite") as db:
            db.execute(statement)
        db.close()


def definition(ident, text):
    return json.dumps({"format": "noko-local-v1", "id": ident, "entryStepId": "s",
                       "nodes": [{"id": "n", "kind": "literal", "text": text}],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []},
                      separators=(",", ":")).encode()


def card(ident, text="a"):
    revision = "sha256:" + hashlib.sha256(definition(ident, text)).hexdigest()
    return {"active": True,
            "card": {"domain": "", "originId": "db:" + ident, "scope": "user", "shortSummary": "",
                     "tags": [], "workflowId": ident},
            "revision": revision, "source": "mutable", "workflowName": ident}


def reply(*cards):
    return (json.dumps({"cards": list(cards)}, separators=(",", ":")) + "\n").encode()


def listing(root):
    """Every entry below root with its type, mode, size, mtime and content hash."""
    found = []
    for path in sorted(root.rglob("*")):
        st = path.lstat()
        content = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() and not path.is_symlink() else ""
        found.append((str(path.relative_to(root)), st.st_mode, st.st_size, st.st_mtime_ns, content))
    return found


def cli_cases(label, binary):
    # Wholly absent default: empty list, refused refresh, nothing created.
    f = Fixture(f"{label}-absent", binary, init=False)
    assert f.call("catalog") == b'{"cards":[]}\n'
    assert b"not initialized" in f.call("catalog-refresh", code=1)
    f.call("catalog", "--state-root", "state", code=1)
    assert list(f.wd.iterdir()) == []

    # Argument errors happen before any I/O.
    for args in (("catalog", "extra"), ("catalog", "--working-dir"), ("catalog", "--working-dir", " "),
                 ("catalog", "--working-dir", ".", "--working-dir", "."), ("catalog", "--unknown", "x"),
                 ("catalog-refresh", "--state-root", ""), ("catalog-refresh", "--state-root", "--working-dir"),
                 ("catalog", "--state-root", "state", "--state-root", "state")):
        f.call(*args, code=2)
    assert list(f.wd.iterdir()) == []

    # Initialized and empty.
    f = Fixture(f"{label}-main", binary)
    assert f.call("catalog-refresh") == reply()
    assert f.published() == reply()
    assert (f.private / "specialist-catalog.json").stat().st_mode & 0o777 == 0o600

    # Reverse insertion, including a prefix pair, then list from another cwd.
    b = f.add("b")
    f.add("a.b", "private-canary-definition-body")
    a = f.add("a")
    assert f.call("catalog") == reply(card("a"), card("a.b", "private-canary-definition-body"), card("b"))
    assert f.published() == reply(), "list must not write"
    before = listing(f.wd)
    out = f.call("catalog", "--state-root", "state", "--working-dir", str(f.wd), cwd=f.other)
    assert b"canary" not in out
    assert listing(f.wd) == before, "list changed the fixture"
    refreshed = f.call("catalog-refresh", "--working-dir", str(f.wd), cwd=f.other)
    assert refreshed == out and f.published() == out and f.staging() == []
    assert f.call("catalog", "--state-root", str(f.store)) == out

    # Update without refresh: list follows authority and ignores the old file.
    a2 = f.change("update", "a", f.source("a2.json", definition("a", "changed")), "--expected", a)
    updated = f.call("catalog")
    assert updated == reply(card("a", "changed"), card("a.b", "private-canary-definition-body"), card("b"))
    assert f.published() == out
    assert f.call("catalog-refresh") == updated

    # Delete, restore and back to empty of one entry.
    deleted = f.change("delete", "b", "--expected", b)
    assert f.call("catalog-refresh") == reply(card("a", "changed"), card("a.b", "private-canary-definition-body"))
    f.change("restore", "b", b, "--expected", deleted)
    assert f.call("catalog-refresh") == updated
    assert a2 != a

    # Claimed and reserved rows are excluded before their content is read.
    f.database("UPDATE heads SET claim=1 WHERE id='b'")
    f.database("UPDATE heads SET ownership=0 WHERE id='a.b'")
    f.database("UPDATE content SET bytes=x'00' WHERE id IN ('b','a.b')")
    filtered = f.call("catalog-refresh")
    assert filtered == reply(card("a", "changed"))
    valid = f.published()

    def refused(message):
        kept = f.published()
        for verb in ("catalog", "catalog-refresh"):
            assert message in f.call(verb, code=1), verb
        assert f.published() == kept and f.staging() == []

    # Damage refuses the whole request and keeps the previous snapshot.
    database = f.store / "catalog.sqlite"
    saved = database.read_bytes()
    for statement in ("UPDATE content SET bytes=x'00' WHERE id='a'",
                      "UPDATE heads SET claim=7 WHERE id='b'",
                      "DELETE FROM history WHERE id='b'",
                      "UPDATE heads SET seq=seq+1 WHERE id='a'"):
        f.database(statement)
        refused(b"store refused")
        database.write_bytes(saved)
        assert f.call("catalog-refresh") == filtered
    journal = f.store / "catalog.sqlite-journal"
    journal.write_bytes(b"leftover")
    os.chmod(journal, 0o600)
    refused(b"requires recovery")
    journal.unlink()

    # A held destination fence reports busy. Listing needs no destination fence.
    fence = os.open(f.private, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(fence, fcntl.LOCK_EX | fcntl.LOCK_NB)
    assert b"busy" in f.call("catalog-refresh", code=1)
    assert f.call("catalog") == filtered
    os.close(fence)
    # A held catalog writer lock reports busy for both commands.
    writer = os.open(f.store / "catalog.lock", os.O_RDWR)
    fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
    refused(b"busy")
    os.close(writer)
    assert f.published() == valid

    # A real short write keeps the previous snapshot and removes the staging file.
    def short_write():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (16, 16))

    assert b"write failed" in f.call("catalog-refresh", code=1, preexec=short_write)
    assert f.published() == valid and f.staging() == []
    assert f.call("catalog-refresh") == filtered

    # Destination refusals: symlink, hard link, wrong mode and directory.
    leaf = f.private / "specialist-catalog.json"
    keep = f.job / "keep"
    keep.write_bytes(b"keep")
    os.chmod(keep, 0o600)

    def destination_refused():
        assert b"destination refused" in f.call("catalog-refresh", code=1)
        assert keep.read_bytes() == b"keep" and f.staging() == []

    leaf.unlink()
    leaf.symlink_to(keep)
    destination_refused()
    leaf.unlink()
    os.link(keep, leaf)
    destination_refused()
    leaf.unlink()
    leaf.write_bytes(b"old")
    os.chmod(leaf, 0o644)
    destination_refused()
    leaf.unlink()
    leaf.mkdir(mode=0o700)
    destination_refused()
    leaf.rmdir()
    # A published file without authority is never trusted, and restart rereads authority.
    assert f.call("catalog-refresh") == filtered

    # Path ownership: symlinks, wrong modes, traversal and overlapping roots.
    link = f.job / "link"
    link.symlink_to(f.wd)
    f.call("catalog", "--working-dir", str(link), code=1)
    store_link = f.wd / "store-link"
    store_link.symlink_to(f.store)
    f.call("catalog", "--state-root", "store-link", code=1)
    store_link.unlink()
    # The private, config and default store directories may not be links either.
    for directory in (f.private, f.config, f.store):
        moved = f.job / "moved"
        directory.rename(moved)
        directory.symlink_to(moved)
        for verb in ("catalog", "catalog-refresh"):
            assert b"path refused" in f.call(verb, code=1), (directory.name, verb)
        directory.unlink()
        moved.rename(directory)
    assert f.published() == filtered and f.staging() == []
    f.call("catalog", "--working-dir", "../wd", code=1)
    for overlapping in (".", ".noko", ".noko/config", str(f.job)):
        assert b"path refused" in f.call("catalog", "--state-root", overlapping, code=1), overlapping
    f.call("catalog", "--state-root", "absent", code=1)
    for directory in (f.wd, f.private, f.config, f.store):
        os.chmod(directory, 0o755)
        f.call("catalog", code=1)
        os.chmod(directory, 0o700)
    assert f.call("catalog") == filtered

    # A working directory below a directory that others can write is refused.
    for mode in (0o770, 0o707):
        os.chmod(f.job, mode)
        for verb in ("catalog", "catalog-refresh"):
            assert b"path refused" in f.call(verb, code=1), (oct(mode), verb)
        assert f.published() == filtered and f.staging() == []
        os.chmod(f.job, 0o700)
    assert f.call("catalog") == filtered

    # A store bound to another working directory is refused.
    other = Fixture(f"{label}-other", binary)
    f.call("catalog", "--state-root", str(other.store), code=1)
    assert other.call("catalog") == reply()

    # A partial layout and a snapshot without authority refuse.
    partial = Fixture(f"{label}-partial", binary, init=False)
    partial.private.mkdir(mode=0o700)
    assert partial.call("catalog") == b'{"cards":[]}\n'
    (partial.private / "specialist-catalog.json").write_bytes(reply())
    partial.call("catalog", code=1)
    (partial.private / "specialist-catalog.json").unlink()
    partial.store.mkdir(mode=0o700)
    partial.call("catalog", code=1)

    # A definition that needs inputs cannot be verified, so nothing is published.
    needs = Fixture(f"{label}-inputs", binary)
    source = (b'{"format":"noko-plan-1","id":"demo","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal",'
              b'"text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}')
    needs.change("import", "demo", needs.source("demo.json", source), "--param", "p=x", "--allow-dependency", "db")
    needs.call("catalog", code=1)
    needs.call("catalog-refresh", code=1)
    assert needs.published() is None

    # Enumeration crosses the internal page size of 100.
    many = Fixture(f"{label}-pages", binary)
    names = [f"w{index:03d}" for index in range(105)]
    for name in reversed(names):
        many.add(name)
    complete = reply(*(card(name) for name in names))
    assert many.call("catalog-refresh") == complete
    # Damage found only on the last page still refuses the whole request.
    many.database("UPDATE content SET bytes=x'00' WHERE id='w104'")
    for verb in ("catalog", "catalog-refresh"):
        assert b"store refused" in many.call(verb, code=1), verb
    assert many.published() == complete and many.staging() == []

    # Earlier delegation routes and near matches are unchanged.
    for args in (("drone", "catalog"), ("specialist", "catalogue"), ("specialist", "catalog-refreshed")):
        result = subprocess.run([str(binary), *args], cwd=f.other, env=f.env, capture_output=True, timeout=30)
        assert b"specialist catalog" not in result.stderr and b'"cards"' not in result.stdout, (args, result)
        assert result.returncode != 0, (args, result)
    help_result = subprocess.run([str(binary), "specialist", "--help"], cwd=f.other, env=f.env, capture_output=True, timeout=30)
    assert help_result.returncode == 0 and b"preview" in help_result.stdout, help_result
    print(f"ok   CLI cases {label}", flush=True)
    return f, filtered


REPLAY_MUTANTS = (("order", "populated", "output"), ("claim", "filtered", "output"),
                                 ("revision", "updated", "output"), ("listwrite", "populated", "writes"),
                                 ("earlyreplace", "failed", "status"))


def main():
    faults = fault_controls.wanted("verify:specialist-catalog", fault_controls.defines(
        "SPECIALIST_MUTANT", (row[0] for row in REPLAY_MUTANTS), f"{PKG}/replay"))
    for needed in ("quint", "lean", "odin"):
        if not shutil.which(needed):
            sys.exit(f"missing pinned tool {needed}")
    run("deps-package", ["python", "-B", DEPS, PKG, "--require", "odin/catalog", "--forbid", "odin/cmd",
                         "--forbid", "odin/workcli", "--forbid", "odin/runhost", "--forbid", "odin/flowapi",
                         "--forbid", "odin/adapter", "--forbid", "vendor/miko"])
    run("deps-cli", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PKG, "--require", "odin/catalog"])
    run("deps-consumer", ["python", "-B", DEPS, "tests/specialist_catalog/consumer", "--require", PKG,
                          "--forbid", "odin/cmd"])
    for source in sorted((ROOT / PKG).glob("*.odin")):
        text = source.read_text()
        assert "turso" not in text.lower(), source
        if not source.name.endswith("_test.odin"):
            for word in ("core:os", "core:net", "getenv", "/Users", "/Volumes"):
                assert word not in text, (source.name, word)
    main_source = (ROOT / "odin/cmd/noko/main.odin").read_text()
    assert main_source.count("specialist_catalog_main(args[2:])") == 1
    assert main_source.index("specialist_catalog_main(") < main_source.index("workcli.delegation_main(args[1], args[2:]")

    # Lean: warning free, placeholder free and an explicit axiom audit.
    proof = ROOT / PKG / "proofs/SpecialistCatalog.lean"
    for banned in ("sorry", "admit", "native_decide"):
        assert not re.search(r"\b" + banned + r"\b", proof.read_text()), banned
    run("lean-raven", [".raven/raven", "lean", "prove", proof])
    audit = run("lean-axioms", ["lean", proof])
    assert "warning" not in audit and "sorryAx" not in audit and "ofReduceBool" not in audit, audit
    assert audit.count("SpecialistCatalog.") >= 6, audit

    binaries = {}
    for mode in check_modes.select(("none", "speed")):
        out = run(f"native-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}",
                                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                     f"-out:{RUN}/native-{mode}"])
        assert re.search(rf"Finished {NATIVE_TESTS} tests\b", out) and "successful" in out, out
        directory = RUN / mode
        directory.mkdir(mode=0o700)
        run(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,specialistcatalog,catalog",
                              f"-o:{mode}", f"-out:{directory}/noko"])
        run(f"link-{mode}", ["python", "-B", "odin/catalog/check_link.py", directory / "noko"])
        run(f"build-consumer-{mode}", ["odin", "build", "tests/specialist_catalog/consumer", "-vet",
                                       "-vet-packages:main", f"-o:{mode}", f"-out:{directory}/consumer"])
        binaries[mode] = directory

    log = run("probe-private", ["odin", "check", "tests/specialist_catalog/probe_private", "-vet",
                                "-max-error-count:20"], expect=None)
    for name in ("open_bound", "read_leaf", "same_roots", "open_owner"):
        assert f"'{name}' is not exported" in log, (name, log)

    for mode, directory in binaries.items():
        fixture, expected = cli_cases(mode, directory / "noko")
        consumed = subprocess.run([str(directory / "consumer"), str(fixture.wd)], capture_output=True, timeout=60)
        assert consumed.returncode == 0 and consumed.stdout == expected, consumed

    # Quint witnesses, invariant and production decision replay with mutants.
    model = f"{PKG}/model.qnt"
    run("quint-check", [".raven/raven", "quint", "check", model])
    traces = RUN / "itf"
    traces.mkdir()
    run("quint-runs", ["quint", "test", model, "--main=specialist_catalog", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", model, "--main=specialist_catalog", "--invariant=inv",
                            "--max-samples=1000", "--max-steps=20", "--seed=12345", "--backend", "rust",
                            "--verbosity=1"])
    names = ("empty", "populated", "filtered", "updated", "busy", "stale", "failed", "restart")
    for name in names:
        assert (traces / f"{name}_run.itf.json").stat().st_size > 0, name
    run("deps-replay", ["python", "-B", DEPS, f"{PKG}/replay", "--require", PKG, "--require", "odin/catalog",
                        "--forbid", "odin/cmd"])
    replay = RUN / "replay"
    run("build-replay", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    for name in names:
        run(f"replay-{name}", [replay, traces / f"{name}_run.itf.json"])
    for mutant, trace, field in REPLAY_MUTANTS if faults else ():
        binary = RUN / f"replay-{mutant}"
        run(f"build-{mutant}", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), "-vet", f"-define:SPECIALIST_MUTANT={mutant}",
                                f"-out:{binary}"])
        out = run(f"reject-{mutant}", [binary, traces / f"{trace}_run.itf.json"], expect=1)
        assert "STATE_MISMATCH" in out and f"field {field}" in out, (mutant, out)
    print("specialist catalog gate passed")


if __name__ == "__main__":
    main()
