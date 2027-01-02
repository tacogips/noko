# noko voice

Capture speech from a microphone to an inbox directory.

## Commands

```text
noko voice listen --inbox DIR [--device UID] [--threshold-db N] [--silence-ms N] [--max-utterance-ms N] [OPTIONS]
noko voice devices
```

## Examples

```sh
noko voice devices
```

## Notes

`listen` records audio and keeps it in the inbox, so start it only when the owner asks. It needs the
microphone permission of the system. `--voice-processing true|false` defaults to true.
See `noko voice --help`. Exit 0 success, 1 failure, 2 usage.
