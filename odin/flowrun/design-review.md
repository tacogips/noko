APPROVED

# Design review: `odin/flowrun/design.md` (`noko workflow run`)

Independent design review and Lean 4 proof verification for `odin/flowrun`
(Riela session `noko-flowrun-session-1`). Only reviewer-owned files
(`odin/flowrun/proofs/Flowrun.lean` and `odin/flowrun/design-review.md`) were
updated/created; `odin/flowrun/design.md`, submodules, CLI, and other packages
were left untouched.

## Rationale

`odin/flowrun/design.md` satisfies all task requirements, aligns cleanly with
`odin/cmd/noko`, `odin/flowgraph`, `odin/adapter`, `odin/aicli`, and the pinned
`vendor/miko` Claude Code driver, documents its capability map against the Rust
reference snapshot `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`, and specifies
explicit ownership, bounded memory, single-writer transitions, and verifiable
proof obligations without contradictions:

- **CLI routing and preservation:** Dispatching on exact
  `len(args) >= 3 && args[1] == "workflow" && args[2] == "run"` in
  `odin/cmd/noko/main.odin` before the `workflow` fallback to
  `flowgraph.process_main` preserves `noko workflow serve`,
  `noko workflow inspect`, `noko workflow --help`, `noko pdf`, `noko ai`,
  `--version`, and the `DISCOVERY` suffix unchanged. Syntax errors and `--help`
  exit without opening any file or launching processes; missing launcher consent
  on a valid agent plan reports `denied` (exit 1) before any process launch,
  while partial launcher flags fail closed as `usage` (exit 2).
- **Preflight validation and static vs executable graph separation (I1):**
  Single nonblocking `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC` open with
  `fstat` `S_IFREG` check and `1_048_577`-byte read cap matches
  `odin/flowgraph/host_darwin.odin`. Running public `flowgraph.scan_json` first
  enforces strict UTF-8 and depth 64 over the whole snapshot before decoding the
  closed `noko-local-v1` shapes. All IDs reuse `flowgraph.valid_id`. Static
  possible edges (`from -> to` for both branch arms even under constant
  predicates, plus `source -> worker` and `worker -> join` for fanout, bounded
  at `<= 256` edges for `<= 128` steps) reject cycles, unreachable steps,
  unused nodes, and conflicting worker/join roles before any effect. Requiring
  entry to be `literal` or `fail`, fanout workers to receive only literal items
  (`<= 4096` bytes) with no outgoing edges, and joins to be distinct `pass` or
  `agent` steps with single incoming wave eliminates empty-input ambiguities
  and recursive output growth.
- **Reference comparison (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`):**
  Verified cited reference modules under `.raven/noko-flowrun-reference/crates/core/`
  (`noko-workflow/src/model/{authored,node,transition}.rs`, `fanout.rs`,
  `validate/*.rs`, `noko-runner/src/runner/{local_routes,execution,fanout,dispatch}.rs`,
  `runner/execution/{identity,claimed_launch,fanout_budget,local_fanout_rounds,local_fanout_settlement,failure}.rs`,
  and `dispatch/agent.rs`). Simplifications from the durable async Rust runner
  (closed literal/pass/fail/agent operations, mutually exclusive `equals`/
  `otherwise` routing on exact decoded bytes, literal 1..8 fanout items,
  concurrency 1..2, fail-fast single-invocation execution, nonrenewable shared
  step budget, no persistence/resume/shell/implicit network) are explicitly
  scoped and justified.
- **Adapter and Miko alignment:** Verified every limit and policy parameter
  against `odin/adapter/{types,plan,run,claude_darwin}.odin`,
  `odin/aicli/{run,host_darwin}.odin`, and `vendor/miko/claude/{request,session}.odin`:
  - `executable <= 4096`, `working_dir <= 1023`, `HOME <= 4096`, optional
    `model` ASCII `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}`, and `env` restricted to
    caller `HOME` + fixed `PATH=/usr/bin:/bin` match `adapter/plan.odin`.
  - Per-attempt `adapter.Authorization` bound to decimal `run_id`, `step_id`,
    `node_id`, `execution_index = serial >= 1`, `.Claude_Code`, and `.Deny_All`
    satisfies `adapter.identity_valid` (all IDs `<= 128 <= 256`, printable
    ASCII).
  - `Limits` (`deadline_ms` in `1..86_399_000`, `max_result_bytes = 4096`,
    `max_stream_bytes = 1_048_576 >= 2 * 4096`, `max_events = 4096`) pass
    `adapter.resolve_limits`.
  - Worst-case joined JSON array is `2 + 8 * (2 + 6 * 4096) + 7 = 196_633`
    bytes, which fits strictly inside `adapter.MAX_PROMPT_BYTES` (`1_048_576`)
    and `adapter.CLAUDE_FRAME_BYTES` (`8_388_608`) even after Miko's stdin JSON
    encoding.
  - Requiring `outcome.reason == .None`, full `adapter.ALL_EVIDENCE`,
    `!outcome.cleanup_failed`, and valid text (`1..4096` UTF-8 bytes, no NUL,
    nonblank under `strings.trim_space`) closes the gap where adapter accepts
    whitespace-only or NUL-containing UTF-8 text.
- **Ownership, bounds, and single-writer execution (I2–I5):** Non-moving heap
  runner storage, fixed 8x4096 child slots, two alternating 196,633-byte text
  buffers, pre-reserved final output buffer, strict separation of logical
  revocation from physical borrow/join, subtraction-only `u64` deadline
  arithmetic (treating clock regression as timeout and never passing 0), and
  batch-open budget checks (`b <= limit - used`) with monotone `u32` serials
  (`<= 256 < 2^32`) satisfy all bounded-resource and finality obligations.
- **Prior design logs inspected:** `.raven/flowrun-design.Mi4V9imM/tools.log`
  (exit 0, Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0`) and
  `.raven/flowrun-design.Mi4V9imM/contract.log` (exit 0, matching `design.md`
  SHA-256 `418962ce…`). Neither `.raven/noko-flowrun-record.log` nor
  `.raven/noko-flowrun-check.log` existed in this checkout.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/flowrun/proofs/Flowrun.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`) |
| Prove log | `.raven/flowrun-review.pTOXcigm/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/flowrun/proofs/Flowrun.lean (712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound)` |
| Proof file SHA-256 | `71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f  odin/flowrun/proofs/Flowrun.lean` |
| Design file SHA-256 | `418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6  odin/flowrun/design.md` |
| Forbidden-token scan | `grep -nHwE 'sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial' odin/flowrun/proofs/Flowrun.lean` matched only header comment line 47. |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; changes no proof obligation). |

## Theorem coverage (`odin/flowrun/proofs/Flowrun.lean`, namespace `Flowrun`)

1. **Compact JSON join encoding bounds and headroom:**
   - `jsonEscapeByteLen_le_six`, `jsonBodyBytes_bound`, `jsonStringBytes_bound`,
     `jsonElemsBytes_bound`, `jsonArrayBytes_le_max` (proves any 1..8 items of
     `<= 4096` bytes encode within `196_633` bytes)
   - `jsonBodyBytes_replicate_one`, `jsonArrayBytes_exact_worst_case` (exact
     constructive `196_633`-byte witness)
   - `joined_fits_adapter_and_miko` (`196_633 <= 1_048_576` and
     `6 * 196_633 + 128 < 8_388_608`)
2. **Monotonic clock & `UInt64` remaining-time arithmetic (I2):**
   - `remainingU64_spec` (exact equivalence between `UInt64` guarded subtraction
     and mathematical `Nat` `remainingNat`)
   - `remainingU64_pos_and_bounded` (`1 <= rem <= budget <= 86_399_000`, never
     emits `0` to the adapter)
   - `remainingU64_regression_none`, `remainingU64_expired_none`,
     `remainingU64_max_clock_safe` (clock regression and expiry yield `none`;
     no wrap at `UInt64` maximum `2^64 - 1`)
3. **Batch budget guard & `UInt32` width relation (I2):**
   - `canOpenBatchU32_iff` (exact `UInt32` <-> `Nat` guard equivalence for
     `1 <= limit <= 256`, `used <= limit`, `b <= limit - used`)
   - `u32_issue_no_wrap` (no `UInt32` wrap on `used + 1 <= limit <= 256 < 2^32`)
   - `batch_open_funds_every_item` (every item `k < b` in an opened batch has
     `used + k < limit`)
4. **Physical borrow vs logical revocation and release (I4):**
   - `slotInit_inv`, `slotStep_preserves_inv`, `slotRun_preserves_inv`
   - `slot_never_released_while_borrowed`, `slot_revoke_preserves_borrow`,
     `slot_at_most_one_release`, `slot_released_absorbing`,
     `slot_teardown_sequence`
5. **Fanout result-slot commutativity & order-independent join (I3):**
   - `writeSlot_same`, `writeSlot_other`, `writeSlot_comm`
   - `applyCompletions_mem`, `readOrdered_order_independent` (any permutation of
     distinct-index child completions covering `0 ..< n` yields the identical
     input-ordered join list)
6. **Single-writer scheduler state machine & inductive preservation (I1–I5):**
   - Core preservation: `schedInit_inv`, `waveInv_live_le_c`,
     `schedStep_preserves_inv`, `runTrace_preserves_inv`, `reachable_inv`
   - **I1 (admission & refusal):** `unadmitted_issue_refused`,
     `issue_implies_running_admitted_pending`, `issue_no_ready_preserves_state`,
     `issue_at_wave_capacity_preserves_state`
   - **I2 (monotone serials, no duplicate launches, budget):**
     `issue_serial_strictly_increasing`,
     `reachable_no_duplicate_launches_and_budget_bound`,
     `wave_batch_budget_refusal`
   - **I3 (bounded fanout & single join on last index):**
     `reachable_wave_bounds`, `wave_join_only_when_all_done`,
     `reachable_wave_join_unique`
   - **I4 (exact live ownership & at-most-once settlement):**
     `settle_nonlive_is_identity`, `settle_wrong_run_rejected`,
     `schedStep_used_mono`, `schedStep_old_ticket_stays_nonlive`,
     `ticket_never_reenters_live`, `settle_removes_live_permanently`,
     `fail_and_stop_revoke_live_permanently`
   - **I5 (finality of terminal states & example witness):**
     `terminal_absorbing_step`, `terminal_absorbing_trace`,
     `design_example_budget_witness` (verifies `design.md`'s 4-step fanout
     example at budgets 2, 3, and 4, plus post-terminal cancellation stuttering)

## Residual assumptions and implementation notes

- **Proof boundary:** Lean verifies the mathematical bounds, `UInt32`/`UInt64`
  arithmetic guards, slot borrow/revocation/release lifecycle, slot write
  commutativity, and single-writer scheduler transition invariants in
  `Flowrun.lean` as a specification with no new FFI. It does not prove Odin
  compilation, native pointer stability, mutex/atomic memory ordering, thread
  lifecycle or allocator failure unwinding, strict JSON/UTF-8 decoding and
  escape handling, Darwin syscalls/signals/file descriptors, or vendor Miko /
  Claude subprocess cleanup. Those remain verified by independent Quint 0.35.0
  (`--backend rust`) modeling and external Odin ITF replay, negative controls,
  OOM/worker-start failure injection, and production CLI tests with offline
  scripted fixtures.
- **Wave batch-open step accounting:** `Flowrun.lean` models opening a closed
  wave batch and issuing its lowest item (`batchStart`) atomically under the
  batch-width guard `b <= limit - used`, followed by subsequent `issue` steps
  for remaining pending items in `[batchStart, batchEnd)`. Implementation and
  Quint replay must uphold the same batch-open refusal semantics (zero items of
  the batch issued when `b > limit - used`).
- **Dynamic result validation:** Because `odin/adapter` only requires nonempty
  valid UTF-8 for `result_text`, the runner host must explicitly enforce
  `design.md`'s text rule (`1..4096` UTF-8 bytes, no NUL, nonblank under
  `strings.trim_space`) plus `outcome.reason == .None`,
  `outcome.evidence == adapter.ALL_EVIDENCE`, and `!outcome.cleanup_failed`
  before settling an agent turn as successful.
- **Approval scope:** Applies strictly to `odin/flowrun/design.md`
  (`418962ce…`) and `odin/flowrun/proofs/Flowrun.lean` (`71c6ac4c…`). Any
  change to either file requires re-running `.raven/raven lean prove` and
  re-review.
