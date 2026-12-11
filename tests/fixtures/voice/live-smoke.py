#!/usr/bin/env python3
"""Opt-in, two-second macOS microphone smoke test for the packaged helper."""

import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import wave


def main():
    if os.environ.get("NOKO_LIVE_VOICE") != "1":
        print("SKIP: set NOKO_LIVE_VOICE=1 to grant microphone smoke-test consent")
        return 0
    if sys.platform != "darwin":
        print("SKIP: live microphone capture requires macOS")
        return 0

    root = Path(__file__).resolve().parents[3]
    binary = root / "target/release/noko"
    helper = root / "target/apple/noko-voice-capture"
    digest = helper.with_name(helper.name + ".sha256")
    for path in (binary, helper, digest):
        if not path.is_file():
            raise RuntimeError(f"missing build artifact: {path}")

    with tempfile.TemporaryDirectory(prefix="noko-live-voice-") as temp:
        temp_path = Path(temp).resolve()
        executable = temp_path / "noko"
        shutil.copy2(binary, executable)
        shutil.copy2(helper, temp_path / helper.name)
        shutil.copy2(digest, temp_path / digest.name)
        inbox = temp_path / "inbox"
        process = subprocess.Popen(
            [str(executable), "voice", "listen", "--inbox", str(inbox)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            time.sleep(2)
            if process.poll() is None:
                process.send_signal(signal.SIGINT)
            stdout, stderr = process.communicate(timeout=15)
        except BaseException:
            process.kill()
            process.communicate()
            raise
        if process.returncode != 0:
            raise RuntimeError(f"capture exited {process.returncode}: {stderr}")

        segments = [json.loads(line) for line in stdout.splitlines() if line.strip()]
        files = set(inbox.glob("*.wav")) if inbox.exists() else set()
        paths = set()
        for segment in segments:
            path = Path(segment["path"])
            if path.parent != inbox or path not in files:
                raise RuntimeError(f"unexpected segment path: {path}")
            if segment["durationMs"] <= 0 or not math.isfinite(segment["peakDb"]):
                raise RuntimeError(f"invalid segment metadata: {segment}")
            with wave.open(str(path), "rb") as recording:
                if (recording.getnchannels(), recording.getsampwidth(), recording.getframerate()) != (1, 2, 16000):
                    raise RuntimeError(f"invalid WAV format: {path}")
                if recording.getnframes() == 0:
                    raise RuntimeError(f"empty WAV: {path}")
            paths.add(path)
        if paths != files or len(paths) != len(segments):
            raise RuntimeError("WAV files and JSONL segments do not correspond")
        print(f"PASS: clean exit; validated {len(segments)} captured segment(s)")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
