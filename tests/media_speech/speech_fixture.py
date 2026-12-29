"""Private fixture for the production media CLI composition test."""
import hashlib
import json
import struct
import sys
from pathlib import Path


def write(home):
    source = json.dumps({
        "format": "noko-plan-2",
        "id": "media-test",
        "entryStepId": "start",
        "nodes": [
            {"id": "start", "kind": "literal", "text": "ready"},
            {"id": "produce", "kind": "media",
             "media": {"op": "text-to-speech", "text": "fixture text"}},
            {"id": "consume", "kind": "media",
             "media": {"op": "speech-to-text", "fromNode": "produce"}},
            {"id": "staged", "kind": "media",
             "media": {"op": "speech-to-text", "attachmentIndex": 1}},
        ],
        "steps": [{"id": node, "nodeId": node} for node in ("start", "produce", "consume", "staged")],
        "transitions": [
            {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}
            for src, dst in (("start", "produce"), ("produce", "consume"), ("consume", "staged"))
        ],
    }, separators=(",", ":")).encode()
    (home / "plan.json").write_bytes(source)
    (home / "runs").mkdir(mode=0o700)
    (home / ".config").mkdir(mode=0o700)
    conf = home / ".config" / "noko"
    conf.mkdir(mode=0o700)
    inputs = conf / "media-inputs"
    inputs.mkdir(mode=0o700)
    rows = []
    for index in (0, 1):
        leaf = inputs / f"sample-{index}"
        leaf.touch(mode=0o600)
        wave = (
            b"RIFF" + struct.pack("<I", 38) + b"WAVEfmt " +
            struct.pack("<IHHIIHH", 16, 1, 1, 8000, 16000, 2, 16) +
            b"data" + struct.pack("<I", 2) + bytes([0, index])
        )
        leaf.write_bytes(wave)
        rows.append(
            f'{{node="staged", role="audio", index={index}, leaf="{leaf.name}", '
            f'size={len(wave)}, sha256="{hashlib.sha256(wave).hexdigest()}"}}'
        )
    config = conf / "config.toml"
    config.touch(mode=0o600)
    source_hash = hashlib.sha256(source).hexdigest()
    config.write_text(f'''[media.grants.fixture]
workflow = "media-test"
source_sha256 = "{source_hash}"
operations = ["text-to-speech", "speech-to-text"]
inputs = [{", ".join(rows)}]
transcription = "first"
synthesis = "second"

[media.speech.first]
enabled = true
direction = "transcription"
provider = "openai"
endpoint = "https://api.openai.com"
model = "{source_hash[:12]}"
credential = "NOKO_MEDIA_TEST_TOKEN"
credential_generation = 1

[media.speech.second]
enabled = true
direction = "synthesis"
provider = "openai"
endpoint = "https://api.openai.com"
model = "{source_hash[12:24]}"
voice = "fixture"
credential = "NOKO_MEDIA_TEST_TOKEN"
credential_generation = 1
''')


def write_tools(home):
    fixture = (Path(__file__).parent / "synthetic-av.mkv").read_bytes()
    digest = hashlib.sha256(fixture).hexdigest()
    assert len(fixture) == 50029 and digest == "f120c7206491673e0116a1188d6d9c3eb71bc3fb5f78b3bf9492d9e900138682"
    source = json.dumps({
        "format": "noko-plan-2", "id": "media-tools", "entryStepId": "start",
        "nodes": [
            {"id": "start", "kind": "literal", "text": "ready"},
            {"id": "video", "kind": "media",
             "media": {"op": "video-frames", "options": {"width": 2}}},
            {"id": "audio", "kind": "media", "media": {"op": "audio-segments"}},
        ],
        "steps": [{"id": node, "nodeId": node} for node in ("start", "video", "audio")],
        "transitions": [
            {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}
            for src, dst in (("start", "video"), ("video", "audio"))
        ],
    }, separators=(",", ":")).encode()
    (home / "tool-plan.json").write_bytes(source)
    conf = home / ".config" / "noko"
    leaf = conf / "media-inputs" / "original"
    leaf.touch(mode=0o600)
    leaf.write_bytes(fixture)
    registry = home / ".noko"
    registry.mkdir(mode=0o700)
    table = registry / "containers.toml"
    table.touch(mode=0o600)
    image = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    table.write_text(f'''[profiles.synthetic]
runtime = "apple-container"
image = "{image}"
runnerPath = "/trusted/libexec/container"
''')
    with (conf / "config.toml").open("a") as config:
        config.write(f'''
[media.grants.tools]
workflow = "media-tools"
source_sha256 = "{hashlib.sha256(source).hexdigest()}"
operations = ["video-frames", "audio-segments"]
inputs = [
    {{node="video", role="video", index=0, leaf="original", size={len(fixture)}, sha256="{digest}"}},
    {{node="audio", role="audio", index=0, leaf="original", size={len(fixture)}, sha256="{digest}"}}
]

[media.tools]
profile = "synthetic"

[sandbox.apple_container]
enabled = true
cli_path = "/trusted/libexec/container"
allowed_versions = ["1.2.3"]
''')


if __name__ == "__main__":
    home = Path(sys.argv[1])
    write(home)
    write_tools(home)
