"""Test-only launcher of the host: takes every free descriptor through TOP with an
inheritable /dev/null, then becomes the host. The host's own pipes and lifts then lie
above TOP, so only a spawn that closes by default keeps them from the worker.

usage: python3 -IB fill_exec.py DIR_FD GRANT_FD TOP LIMIT RECORD ENV_JSON HOST [ARG...]

Exits without running the host when the setup cannot be completed.
"""
import fcntl
import json
import os
import resource
import signal
import sys


def inheritable(fd):
    """False for a closed or a close-on-exec descriptor."""
    try:
        return not fcntl.fcntl(fd, fcntl.F_GETFD) & fcntl.FD_CLOEXEC
    except OSError:
        return False


def main():
    keep = (int(sys.argv[1]), int(sys.argv[2]))
    top, limit = int(sys.argv[3]), int(sys.argv[4])
    record, env, host = sys.argv[5], json.loads(sys.argv[6]), sys.argv[7:]
    if not all(3 <= fd < 256 and inheritable(fd) for fd in keep) or top + 64 > limit:
        sys.exit("fill_exec: unusable inputs")
    # Only this process and its children see the raised limit. It leaves room above
    # TOP for the host's pipes and lifted descriptors.
    resource.setrlimit(resource.RLIMIT_NOFILE, (limit, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
    base = os.open(os.devnull, os.O_RDONLY)
    os.set_inheritable(base, True)
    for fd in range(3, top + 1):
        if not inheritable(fd):
            os.dup2(base, fd, inheritable=True)
    if not all(inheritable(fd) for fd in range(3, top + 1)):
        sys.exit("fill_exec: a descriptor was not filled")
    # Every number through TOP is taken, so this opens above it and closing it
    # leaves no low hole.
    out = os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(out, json.dumps({"low": 3, "high": top, "inputs": list(keep), "above": out > top}).encode())
    os.close(out)
    # Python ignores these; an ignored signal would survive into the host.
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    signal.signal(signal.SIGXFSZ, signal.SIG_DFL)
    os.execve(host[0], host, env)


if __name__ == "__main__":
    main()
