#!/usr/bin/python3 -I
"""External subprocess double for the native pipe and private file boundary."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import struct
import signal
import sys

SENTINEL = b"noko-media-apple-1\n"
HEAD = 65536
PROBES = {
    7: b"ffmpeg version fixture\n",
    8: b"ffprobe version fixture\n",
    9: b"... silencedetect x\n... scale x\n... fps x\n... format x\n... aresample x\n",
    10: b"A..... libmp3lame x\nV..... mjpeg x\nV..... rawvideo x\n",
    11: b"D wav x\nD mp3 x\nD flac x\nD ogg x\nD mov,mp4 x\nD matroska,webm x\nD aac x\n",
    12: b"Input:\n  file\n  pipe\nOutput:\n  pipe\n",
}


def event(home, kind, **fields):
    with (home / "apple-events.jsonl").open("a") as log:
        log.write(json.dumps(dict(kind=kind, **fields), sort_keys=True) + "\n")


def emit(fd, data):
    while data:
        count = os.write(fd, data)
        assert count > 0
        data = data[count:]


def frame(phase, nonce, payload=b""):
    body = bytes([phase]) + nonce + payload
    emit(5, struct.pack(">I", len(body)) + body)


def helper():
    assert len(sys.argv) == 1
    raw = sys.stdin.buffer.read(301)
    assert raw[:8] == b"\x00\x00\x01)NMA1"
    assert len(raw) == 301
    nonce = raw[8:24]
    hashes = [raw[i:i + 32] for i in range(24, 216, 32)]
    size, memory, cpus, pids, timeout, ms, op, out, err, at, duration, interval, noise, silence, width, samples = (
        struct.unpack(">QIIIIIBIIdddddII", raw[216:])
    )
    directory = Path(os.fsdecode(fcntl.fcntl(3, 50, bytes(1024)).split(b"\0", 1)[0]))
    home = directory.parents[2]
    assert directory.name == nonce.hex()
    assert directory.stat().st_mode & 0o777 == 0o700
    assert os.fstat(4).st_ino == (directory / "manifest").stat().st_ino
    for i, name in enumerate(("kernel", "init.ext4", "root.ext4", "input/input"), start=2):
        assert hashlib.sha256((directory / name).read_bytes()).digest() == hashes[i]
    assert (directory / "input").stat().st_mode & 0o777 == 0o555
    assert [p.name for p in (directory / "input").iterdir()] == ["input"]
    assert (directory / "input/input").stat().st_mode & 0o777 == 0o444
    content = (directory / "input/input").read_bytes()
    assert size == len(content)
    if op >= 6:
        assert content == SENTINEL
    else:
        assert size == 50029
        assert hashlib.sha256(content).hexdigest() == "f120c7206491673e0116a1188d6d9c3eb71bc3fb5f78b3bf9492d9e900138682"
    assert (memory, cpus, pids, timeout) == (1024, 2, 64, 600) and 0 < ms <= 600000
    event(home, "preparing", op=op, size=size, caps=[out, err], nonce=nonce.hex())
    overhead = 256 * 1048576
    settings = struct.pack(">QHHBBQHQH", memory * 1048576, cpus, pids, 0x7f, op,
                           memory * 1048576 + overhead, cpus, overhead, pids)
    mode = (home / "apple-fault").read_text().strip() if (home / "apple-fault").exists() else ""
    stale = b"\xff" * 16 if mode == "nonce" else nonce
    frame(1, stale, b"".join(hashes) + settings)
    if sys.stdin.buffer.read(17) != b"\x01" + nonce:
        return
    assert (directory / "manifest").read_bytes()[4] == 2
    event(home, "started", op=op, operands=[at, duration, interval, noise, silence, width, samples], pid=os.getpid())
    if mode == "lost":
        os._exit(19)
    if mode == "signal":
        os.kill(os.getpid(), signal.SIGKILL)
    if mode in {"cancel", "wedged"} and op < 6:
        (home / "runs" / "h-0000000000000001" / "cancel").touch(mode=0o600, exist_ok=False)
        if mode == "wedged":
            signal.pause()
        assert not sys.stdin.buffer.read(1)
        os.close(1)
        os.close(2)
        frame(2, nonce, b"\xff" * 4)
        frame(3, nonce)
        event(home, "stopped", op=op)
        return
    if mode == "cleanup":
        (directory / "unexpected").touch(mode=0o600)
    if mode == "swap":
        input_directory = directory / "input"
        input_directory.chmod(0o700)
        (input_directory / "input").unlink()
        (input_directory / "input").write_bytes(b"substituted")
        (input_directory / "input").chmod(0o444)
        input_directory.chmod(0o555)
        os._exit(19)
    error = b""
    if op == 6:
        report = b"NMM1" + struct.pack(">QQQQQ", memory * 1048576, 200000, 100000,
                                       pids - (mode == "nproc"), pids)
    elif op in PROBES:
        report = PROBES[op] if mode != "protocol" or op != 12 else b"Input:\nfile\npipe\nOutput:\nfile\n"
    elif op == 1:
        assert (out, err) == (HEAD, HEAD)
        report = b'{"streams":[{"codec_type":"audio"},{"codec_type":"video"}],"format":{"duration":"1.5"}}'
    elif op == 2:
        assert (interval, samples, out, err) == (10, 2, 544, HEAD)
        report = bytes(272)
    elif op == 3:
        assert (at, width, out, err) == (0, 2, 10000000, HEAD)
        frame_bytes = bytearray(115)
        frame_bytes[:6] = b"\xff\xd8\xff\xdb\x00C"
        frame_bytes[71:75] = b"\xff\xc4\x00\x14"
        frame_bytes[93:106] = b"\xff\xc0\x00\x0b\x08\x00\x02\x00\x02\x01\x01\x11\x00"
        frame_bytes[106:] = b"\xff\xda\x00\x08\x01\x01\x00\x00\x3f"
        report = bytes(frame_bytes) + b"\x00\x00\xff\xd9"
    elif op == 4:
        assert (noise, silence, out, err) == (-35, 0.4, 0, 4194304)
        report = b"" if mode != "overflow" else b"x"
        error = b"[silencedetect @ 0] silence_start: 0.4\n[silencedetect @ 0] silence_end: 0.6 | silence_duration: 0.2\n"
    elif op == 5:
        assert (at, duration, out, err) == (0, 1.5, 74536, HEAD)
        report = b"\xff\xf3\x64" + bytes(141)
    else:
        raise AssertionError(op)
    emit(1, report)
    emit(2, error)
    os.close(1)
    os.close(2)
    frame(2, nonce, bytes(4))
    if mode == "truncated":
        emit(5, b"\x00")
        return
    frame(3, nonce)
    if mode == "tail":
        emit(5, b"\x00")
    event(home, "stopped", op=op)


if Path(sys.argv[0]).name == "container":
    prefix = Path(os.environ["CONTAINER_INSTALL_ROOT"])
    assert Path(sys.argv[0]) == prefix / "libexec/container" and sys.argv[1:] == ["--version"]
    assert not sys.stdin.buffer.read(1)
    event(prefix.parent, "version", argv=sys.argv[1:])
    fault = prefix.parent / "apple-fault"
    if fault.exists() and fault.read_text().strip() in {"init-disappears", "root-disappears"}:
        if fault.read_text().strip() == "init-disappears":
            (prefix / "share" / "noko-media" / "init.ext4").unlink()
        else:
            next((prefix / "share" / "noko-media").glob("root-*.ext4")).unlink()
    print("container CLI version 1.8.0 (build: release, commit: 762220b)")
else:
    helper()
