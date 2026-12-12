---
name: noko-voice
description: Capture speech or list input devices.
---

# noko voice

## Usage

`noko voice devices` lists input devices. `noko voice listen --inbox DIR` captures utterances as WAV segments and emits JSON lines. Options: `--device UID`, `--threshold-db FLOAT` (-120 through 0), `--min-speech-ms N`, `--silence-ms N`, `--max-utterance-ms N` (positive), `--pre-roll-ms N`, `--retain-seconds N` (0 retains indefinitely), and `--voice-processing true|false` (default true). Capture requires macOS. Configure the optional helper using `tools.voice_helper_path` in `config.toml`.

Example: `noko voice listen --inbox /absolute/path/inbox --threshold-db -40`.

## Exit codes

`0` success; `1` unavailable or runtime failure; `2` invalid arguments or configuration.

Use `noko voice --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
