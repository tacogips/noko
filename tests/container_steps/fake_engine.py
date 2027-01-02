"""A stand-in for the Docker client and its engine. check.py copies it into the
private bin directory of a case as `docker`, below a `#!PYTHON -IB` line. No
container and no real engine is involved.

The product starts it with an empty environment, so all state is beside the
file: calls.jsonl, behavior.json, boxes/NAME (the guest's process id), marks/
and `stop`, which a check writes to end the stubborn guests of its case.
A guest runs in its own session, as a container does: killing the client does
not stop it. It waits on a private pipe until its box names it, so no guest runs
that a removal cannot find: a client that ends first ends it too. A guest says
where it is in marks/started.PID and marks/released.PID."""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

HERE = Path(os.path.abspath(__file__)).parent
BOXES, MARKS = HERE / "boxes", HERE / "marks"
INFO_FORMAT = "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}"
IMAGE_FORMAT = '{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}'
FIXED = ["--rm", "--pull=never", "--read-only", "--privileged=false", "--cap-drop=ALL",
         "--security-opt=no-new-privileges", "--no-healthcheck", "--restart=no", "--log-driver=none",
         "--interactive", "--network=none", "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777"]
VALUED = ["--name=", "--label=noko.run=", "--cpus=", "--memory=", "--memory-swap=", "--pids-limit=",
          "--env-file=", "--entrypoint="]
USAGE = 64


def behavior():
    out = {"info": "linux true true true true\n/var/lib/docker\n", "info_exit": 0,
           "image": "sha256:" + "a" * 64 + " linux 0\n", "image_exit": 0, "run": "normal",
           "rm_fail": False, "ls_fail": False}
    path = HERE / "behavior.json"
    if path.exists():
        out.update(json.loads(path.read_text()))
    return out


def record(row):
    data = (json.dumps(row) + "\n").encode()
    fd = os.open(HERE / "calls.jsonl", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        # One append holds one line. A rest written later could land behind
        # another client's line.
        if os.write(fd, data) != len(data):
            raise OSError("short append to calls.jsonl")
    finally:
        os.close(fd)


def stubborn():
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    end = time.monotonic() + 600
    while time.monotonic() < end:
        # Seen on entry too: a guest that starts late ends at once.
        if (HERE / "stop").exists():
            sys.exit(71)
        time.sleep(0.05)


def cut(point):
    """behavior "run" may name a point at which the client dies, as if killed."""
    if behavior()["run"] == point:
        os.kill(os.getpid(), signal.SIGKILL)


def held_guest(gate, queue):
    """The guest until its box names it. The end of the pipe without the byte
    means the client is gone or could not name it: nothing has run yet."""
    (MARKS / ("started.%d" % os.getpid())).write_text("")
    released = os.read(gate, 1)
    os.close(gate)
    if released != b"g":
        sys.exit(70)
    (MARKS / ("released.%d" % os.getpid())).write_text("")
    guest(queue)


def abandon(child):
    """Ends a guest that was never released. Its pipe is closed by now, so it
    ends by itself; the kill bounds the wait."""
    try:
        child.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        child.kill()
        child.communicate(timeout=30)


def guest(queue):
    """The program inside the box: a list of actions."""
    out = sys.stdout.buffer
    while queue:
        action = queue.pop(0)
        if action == "say":
            out.write(queue.pop(0).encode())
        elif action == "cat":
            out.write(sys.stdin.buffer.read())
        elif action == "exit":
            out.flush()
            sys.exit(int(queue.pop(0)))
        elif action == "sleep":
            time.sleep(float(queue.pop(0)))
        elif action == "env":
            out.write(("value=" + os.environ.get(queue.pop(0), "")).encode())
        elif action == "ignore":
            queue.clear()
        elif action == "stubborn":
            stubborn()
        elif action == "first":
            # The first start never ends by itself, a later one answers.
            text, mark = queue.pop(0), MARKS / "first"
            if not mark.exists():
                mark.write_text("")
                stubborn()
            out.write(text.encode())
        elif action == "meet":
            # Ends only when this many guests are alive at the same time.
            wanted = int(queue.pop(0))
            (MARKS / ("meet.%d" % os.getpid())).write_text("")
            end = time.monotonic() + 60
            while len(list(MARKS.glob("meet.*"))) < wanted:
                if time.monotonic() > end:
                    sys.exit(9)
                time.sleep(0.02)
        else:
            sys.exit(127)
        out.flush()


def parse_run(args):
    """The options of `run`, strictly: an unknown or missing one is refused."""
    if "--" not in args:
        sys.exit(USAGE)
    split = args.index("--")
    options, rest = args[:split], args[split + 1:]
    values, extra, fixed = {}, [], []
    for option in options:
        key = next((k for k in VALUED if option.startswith(k)), None)
        if option in FIXED:
            fixed.append(option)
        elif key is not None and key not in values:
            values[key] = option[len(key):]
        elif (option.startswith("--workdir=") or option.startswith("--tmpfs=")) and \
                option.split("=", 1)[0] not in [e.split("=", 1)[0] for e in extra]:
            extra.append(option)
        else:
            sys.exit(USAGE)
    if sorted(fixed) != sorted(FIXED) or sorted(values) != sorted(VALUED) or not rest:
        sys.exit(USAGE)
    if values["--env-file="] != "/dev/fd/3":
        sys.exit(USAGE)
    return values, rest


def run(argv, args):
    values, rest = parse_run(args)
    name = values["--name="]
    with os.fdopen(3, "rb") as handle:
        env_bytes = handle.read()
    data = sys.stdin.buffer.read()
    record({"verb": "run", "argv": argv, "env": sorted(os.environ), "name": name,
            "fd3": env_bytes.decode(), "stdin": hashlib.sha256(data).hexdigest()})
    box = BOXES / name
    try:
        fd = os.open(box, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        sys.exit(125)
    os.write(fd, b"0")
    os.close(fd)
    if behavior()["run"] == "error":
        sys.exit(125)
    env = dict(line.split("=", 1) for line in env_bytes.decode().split("\n") if line)
    gate, release = os.pipe()
    try:
        child = subprocess.Popen([sys.executable, "-IB", os.path.abspath(__file__), "__guest__", str(gate),
                                  values["--entrypoint="], *rest[1:]],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 env=env, start_new_session=True, pass_fds=(gate,))
    except BaseException:
        os.close(release)
        raise
    finally:
        os.close(gate)
    released = False
    try:
        cut("cut_publish")
        pending = BOXES.parent / (name + ".pending")
        pending.write_text(str(child.pid))
        os.replace(pending, box)
        os.write(release, b"g")
        released = True
        cut("cut_release")
    finally:
        os.close(release)
        if not released:
            abandon(child)
            box.unlink(missing_ok=True)
    out = child.communicate(data)[0]
    sys.stdout.buffer.write(out)
    sys.stdout.buffer.flush()
    box.unlink(missing_ok=True)
    sys.exit(child.returncode if child.returncode >= 0 else 137)


def main():
    argv = sys.argv[1:]
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.SIG_DFL)
    if argv[:1] == ["__guest__"]:
        held_guest(int(argv[1]), argv[2:])
        return
    BOXES.mkdir(exist_ok=True)
    MARKS.mkdir(exist_ok=True)
    if len(argv) < 3 or not argv[0].startswith("--host=unix:///") or not argv[1].startswith("--config=/"):
        sys.exit(USAGE)
    # The private client directory holds no file, not even the variables.
    if os.listdir(argv[1][len("--config="):]):
        sys.exit(USAGE)
    command = argv[2:]
    if command[0] == "run":
        run(argv, command[1:])
    record({"verb": " ".join(command[:2]) if command[0] in ("image", "container") else command[0],
            "argv": argv, "env": sorted(os.environ)})
    answers = behavior()
    if command == ["info", "--format", INFO_FORMAT]:
        sys.stdout.write(answers["info"])
        sys.exit(answers["info_exit"])
    if command[:-1] == ["image", "inspect", "--format", IMAGE_FORMAT, "--"]:
        sys.stdout.write(answers["image"])
        sys.exit(answers["image_exit"])
    if command[:-1] == ["rm", "--force", "--volumes", "--"]:
        box = BOXES / command[-1]
        if answers["rm_fail"] or not box.exists():
            sys.exit(1)
        pid = int(box.read_text() or "0")
        if pid > 0:
            try:
                os.killpg(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        box.unlink(missing_ok=True)
        sys.exit(0)
    if command[:-1] == ["container", "ls", "--all", "--quiet", "--filter"] and command[-1].startswith("name="):
        if answers["ls_fail"]:
            sys.exit(1)
        if (BOXES / command[-1][len("name="):]).exists():
            sys.stdout.write("0123456789ab\n")
        sys.exit(0)
    sys.exit(USAGE)


main()
