"""Isolated fixture worker that stands in for the noko-storage sibling.

run.py copies this file and wirelib.py next to a copied host and writes mode.json. The
worker speaks the real descriptor contract: request on 0, reply on 1, slug on 2, directory
on 3 and the grant channel on 4. It never touches the directory. Marker files in its own
directory give the test deterministic synchronisation points:
  spawned  the pid, written first
  granted  written after the grant frame was read
  started  written after the start frame was read
  replied  written after the reply was sent and stdout and stderr were closed
  fds      with "scan", the open descriptors from 5 up to that number
  eof      written after the request reached end of stream
  timeout  written when "deadline_s" passed while a read was still waiting
Mode "early" writes its slug and exits without reading anything. Mode "early_success" reads
only the request metadata of a put, closes the request before its body is drained and
answers a matching success; start_seen is written if a start frame arrives anyway.
"""
import fcntl
import json
import errno
import os
import select
import signal
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import wirelib as w  # noqa: E402

CFG = json.load(open(os.path.join(HERE, "mode.json")))


def mark(name, text="1"):
    tmp = os.path.join(HERE, "." + name + ".tmp")
    with open(tmp, "w") as f:
        f.write(text)
    os.rename(tmp, os.path.join(HERE, name))


# The monotonic end of every protocol read when "deadline_s" is set. It is fixed once,
# so partial reads cannot restart it.
DEADLINE = None


class Late(Exception):
    pass


def read_some(fd, n):
    if DEADLINE is not None:
        left = DEADLINE - time.monotonic()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            raise Late
    return os.read(fd, n)


def read_exact(fd, n):
    out = b""
    while len(out) < n:
        b = read_some(fd, n - len(out))
        if not b:
            raise EOFError
        out += b
    return out


def read_frame(fd):
    head = read_exact(fd, 4)
    return head + read_exact(fd, int.from_bytes(head, "big"))


def read_all(fd):
    out = b""
    while True:
        b = read_some(fd, 65536)
        if not b:
            return out
        out += b


def write_all(fd, data):
    while data:
        n = os.write(fd, data)
        data = data[n:]


def read_metadata(fd):
    """The request up to its payload, which stays unread."""
    head = read_exact(fd, 4 + 2 + 8 + 8 + 8 + 1 + 4 + 4)
    attempt, generation = (int.from_bytes(head[at:at + 8], "big") for at in (6, 22))
    verb = w.VERBS[head[30]]
    length = int.from_bytes(head[31:35], "big")
    texts = [read_exact(fd, int.from_bytes(read_exact(fd, 2), "big")).decode() for _ in range(3)]
    return {"attempt": attempt, "generation": generation, "verb": verb, "length": length, "name": texts[1]}


def open_descriptors(limit):
    """Every open descriptor above the five slots."""
    found = []
    for fd in range(5, limit):
        try:
            fcntl.fcntl(fd, fcntl.F_GETFD)
        except OSError as error:
            if error.errno != errno.EBADF:
                raise
            continue
        found.append(fd)
    return found


def main():
    global DEADLINE
    if "deadline_s" in CFG:
        DEADLINE = time.monotonic() + CFG["deadline_s"]
    if "scan" in CFG:
        # Before this worker opens anything of its own.
        mark("fds", json.dumps(open_descriptors(CFG["scan"])))
    mark("spawned", str(os.getpid()))
    if CFG.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if CFG["mode"] == "early":
        os.write(2, CFG["text"].encode())
        return 1
    if CFG["mode"] == "early_success":
        read_frame(4)
        req = read_metadata(0)
        os.close(0)
        # A start cannot be due: the host still holds most of the body.
        if select.select([4], [], [], 0.5)[0] and os.read(4, 1):
            mark("start_seen")
        write_all(1, w.reply(req["attempt"], req["generation"], req["verb"], req["name"],
                             size=req["length"], etag="e1"))
        return 0
    try:
        read_frame(4)
        mark("granted")
        raw = read_all(0)
        mark("eof")
        req = w.parse_request(raw)
        read_frame(4)
    except Late:
        # Never taken for the end of the request.
        mark("timeout")
        return 9
    mark("started")
    mode = CFG["mode"]
    if mode == "hang":
        time.sleep(600)
        return 1
    if mode == "slug":
        os.write(2, CFG["text"].encode())
        return CFG.get("exit", 1)
    if mode == "silent":
        return CFG.get("exit", 1)
    if mode == "flood":
        try:
            for _ in range(48):
                os.write(1, b"\0" * 65536)
        except OSError:
            pass
        return 0
    # mode "reply": echo the request binding, then apply the configured mutations.
    size = req["length"] if CFG.get("size") == "request" else CFG.get("size", 0)
    data = bytes.fromhex(CFG.get("data", ""))
    out = w.reply(
        req["attempt"] + CFG.get("attempt_add", 0),
        req["generation"] + CFG.get("gen_add", 0),
        CFG.get("verb", req["verb"]),
        CFG.get("target", req["name"]),
        status=CFG.get("status", 0),
        cause=CFG.get("cause", 0),
        size=size,
        etag=CFG.get("etag", "e1"),
        data=data,
        entries=[tuple(e) for e in CFG.get("entries", [])],
        nxt=CFG.get("next", ""),
    )
    if "raw" in CFG:
        out = bytes.fromhex(CFG["raw"])
    if "truncate" in CFG:
        out = out[:CFG["truncate"]]
    out += bytes.fromhex(CFG.get("trailing", ""))
    if CFG.get("stderr"):
        os.write(2, CFG["stderr"].encode())
    write_all(1, out)
    if "late" in CFG:
        os.close(1)
        os.close(2)
        mark("replied")
        time.sleep(CFG["late"])
    return CFG.get("exit", 0)


if __name__ == "__main__":
    try:
        code = main()
    except BrokenPipeError:
        code = 1
    sys.exit(code)
