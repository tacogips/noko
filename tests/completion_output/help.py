"""Exercise Darwin help entry points in the actual CLI and app binaries."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

# Golden bytes from the original native help arms, with their printed LF.
APP = b"usage: noko-app [--help]\n"
TUI = (
    b"noko tui\n"
    b"  Lists your runs. Up/Down or j/k move   Enter open   b back   r refresh   / find   q quit\n"
    b"noko tui --topics [SEND]   noko tui --topic SLUG [SEND]\n"
    b"  Enter open   m write   Tab next line   c cancel a turn   b back   SEND: options of noko send\n"
    b"noko tui --needs-you [GRANT]\n"
    b"  Enter open   a yes   x no   b back   GRANT: grant of noko workflow continue\n"
    b"noko tui --store ROOT --run-id ID\n"
    b"  j/k move   r refresh   q quit   / find   Redirect output for a plain snapshot.\n"
    b"  While finding: Enter select   Backspace erase   Ctrl-G cancel.\n"
)
INSPECT = (
    b"noko tui --inspect [--profile-dir ROOT] [--board DIR --topic topic:SLUG [--topics DIR --bot B]]\n"
    b"                   [--quota-fd 3 --route ROUTE --source SOURCE]\n"
    b"noko tui --inspect --help\n"
    b"  Inspect local stores in a terminal. Up/Down or j/k move, Enter opens, b or Esc goes back.\n"
    b"  / filters, r refreshes, q or Ctrl-C quits. Supply an inherited read pipe for quota.\n"
)
SANDBOX = (
    b"Usage: noko sandbox run [--backend auto|seatbelt|bubblewrap|container] [--working-dir PATH] "
    b"[--read-path PATH]... [--write-path PATH]... [--credential-path PATH]... [--env NAME]... "
    b"[--allow-network] [--timeout-ms N] [--container-image IMAGE] [--options TEXT] -- <executable> [arguments...]\n"
)
USAGE_ERROR = b"usage: noko <command> [options] (run `noko --help` for commands)\n"
INSPECT_ERROR = b"noko tui: invalid inspection options\n" + INSPECT
CLI_WRITE_ERROR = b"noko: error: writing the result failed\n"
APP_WRITE_ERROR = b"noko-app: error: writing the result failed\n"
INPUT = b"help input must remain unread\n"
SINK = b"read-only stdout fixture\n"
TIMEOUT = 10


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def no_reader(stack):
    read, write = os.pipe()
    stack.callback(os.close, write)
    os.close(read)
    return write


def confinement(root, program):
    """Allow the entry binary and observable private writes, with no OS services or children."""
    case = json.dumps(str(root), ensure_ascii=False)
    executable = json.dumps(str(program), ensure_ascii=False)
    return f"""
(version 1)
(deny default)
; macOS loads the shared cache from the system cryptex before main.
; Import only the loader rules. Keep service access and fork denied.
(import "dyld-support.sb")
(allow process-exec (literal {executable}))
(allow sysctl-read)
(allow file-read-metadata)
(allow file-map-executable (subpath "/System/Library") (subpath "/usr/lib") (literal {executable}))
(allow file-read* (subpath "/System/Library") (subpath "/usr/lib")
    (subpath "/usr/share") (subpath "/private/var/db/timezone") (literal {executable}))
(allow file-read* file-write* (subpath {case}))
"""


def kill_group(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        return False
    return True


def invoke(root, program, args, stdin, stdout, stderr, env, label):
    argv = ["/usr/bin/sandbox-exec", "-p", confinement(root, program), program, *args]
    # Popen restores SIGPIPE to SIG_DFL across exec. Clear an inherited
    # SIGPIPE mask for the spawn and put the harness's mask back immediately.
    mask = signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGPIPE})
    try:
        child = subprocess.Popen(
            argv, cwd=env["PWD"], env=env, stdin=stdin, stdout=stdout, stderr=stderr,
            restore_signals=True, process_group=0,
        )
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
    try:
        try:
            out, err = child.communicate(timeout=TIMEOUT)
        except BaseException:
            kill_group(child.pid)
            child.wait(timeout=TIMEOUT)
            raise
        require(not kill_group(child.pid), f"{label}: a child process survived exit")
    finally:
        for stream in (child.stdout, child.stderr):
            if stream is not None:
                stream.close()
    return child.returncode, out or b"", err or b""


def check_case(scratch, program, args, mode, expected):
    label = f"{program.name} {' '.join(args)} [{mode}]"
    with tempfile.TemporaryDirectory(prefix="help-", dir=scratch) as directory, ExitStack() as stack:
        root = Path(directory)
        env = {"LC_ALL": "C", "TERM": "dumb"}
        directories = set()
        for key in ("HOME", "PWD", "PATH", "TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
                    "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR"):
            folder = root / key.lower()
            folder.mkdir(mode=0o700)
            directories.add(folder.name)
            env[key] = str(folder)
        env["TMP"] = env["TEMP"] = env["TMPDIR"]
        # The implicit profile lives under the private HOME. Leave it absent
        # so an attempted app/profile startup would leave a detectable tree.
        read, write = os.pipe()
        stdin = stack.enter_context(os.fdopen(read, "rb", buffering=0))
        input_writer = stack.enter_context(os.fdopen(write, "wb", buffering=0))
        require(input_writer.write(INPUT) == len(INPUT), "could not seed stdin")

        stdout = stderr = subprocess.PIPE
        sink = root / "readonly-stdout"
        if mode == "readonly":
            sink.write_bytes(SINK)
            stdout = stack.enter_context(sink.open("rb", buffering=0))
        if mode in ("broken", "both-broken"):
            stdout = no_reader(stack)
        if mode in ("both-broken", "stderr-broken"):
            stderr = no_reader(stack)

        observed = invoke(root, program, args, stdin, stdout, stderr, env, label)
        print(f"{label}: exit {observed[0]}", flush=True)
        require(observed == expected, f"{label}: expected {expected!r}, got {observed!r}")
        input_writer.close()
        require(stdin.read(len(INPUT) + 1) == INPUT, f"{label}: stdin changed")
        # These pipes had no tty and the sandbox blocks process creation and
        # native activation. Compare all private roots for startup artifacts.
        expected_top = directories
        if mode == "readonly":
            require(stdout.tell() == 0 and sink.read_bytes() == SINK, f"{label}: readonly sink changed")
            expected_top = directories | {sink.name}
        require({item.name for item in root.iterdir()} == expected_top,
                f"{label}: unexpected files at {root}")
        for name in sorted(directories):
            folder = root / name
            require(folder.is_dir() and not folder.is_symlink() and not list(folder.iterdir()),
                    f"{label}: startup artifacts in {folder}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=Path)
    parser.add_argument("noko_app", type=Path)
    parser.add_argument("private_run_dir", type=Path)
    options = parser.parse_args()
    require(sys.platform == "darwin", "the help output gate requires Darwin")
    scratch = options.private_run_dir.resolve(strict=True)
    require(scratch.is_dir() and scratch.stat().st_uid == os.getuid()
            and scratch.stat().st_mode & 0o777 == 0o700, "expected an owned mode-0700 run directory")
    cli, app = (path.resolve(strict=True) for path in (options.noko, options.noko_app))

    # This child proves a write on the readerless setup can actually kill
    # an unprotected command. An inherited SIG_IGN or mask would fail it.
    check_case(scratch, Path("/bin/sh"), ("-c", "printf '%s' pipe-probe"),
               "broken", (-signal.SIGPIPE, b"", b""))

    success = [
        (app, ("--help",), APP, APP_WRITE_ERROR),
        (cli, ("tui", "--help"), TUI, CLI_WRITE_ERROR),
        (cli, ("tui", "--inspect", "--help"), INSPECT, CLI_WRITE_ERROR),
        (cli, ("sandbox", "run", "--help"), SANDBOX, CLI_WRITE_ERROR),
        (cli, ("sandbox", "run", "-h"), SANDBOX, CLI_WRITE_ERROR),
        (cli, ("sandbox", "run", "--backend", "auto", "--help"), SANDBOX, CLI_WRITE_ERROR),
        (cli, ("sandbox", "run", "--help", "--bogus"), SANDBOX, CLI_WRITE_ERROR),
    ]
    for program, args, help_bytes, diagnostic in success:
        for mode, expected in (
            ("writable", (0, help_bytes, b"")),
            ("readonly", (1, b"", diagnostic)),
            ("broken", (1, b"", diagnostic)),
            ("both-broken", (1, b"", b"")),
            ("stderr-broken", (0, help_bytes, b"")),
        ):
            check_case(scratch, program, args, mode, expected)

    invalid = [
        (app, ("--bogus",), APP),
        (app, ("--help", "--bogus"), APP),
        (cli, ("tui", "--inspect", "--help", "--bogus"), INSPECT_ERROR),
        (cli, ("tui", "--inspect", "--quota-fd"), INSPECT_ERROR),
        (cli, ("sandbox", "run", "--bogus", "--help"),
         b"unknown sandbox option: --bogus\n" + USAGE_ERROR),
        (cli, ("sandbox", "run", "--backend", "bogus", "--help"),
         b"invalid sandbox backend\n" + USAGE_ERROR),
    ]
    for program, args, diagnostic in invalid:
        check_case(scratch, program, args, "writable", (2, b"", diagnostic))


if __name__ == "__main__":
    main()
