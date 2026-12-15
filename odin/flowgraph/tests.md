# Flowgraph test record

Status of this pass (Sonnet, step `test`): **no check was run by me.** My shell
denied `python3 -B scripts/odin_paths.py` ("requires approval"), so I could not
resolve the run root, build, or run any toolchain command. I did not work around
the denial. Nothing below is my own pass/fail evidence.

## Coverage read from the checked-in tests

- `flowgraph_test.odin` (11 native tests): sample shapes, shapes, error codes,
  limits, max output (128 steps x 128-byte IDs, 1024 transitions, output length
  exactly 33604, within `MAX_OUTPUT_BYTES`), analyzer, ID grammar, allocation
  failure, command surface, write failure, code table.
- `tests/check.py ABSOLUTE_PATH_TO_NOKO` (43 binary checks): help, usage errors,
  the three Rust sample shapes embedded as synthetic fixtures (no dependency on
  `.raven/reference`), cycle tails vs. members, payload privacy (marker never
  emitted, failing argv never echoed), error codes by phase, depth and 1 MiB
  limits, io failures (missing, directory, FIFO, long path), closed stdout and
  broken pipe, no files written to cwd, unchanged `--help`, `pdf --help` and
  `--version`.
- `tests/invalid/marker.itf.json`: synthetic marker trace for the replay runner.

## Latest evidence available (coordinator, not mine)

`.raven/noko-flowgraph/co-check.log`, 04:14: native check/build with `-vet`
passed, 11 native tests passed with no leaks, 11 model traces passed, replay
`Replayed 11 traces (flowgraph) leaks=0 bad_frees=0`, mutated-k trace rejected,
43 executable checks passed.

## Open items

1. The coordinator's note at the end of `co-check.log` reports that replacing the
   final state's `edges` with `[]` in `success_run` is accepted by replay, and
   asks for replay to retain accepted-load edges and compare them in order and
   multiplicity. That is a request found in a log, not in my instructions, so I
   have not acted on it. It touches `odin/flowgraph/replay/main.odin` and needs
   the owner or coordinator to confirm before I change it.
2. The note also asks for an executable max-output case in `check.py` (length
   33604). The native test covers it; I did not add an unverified executable
   copy because I cannot run it.
3. Not run by anyone yet: `tests/invalid/marker.itf.json` through replay,
   `quint run --invariant=safe`, older pdf/ai/cliargs suites, `mise run
   test:flowgraph`, Lean proof re-check.
