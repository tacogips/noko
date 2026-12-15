# odin/aicli tests

Everything runs offline. No network, real provider, credential or private
environment value is used. Generated files live under `.raven/noko-aicli/`.

## Layers

| Layer | Where | What it covers |
| --- | --- | --- |
| Model | `aicli.qnt` (`safe`, `*_run`) | consent, stdin, launch count, exit and stdout transitions |
| Replay | `replay/main.odin` | each trace row is decoded, production `decide` and machine procedures are run, every observable is compared with the production value |
| Package | `aicli_test.odin` | `execute` driven through a scripted `Host`: bounds (1 MiB prompt), cancellation, timeout, failures, terminal evidence, output only on verified success |
| Executable | `tests/check.py` | the real binary, adapter and Miko driver against `tests/provider.py` |
| Invalid traces | `tests/invalid/` | traces the replay must reject with a fixed message and exit 1, without echoing trace text |

## check.py

Run as `python odin/aicli/tests/check.py /absolute/path/to/noko`.

- Standard library only. Each run uses a `tempfile.mkdtemp` directory under
  `.raven/noko-aicli/`, so reused PIDs cannot collide.
- Parent environment holds canaries (`ANTHROPIC_API_KEY`,
  `CLAUDE_CODE_OAUTH_TOKEN`, `NOKO_AUTHORIZE_LAUNCH` with a unique sentry value).
  The child may see only `HOME`, `PATH` and interpreter-added names
  (`__CF_USER_TEXT_ENCODING` on macOS). Consent can never come from the
  environment or the prompt text.
- Help, version and syntax errors run with stdin held open and a kill timer, so
  waiting for stdin or launching is detected.
- Provider launches are counted from the provider log. Every failure case must
  show exactly one launch and a process group that is gone afterwards.
- The stdin-deadline case uses `proc.wait()` and not `communicate()`, which would
  close stdin and turn the wait into an empty prompt.
- Signals (INT, TERM, HUP) during a stalled and a TERM-ignoring provider, and
  during the stdin wait, must give exit 130, no output and no orphan.

## Replay hardening

`decode_expected` validates each expected enum name against the production enum
and rejects negative numbers. `decode_action` rejects negative `bytes`, `budget`
and `elapsed` before any `u64` cast. Messages are fixed strings. The
`tests/invalid/marker.itf.json` regression holds the reported marker leak.

## Not yet run

The shell was denied in this session, so none of the following has been run
here: `mise run test:aicli` (compile, prove, replay, package tests, `check.py`
in debug and speed). The coordinator's scratch runs showed 32 native tests and
15 output cases passing with the `host_write` fix, and five `check.py` failures
that are addressed above. Unconfirmed: the `exit7` and `blank` adapter messages
(asserted by exit code only).
