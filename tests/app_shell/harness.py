"""What the five app suites share: the job limit, the strict reader of a test
run, the kept test binaries, the checked tree snapshot and the pixel rule.
tests/app_shell/harness_test.py holds its controls.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

PROCESS_LIMIT = 1800
# The most jobs any app suite runs at once. MISE_JOBS may lower it.
MOST_JOBS = 2
# The number of tests in each package, stated apart from any output of a run.
# The rows in mise.toml and harness_test.py must agree with it.
COUNTS = {
    "appservice": 17,
    "appmodel": 10,
    "appshell/decide": 8,
    "appshell": 19,
    "appscreens/runs": 23,
    "appscreens/topics": 31,
    "appscreens/flows/canvas": 10,
    "appscreens/flows": 24,
    "appscreens/fence": 6,
    "appscreens/instances": 24,
    "appscreens/settings": 20,
    "appscreens/timeline/decide": 6,
    "appscreens/timeline/trace": 7,
    "appscreens/timeline": 26,
    "appscreens/operations": 17,
}

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
SUMMARY = re.compile(r"Finished (\d+) tests? in \S+\.(.*)")
# The whole record: " - package.name", padding, a tab, a reason and the LF.
FAILED_LINE = re.compile(r" - (\w+)\.(\w+) *\t[ \t]*\S[^\n]*\n")


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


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


def read_summary(output, returncode, name, total, label):
    """The failed tests of one complete run of `total` tests of package `name`.
    Anything else that a run can end with is an error."""
    # Each line keeps its LF, so that a cut last line shows.
    lines = re.split(r"(?<=\n)", ANSI.sub("", output))

    def check(ok, what):
        require(ok, f"{label}: {what}: exit {returncode}:\n{output[-4000:]}")

    found = [(index, m) for index, line in enumerate(lines) if (m := SUMMARY.fullmatch(line.rstrip()))]
    check(len(found) == 1, f"{len(found)} summaries")
    at, summary = found[0]
    check(int(summary[1]) == total, f"ran {summary[1]} of {total} tests")
    tail = summary[2].strip()
    some = re.fullmatch(r"(\d+) tests? failed\.", tail)
    if tail in ("All tests were successful.", "The test was successful."):
        count = 0
    elif tail in ("All tests failed.", "The test failed."):
        count = total
    else:
        check(some is not None and 0 < int(some[1]) < total, f"summary {tail!r}")
        count = int(some[1])
    failed = []
    for line in lines[at + 1:]:
        if line.startswith(" - "):
            m = FAILED_LINE.fullmatch(line)
            check(m is not None and m[1] == name, f"failure line {line!r}")
            failed.append(m[2])
    check(len(failed) == count and len(set(failed)) == count, f"{count} failures, named {failed}")
    check(returncode == (1 if count else 0), "exit status does not match the summary")
    return sorted(failed)


def _finish(command, work, label, package, run):
    r = run(command, cwd=work, env={**os.environ, "TMPDIR": str(work)}, capture_output=True, text=True,
            errors="replace", timeout=PROCESS_LIMIT)
    return read_summary(r.stdout + r.stderr, r.returncode, package_name(package), COUNTS[package], label)


def failed_tests(directory, label, package, define, run=subprocess.run):
    """Compile the package with a seeded defect, run it and name what failed."""
    work = Path(directory) / label
    work.mkdir(mode=0o700)
    command = ["odin", "test", str(ROOT / "odin" / package), "-vet", check_modes.tool(),
               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
               f"-out:{work / 'tests'}", define]
    return _finish(command, work, label, package, run)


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


# Files and pixels.

def snapshot(root, skip=()):
    """relative path -> (lstat result, bytes of a file or target of a link, else
    None) below the directory root, without the names in skip. A listing or read
    that fails raises, so no partial tree is ever compared. Links are not
    followed."""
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
                if entry.name in skip:
                    continue
                data = None
                if stat.S_ISREG(st.st_mode):
                    data = path.read_bytes()
                elif stat.S_ISLNK(st.st_mode):
                    data = os.readlink(path)
                out[str(path.relative_to(root))] = (st, data)
    return out


def close_to(got, want, what):
    """One BGRA pixel: four bytes, each within 1 of the wanted one."""
    require(len(got) == len(want) == 4
            and all(type(a) is int and 0 <= a <= 255 and abs(a - b) <= 1 for a, b in zip(got, want)),
            f"{what}: got {got}, want {want}")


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
    equal(lines, session_lines(configs), "the session owner under refusals")


def home_cases(base):
    """(what, HOME) for every HOME a driver refuses, over fixtures below base;
    also the scratch folder and the folder a link escapes to."""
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
    cases = [("a sibling with the same prefix", f"{base}/scratch-sibling/home"),
             ("parent parts", f"{scratch}/home/../../outside"),
             ("the parent", f"{scratch}/.."),
             ("empty", ""),
             ("the scratch folder", str(scratch)),
             ("a trailing slash", f"{scratch}/"),
             ("missing", f"{scratch}/none"),
             ("an escaping link", f"{scratch}/link"),
             ("open to others", f"{scratch}/open"),
             ("a file", f"{scratch}/file"),
             ("not a direct child", f"{scratch}/home/deeper")]
    return cases, scratch, outside


def require_contained(driver, mode, directory, run=subprocess.run):
    """The driver refuses every HOME that is no private child of its scratch
    folder, before it does anything, and runs its controls in one that is."""
    base = Path(directory) / "contain"
    cases, scratch, outside = home_cases(base)

    def start(mode, home):
        return run([str(driver), mode, str(scratch)], env={"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": str(base)},
                   cwd=base, stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)

    for what, home in cases:
        r = start(mode, home)
        require(r.returncode == 1 and r.stdout == b"" and r.stderr.startswith(b"driver: HOME refused: "),
                f"HOME {what}: exit {r.returncode} {(r.stdout + r.stderr)[-2000:]!r}")
    equal(list(outside.iterdir()), [], "the folder outside the scratch folder")
    r = start("session", f"{scratch}/home")
    require(r.returncode == 0, f"a private HOME: exit {r.returncode} {(r.stdout + r.stderr)[-2000:]!r}")
    return [json.loads(line) for line in r.stdout.decode().splitlines()]
