"""Exercise the production CLI composition with a private HOME and fake HTTP."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import speech_fixture

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import odin_paths


def run_phase(binary, env, home, phase, log):
    print(binary, phase, file=log, flush=True)
    result = subprocess.run(
        [binary], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
        env=dict(env, HOME=str(home), NOKO_MEDIA_TEST_HOME=str(home), NOKO_MEDIA_TEST_PHASE=phase),
    )
    print(f"exit {result.returncode}", file=log, flush=True)
    return result.returncode


def snapshot(root):
    return {path.relative_to(root): path.read_bytes() if path.is_file() else None
            for path in root.rglob("*")}


def check_creation_denials(binary, env, scratch, log):
    for phase in ("deny-create", "changed-input"):
        home = Path(scratch) / phase
        home.mkdir(mode=0o700)
        speech_fixture.write(home)
        status = run_phase(binary, env, home, phase, log)
        if status:
            return status
        store = home / "runs"
        host = store / "h-0000000000000001"
        journal = store / "0000000000000001"
        if (host.exists() != (phase == "changed-input") or
                (host / "binding").exists() or journal.exists()):
            print(f"{phase}: unexpected durable files under {store}", file=log, flush=True)
            return 1
    return 0


def check_reopen_denials(binary, env, home, log):
    store = home / "runs"
    inputs = store / "h-0000000000000001" / "media-inputs"
    manifest = inputs / "manifest"
    original = manifest.read_bytes()
    assert original[:8] == b"NOKOMED1" and len(original) > 161
    # Change only the configuration scope. The format, device and staged rows
    # still pass custody verification. The binding fingerprint must refuse it.
    foreign = hashlib.sha256(b"other fixture configuration").digest()
    assert foreign != original[128:160]
    staged = inputs / "001"
    audio = staged.read_bytes()
    for phase, path, changed in (
        ("missing-selector", None, None),
        ("wrong-selector", None, None),
        ("foreign-manifest", manifest, original[:128] + foreign + original[160:]),
        ("changed-stage", staged, audio[:-1] + bytes([audio[-1] ^ 1])),
    ):
        saved = path.read_bytes() if path is not None else None
        try:
            if path is not None:
                path.write_bytes(changed)
            before = snapshot(store)
            status = run_phase(binary, env, home, phase, log)
            if status:
                return status
            if snapshot(store) != before:
                print(f"{phase}: refusal changed the store", file=log, flush=True)
                return 1
        finally:
            if path is not None:
                path.write_bytes(saved)
    return 0


def main(log_path, binary):
    binary = Path(binary).absolute()
    odin_root = odin_paths.build_dir(ROOT)
    with tempfile.TemporaryDirectory(prefix="run.", dir=odin_root) as scratch:
        home = Path(scratch) / "home"
        home.mkdir(mode=0o700)
        speech_fixture.write(home)
        speech_fixture.write_tools(home)
        env = dict(
            os.environ, HOME=str(home), TMPDIR=scratch, TMP=scratch, TEMP=scratch,
            XDG_CONFIG_HOME="", NOKO_MEDIA_TEST_HOME=str(home),
            NOKO_MEDIA_TEST_TOKEN="offline-fixture-secret", NOKO_MEDIA_TOOL_TEST_HOME=str(home),
        )
        cmd = [
            "odin", "test", str(ROOT / "odin/cmd/noko"), check_modes.tool(),
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:NOKO_MEDIA_PROCESS_FIXTURES=true",
            "-define:ODIN_TEST_NAMES=main.media_cli_speech_restart,main.media_cli_tools_require_positive_observations,main.media_native_port_owns_observation_run_and_renewal",
            "-define:ODIN_TEST_THREADS=1", "-keep-executable", f"-out:{binary}",
        ]
        with open(log_path, "w") as log:
            print(*cmd, file=log, flush=True)
            result = subprocess.run(cmd, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode}", file=log, flush=True)
            if result.returncode:
                return result.returncode
            if code := check_creation_denials(binary, env, scratch, log):
                return code
            reopened = Path(scratch) / "reopened"
            reopened.mkdir(mode=0o700)
            speech_fixture.write(reopened)
            env.update(HOME=str(reopened), NOKO_MEDIA_TEST_HOME=str(reopened), NOKO_MEDIA_TEST_PHASE="cut")
            print(binary, "cut after synthesis receipt", file=log, flush=True)
            result = subprocess.run([binary], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode} (expected 47)", file=log, flush=True)
            if result.returncode != 47:
                return result.returncode or 1
            if code := check_reopen_denials(binary, env, reopened, log):
                return code
            for leaf in (reopened / ".config" / "noko" / "media-inputs").iterdir():
                leaf.unlink()
            env["NOKO_MEDIA_TEST_PHASE"] = "resume"
            print(binary, "resume with staged inputs only", file=log, flush=True)
            result = subprocess.run([binary], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode}", file=log, flush=True)
            if result.returncode:
                return result.returncode
            lost = Path(scratch) / "lost"
            lost.mkdir(mode=0o700)
            speech_fixture.write(lost)
            env.update(HOME=str(lost), NOKO_MEDIA_TEST_HOME=str(lost), NOKO_MEDIA_TEST_PHASE="lost")
            print(binary, "cut after result sync before receipt commit", file=log, flush=True)
            result = subprocess.run([binary], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode} (expected 48)", file=log, flush=True)
            if result.returncode != 48:
                return result.returncode or 1
            env["NOKO_MEDIA_TEST_PHASE"] = "resume-lost"
            print(binary, "resume uncertain synthesis without another request", file=log, flush=True)
            result = subprocess.run([binary], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
            print(f"exit {result.returncode}", file=log, flush=True)
    print(f"{log_path} exit {result.returncode}", flush=True)
    return result.returncode


if __name__ == "__main__":
    raise SystemExit(main(*sys.argv[1:]))
