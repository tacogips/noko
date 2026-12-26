#!/usr/bin/env python3
"""The program a test plan runs. It appends one line per start to LOG and then
does exactly what its arguments say. It reads no file but its own standard
input and writes only LOG and the files named beside it. `sleep` and
`stubborn` end early once LOG.stop exists: the check that started the run asks
them to end that way and never signals their numbers.

    recorder.py LOG [say TEXT | err TEXT | exit N | sleep SECONDS | stubborn PIDS
                     | secret NAME | signal N]...
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import time

log, actions = sys.argv[1], sys.argv[2:]
data = sys.stdin.buffer.read()
# The grandchild of `stubborn` waits by the same rule.
LINGER = ("import os, sys, time\n"
          "end = time.monotonic() + float(sys.argv[2])\n"
          "while not os.path.exists(sys.argv[1]) and time.monotonic() < end:\n"
          "    time.sleep(0.05)\n")


def linger(seconds):
    end = time.monotonic() + seconds
    while not os.path.exists(log + ".stop") and time.monotonic() < end:
        time.sleep(min(0.05, max(0.0, end - time.monotonic())))


with open(log, "a") as out:
    out.write(json.dumps({"argv": actions, "cwd": os.getcwd(), "pid": os.getpid(), "group": os.getpgrp(),
                          "stdin": hashlib.sha256(data).hexdigest()}) + "\n")
code = 0
i = 0
while i < len(actions):
    verb, value = actions[i], actions[i + 1]
    i += 2
    if verb == "say":
        print(value, flush=True)
    elif verb == "err":
        print(value, file=sys.stderr, flush=True)
    elif verb == "exit":
        code = int(value)
    elif verb == "sleep":
        linger(float(value))
    elif verb == "secret":
        print("value=" + os.environ[value], flush=True)
    elif verb == "signal":
        os.kill(os.getpid(), int(value))
        time.sleep(5)
    elif verb == "stubborn":
        # Ignores TERM, with a grandchild that does too and holds stdout.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen([sys.executable, "-c", LINGER, log + ".stop", "120"])
        with open(value + ".part", "w") as out:
            out.write("%d %d %d" % (os.getpid(), child.pid, os.getpgrp()))
        os.rename(value + ".part", value)
        linger(120)
    else:
        sys.exit("unknown action " + verb)
sys.exit(code)
