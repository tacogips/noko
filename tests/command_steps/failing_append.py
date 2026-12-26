#!/usr/bin/env python3
"""Runs a fixture script with the append to one of its ledgers failing.

    failing_append.py MODE NAME LOG SCRIPT [ARGS...]

MODE is zero, short, raise, close, none or encode. Only descriptors opened for a file
called NAME are changed. LOG gets one line per write and close of such a
descriptor, so a check can require one of each. In mode close the whole append
succeeds and its close reports a failure.

In mode encode the serialization of the agent's {"bytes": N} record, or of a
launch record with a "role", fails
instead, and LOG also gets one line per such open."""
import json
import os
import runpy
import sys

mode, name, log, script = sys.argv[1:5]
real_open, real_write, real_close = os.open, os.write, os.close
real_dumps = json.dumps
ledger = set()


def note(word):
    fd = real_open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    real_write(fd, (word + "\n").encode())
    real_close(fd)


def opened(path, *args, **keywords):
    fd = real_open(path, *args, **keywords)
    if os.path.basename(os.fsdecode(path)) == name:
        ledger.add(fd)
        if mode == "encode":
            note("open")
    return fd


def dumps(value, *args, **keywords):
    if type(value) is dict and (set(value) == {"bytes"} or "role" in value):
        note("encode")
        raise MemoryError("injected encoding failure")
    return real_dumps(value, *args, **keywords)


def write(fd, data):
    if fd not in ledger:
        return real_write(fd, data)
    note("write")
    if mode == "raise":
        raise OSError("injected append failure")
    if mode == "zero":
        return 0
    return real_write(fd, data[:len(data) // 2] if mode == "short" else data)


def close(fd):
    if fd in ledger:
        ledger.discard(fd)
        note("close")
        if mode == "close":
            real_close(fd)
            raise OSError("injected close failure")
    real_close(fd)


os.open, os.write, os.close = opened, write, close
if mode == "encode":
    json.dumps = dumps
sys.argv = [script, *sys.argv[5:]]
runpy.run_path(script, run_name="__main__")
