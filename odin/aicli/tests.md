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

## Round 2 additions

- Package tests: stdin buffer allocation failure, a `#load` scan of the six
  production sources for forbidden direct imports, private/read-only option
  tables, and the detail line for `Unverified` with reason `None`.
- `check.py`: the stdin-wait signal case keeps stdin open and uses `wait()`;
  syntax errors with an open `--prompt-stdin` stdin; NUL on stdin; closed
  stdout on help and version; `provider_gone` checks the process group.
- Replay negative `promptLen`, `deadlineMs` and `exitCode` cases belong to the
  coordinator's `scripts/check-replay-mutation.py`.

## Run status

Round 1 (measured by others, Sonnet ran nothing): the coordinator's
`.raven/noko-aicli/gate.log` and Neon's `.raven/noko-aicli/review-test-aicli.log`
both ended with exit 0 (32 package tests, 29 `*_run` traces, 533 `check.py`
conditions in debug and speed).

Round 2 (measured by the coordinator's watcher, not by Sonnet, whose shell was
denied): `.raven/noko-aicli/co-check.log`, written 10:30:34 after the last
source edit, shows `odin check`, build, native tests (36 tests, all
successful), 29 `*_run` replays with leaks=0 bad_frees=0, the mutation script
(including rejected `invalid-promptLen`, `invalid-deadlineMs`,
`invalid-exitCode` and `mutated-launches`) and `check.py` with 571 conditions
and 0 failures, with no `*_FAILED` marker. This is the quick loop, not the full
`mise run test:aicli` gate, which the coordinator still owns. The `exit7` and
`blank` adapter messages stay asserted by exit code only.
