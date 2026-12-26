#!/usr/bin/env python3
"""Package checks of docs/migration/noko-cli-package.md section 8.

    check.py [--only CASE]... TOOL FIXTURES PRODUCT WORK

TOOL is a built noko-release. FIXTURES holds the variants of fixtures.py.
PRODUCT holds 0.1.0/ and 0.2.0/ with real noko and noko-storage builds, or is
"-" when only fixture cases are selected. WORK is an absent or empty directory.
Every prefix, home and temporary directory is below WORK. Nothing here looks for
the real brew or uses the network.
"""
import argparse
import concurrent.futures
import gzip
import hashlib
import importlib.util
import os
import shutil
import stat
import signal
import subprocess
import sys
import tarfile
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
CATALOG = ROOT / "packaging" / "homebrew" / "units.toml"
BREW = HERE / "brew.rb"
TIMEOUT = 1800
DRAIN = 30
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
LINE = b"noko: error: storage"

TOOL = FIXTURES = PRODUCT = WORK = None
CASES = {}
PRODUCT_CASES = set()


def case(fn):
    CASES[fn.__name__] = fn
    return fn


def product_case(fn):
    PRODUCT_CASES.add(fn.__name__)
    return case(fn)


class Failed(Exception):
    pass


def expect(condition, message):
    if not condition:
        raise Failed(message)


def equal(got, want, message):
    expect(got == want, f"{message}: got {got!r}, want {want!r}")


def target():
    return "darwin-arm64" if os.uname().machine == "arm64" else "darwin-x64"


def archive_name(version):
    return f"noko-{version}-{target()}.tar.gz"


class Operations:
    """What one run of a process group uses. A control passes scripted ones."""

    spawn = staticmethod(subprocess.Popen)
    killpg = staticmethod(os.killpg)


def group_absent(killpg, pgid):
    """Signal 0 only: the leader is reaped, so the number may name another group.
    Only "no such group" proves absence."""
    try:
        killpg(pgid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def end_group(process, killpg):
    """Kills and reaps while the unreaped leader still pins the group number.
    Returns what failed, or an empty string."""
    if process.returncode is not None:
        return ""
    problems = []
    try:
        killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except OSError as error:
        problems.append(f"kill: {error!r}")
    try:
        process.communicate(timeout=DRAIN)
    except Exception as error:  # noqa: BLE001
        problems.append(f"drain: {error!r}")
        if process.returncode is None:
            try:
                process.wait(timeout=DRAIN)
            except Exception as late:  # noqa: BLE001
                problems.append(f"reap: {late!r}")
    return "; ".join(problems)


def run_group(argv, env, cwd, operations):
    """Runs argv as the leader of a new process group and requires that nothing
    it started is left in that group. No signal is sent after the leader is
    reaped."""
    process = operations.spawn(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    try:
        out, err = process.communicate(timeout=TIMEOUT)
    except BaseException as failure:
        problem = end_group(process, operations.killpg)
        if problem:
            raise Failed(f"{failure!r}; cleanup failed: {problem}") from failure
        raise
    finally:
        process.stdout.close()
        process.stderr.close()
    expect(group_absent(operations.killpg, process.pid),
           "a started program still runs, or its group cannot be observed")
    return subprocess.CompletedProcess(argv, process.returncode, out, err)


class Box:
    """One case: a private home, temporary directory and work area."""

    def __init__(self, name):
        self.root = WORK / name
        self.home = self.root / "home"
        self.tmp = self.root / "tmp"
        for path in (self.root, self.home, self.tmp):
            path.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.tmp), "PATH": "/usr/bin:/bin"}

    def dir(self, name):
        path = self.root / name
        path.mkdir(parents=True, exist_ok=True)
        return path

    def run(self, argv):
        return subprocess.run([str(part) for part in argv], env=self.env, cwd=self.root,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)

    def tool(self, *args):
        return self.run([TOOL, *args])

    def archive_args(self, bin_dir, version, out):
        return ("archive", "--catalog", CATALOG, "--unit", "noko", "--version", version,
                "--bin-dir", bin_dir, "--out-dir", out)

    def archive(self, bin_dir, version, out):
        return self.tool(*self.archive_args(bin_dir, version, out))

    def alone(self, *args):
        """The tool as the leader of its own process group, see run_group."""
        return run_group([str(part) for part in (TOOL, *args)], self.env, self.root, Operations)

    def formula(self, version, dist, out, pinned=False):
        flags = ["--pinned"] if pinned else []
        return self.tool("formula", "--catalog", CATALOG, "--formula", "noko", "--version", version,
                         "--dist", dist, "--out-dir", out, *flags)

    def programs(self, source, name):
        """A private copy of built programs, which a case may change."""
        path = self.dir(name)
        for program in ("noko", "noko-storage"):
            shutil.copy2(source / program, path / program)
        return path


def done(result, what):
    expect(result.returncode == 0, f"{what}: exit {result.returncode}: {result.stderr[-2000:]!r}")
    return result


def line_of(result, what):
    done(result, what)
    out = result.stdout.decode()
    expect(out.endswith("\n") and out.count("\n") == 1, f"{what}: output {out!r}")
    return out[:-1].split("\t")


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def released(box, source, version):
    """Archive and both formulas of one version, built from `source`."""
    bin_dir = box.programs(source, f"bin-{version}")
    dist = box.dir(f"dist-{version}")
    out = box.dir(f"formulas-{version}")
    done(box.archive(bin_dir, version, dist), f"archive {version}")
    done(box.formula(version, dist, out), f"formula {version}")
    done(box.formula(version, dist, out, pinned=True), f"pinned formula {version}")
    return dist, out


@case
def archive_bytes(box):
    bin_dir = box.programs(FIXTURES / "0.1.0", "bin")
    out = box.dir("dist")
    fields = line_of(box.archive(bin_dir, "0.1.0", out), "archive")
    name = archive_name("0.1.0")
    data = (out / name).read_bytes()
    checksum = hashlib.sha256(data).hexdigest()
    equal(fields, ["archive", name, checksum, str(len(data)), "written"], "output line")
    equal((out / f"{name}.sha256").read_text(), f"{checksum}  {name}\n", "checksum file")
    equal(sorted(p.name for p in out.iterdir()), [name, f"{name}.sha256"], "output directory")
    equal(data[4:8], b"\0\0\0\0", "gzip time")
    gzip.decompress(data)
    with tarfile.open(out / name, "r:gz") as tar:
        members = tar.getmembers()
        equal([m.name for m in members], ["bin", "bin/noko", "bin/noko-storage"], "member order")
        expect(members[0].isdir(), "bin is not a directory")
        for member in members:
            equal((member.mode, member.mtime, member.uid, member.gid, member.uname, member.gname),
                  (0o755, 0, 0, 0, "", ""), f"header of {member.name}")
            equal(member.pax_headers, {}, f"extended headers of {member.name}")
        for member, program in zip(members[1:], ("noko", "noko-storage")):
            expect(member.isreg(), f"{member.name} is not a regular file")
            equal(tar.extractfile(member).read(), (bin_dir / program).read_bytes(), member.name)
    verified = subprocess.run(["/usr/bin/shasum", "-a", "256", "-c", f"{name}.sha256"], cwd=out, env=box.env,
                              capture_output=True, timeout=TIMEOUT)
    done(verified, "shasum")


@case
def archive_repeat(box):
    bin_dir = box.programs(FIXTURES / "0.1.0", "bin")
    out = box.dir("dist")
    name = archive_name("0.1.0")
    done(box.archive(bin_dir, "0.1.0", out), "first run")
    before = {p.name: (p.stat().st_ino, p.read_bytes()) for p in out.iterdir()}
    equal(line_of(box.archive(bin_dir, "0.1.0", out), "second run")[-1], "unchanged", "second run")
    equal({p.name: (p.stat().st_ino, p.read_bytes()) for p in out.iterdir()}, before, "second run files")
    # The companion is never run, so changing it keeps the version run valid.
    with open(bin_dir / "noko-storage", "ab") as f:
        f.write(b"\0")
    changed = box.archive(bin_dir, "0.1.0", out)
    equal(changed.returncode, 1, "changed program")
    equal(changed.stderr.decode(), f"noko-release: error: exists: {name}\n", "changed program message")
    equal({p.name: (p.stat().st_ino, p.read_bytes()) for p in out.iterdir()}, before, "old files")


@case
def archive_crash(box):
    bin_dir = box.programs(FIXTURES / "0.1.0", "bin")
    out = box.dir("dist")
    name = archive_name("0.1.0")
    done(box.archive(bin_dir, "0.1.0", out), "first run")
    inode, data = (out / name).stat().st_ino, (out / name).read_bytes()
    sums = (out / f"{name}.sha256").read_bytes()
    (out / f"{name}.sha256").unlink()
    equal(line_of(box.archive(bin_dir, "0.1.0", out), "repeat")[-1], "unchanged", "repeat")
    equal(((out / name).stat().st_ino, (out / name).read_bytes()), (inode, data), "archive")
    equal((out / f"{name}.sha256").read_bytes(), sums, "restored checksum")


@case
def version_run(box):
    for variant in ("dev", "hang", "fail", "chatty"):
        bin_dir = box.programs(FIXTURES / variant, f"bin-{variant}")
        out = box.dir(f"dist-{variant}")
        result = box.alone(*box.archive_args(bin_dir, "0.1.0", out))
        equal(result.returncode, 1, f"{variant} exit")
        equal(result.stderr.decode(), "noko-release: error: version_run: noko\n", f"{variant} message")
        equal([p.name for p in out.iterdir()], [], f"{variant} output directory")


class Stream:
    closed = False

    def close(self):
        self.closed = True


class Scripted:
    """One scripted process group. `communicate` lists what each call does, and
    `observed` is what signal 0 raises, None for a group that is there."""

    pid = 4242

    def __init__(self, communicate, observed=ProcessLookupError, wait="ok"):
        self.script, self.observed, self.wait_result = list(communicate), observed, wait
        self.events = []
        self.returncode = None
        self.stdout, self.stderr = Stream(), Stream()

    def spawn(self, argv, **options):
        equal(options.get("start_new_session"), True, "own group")
        return self

    def killpg(self, pgid, signum):
        equal(pgid, self.pid, "group")
        self.events.append(("killpg", signum))
        if signum == 0 and self.observed is not None:
            raise self.observed()

    def communicate(self, timeout=None):
        self.events.append(("communicate", timeout))
        if self.script.pop(0) == "timeout":
            raise subprocess.TimeoutExpired("scripted", timeout)
        self.returncode = 0
        return b"", b""

    def wait(self, timeout=None):
        self.events.append(("wait", timeout))
        if self.wait_result == "timeout":
            raise subprocess.TimeoutExpired("scripted", timeout)
        self.returncode = -9


@case
def signal_authority(box):
    """run_group never signals a group after its leader was reaped."""
    finished = [("communicate", TIMEOUT), ("killpg", 0)]
    ended = [("communicate", TIMEOUT), ("killpg", signal.SIGKILL), ("communicate", DRAIN)]
    rows = (
        ("absent group", Scripted(["ok"]), None, finished),
        ("present or reused group", Scripted(["ok"], observed=None), Failed, finished),
        ("denied observation", Scripted(["ok"], observed=PermissionError), Failed, finished),
        ("failed observation", Scripted(["ok"], observed=OSError), Failed, finished),
        ("timeout", Scripted(["timeout", "ok"]), subprocess.TimeoutExpired, ended),
        ("timeout that does not drain", Scripted(["timeout", "timeout"]), Failed, ended + [("wait", DRAIN)]),
        ("timeout that does not end", Scripted(["timeout", "timeout"], wait="timeout"), Failed,
         ended + [("wait", DRAIN)]),
    )
    for name, script, failure, events in rows:
        raised = None
        try:
            run_group(["scripted"], box.env, box.root, script)
        except Exception as error:  # noqa: BLE001
            raised = type(error)
        equal(raised, failure, f"{name}: outcome")
        equal(script.events, events, f"{name}: calls")
        expect(script.stdout.closed and script.stderr.closed, f"{name}: streams left open")


@case
def archive_tampered(box):
    bin_dir = box.programs(FIXTURES / "0.1.0", "bin")
    dist = box.dir("dist")
    out = box.dir("formulas")
    name = archive_name("0.1.0")
    done(box.archive(bin_dir, "0.1.0", dist), "archive")
    data = bytearray((dist / name).read_bytes())
    data[len(data) // 2] ^= 1
    (dist / name).write_bytes(data)
    result = box.formula("0.1.0", dist, out)
    equal(result.returncode, 1, "exit")
    equal(result.stderr.decode(), f"noko-release: error: checksum_mismatch: {name}\n", "message")
    equal([p.name for p in out.iterdir()], [], "formula directory")
    (dist / f"{name}.sha256").unlink()
    missing = box.formula("0.1.0", dist, out)
    equal(missing.returncode, 1, "missing checksum exit")
    expect(missing.stderr.startswith(b"noko-release: error: read: "), f"missing checksum: {missing.stderr!r}")


@case
def formula_files(box):
    _, out = released(box, FIXTURES / "0.1.0", "0.1.0")
    dist = box.root / "dist-0.1.0"
    stable, pinned = out / "noko.rb", out / "noko@0.1.0.rb"
    equal(sorted(p.name for p in out.iterdir()), ["noko.rb", "noko@0.1.0.rb"], "formula names")
    for path in (stable, pinned):
        done(box.run(["/usr/bin/ruby", "--disable-gems", "-c", path]), f"ruby -c {path.name}")
    equal(line_of(box.formula("0.1.0", dist, out), "repeat"),
          ["formula", "noko.rb", digest(stable), str(stable.stat().st_size), "unchanged"], "output line")
    original = stable.read_bytes()
    stable.write_bytes(b"# old\n")
    equal(line_of(box.formula("0.1.0", dist, out), "replace")[-1], "written", "stable is replaceable")
    equal(stable.read_bytes(), original, "stable bytes")
    pinned.write_bytes(b"# published\n")
    refused = box.formula("0.1.0", dist, out, pinned=True)
    equal(refused.returncode, 1, "pinned exit")
    equal(refused.stderr.decode(), "noko-release: error: exists: noko@0.1.0.rb\n", "pinned message")
    equal(pinned.read_bytes(), b"# published\n", "pinned bytes")


@product_case
def libraries(box):
    for version in ("0.1.0", "0.2.0"):
        for program in ("noko", "noko-storage"):
            listed = done(box.run(["/usr/bin/otool", "-L", PRODUCT / version / program]), "otool")
            names = [line.strip().split(" (")[0] for line in listed.stdout.decode().splitlines()[1:]]
            expect(names, f"otool lists nothing for {version}/{program}")
            for name in names:
                expect(name.startswith(SYSTEM_PREFIXES), f"{version}/{program} loads {name}")


class Tap:
    """A fake prefix, release downloads and tap."""

    def __init__(self, box, source_of):
        self.box = box
        self.prefix = box.dir("prefix")
        self.assets = box.dir("assets")
        expect(self.prefix.resolve().is_relative_to(WORK), "the prefix is outside the work directory")
        self.formulas = self.prefix / "tap" / "Formula"
        self.formulas.mkdir(parents=True)
        self.releases = {v: released(box, source_of(v), v) for v in ("0.1.0", "0.2.0")}

    def asset(self, version):
        return self.assets / "tacogips/noko/releases/download" / f"v{version}" / archive_name(version)

    def publish(self, version):
        dist, formulas = self.releases[version]
        self.asset(version).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(dist / archive_name(version), self.asset(version))
        for path in formulas.iterdir():
            shutil.copy2(path, self.formulas / path.name)

    def damage(self, version):
        data = bytearray(self.asset(version).read_bytes())
        data[len(data) // 2] ^= 1
        self.asset(version).write_bytes(data)

    def brew(self, verb, name):
        return self.box.run(["/usr/bin/ruby", "--disable-gems", BREW, self.prefix, self.assets, verb, name])

    def command(self):
        return self.prefix / "bin" / "noko"

    def check(self, step, formula, version):
        """The linked command prints `version` and finds its companion."""
        result = self.box.run([self.command(), "--version"])
        expect(result.returncode == 0, f"{step}: linked command: {result.stderr[-500:]!r}")
        equal(result.stdout.decode(), f"noko {version} (odin)\n", f"{step}: version")
        real = Path(os.path.realpath(self.command()))
        companion = real.parent / "noko-storage"
        expect(companion.is_file(), f"{step}: no companion beside {real}")
        equal(stat.S_IMODE(companion.stat().st_mode), 0o555, f"{step}: companion mode")
        equal(real.parent.parent.name, version, f"{step}: keg of the command")
        done(self.brew("test", formula), f"{step}: brew test {formula}")


def steps(tap):
    """Install, upgrade, roll back and return."""
    tap.publish("0.1.0")
    done(tap.brew("install", "noko"), "install noko 0.1.0")
    tap.check("installed", "noko", "0.1.0")
    tap.publish("0.2.0")
    done(tap.brew("upgrade", "noko"), "upgrade noko")
    tap.check("upgraded", "noko", "0.2.0")
    expect(not (tap.prefix / "Cellar/noko/0.1.0").exists(), "upgrade kept the old keg")
    done(tap.brew("install", "noko@0.1.0"), "install noko@0.1.0")
    tap.check("still 0.2.0", "noko", "0.2.0")
    done(tap.brew("link", "noko@0.1.0"), "link noko@0.1.0")
    tap.check("rolled back", "noko@0.1.0", "0.1.0")
    done(tap.brew("link", "noko"), "link noko")
    tap.check("returned", "noko", "0.2.0")


def product_of(version):
    return PRODUCT / version


def fixture_of(version):
    return FIXTURES / version


@product_case
def journey(box):
    steps(Tap(box, product_of))


@case
def companion_fixture(box):
    steps(Tap(box, fixture_of))


def tree_of(path):
    out = {}
    for base, dirs, files in os.walk(path):
        for name in dirs + files:
            item = Path(base) / name
            info = item.lstat()
            body = item.read_bytes() if stat.S_ISREG(info.st_mode) else None
            out[str(item.relative_to(path))] = (info.st_mode, info.st_mtime_ns, body)
    return out


@product_case
def data_untouched(box):
    data = box.home / ".noko"
    (data / "nokoapp" / "sessions").mkdir(parents=True, mode=0o700)
    (data / "nokoapp" / "sessions" / "marker").write_bytes(b"user data")
    (data / "marker").write_bytes(b"more")
    os.chmod(data / "marker", 0o600)
    before = tree_of(data)
    steps(Tap(box, product_of))
    equal(tree_of(data), before, "the data directory")


def storage_module():
    spec = importlib.util.spec_from_file_location("storage_local_run", ROOT / "tests/storage_soko/local/run.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@product_case
def storage_after_rollback(box):
    tap = Tap(box, product_of)
    steps(tap)
    done(tap.brew("link", "noko@0.1.0"), "roll back again")
    tap.check("rolled back again", "noko@0.1.0", "0.1.0")
    run = storage_module()
    run.RUN_DIR = str(box.dir("storage"))
    run.POISON = str(box.dir("empty-path"))
    state = run.Case("objects")
    try:
        tree = state.tree()
        body = run.blob(70000)
        command = str(tap.command())
        stored = run.cli(tree, "put", run.G(), noko=command, key="a/blob", stdin=body)
        expect(stored.code == 0, f"put: {stored.code} {stored.err[:200]!r}")
        read = run.cli(tree, "get", run.G(), noko=command, key="a/blob")
        expect(read.code == 0, f"get: {read.code} {read.err[:200]!r}")
        expect(read.out == body, f"get returned {len(read.out)} bytes that differ")
    finally:
        state.close()


@case
def bad_download(box):
    tap = Tap(box, fixture_of)
    tap.publish("0.1.0")
    done(tap.brew("install", "noko"), "install noko 0.1.0")
    tap.publish("0.2.0")
    tap.damage("0.2.0")
    failed = tap.brew("upgrade", "noko")
    expect(failed.returncode != 0 and b"SHA-256 mismatch" in failed.stderr, f"upgrade: {failed.stderr!r}")
    tap.check("after a failed upgrade", "noko", "0.1.0")
    expect(not (tap.prefix / "Cellar/noko/0.2.0").exists(), "a failed upgrade left a keg")
    tap.publish("0.2.0")
    done(tap.brew("upgrade", "noko"), "upgrade noko")
    tap.damage("0.1.0")
    failed = tap.brew("install", "noko@0.1.0")
    expect(failed.returncode != 0 and b"SHA-256 mismatch" in failed.stderr, f"rollback: {failed.stderr!r}")
    tap.check("after a failed rollback download", "noko", "0.2.0")
    expect(not (tap.prefix / "Cellar/noko@0.1.0").exists(), "a failed install left a keg")


@case
def foreign_file(box):
    tap = Tap(box, fixture_of)
    tap.publish("0.1.0")
    (tap.prefix / "bin").mkdir()
    tap.command().write_bytes(b"mine")
    failed = tap.brew("install", "noko")
    expect(failed.returncode != 0 and b"is in the way" in failed.stderr, f"install: {failed.stderr!r}")
    equal(tap.command().read_bytes(), b"mine", "the user's file")
    expect(not (tap.prefix / "bin" / "noko-storage").exists(), "a partial link was left")


def run_case(name):
    try:
        CASES[name](Box(name))
    except Exception as error:  # noqa: BLE001
        detail = str(error) if isinstance(error, Failed) else traceback.format_exc()
        return name, detail
    return name, None


def main():
    global TOOL, FIXTURES, PRODUCT, WORK
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--only", action="append", default=[])
    parser.add_argument("tool")
    parser.add_argument("fixtures")
    parser.add_argument("product")
    parser.add_argument("work")
    args = parser.parse_args()
    names = [n for n in CASES if not args.only or n in args.only]
    unknown = sorted(set(args.only) - set(CASES))
    if unknown or not names:
        print(f"cli_package: no such case: {unknown}", file=sys.stderr)
        return 1
    if args.product == "-" and PRODUCT_CASES.intersection(names):
        print("cli_package: the selected cases need PRODUCT", file=sys.stderr)
        return 1
    TOOL = Path(args.tool).resolve()
    FIXTURES = Path(args.fixtures).resolve()
    PRODUCT = None if args.product == "-" else Path(args.product).resolve()
    WORK = Path(args.work).resolve()
    WORK.mkdir(parents=True, exist_ok=True, mode=0o700)
    if any(WORK.iterdir()):
        print(f"cli_package: {WORK} is not empty", file=sys.stderr)
        return 1
    WORK = private_scratch(WORK, plain=True)
    if not args.only:
        from scratch_check import controls
        controls(private_scratch(WORK, plain=True))
    failures = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        for name, error in pool.map(run_case, names):
            if error is None:
                print(f"ok   {name}", flush=True)
            else:
                failures += 1
                print(f"FAIL {name}: {error}", flush=True)
    print(f"cli_package: {len(names)} cases, {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
