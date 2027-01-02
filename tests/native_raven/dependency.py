"""Run the native helper controls and the FIFO probe in a disposable Raven checkout."""
import hashlib
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
from quint_version import pinned_quint_version
import test_completion

PIN = "1527f16c09e639a89ab67aa9b432fdaf9ff3d124"
REFERENCE = "32b596f656173dc72175adc26c713a25de70b11a"

# Content digests of the two PIN blobs and the sorted CLI Odin basenames
# (one basename per line, including the final newline).
PATHS_DIGEST = "73bb6e9520c8d4a478f8ddccb51e1ac452309ce4788db1f442a6854da354951c"
IDENTITY_DIGEST = "3406252188b361af36213b2244da6952dcb6b5b10aeb73bcbfeac88af2153f77"
ROSTER_DIGEST = "955f06203cb4b042b9fe6b1c005b3fa4aee25e8d276105fdac515274ddbb955d"
FIXTURE_DIGEST = "966ed212688ca36bc6a6b7713ca0418e0b3f7842cb394f3ebd7327d3d6b63c56"
PATHS_FILE = "build_paths_test.odin"
IDENTITY_FILE = "reuse_identity.odin"
OLD_FIFO_FILE = "noko_fifo_test.odin"
LOAD_ROW = b'\t\t{"cli/build_paths_test.odin", #load("build_paths_test.odin")},'
OS_IMPORT = b'import "core:os"\n'
POSIX_IMPORT = b'import "core:sys/posix"\n'
FIFO_NAME = "test_noko_cross_volume_fifo"
FIFO_DECL = b"@(test)\n" + FIFO_NAME.encode() + b" :: proc(t: ^testing.T) {\n"
FIFO_RUN_ERROR = re.compile(r"No test found for the name|No tests to run|No test names specified|"
                            r"^\[(?:ERROR|FATAL)\s*\]", re.M)


def run(root, env, *command, timeout=3600, check=True, capture=False):
    print(f"{root}: {shlex.join(map(str, command))}", flush=True)
    streams = {"stdout": subprocess.PIPE, "stderr": subprocess.STDOUT} if capture else {}
    try:
        result = subprocess.run(command, cwd=root, env=env, timeout=timeout, check=False, **streams)
    except subprocess.TimeoutExpired as error:
        print(f"timed out after {timeout}s", flush=True)
        result = subprocess.CompletedProcess(command, 124, stdout=error.output)
    if capture and result.stdout:
        sys.stdout.buffer.write(result.stdout)
        sys.stdout.buffer.flush()
        if not result.stdout.endswith(b"\n"):
            print()
    print(f"exit {result.returncode}: {shlex.join(map(str, command))}", flush=True)
    if check:
        result.check_returncode()
    return result


def stage(base, lean_bin, quint):
    project = base / "raven dependency"
    project.mkdir()
    home = base / "home"
    home.mkdir(mode=0o700)
    temp = base / "tmp"
    temp.mkdir(mode=0o700)
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
               PATH=os.pathsep.join((str(lean_bin), str(quint.parent), os.environ["PATH"])),
               RAVEN_TOOL_LEAN=str(lean_bin / "lean"), RAVEN_TOOL_QUINT=str(quint),
               RAVEN_BUILD_ROOT=str(base / "outputs"), ODIN_CHECK_CONTROLS="1",
               TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp))
    run(project, env, "git", "init", "-q")
    run(project, env, "git", "fetch", "--no-tags", ROOT / "vendor/raven", PIN, REFERENCE)
    run(project, env, "git", "checkout", "--detach", PIN)
    run(project, env, "git", "diff", "--exit-code", PIN)
    run(project, env, "git", "cat-file", "-e", REFERENCE + "^{commit}")
    _authenticated_fifo(project / "cli")
    boot = base / "raven-boot"
    run(project, env, "odin", "check", "cli", "-vet")
    run(project, env, "odin", "build", "cli", check_modes.tool(), f"-out:{boot}")
    run(project, env, boot, "install", project / "bin")
    run(project, env, project / "bin/raven", "builds", "prepare")
    return project, env


def native_commands(project):
    manifest = tomllib.loads((project / "mise.toml").read_text())
    tasks = manifest["tasks"]
    suite = tasks["test:native-helpers"]
    for name in [*suite["depends"], "test:native-helpers"]:
        commands = tasks[name]["run"]
        for line in [commands] if isinstance(commands, str) else commands:
            yield native_command(line)
    for script in ("tests/build_paths.py", "tests/builds_run_edges.py"):
        yield [sys.executable, "-B", script]
    yield ["odin", "test", "formal", "-vet", check_modes.tool(), "-out:.raven/formal-unit",
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]


def native_command(line):
    command = shlex.split(line)
    if command[:2] == ["odin", "test"]:
        command = [arg for arg in command if not arg.startswith("-o:")]
        command.append(check_modes.tool())
        memory_flag = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
        if memory_flag not in command:
            command.append(memory_flag)
    elif command[0] == "python":
        command[0] = sys.executable
    elif command[:2] != ["odin", "check"]:
        raise ValueError(f"unexpected pinned test command: {line}")
    return command


def _require(condition, message):
    if not condition:
        raise ValueError(message)


def _read_regular(path):
    _require(os.path.lexists(path), f"missing CLI source {path.name}")
    info = path.lstat()
    _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
             f"expected a regular CLI source with one link: {path.name}")
    return path.read_bytes()


def _fifo_files(cli):
    _require(stat.S_ISDIR(cli.lstat().st_mode), "expected a physical CLI directory")
    _require(not os.path.lexists(cli / OLD_FIFO_FILE), "found the old alternate FIFO path")
    paths = _read_regular(cli / PATHS_FILE)
    identity = _read_regular(cli / IDENTITY_FILE)
    _require(identity.splitlines().count(LOAD_ROW) == 1, "expected the original load row once")
    roster = tuple(sorted(path.name for path in cli.glob("*.odin")))
    for name in roster:
        if name not in (PATHS_FILE, IDENTITY_FILE):
            _require(FIFO_NAME.encode() not in _read_regular(cli / name),
                     f"found the FIFO name in another CLI source {name}")
    return paths, identity, roster


def _anchor(lines):
    _require(lines.count(OS_IMPORT) == 1, "expected exactly one complete core:os import")
    return lines.index(OS_IMPORT)


def _fifo_source(original: bytes, fixture: bytes) -> bytes:
    _require(original.startswith(b"#+build !windows\npackage main\n"),
             "expected the pinned non-Windows main package header")
    lines = original.splitlines(keepends=True)
    anchor = _anchor(lines)
    _require(b'"core:sys/posix"' not in original, "POSIX import already present")
    _require(FIFO_NAME.encode() not in original, "FIFO test already present")
    _require(fixture.startswith(FIFO_DECL) and fixture.count(FIFO_NAME.encode()) == 1,
             "expected one annotated FIFO test in the fixture")
    _require(hashlib.sha256(fixture).hexdigest() == FIXTURE_DIGEST, "sealed FIFO fixture changed")
    lines.insert(anchor + 1, POSIX_IMPORT)
    return b"".join(lines) + b"\n" + fixture


def _verify_fifo(cli, original, identity, roster, fixture):
    staged, current_identity, current_roster = _fifo_files(cli)
    _require(current_identity == identity, "CLI source identity file changed")
    _require(current_roster == roster, "CLI source roster changed")
    suffix = b"\n" + fixture
    _require(staged.endswith(suffix), "staged FIFO payload changed")
    lines = staged[:-len(suffix)].splitlines(keepends=True)
    anchor = _anchor(lines)
    _require(staged.count(b'"core:sys/posix"') == 1 and
             lines[anchor + 1:anchor + 2] == [POSIX_IMPORT], "expected one adjacent POSIX import")
    _require(staged.count(FIFO_DECL) == 1 and staged.count(FIFO_NAME.encode()) == 1,
             "expected exactly one staged FIFO test declaration")
    del lines[anchor + 1]
    _require(b"".join(lines) == original, "original CLI fault helpers changed")


def _fifo_guard_controls(base, original, identity, fixture, staged):
    # Two real input files suffice to exercise the same read-back guard.
    with tempfile.TemporaryDirectory(prefix="fifo-guard-", dir=base) as scratch:
        cli = Path(scratch)
        paths, identity_path = cli / PATHS_FILE, cli / IDENTITY_FILE
        identity_path.write_bytes(identity)
        paths.write_bytes(staged)
        roster = tuple(sorted((PATHS_FILE, IDENTITY_FILE)))
        _verify_fifo(cli, original, identity, roster, fixture)
        for label, wanted, source, source_identity, renamed in (
            ("missing path", "missing CLI source " + PATHS_FILE, None, identity, False),
            ("old layout", "found the old alternate FIFO path", None, identity, True),
            ("duplicate anchor", "expected exactly one complete core:os import",
             staged.replace(OS_IMPORT, OS_IMPORT * 2), identity, False),
            ("absent anchor", "expected exactly one complete core:os import",
             staged.replace(OS_IMPORT, b""), identity, False),
            ("changed load", "expected the original load row once",
             staged, identity.replace(LOAD_ROW, b""), False),
            ("changed helper", "original CLI fault helpers changed",
             staged.replace(b"sandbox :: proc", b"other_sandbox :: proc", 1), identity, False),
            ("truncated payload", "staged FIFO payload changed", staged[:-1], identity, False),
        ):
            if source is None:
                paths.unlink()
            else:
                paths.write_bytes(source)
            alternate = cli / OLD_FIFO_FILE
            if renamed:
                alternate.write_bytes(staged)
            identity_path.write_bytes(source_identity)
            try:
                _verify_fifo(cli, original, identity, roster, fixture)
            except ValueError as error:
                if str(error) != wanted:
                    raise ValueError(f"FIFO guard control {label}: expected {wanted!r}, got {error}") from error
            else:
                raise ValueError(f"FIFO guard control accepted {label}")
            finally:
                paths.write_bytes(staged)
                alternate.unlink(missing_ok=True)
            print(f"FIFO guard rejected {label}: {wanted}", flush=True)


def _authenticated_fifo(cli):
    original, identity, roster = _fifo_files(cli)
    _require(hashlib.sha256(original).hexdigest() == PATHS_DIGEST, "pinned CLI fault helpers changed")
    _require(hashlib.sha256(identity).hexdigest() == IDENTITY_DIGEST, "pinned CLI identity file changed")
    roster_bytes = ("\n".join(roster) + "\n").encode()
    _require(hashlib.sha256(roster_bytes).hexdigest() == ROSTER_DIGEST, "pinned CLI source roster changed")
    fixture = (ROOT / "tests/native_raven/fifo_test.odin").read_bytes()
    staged = _fifo_source(original, fixture)
    return original, identity, roster, fixture, staged


def _run_fifo(project: Path, env: dict[str, str]) -> None:
    cli = project / "cli"
    original, identity, roster, fixture, staged = _authenticated_fifo(cli)
    _fifo_guard_controls(project.parent, original, identity, fixture, staged)
    # Preserve the loaded path and the file-private scope of the fault helpers.
    (cli / PATHS_FILE).write_bytes(staged)
    _verify_fifo(cli, original, identity, roster, fixture)

    binary = ".raven/noko-fifo"
    run(project, env, "odin", "build", "cli", "-build-mode:test", check_modes.tool(),
        "-define:ODIN_TEST_TRACK_MEMORY=false", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        f"-out:{binary}", timeout=90)
    result = run(project, env, binary, f"-tests:main.{FIFO_NAME}", timeout=90, capture=True)
    output = (result.stdout or b"").decode("utf-8", "replace")
    problem = test_completion.problem(output, 1, result.returncode)
    _require(problem is None, f"FIFO test completion: {problem}")
    plain = test_completion.ANSI.sub("", output)
    _require(not FIFO_RUN_ERROR.search(plain),
             "FIFO test reported an empty selection or an error")


def main():
    lean_install = subprocess.check_output(["mise", "where", "github:leanprover/lean4"],
                                           cwd=ROOT, text=True, timeout=1800).strip()
    lean_bin = Path(lean_install) / "bin"
    if not lean_bin.is_absolute() or not os.access(lean_bin / "lean", os.X_OK):
        raise ValueError(f"pinned Lean executable is missing from {lean_bin}")
    quint = Path(subprocess.check_output(["mise", "which", "quint"], cwd=ROOT,
                                         text=True, timeout=60).strip())
    if not quint.is_absolute() or not os.access(quint, os.X_OK):
        raise ValueError(f"pinned Quint executable is missing from {quint}")
    version = run(ROOT, os.environ, quint, "--version", timeout=60, capture=True)
    if version.stdout.decode().strip() != pinned_quint_version(ROOT):
        raise ValueError("Quint version does not match mise.toml")
    with tempfile.TemporaryDirectory(prefix="native-raven-", dir=os.environ["TMPDIR"]) as scratch:
        base = Path(scratch).resolve()
        project, env = stage(base, lean_bin, quint)
        for command in native_commands(project):
            result = run(project, env, *command, check=False)
            if result.returncode:
                retry = base / "clean-reproduction"
                retry.mkdir()
                copy, retry_env = stage(retry, lean_bin, quint)
                run(copy, retry_env, *command, check=False)
                result.check_returncode()
        _run_fifo(project, env)


if __name__ == "__main__":
    main()
