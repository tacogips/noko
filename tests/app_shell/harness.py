"""What the five app suites share: the job limit, the strict reader of a test
run, the kept test binaries, the checked tree snapshot, the pixel rule, the
reader of driver records and the end of a child with pipes.
tests/app_shell/harness_test.py and checks_test.py hold its controls.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
import re
import select
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
from held import REAP_LIMIT, ending, strict_object  # noqa: E402

# The most that one child may say on stdout through ChildOutput.
MOST_OUTPUT = 1 << 20
PROCESS_LIMIT = 1800
# The most jobs any app suite runs at once. MISE_JOBS may lower it.
MOST_JOBS = 2
# The number of tests in each package, stated apart from any output of a run.
# The rows in mise.toml and harness_test.py must agree with it.
COUNTS = {
    "appservice": 18,
    "appmodel": 13,
    "appshell/decide": 8,
    "appshell": 20,
    "appscreens/runs": 23,
    "appscreens/topics": 32,
    "appscreens/flows/canvas": 10,
    "appscreens/flows": 35,
    "appscreens/fence": 6,
    "appscreens/instances": 27,
    "appscreens/settings": 23,
    "appscreens/timeline/decide": 6,
    "appscreens/timeline/trace": 7,
    "appscreens/timeline": 29,
    "appscreens/operations": 17,
    "cmd/noko-app": 6,
}

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
SUMMARY = re.compile(r"Finished (\d+) (tests?) in \S+\.(.*)")
# The start of the runner's count record, whole or cut anywhere after the count.
# A diagnostic with a prefix of its own is none.
COUNT_RECORD = re.compile(r"Finished \d+(?:(?: t| te| tes)?$| tests?\b)")
# The start of a failure record, whole or cut anywhere after the name.
NAMED_ROW = re.compile(r" - \w+\.\w+")
# The whole record: " - package.name", padding, a tab, a reason and the LF.
FAILED_LINE = re.compile(r" - (\w+)\.(\w+) *\t[ \t]*\S[^\n]*\n")


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def same(got, want):
    """got == want with the type of every value: True is not 1 and 1.0 is not 1."""
    if type(got) is not type(want):
        return False
    if type(got) is dict:
        return got.keys() == want.keys() and all(same(got[key], want[key]) for key in got)
    if type(got) in (list, tuple):
        return len(got) == len(want) and all(map(same, got, want))
    return got == want


def exact(got, want, what):
    """equal for what a driver said (same)."""
    require(same(got, want), f"{what}: got {got!r}, want {want!r}")


# Driver records (tests/app_shell/kit): one JSON object per line. The protocols of
# the CLI and of a model are not read here.

def read_object(line):
    """One record: a JSON object in UTF-8 that ends in LF, with no key twice at
    any depth."""
    require(line.endswith(b"\n"), f"a record without its LF: {line[-200:]!r}")
    try:
        return strict_object(line[:-1])
    except ValueError as error:
        raise AssertionError(f"not a record: {error}: {line[:200]!r}") from error


def read_objects(data):
    """The records of a whole output, split at LF only."""
    lines = data.split(b"\n")
    require(lines[-1] == b"", f"a record without its LF: {lines[-1][-200:]!r}")
    return [read_object(line + b"\n") for line in lines[:-1]]


# Children with pipes.

def end_child(child, what, limit=REAP_LIMIT):
    """Ends and collects a child this process started and closes its pipes, and
    returns what could not be shown. A refused kill never skips the wait, and a
    child that was collected is not signalled."""
    problems = []
    try:
        running = child.poll() is None
    except OSError as error:
        running = True
        problems.append(f"{what} cannot be asked for: {error}")
    if running:
        try:
            child.kill()
        except OSError as error:
            problems.append(f"{what} could not be killed: {error}")
        try:
            child.wait(limit)
        except (OSError, subprocess.TimeoutExpired) as error:
            problems.append(f"{what} was not reaped: {error}")
    for stream in (child.stdin, child.stdout, child.stderr):
        if stream is not None:
            try:
                stream.close()
            except OSError as error:
                problems.append(f"a pipe of {what} was not closed: {error}")
    return problems


def owned_child(child, what, limit=REAP_LIMIT):
    """Around the use of one child, from its creation on (held.ending). The first
    failure stays and the cleanup failures are told beside it."""
    return ending(lambda passed, ready: end_child(child, what, limit))


class ChildOutput:
    """The two pipes of one child, read against one deadline: stdout by record
    while stderr is drained, so that neither can block the child or the reader."""

    def __init__(self, child, limit, clock=time.monotonic):
        self.clock, self.deadline = clock, clock() + limit
        self.out, self.err = bytearray(), bytearray()
        self.stdout = child.stdout.fileno()
        self.open = {self.stdout, child.stderr.fileno()}

    def said(self):
        return f"stdout {bytes(self.out[-500:])!r} stderr {self.err.decode(errors='replace')[-2000:]!r}"

    def _more(self):
        left = self.deadline - self.clock()
        ready = select.select(list(self.open), [], [], left)[0] if left > 0 else []
        require(ready, f"the child did not speak in time: {self.said()}")
        for fd in ready:
            data = os.read(fd, 65536)
            if not data:
                self.open.discard(fd)
            elif fd == self.stdout:
                self.out += data
                require(len(self.out) <= MOST_OUTPUT, "the child said too much")
            else:
                self.err += data
                del self.err[:-4096]

    def record(self):
        while b"\n" not in self.out:
            require(self.stdout in self.open, f"the stream ended in a record: {self.said()}")
            self._more()
        end = self.out.index(b"\n") + 1
        line = bytes(self.out[:end])
        del self.out[:end]
        return read_object(line)

    def require_quiet(self):
        """stdout holds nothing unread, neither here nor in its pipe, and has not
        ended. For a step that the child's next record must come after. It looks
        at this moment only and never waits."""
        require(not self.out, f"output before its time: {self.said()}")
        require(self.stdout in self.open and not select.select([self.stdout], [], [], 0)[0],
                f"output or end of stream before its time: {self.said()}")

    def finish(self):
        """Both pipes to their end, with nothing after the last record."""
        while self.open:
            self._more()
        require(not self.out, f"output after the last record: {self.said()}")


# Jobs.

def slots():
    text = os.environ.get("MISE_JOBS", "")
    if not text:
        return MOST_JOBS
    require(re.fullmatch(r"[1-9][0-9]*", text) is not None, f"MISE_JOBS must be a positive number, got {text!r}")
    return min(MOST_JOBS, int(text))


def each(job, items):
    """job(item) for every item, at most slots() at once. Every job runs and is
    joined before the first failure in item order is raised."""
    with ThreadPoolExecutor(slots()) as pool:
        futures = [pool.submit(job, item) for item in items]
    return [future.result() for future in futures]


def run_parts(suite, parts):
    """Every named part once; all failures are printed before the suite fails."""
    with ThreadPoolExecutor(slots()) as pool:
        futures = {name: pool.submit(part) for name, part in parts.items()}
    failed = {name: f.exception() for name, f in futures.items() if f.exception() is not None}
    for name, error in failed.items():
        print(f"--- {name}: {type(error).__name__}: {error}", flush=True)
    require(not failed, f"failed parts: {sorted(failed)}")
    print(f"{suite}: {', '.join(parts)} ok", flush=True)


# Test runs.

def package_name(package):
    """The declared Odin name of odin/<package>, which a failure line carries."""
    names = set()
    for path in (ROOT / "odin" / package).glob("*.odin"):
        found = re.search(r"^package (\w+)", path.read_text(), re.MULTILINE)
        if found:
            names.add(found[1])
    require(len(names) == 1, f"{package}: package names {sorted(names)}")
    return names.pop()


def count_records(stdout, stderr):
    """The records of both streams that begin the runner's count, without their
    colour codes. A carriage return starts a record too."""
    return [part for text in (stdout, stderr) for part in re.split(r"[\r\n]", ANSI.sub("", text))
            if COUNT_RECORD.match(part.rstrip())]


def read_summary(stdout, stderr, returncode, name, total, label):
    """The failed tests of one complete run of `total` tests of package `name`.
    Anything else that a run can end with is an error. Each stream is read by
    itself, so that a record split between them is none, and only the stream of
    the summary may name failures."""
    # Each line keeps its LF, so that a cut last line shows. Only LF ends a line.
    streams = [re.split(r"(?<=\n)", ANSI.sub("", text)) for text in (stdout, stderr)]

    def check(ok, what):
        require(ok, f"{label}: {what}: exit {returncode}:\nstdout:\n{stdout[-4000:]}\nstderr:\n{stderr[-4000:]}")

    # A carriage return ends no line, so a summary behind one is not counted
    # below. It still contradicts the report, on either stream.
    hidden = [part for lines in streams for line in lines if "\r" in line
              for part in line.split("\r") if SUMMARY.fullmatch(part.rstrip())]
    check(not hidden, f"summaries behind a carriage return {hidden!r}")
    found = [(stream, index, m) for stream, lines in enumerate(streams) for index, line in enumerate(lines)
             if (m := SUMMARY.fullmatch(line.rstrip()))]
    check(len(found) == 1, f"{len(found)} summaries")
    # Another count, even one cut before its timing, contradicts the summary.
    counts = count_records(stdout, stderr)
    check(len(counts) == 1, f"runner count records {counts!r}")
    stream, at, summary = found[0]
    lines = streams[stream]
    # A row beside the report, whole or cut, contradicts it whatever it counts,
    # also behind a carriage return.
    beside = [part for line in streams[1 - stream] for part in line.split("\r") if part.startswith(" - ")]
    check(not beside, f"failure lines beside the summary {beside!r}")
    check(lines[at].endswith("\n"), "a summary without its LF")
    # The runner writes LF only: from the summary on, a carriage return is no end.
    check(not any("\r" in line for line in lines[at:]), "a carriage return in the report")
    check(int(summary[1]) == total, f"ran {summary[1]} of {total} tests")
    # core/testing chooses the noun and the verdict by the total, and the noun of
    # a partial failure by the number that failed.
    one = total == 1
    check(summary[2] == ("test" if one else "tests"), f"the noun {summary[2]!r} for {total} tests")
    tail = summary[3].strip()
    some = re.fullmatch(r"(\d+) (tests?) failed\.", tail)
    if tail == ("The test was successful." if one else "All tests were successful."):
        count = 0
    elif tail == ("The test failed." if one else "All tests failed."):
        count = total
    else:
        check(some is not None and 0 < int(some[1]) < total
              and some[2] == ("test" if int(some[1]) == 1 else "tests"), f"summary {tail!r}")
        count = int(some[1])
    # The runner names failures after its summary. A record before it, whole or
    # cut, contradicts the report, unlike a diagnostic with a prefix of its own.
    early = [part for part in re.split(r"[\r\n]", "".join(lines[:at])) if NAMED_ROW.match(part)]
    check(not early, f"failure lines before the summary {early!r}")
    failed = []
    for line in lines[at + 1:]:
        if line.startswith(" - "):
            m = FAILED_LINE.fullmatch(line)
            check(m is not None and m[1] == name, f"failure line {line!r}")
            failed.append(m[2])
    check(len(failed) == count and len(set(failed)) == count, f"{count} failures, named {failed}")
    check(returncode == (1 if count else 0), "exit status does not match the summary")
    return sorted(failed)


def _unsafe_catalog_ancestor(directory):
    """Check the resolved directories above a future private root as workerhost.open_root does."""
    for path in (directory, *directory.parents):
        if path == path.parent:
            break  # open_root starts from / and checks the components below it.
        info = path.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.geteuid())
                or info.st_mode & 0o022):
            return path
    return None


def _catalog_build_dir():
    """Select the checkout's hashed build directory under the Darwin user's temp directory."""
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30)
    user_dir = Path(os.fsdecode(user_tmp.stdout).rstrip("\n"))
    require(user_dir.is_absolute(), "no absolute Darwin user temporary directory")
    user_dir = user_dir.resolve(strict=True)
    bad = _unsafe_catalog_ancestor(user_dir)
    require(bad is None, f"unsafe catalog fixture ancestor: {bad}")
    build_root = user_dir / "odin"
    build_root.mkdir(mode=0o700, exist_ok=True)
    build_root = build_root.resolve(strict=True)
    bad = _unsafe_catalog_ancestor(build_root)
    require(bad is None, f"unsafe catalog fixture ancestor: {bad}")
    found = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")],
                           check=True, cwd=ROOT, env={**os.environ, "ODIN_BUILD_ROOT": str(build_root)},
                           stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60)
    checkout_dir = Path(os.fsdecode(found.stdout).rstrip("\n"))
    require(checkout_dir.is_absolute(), "no absolute catalog fixture build directory")
    return checkout_dir.resolve(strict=True)


@contextmanager
def _catalog_tmp(directory):
    """Reuse a safe fixture directory or own one checked allocation for this run."""
    preferred = Path(directory).resolve(strict=True)
    if _unsafe_catalog_ancestor(preferred) is None:
        yield preferred
        return
    base = _catalog_build_dir()
    bad = _unsafe_catalog_ancestor(base)
    require(bad is None, f"unsafe catalog fixture ancestor: {bad}")
    with tempfile.TemporaryDirectory(prefix="run.", dir=base) as allocated:
        path = Path(allocated)
        bad = _unsafe_catalog_ancestor(path)
        require(bad is None, f"unsafe catalog fixture ancestor: {bad}")
        info = path.lstat()
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
                f"catalog fixture allocation is not private: {path}")
        yield path


def captured(run, command, directory, *, package=None):
    """Run in `directory` and capture stdout and stderr as bytes before decoding.

    Workflows needs private ancestry for the catalog it creates in temp space.
    Its three temp variables name the checked directory for the life of the run.
    """
    env = {**os.environ, "TMPDIR": str(directory)}
    options = dict(cwd=directory, capture_output=True, timeout=PROCESS_LIMIT)
    if package == "appscreens/flows":
        with _catalog_tmp(directory) as scratch:
            env.update(TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
            r = run(command, env=env, **options)
    else:
        r = run(command, env=env, **options)
    return r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace"), r.returncode


def _finish(command, work, label, package, run):
    return read_summary(*captured(run, command, work, package=package), package_name(package), COUNTS[package], label)


def failed_tests(directory, label, package, define, run=subprocess.run):
    """Compile the package with a seeded defect, run it and name what failed."""
    work = Path(directory) / label
    work.mkdir(mode=0o700)
    command = ["odin", "test", str(ROOT / "odin" / package), "-vet", check_modes.tool(),
               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
               f"-out:{work / 'tests'}", define]
    return _finish(command, work, label, package, run)


def first_run(package, count, directory, command, run=subprocess.run):
    """The first run of one app package, by the command of its recipe, in the
    empty folder `directory`. Passes on one complete report of exactly `count`
    successful tests; both streams are printed whatever happens."""
    equal(COUNTS.get(package), count, f"the declared number of tests of {package}")
    stdout, stderr, returncode = captured(run, command, directory, package=package)
    sys.stdout.write(stdout)
    sys.stderr.write(stderr)
    sys.stdout.flush()
    sys.stderr.flush()
    failed = read_summary(stdout, stderr, returncode, package_name(package), count, package)
    require(not failed, f"{package}: failed tests {failed}")


def kept_tests(binaries, directory, label, package, run=subprocess.run):
    """A clean control: the test binary the suite compiled and kept, of the mode
    the mutants are built in, run again in a folder of its own."""
    binaries = Path(binaries)
    mode = check_modes.tool().removeprefix("-o:")
    require(binaries.name == mode, f"{label}: binaries of mode {binaries.name!r}, want {mode!r}")
    binary = binaries / f"{package.replace('/', '-')}-tests"
    require(binary.is_file() and os.access(binary, os.X_OK), f"{label}: no kept test binary {binary}")
    work = Path(directory) / label
    work.mkdir(mode=0o700)
    failed = _finish([str(binary.resolve())], work, label, package, run)
    require(not failed, f"{label}: clean run failed: {failed}")


def clean(binaries, directory, when, packages, run=subprocess.run):
    packages = sorted(set(packages))
    each(lambda p: kept_tests(binaries, directory, f"{when}-{p.replace('/', '-')}", p, run), packages)
    print(f"clean {when}: {len(packages)} packages pass", flush=True)


def mutant(directory, define, value, package, expected):
    failed = failed_tests(directory, f"{value}-{package.replace('/', '-')}", package, f"-define:{define}={value}")
    equal(failed, sorted(expected), f"mutant {value} in {package}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


# Forced exits. Two fixtures hold a worker past shutdown: their environment
# switch, the line each prints once the worker is held and the report of the
# exit that follows. The Odin tests state the same lines.
STUCK = {
    "appservice": ("NOKO_APPSERVICE_STUCK", "appservice fixture: the worker is held",
                   "appservice fixture: a service thread did not stop, exiting before its owners end"),
    "cmd/noko-app": ("NOKO_APP_STUCK", "noko-app fixture: the worker is held",
                     "noko-app fixture: a service thread did not stop, exiting before its owners end"),
}
CLEANUP_RAN = "cleanup ran after a failed join"


def require_forced_exit(package, stdout, stderr, returncode):
    """A held worker, then the forced exit, before anything unwound: on stderr
    the held line once, then the report once, each ended by its LF, exit 1, no
    line of a deferred cleanup and no count of the test runner. No other line of either stream, a cut one
    included, is one of either fixture. A report without a held worker shows
    nothing."""
    _, held, report = STUCK[package]
    # The last element of each is what no LF ended: empty in a whole transcript.
    out = ANSI.sub("", stdout).split("\n")
    err = ANSI.sub("", stderr).split("\n")
    lines = err[:-1]

    def check(ok, what):
        require(ok, f"{package}: {what}: exit {returncode}:\nstdout:\n{stdout[-4000:]}\nstderr:\n{stderr[-4000:]}")

    check(returncode == 1, "the exit status")
    check(lines.count(held) == 1, "the held line, exactly once")
    check(lines.count(report) == 1, "the whole report, exactly once")
    check(lines.index(held) < lines.index(report), "the report came before the worker was held")
    markers = [line for spoken in STUCK.values() for line in spoken[1:]]
    spoken = [line for line in out + err if any(f"{name.rsplit('/', 1)[-1]} fixture:" in line for name in STUCK)]
    check(spoken == [held, report], "another or a cut line of a fixture")
    check(not any(tail and any(marker.startswith(tail) for marker in markers) for tail in (out[-1], err[-1])),
          "a cut line of a fixture")
    # Terminal codes can split the marker, and removing them can also eat its
    # first letter: the streams are searched as written and without the codes.
    check(not any(CLEANUP_RAN in text for text in (stdout, stderr, ANSI.sub("", stdout), ANSI.sub("", stderr))),
          "a deferred cleanup ran")
    # The exit came before the runner could report: a completion, whole or cut,
    # means the test ran to its end.
    completed = count_records(stdout, stderr)
    check(not completed, f"the runner reported completion {completed!r}")


def forced_exit(package, directory, binary, run=subprocess.run):
    """The kept test binary of `package` run again with its switch set, in the
    empty folder `directory`."""
    switch = STUCK[package][0]
    r = run([str(Path(binary).resolve()), "-tests:terminal_timeout_exits"], cwd=directory,
            env={**os.environ, "TMPDIR": str(directory), switch: "1"}, capture_output=True, timeout=PROCESS_LIMIT)
    stdout, stderr = (stream.decode("utf-8", "replace") for stream in (r.stdout, r.stderr))
    sys.stdout.write(stdout)
    sys.stderr.write(stderr)
    sys.stdout.flush()
    sys.stderr.flush()
    require_forced_exit(package, stdout, stderr, r.returncode)


# Files and pixels.

def snapshot(root, skip=()):
    """relative path -> (lstat result, bytes of a file or target of a link, else
    None) below the directory root, without the entries whose relative path is in
    skip: a namesake deeper in the tree is kept. A listing or read that fails
    raises, so no partial tree is ever compared. Links are not followed."""
    root = Path(root)
    require(stat.S_ISDIR(root.lstat().st_mode), f"{root} is not a directory")
    out = {}
    folders = [root]
    while folders:
        with os.scandir(folders.pop()) as entries:
            for entry in entries:
                path = Path(entry.path)
                st = path.lstat()
                if stat.S_ISDIR(st.st_mode):
                    folders.append(path)
                relative = str(path.relative_to(root))
                if relative in skip:
                    continue
                data = None
                if stat.S_ISREG(st.st_mode):
                    data = path.read_bytes()
                elif stat.S_ISLNK(st.st_mode):
                    data = os.readlink(path)
                out[relative] = (st, data)
    return out


def content(root, skip=()):
    """snapshot as values that two moments can be compared by: relative path ->
    (type and mode, bytes or link target)."""
    return {name: (st.st_mode, data) for name, (st, data) in snapshot(root, skip).items()}


def close_to(got, want, what):
    """One BGRA pixel: four bytes, each within 1 of the wanted one."""
    require(len(got) == len(want) == 4
            and all(type(a) is int and 0 <= a <= 255 and abs(a - b) <= 1 for a, b in zip(got, want)),
            f"{what}: got {got}, want {want}")


def require_drawn(shot, what, targets, labels=None):
    """The counters of one capture that are later compared between captures:
    positive integers, not below the targets and labels counted in the same
    capture. labels None: the capture records none."""
    for name, least in (("commands", targets), ("labels", labels)):
        if name == "labels" and least is None:
            continue
        got = shot.get(name)
        require(type(got) is int and type(least) is int and got >= max(least, 1),
                f"{what}: {name} is {got!r}, with {least!r} counted in the capture")


# Drivers (tests/app_shell/kit).

def session_lines(configs):
    """What kit.session_control prints for (grace_ms, visible) of each config."""
    want = [{"home_without_memory": "Memory"}]
    opened = ["open", "create", "start", "wait"]
    for grace, visible in configs:
        for fail, code, end, log, stopped, started in (
                ("none", 0, "Stopped", opened + ["post", "stop", "model", "hub"], grace, visible),
                ("open", 1, "Refused", ["open"], 0, False),
                ("create", 1, "Refused", ["open", "create", "stop"], grace, False),
                ("start", 1, "Refused", ["open", "create", "start", "stop", "hub"], grace, visible),
                # Nothing is posted without the first snapshot.
                ("wait", 1, "Stopped", opened + ["stop", "model", "hub"], grace, visible),
                ("post", 1, "Stopped", opened + ["post", "stop", "model", "hub"], grace, visible),
                # A worker that did not stop keeps the model and the hub.
                ("stuck", 1, "Stuck", opened + ["post", "stop"], grace, visible)):
            want.append({"fail": fail, "code": code, "end": end, "log": log, "grace": stopped, "visible": started})
    return want


def trace(name, code, asked, grace, visible):
    """What kit.traced writes for a session whose steps made the requests
    `asked`, as (name, key), and ended with `code`."""
    return {"trace": name, "code": code, "end": "Stopped",
            "log": ["open", "create", "start", *[request for request, _ in asked], "stop", "model", "hub"],
            "keys": [key for _, key in asked], "grace": grace, "visible": visible}


def require_sessions(lines, configs):
    exact(lines, session_lines(configs), "the session owner under refusals")


def home_cases(base):
    """(what, HOME, why) for every HOME a driver refuses, over fixtures below
    base; also the scratch folder and the folder a link escapes to. why is what
    tests/app_shell/kit/home.odin check_home says of it: Not_Child for the
    spelling, Missing for an absent folder, Not_Private for a link, a mode or a
    file."""
    def folder(path, mode=0o700):
        path.mkdir(mode=mode)
        os.chmod(path, mode)
        return path

    folder(base)
    scratch = folder(base / "scratch")
    folder(scratch / "home")
    folder(scratch / "home" / "deeper")
    folder(scratch / "open", 0o755)
    folder(base / "scratch-sibling")
    folder(base / "scratch-sibling" / "home")
    outside = folder(base / "outside")
    (scratch / "link").symlink_to(outside)
    (scratch / "file").write_bytes(b"")
    cases = [("a sibling with the same prefix", f"{base}/scratch-sibling/home", "Not_Child"),
             ("parent parts", f"{scratch}/home/../../outside", "Not_Child"),
             ("the parent", f"{scratch}/..", "Not_Child"),
             ("empty", "", "Not_Child"),
             ("the scratch folder", str(scratch), "Not_Child"),
             ("a trailing slash", f"{scratch}/", "Not_Child"),
             ("missing", f"{scratch}/none", "Missing"),
             ("an escaping link", f"{scratch}/link", "Not_Private"),
             ("open to others", f"{scratch}/open", "Not_Private"),
             ("a file", f"{scratch}/file", "Not_Private"),
             ("not a direct child", f"{scratch}/home/deeper", "Not_Child")]
    return cases, scratch, outside


def require_contained(driver, mode, directory, run=subprocess.run):
    """The driver refuses every HOME that is no private child of its scratch
    folder, before it does anything, and runs its controls in one that is. After
    each refusal the whole fixture tree, which holds every such HOME, is as it
    was: no entry, type, mode, link or byte differs."""
    base = Path(directory) / "contain"
    cases, scratch, outside = home_cases(base)

    def start(mode, home):
        return run([str(driver), mode, str(scratch)], env={"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": str(base)},
                   cwd=base, stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)

    def tree():
        return base.lstat().st_mode, content(base)

    before = tree()
    for what, home, why in cases:
        r = start(mode, home)
        require(r.returncode == 1 and r.stdout == b"" and r.stderr == f"driver: HOME refused: {why}\n".encode(),
                f"HOME {what}: exit {r.returncode} {(r.stdout + r.stderr)[-2000:]!r}")
        require(tree() == before, f"HOME {what}: the refused driver changed the fixtures")
    r = start("session", f"{scratch}/home")
    require(r.returncode == 0, f"a private HOME: exit {r.returncode} {(r.stdout + r.stderr)[-2000:]!r}")
    return read_objects(r.stdout)


if __name__ == "__main__":
    # usage: harness.py first-run <package> <count> <folder> <command>...
    #        harness.py stuck <package> <folder> <binary>
    mode, package, *rest = sys.argv[1:]
    if mode == "stuck" and len(rest) == 2:
        forced_exit(package, *rest)
    else:
        require(mode == "first-run" and len(rest) > 2,
                f"usage: {sys.argv[0]} first-run <package> <count> <folder> <command>... | stuck <package> <folder> <binary>")
        count, directory, *command = rest
        first_run(package, int(count), directory, command)
