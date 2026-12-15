APPROVED

# Design review: `odin/flowgraph/design.md` (`noko workflow inspect FILE`)

Independent design review and Lean proof authoring for `odin/flowgraph`
(Riela session `noko-flowgraph-session-17`). No production code, Quint model,
replay harness or tests were written; no delegation or external operations were
performed.

## Rationale

With defects D1–D8 repaired in place in `odin/flowgraph/design.md`, the contract
meets every task requirement with bounded resources, deterministic outputs, and
unobtrusive integration into `noko`:

- **Scope and topology semantics:** Single read-only structural JSON operation
  `noko workflow inspect FILE` plus `noko workflow --help`, explicitly
  distinguishing local topology inspection from executability validation. No
  GraphQL, HTTP, credentials, SQLite, inheritance resolution, plugin binding or
  node execution.
- **Sample compatibility:** Supports all three legacy Rust sample shapes
  (`linear` with explicit `steps`, `branch` with inferred `steps` and
  conditional local transitions, `convergence` with inferred `steps`, loops and
  ignored root `loop` metadata) and matches all three verified golden outputs.
- **Unobtrusive CLI integration:** Exact `argv[1] == "workflow"` dispatch before
  `pdf` in `odin/cmd/noko/main.odin` preserves all existing `pdf`, `ai`,
  `--version`, `--help`, and `DISCOVERY` suffix bytes checked by
  `odin/pdfcli/tests/check.py` and `odin/aicli/tests/check.py`.
- **Safety and bounds:** Bounded file read (1 MiB, never sized from `st_size`,
  regular-file check via `fstat` after nonblocking open), two-pass strict
  UTF-8 JSON validation (depth 64) before projection, per-context duplicate
  recognized key rejection, explicit rejection of unsupported routing
  (`extends`, inline step `transitions`, non-`local` target `kind`), no payload
  retention or argv/payload emission, fixed 36 KiB output buffer strictly above
  the proven 33,604-byte worst case, and an iterative `O(n^3)` Warshall analyzer
  (`n <= 128`, `transitions <= 1024`).

## Verification evidence

| Item | Value |
| --- | --- |
| Command | `MISE_JOBS=2 nice -n 10 mise exec -- .raven/raven lean prove odin/flowgraph/proofs/Flowgraph.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`) |
| Complete log | `.raven/noko-flowgraph/design-review-prove.log` |
| Exit status | `0` |
| Proof file SHA-256 | `2d5d55854bd0ff92ddcf6caf786b1b45df364fee99ef4112499e5ae822b742ad  odin/flowgraph/proofs/Flowgraph.lean` |
| Design file SHA-256 | `786246555393bdfe88c139b9702f0442f9a0a7a67a55e43e91494041a3c6c01f  odin/flowgraph/design.md` |
| Axiom audit | `axiom audit ok: odin/flowgraph/proofs/Flowgraph.lean (410 declarations, 200 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | `grep -nwE 'sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial' odin/flowgraph/proofs/Flowgraph.lean` matches only the header comment on line 24. |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; changes no theorem or proof obligation). |

## Repository and legacy sources checked

- `.raven/reference/crates/core/noko-workflow/src/model/{authored.rs,ids.rs,transition.rs}`:
  Confirmed exact ID grammar (`valid_component`: length `1..=128`, ASCII
  alphanumeric start, `[A-Za-z0-9._-]` body, no `..`), absent-`steps` synthesis
  from `nodes` only, `TransitionTarget` kinds (`local`, `crossWorkflow`,
  `dynamicWorkflow`, `fanout`), step-inline `transitions`, and `extends`
  (including Riela derived docs that omit `id`/`nodes` in `inherit/riela.rs`).
- `.raven/reference/crates/core/noko-workflow/src/{json_decode.rs,validate.rs,validate/authored.rs}`:
  Confirmed duplicate-key rejection, explicit-null rejection, and `entryStepId`
  validation against materialized steps.
- `.raven/reference/src/commands/workflow/{inspect.rs,validate.rs}` and
  `.raven/reference/crates/tooling/noko-formal-harness/src/adapters/core/workflow_graph.rs`:
  Confirmed legacy command separation of structural vs executable validation and
  declaration-order transition handling.
- `.raven/reference/examples/{linear,branch,convergence}/workflow.json`:
  Hand-verified all three golden JSON outputs in `design.md`.
- `odin/cmd/noko/main.odin`, `odin/pdfcli/{host_darwin.odin,run.odin,machine.odin,tests/check.py}`,
  `odin/cliargs/cliargs.odin`, `odin/aicli/tests/check.py`:
  Confirmed `DISCOVERY` suffix assertions (must stay unchanged), `SIGPIPE`
  ignore pattern in `process_main`, `EINTR`/`EAGAIN` write loop, and
  `fstat`/`O_NONBLOCK` regular-file checks on macOS.

## Corrections made in place to `odin/flowgraph/design.md`

- **D1 — Output line buffer overflow bug (32 KiB -> 36 KiB).**
  The original design claimed a 32 KiB (32,768-byte) buffer sufficed for two
  128-element lists of 128-byte IDs. Exact byte accounting shows the worst-case
  valid graph (128 steps, 1,024 transitions, 128-byte IDs, 127 unreachable IDs,
  128 cyclic IDs) renders `73 + 128 + (127 * 130 + 126) + (128 * 130 + 127) =
  33,604` bytes, overflowing 32 KiB by 836 bytes. Updated `design.md` to
  require `MAX_OUTPUT_BYTES = 36,864` (36 KiB) and added a worst-case 128-step
  test requirement. Both the exact bound (`<= 33,604 < 36,864`) and the 33,604
  witness exceeding 32 KiB are proved in `Flowgraph.lean`.
- **D2 — `SIGPIPE` ignore and `--help` write-failure semantics.**
  Specified that `process_main` ignores `SIGPIPE` on macOS (matching `pdfcli`
  and `aicli`) and loops over `EINTR`/`EAGAIN` on writes, and clarified that
  stdout failure on either `--help` or `inspect` results attempts
  `noko: workflow: write_failed\n` once on stderr and exits 1. Added the
  complete explicit list of all 16 lowercase error codes.
- **D3 — Phase 2 vs Phase 3 strict two-pass ordering.**
  Eliminated single-pass interleaving ambiguity by requiring Phase 2 (strict
  UTF-8 JSON grammar and depth-64 check with a fixed 64-entry stack and zero
  dynamic allocation) to complete over the entire snapshot before Phase 3
  begins, guaranteeing malformed or over-depth skipped payloads always produce
  Phase 2 errors before any Phase 3 error.
- **D4 — `entryStepId` type-error contradiction (`schema` vs `invalid_entry`).**
  Resolved conflict between Phase 3 rejecting wrong shapes/nulls as `schema`
  and Phase 4 diagnosing bad `entryStepId` (including `null`) as
  `invalid_entry`. Phase 3 now captures string `entryStepId` or skips
  non-string values (recording an invalid entry type for Phase 4), while
  duplicate `entryStepId` keys still fail with `duplicate_key` in Phase 3.
- **D5 — Phase 3 structural edge cases.**
  Explicitly specified: non-object root, elements, or `target` give `schema`;
  empty `steps: []` and `steps: null` give `schema` (only absent `steps`
  synthesizes from `nodes`); `extends` on Root (including Riela derived docs
  without `nodes`) and inline `transitions` on Step reject immediately as
  `unsupported` for any JSON value; Target close checks run in exact order
  missing `kind` (`schema`) -> `kind != "local"` (`unsupported`) -> missing
  `toStepId` (`schema`); duplicate-key tracking applies to recognized
  structural keys only while unlisted/skipped objects are syntax- and
  depth-checked in Phase 2 without retaining keys.
- **D6 — Phase 4 resolution order and bounded string scratch.**
  Clarified per-transition endpoint resolution order (`fromStepId` ->
  `missing_source`, then `toStepId` -> `missing_target`, per transition in
  declaration order) and bounded scratch sizing (11-byte stack scratch for
  recognized keys; snapshot-bounded scratch or 128-byte slots with overflow
  flag for recognized IDs).
- **D7 — Phase 1 macOS open/read boundary details.**
  Added explicit `MAX_PATH_BYTES = 4,096` check before `open` (`io`),
  `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC`, `EINTR` retry on
  `open`/`fstat`/`read`, and `S_IFMT == S_IFREG` verification.
- **D8 — Pure 3-phase analyzer state machine contract.**
  Specified exact `Phase` (`Empty`, `Running`, `Done`) and guards for `init`,
  `load`, `pivot`, and `report` so the Lean model, Quint specification, Odin
  production code, and typed ITF replay share one unambiguous transition
  contract.

## Theorem coverage (`odin/flowgraph/proofs/Flowgraph.lean`, namespace `Flowgraph`)

1. **Positive-length bounded walks and Warshall recurrence:**
   - `hasEdge_true_iff`, `walkEdges_concat`, `walkEdges_split`,
     `list_split_first`, `list_split_last`, `walkEdges_internal_lt`
   - `hasBoundedWalk_zero_iff`, `hasBoundedWalk_succ_iff`,
     `hasBoundedWalk_n_iff_hasWalk`
   - `warshall_base_iff` (base matrix equals exact local edge relation, no
     identity seeding)
   - `warshall_iff_boundedWalk` (exact equivalence after `k` pivots to
     positive-length walks with internal vertices `< k`)
   - `warshall_n_iff_hasWalk` (at `k = n` under `ValidEdges`, exact
     equivalence to unrestricted positive-length walks)
   - `parallel_edge_preserves_warshall` (duplicate/parallel edges preserve
     reachability)
2. **Pivot invariance and in-place row-major sweep equivalence:**
   - `warshallStep_pivot_row`, `warshallStep_pivot_col`
   - `updateCell_pivot_row`, `updateCell_pivot_col`,
     `sweepRow_pivot_row`, `sweepRow_pivot_col`, `sweepRow_spec`,
     `sweepMatrix_pivot_row`, `sweepMatrix_pivot_col`, `sweepMatrix_spec`
   - `sweepMatrix_eq_warshallStep` (sequential row-major in-place cell updates
     produce the exact pure pivot matrix on `0..<n × 0..<n`)
   - `warshallInPlace_eq_warshall` (full in-place loop equals pure Warshall
     for all `k <= n`)
3. **Report predicates, cycle tails, isolated entry, ordering and lengths:**
   - `cyclic_iff_walk`, `unreachable_iff_no_walk`
   - `entry_not_in_unreachable`, `isolated_entry_report`
   - `outgoing_tail_not_cyclic`, `incoming_tail_not_cyclic` (neither incoming
     nor outgoing tails of a cycle are reported cyclic)
   - `self_loop_cyclic`, `disconnected_cycle_detected`
   - `cyclicList_sorted_nodup`, `unreachableList_sorted_nodup`
   - `cyclicList_length_le` (`<= n`), `unreachableList_length_le` (`<= n - 1`)
4. **Pure 3-phase analyzer state machine:**
   - `validLoadInput_iff`, `analyzerInit_inv`
   - `analyzerLoad_preserves_inv`, `analyzerLoad_reject_preserves_state`
   - `analyzerPivot_preserves_inv`, `analyzerPivot_reject_preserves_state`
   - `runPivots_preserves_inv`, `runPivots_reaches_done` (exact termination in
     `n` pivots from `k = 0`)
   - `analyzerReport_empty_before_done`, `analyzerReport_sound_complete`
5. **CLI routing, exit codes, ID JSON-safety and output byte bound:**
   - `exitCode_zero_iff`, `exitCode_two_iff`, `exitCode_one_iff`,
     `exitCode_le_two`
   - `routeTail_help`, `routeTail_inspect_valid`,
     `routeTail_non_inspect_no_open`
   - `validId_len`, `validId_json_safe` (every valid ID is `1..=128` bytes of
     printable ASCII without `"`, `\` or controls)
   - `renderedLineBytes_bound` (`<= 33,604 < 36,864`),
     `worst_case_exceeds_32kib` (constructive witness attaining `33,604 > 32,768`)

## Residual assumptions and proof limits

- **Model boundary:** Lean proves properties of the mathematical definitions in
  `Flowgraph.lean`, not Odin compilation, memory safety, allocator cleanup, or
  the Odin-to-Lean correspondence.
- **Native parsing and I/O:** Strict UTF-8 validation, RFC 8259 JSON grammar
  and depth-64 scanning, key unescaping, Phase 3 projection, Phase 4 string
  resolution, macOS `open`/`fstat`/`read`/`write`/`sigaction` syscalls, and
  non-leakage of payloads/argv rest on careful Odin implementation, package
  tests, and offline binary tests.
- **State-machine correspondence:** The Odin `init`/`load`/`pivot`/`report`
  procedures must match `analyzerInit`/`analyzerLoad`/`analyzerPivot`/
  `analyzerReport` branch for branch (including the row-major in-place Warshall
  loop and guard refusals), checked by the independent Quint model and typed
  ITF replay against production transitions.
- **Approval scope:** This approval applies strictly to the hashed
  `design.md` (`78624655…`) and `proofs/Flowgraph.lean` (`2d5d5585…`). Any
  contract or proof modification requires re-running `.raven/raven lean prove`
  and re-review.
