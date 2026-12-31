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

PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
REFERENCE = "32b596f656173dc72175adc26c713a25de70b11a"


def run(root, env, *command, timeout=3600, check=True):
    print(f"{root}: {shlex.join(map(str, command))}", flush=True)
    try:
        result = subprocess.run(command, cwd=root, env=env, timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        print(f"timed out after {timeout}s", flush=True)
        result = subprocess.CompletedProcess(command, 124)
    print(f"exit {result.returncode}: {shlex.join(map(str, command))}", flush=True)
    if check:
        result.check_returncode()
    return result


def stage(base):
    project = base / "raven dependency"
    project.mkdir()
    home = base / "home"
    home.mkdir(mode=0o700)
    temp = base / "tmp"
    temp.mkdir(mode=0o700)
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
               RAVEN_BUILD_ROOT=str(base / "outputs"), TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp))
    run(project, env, "git", "init", "-q")
    run(project, env, "git", "fetch", "--no-tags", ROOT / "vendor/raven", PIN, REFERENCE)
    run(project, env, "git", "checkout", "--detach", PIN)
    run(project, env, "git", "diff", "--exit-code", PIN)
    run(project, env, "git", "cat-file", "-e", REFERENCE + "^{commit}")
    boot = base / "raven-boot"
    run(project, env, "odin", "build", "cli", check_modes.tool(), f"-out:{boot}")
    run(project, env, boot, "install", project / "bin")
    run(project, env, project / "bin/raven", "builds", "prepare")
    return project, env


def native_commands(project):
    manifest = tomllib.loads((project / "mise.toml").read_text())
    for line in manifest["tasks"]["test:native-helpers"]["run"]:
        command = shlex.split(line)
        if command[:2] == ["odin", "test"]:
            command = [arg for arg in command if not arg.startswith("-o:")]
            command.extend((check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"))
        elif command[0] == "python":
            command[0] = sys.executable
        elif command[:2] != ["odin", "check"]:
            raise ValueError(f"unexpected pinned test command: {line}")
        yield command
    for script in ("tests/build_paths.py", "tests/builds_run_edges.py"):
        yield [sys.executable, "-B", script]
    yield ["odin", "test", "formal", "-vet", check_modes.tool(), "-out:.raven/formal-unit",
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]


def main():
    with tempfile.TemporaryDirectory(prefix="native-raven-", dir=os.environ["TMPDIR"]) as scratch:
        base = Path(scratch).resolve()
        project, env = stage(base)
        for command in native_commands(project):
            result = run(project, env, *command, check=False)
            if result.returncode:
                retry = base / "clean-reproduction"
                retry.mkdir()
                copy, retry_env = stage(retry)
                run(copy, retry_env, *command, check=False)
                result.check_returncode()
        # The pinned fault helpers are file-private. Keep their original file
        # scope in a disposable combined test file after the untouched suite.
        fault_tests = project / "cli/build_paths_test.odin"
        body = fault_tests.read_text().replace('import "core:os"', 'import "core:os"\nimport "core:sys/posix"', 1)
        fault_tests.unlink()
        (project / "cli/noko_fifo_test.odin").write_text(body + "\n" + (ROOT / "tests/native_raven/fifo_test.odin").read_text())
        run(project, env, "odin", "test", "cli", check_modes.tool(),
            "-define:ODIN_TEST_TRACK_MEMORY=false", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_NAMES=test_noko_cross_volume_fifo",
            "-out:.raven/noko-fifo", timeout=90)


if __name__ == "__main__":
    main()
