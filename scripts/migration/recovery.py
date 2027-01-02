"""Reconcile incomplete local Riela streams without trusting a stale status."""
from collections import deque
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import time


def tail(log):
    # A killed writer can leave a partial UTF-8 codepoint or object at EOF.
    records = deque(maxlen=4)
    with log.open("rb") as stream:
        for raw in stream:
            try:
                item = json.loads(raw)
            except (UnicodeError, json.JSONDecodeError):
                if raw.endswith(b"\n"):
                    raise
                break
            if not isinstance(item, dict):
                raise ValueError("invalid Riela event")
            records.append(item)
    return list(records)


def identity(name, log):
    with log.open("rb") as stream:
        first = stream.readline()
    if not first:
        return None
    try:
        start = json.loads(first)
    except (UnicodeError, json.JSONDecodeError):
        if first.endswith(b"\n"):
            raise
        return None
    sid = start.get("sessionId")
    if not sid and start.get("type") != "session_started":
        return None
    if (start.get("workflowId") != name or start.get("type") != "session_started"
            or not isinstance(sid, str) or not re.fullmatch(re.escape(name)+r"-session-[0-9]+", sid)):
        raise ValueError("unbound Riela session")
    return sid


def inspect(name, sid):
    # Match RielaCLI SessionExecutionLockRegistry. The file persists after
    # exit. Only the advisory lock identifies a current owner.
    store = Path(".riela/sessions/runtime-records/execution-locks")
    try:
        fd = os.open(store / (sid + ".lock"), os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return "unknown", None
    with os.fdopen(fd, "rb") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return "owned", None
        try:
            result = subprocess.run(["riela", "session", "status", sid, "--output", "json"],
                                    capture_output=True, timeout=30, check=True)
            record = json.loads(result.stdout)
        except (subprocess.SubprocessError, OSError, ValueError):
            return "unknown", None
        if record.get("sessionId") != sid or record.get("workflowName") != name:
            raise ValueError("Riela status identity mismatch")
        return record.get("status"), record.get("currentStepId")


def reconcile(name, log, *, reaped):
    """Return a new entry step only after the original writer is gone."""
    sid = identity(name, log)
    if not sid:
        if reaped:
            return "no session started", "design-revision"
        raise SystemExit(f"cannot establish prior writer identity for {log}")
    delay = 5
    previous = None
    while True:
        status, step = inspect(name, sid)
        if status == "cancelled":
            raise SystemExit("cancelled")
        if status in ("failed", "completed", "created", "running"):
            # Even 'completed' cannot advance without a positive run_result.
            # A persisted running/created session with a free execution lock
            # can be left by a crash. Recheck after a quiet interval first.
            if status in ("failed", "completed") or previous == (status, step):
                return sid, ("design-revision" if step in (None, "design", "design-revision")
                             else "design-review")
        previous = (status, step)
        print("Waiting for session", sid, status, step, flush=True)
        time.sleep(delay)
        delay = min(60, delay * 2)
