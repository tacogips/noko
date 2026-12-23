"""Isolated fixture worker that stands in for the noko-storage sibling.

run.py copies this file and wirelib.py next to a copied host and writes mode.json. The
worker speaks the real descriptor contract: request on 0, reply on 1, slug on 2, directory
on 3 and the grant channel on 4. It never touches the directory. Marker files in its own
directory give the test deterministic synchronisation points:
  spawned  the pid, written first
  started  written after the start frame was read
  replied  written after the reply was sent and stdout and stderr were closed
"""
import json
import os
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


def read_exact(fd, n):
    out = b""
    while len(out) < n:
        b = os.read(fd, n - len(out))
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
        b = os.read(fd, 65536)
        if not b:
            return out
        out += b


def write_all(fd, data):
    while data:
        n = os.write(fd, data)
        data = data[n:]


def main():
    mark("spawned", str(os.getpid()))
    if CFG.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    read_frame(4)
    req = w.parse_request(read_all(0))
    read_frame(4)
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
