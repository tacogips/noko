"""Use the actual workflow runner, status reader and a resizable macOS pty."""
import fcntl
import json
import os
import pty
import select
import struct
import subprocess
import sys
import termios
import time
from pathlib import Path

exe, store = sys.argv[1:]
for level in (["--help"], ["-h"]):
    index = subprocess.check_output([exe, *level])
    assert index.startswith(b"noko: shipped operations")
    assert index.count(b"noko.tui.status") == 1
    assert b"noko tui --store ROOT --run-id N" in index
for level in (["ai", "--help"], ["ai", "run", "--help"]):
    narrow = subprocess.check_output([exe, *level])
    assert narrow.startswith(b"noko ai run:") and b"noko tui --help" not in narrow
assert b"--run-id" in subprocess.check_output([exe, "tui", "--help"])
Path(store).mkdir(mode=0o700)
args = ['--store', store, '--run-id', '1']
cmd = [exe, 'tui', *args]
status = [exe, 'workflow', 'status', *args]
subprocess.check_output([exe, 'workflow', 'run', *args, 'examples/workflows/fanout.json'])
before = subprocess.check_output(status)
run = json.loads(before)
plain = subprocess.check_output(cmd)
assert b'\x1b' not in plain and b'Succeeded' in plain
assert f"Run 1   revision {run['revision']}".encode() in plain
assert plain.count(b'Attempt ') == len(run['receipts']) == 4
assert subprocess.run(cmd[:-1]+['01'], capture_output=True).returncode == 2


def exercise(exit_key):
    master, slave = pty.openpty()
    saved = termios.tcgetattr(slave)

    def resize(rows, cols):
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))

    def until(marker):
        data = b''
        limit = time.monotonic() + 6
        while marker not in data:
            ready, _, _ = select.select([master], [], [], max(0, limit-time.monotonic()))
            assert ready, (marker, data[-500:])
            data += os.read(master, 65536)
        return data

    resize(5, 70)
    proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=subprocess.PIPE)
    try:
        assert b'\x1b[?1049h' in until(b'q quit')
        os.write(master, b'jjj')
        until(b'Attempt 4')
        os.write(master, b'kkkr')
        until(b'Attempt 1')
        resize(1, 8)
        until(b'Noko')
        resize(12, 80)
        until(b'Attempt 4')
        os.write(master, exit_key)
        until(b'\x1b[?1049l')
        assert proc.wait(timeout=5) == 0, proc.stderr.read()
        assert termios.tcgetattr(slave) == saved, (saved, termios.tcgetattr(slave))
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stderr.close()
        os.close(master)
        os.close(slave)


for key in (b'q', b'\x03'):
    exercise(key)
assert subprocess.check_output(status) == before
print('Neko snapshot, scroll, refresh, resize, quit, Ctrl-C and unchanged status passed')
