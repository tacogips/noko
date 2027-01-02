"""Run the unmodified native helper controls in an independent Raven checkout."""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls

PIN = "40265ee922404ec183cc7a00f14429223c9e3fe4"
REFERENCE = "32b596f656173dc72175adc26c713a25de70b11a"


def run(root, env, *command, timeout=3600, check=True, capture_output=False):
    print(f"{root}: {shlex.join(map(str, command))}", flush=True)
    try:
        result = subprocess.run(command, cwd=root, env=env, timeout=timeout, check=False,
                                stdout=subprocess.PIPE if capture_output else None,
                                stderr=subprocess.STDOUT if capture_output else None, text=True)
        if capture_output:
            print(result.stdout, end="", flush=True)
    except subprocess.TimeoutExpired:
        print(f"timed out after {timeout}s", flush=True)
        result = subprocess.CompletedProcess(command, 124)
    print(f"exit {result.returncode}: {shlex.join(map(str, command))}", flush=True)
    if check:
        result.check_returncode()
    return result


def stage(base, lean_bin):
    project = base / "raven dependency"
    project.mkdir()
    home = base / "home"
    home.mkdir(mode=0o700)
    temp = base / "tmp"
    temp.mkdir(mode=0o700)
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
               PATH=str(lean_bin) + os.pathsep + os.environ["PATH"],
               RAVEN_BUILD_ROOT=str(base / "outputs"), ODIN_CHECK_CONTROLS="1", TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp))
    run(project, env, "git", "init", "-q")
    run(project, env, "git", "fetch", "--no-tags", ROOT / "vendor/raven", PIN, REFERENCE)
    run(project, env, "git", "checkout", "--detach", PIN)
    run(project, env, "git", "diff", "--exit-code", PIN)
    run(project, env, "git", "cat-file", "-e", REFERENCE + "^{commit}")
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


def main():
    lean_install = subprocess.check_output(["mise", "where", "github:leanprover/lean4"],
                                           cwd=ROOT, text=True, timeout=1800).strip()
    lean_bin = Path(lean_install) / "bin"
    if not lean_bin.is_absolute() or not os.access(lean_bin / "lean", os.X_OK):
        raise ValueError(f"pinned Lean executable is missing from {lean_bin}")
    with tempfile.TemporaryDirectory(prefix="native-raven-", dir=os.environ["TMPDIR"]) as scratch:
        base = Path(scratch).resolve()
        project, env = stage(base, lean_bin)
        for command in native_commands(project):
            result = run(project, env, *command, check=False)
            if result.returncode:
                retry = base / "clean-reproduction"
                retry.mkdir()
                copy, retry_env = stage(retry, lean_bin)
                run(copy, retry_env, *command, check=False)
                result.check_returncode()
        # The pinned fault helpers are file-private. Keep their original file
        # scope in a disposable combined test file after the untouched suite.
        fault_tests = project / "cli/build_paths_test.odin"
        fault_controls.adapt(fault_tests, 'import "core:os"', 'import "core:os"\nimport "core:sys/posix"')
        with fault_tests.open("a") as output:
            output.write("\n" + (ROOT / "tests/native_raven/fifo_test.odin").read_text())
        run(project, env, "odin", "build", "cli", "-build-mode:test", check_modes.tool(),
            "-define:ODIN_TEST_TRACK_MEMORY=false", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-out:.raven/noko-fifo")
        fifo = run(project, env, ".raven/noko-fifo", "-tests:main.test_noko_cross_volume_fifo",
                   timeout=90, capture_output=True)
        if not any(line.startswith("Finished 1 test in ") for line in fifo.stdout.splitlines()):
            raise ValueError("expected exactly one cross-volume FIFO test to run")


if __name__ == "__main__":
    main()
