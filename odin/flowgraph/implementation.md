# flowgraph implementation notes

Implements the approved `design.md` (`design-review.md` first line `APPROVED`)
against `proofs/Flowgraph.lean`. Neither file nor the proof was edited. No
contract changed. Implemented by Sonnet 5.5 in Riela session
`noko-flowgraph-session-17`.

My shell refused every toolchain call, so I ran nothing myself. All results
below come from the coordinator's `.raven/noko-flowgraph/co-check.log`,
read at 2026-12-15 04:14 after my last edit.

## Files

| File | Role |
| --- | --- |
| `types.odin` | caps, 16 `Code`s, exit table, help text, `valid_id` (pure) |
| `analyzer.odin` | `Analyzer` init/load/pivot/report, Warshall in place (pure) |
| `scan.odin` | Phase 2 strict JSON scan, fixed 64-entry stack; string decode helpers (pure) |
| `project.odin` | Phase 3 projection and Phase 4 checks over a caller `Workspace` (pure) |
| `render.odin` | bounded writer, result line, `inspect_bytes` pipeline |
| `run.odin` | `Host`, `route`, `execute`: the only effect sequence |
| `host_darwin.odin` | libc open/fstat/read/write, SIGPIPE ignore, `process_main` |
| `flowgraph_test.odin` | package tests |
| `flowgraph.qnt` | model: invariant `safe`, 11 named `*_run` traces incl. `success_run` |
| `replay/main.odin` | ITF replay importing `../../../vendor/raven/quint-odin` |
| `tests/check.py` | executable tests through the binary |
| `tests/invalid/marker.itf.json` | decode-fault trace carrying a synthetic marker |
| `../cmd/noko/main.odin` | `workflow` routed before `pdf` and `ai` (4 lines) |

The package imports only `base`/`core`. It does not import `pdfcli`, `aicli`,
`adapter` or Miko.

## Decisions inside the contract

1. **Strings as spans.** Decoded IDs are stored as `(offset, len)` into one
   arena of `len(snapshot)` bytes. A decoded string never exceeds its encoded
   form, so the arena fits all of them and no per-ID slot or overflow flag is
   needed. Synthesized steps reuse the node's span. Keys decode into an
   11-byte stack scratch; a longer key is unlisted.
2. **Allocations.** `inspect_bytes` makes four checked allocations from the
   supplied allocator: workspace, arena, 36,864-byte output, analyzer. It
   frees all but the output on every return and returns the whole output
   allocation (`out`, with length `n`), so the caller frees the exact
   allocation. The host's snapshot buffer is always 1 MiB + 1 bytes,
   independent of file metadata, and freed through `Snapshot.backing`.
3. **No recursion.** Phase 2 is an explicit state machine. Phase 3 is five
   procedures for the fixed shapes (root, array, node/step/transition,
   target). Opaque values go through an iterative `skip_value`.
4. **Check order.** Limit is tested before the element type for array
   overflow. `extends` and inline step `transitions` are rejected the moment
   the key is seen, before the duplicate-key test. All `invalid_id` checks
   precede the duplicate, missing-node and transition checks, as designed.
5. **Host.** Symlinks are followed (the design lists no `O_NOFOLLOW`). The
   libc `open$NOCANCEL`/`fstat` bindings follow `pdfcli`. A write failure on
   help or result attempts `write_failed` once on stderr and exits 1 even if
   that fails.
6. **Replay.** The replay builds a fixed array of edges from decoded inputs
   and calls the production `analyzer_init/load/pivot/report`. Expected
   values are decoded separately and only compared. Integers are range
   checked against the model alphabet (at most 4 vertices, 4 edges), and an
   unknown phase is a fixed-message decode fault, so no trace text is echoed.
   The random model uses at most 3 edges; `tails_run` uses 4.

## Evidence (coordinator log, 2026-12-15 04:14)

Executable results, model coverage and proof scope are separate.

- **Native.** `odin check` and the `noko` build with
  `-vet -vet-packages:main,flowgraph` passed. `odin test` ran 11 tests,
  all successful, with memory tracking and no leak report. They cover the
  three sample shapes, shapes (isolated entry, non-first entry, shared node,
  parallel edges, self-loop, diamond, tails plus disconnected cycle,
  escaped and reordered keys), every error code, depth/ID/array/byte caps at
  and one over, the 33,604-byte maximal output, injected allocation failure
  at each of the four allocations, scripted read/write failures and the
  exact help, usage and secret-non-leak behaviour.
- **Model.** Quint parsed and the 11 `*_run` traces passed
  (`quint test --match '_run$' --seed=12345`). Coverage: runs only; I did
  not see an exhaustive `quint run --invariant=safe` result in this log,
  so `safe` is checked on the named runs only.
  Out of model scope: more than 4 vertices, the 128/1024 caps, negative
  inputs, JSON, rendering and I/O.
- **Replay.** `Replayed 11 traces (flowgraph) leaks=0 bad_frees=0`. The
  mutation check `check-replay-mutation.py` rejected `mutated-k.itf.json`
  (state `k` changed to 0 on `success_run`).
- **Executable.** `tests/check.py`: 43 checks passed against the real
  binary. It covers help, usage, the three samples, tails, payload
  non-leak, error codes, 1 MiB at and one over the cap, missing file,
  directory, over-long path, FIFO, symlink, closed stdout, broken pipe,
  no files written, and unchanged top-level, `pdf` and `--version` output.
- **Not run.** `tests/invalid/marker.itf.json` (the log's replay step does
  not use it; run `replay tests/invalid/marker.itf.json` and expect
  `DECODE` without the marker). The older pdf/ai/cliargs suites, the
  dependency checks (`mise run test:flowgraph`), `quint run
  --invariant=safe` simulation and `raven lean prove` were not run by me.
- **Proofs.** Lean proof scope is unchanged and covers the mathematical
  analyzer, exit partition, ID safety and output bound only. It does not
  cover this Odin code, parsing, memory or I/O; the model and replay are the
  link between them for the analyzer.
