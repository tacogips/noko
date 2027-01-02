APPROVED

# Design review: `odin/flowrun/design.md` (`noko workflow run`)

Independent design review and Lean 4 proof re-verification for `odin/flowrun`
in fresh Riela session `noko-flowrun-session-4`. Both existing inputs
(`odin/flowrun/design.md` and `odin/flowrun/proofs/Flowrun.lean`) were
independently audited against the Rust reference snapshot, Odin integration
boundaries, and proof obligations, and were preserved byte-for-byte. Only
reviewer-owned `odin/flowrun/design-review.md` was updated with this session's
fresh verification record; no snapshot, implementation package, CLI, submodule,
or workflow file was modified.

## Rationale

`odin/flowrun/design.md` meets every functional, safety, resource, and
verification requirement for `noko workflow run` on macOS (Odin `dev-2026-12`)
with no internal contradictions or contract mismatches:

- **Narrow CLI routing and command preservation:** `odin/cmd/noko/main.odin`
  dispatches solely on exact `len(args) >= 3 && args[1] == "workflow" && args[2] == "run"`
  to `flowrun.process_main(args[3:])` before the `workflow` fallback to
  `flowgraph.process_main`, leaving `workflow serve`, `workflow inspect`,
  `workflow --help`, `pdf`, `ai`, `--version`, and `DISCOVERY` intact. Help and
  syntax failures never open files or spawn workers; partial launcher flags fail
  as `usage` (exit 2), while a valid agent workflow without caller launch
  consent fails closed as `denied` (exit 1) before any process launch.
- **Whole-input preflight and static vs executable graph separation (I1):**
  Single nonblocking `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC` open,
  `fstat` `S_IFREG` check, and `1_048_577`-byte read cap match
  `odin/flowgraph/host_darwin.odin`. Running public `flowgraph.scan_json` first
  enforces strict UTF-8 and container depth `64` over the full snapshot prior to
  closed `noko-local-v1` decoding (escape decoding before key comparison,
  bitmask rejection of duplicates/unknowns, `flowgraph.valid_id`). Static
  possible edges (both branch arms even under constant predicates, plus
  `source -> worker` and `worker -> join`) reject cycles, unreachable steps,
  unused nodes, and conflicting worker/join roles before any effect. Restricting
  entry to `literal`/`fail`, workers to literal `1..8` items (`<= 4096` bytes)
  with no outgoing transitions, and joins to distinct `pass`/`agent` steps with
  one incoming wave prevents empty-input ambiguity and recursive output growth.
- **Rust reference capability map (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`):**
  Independently checked referenced modules under
  `.raven/noko-flowrun-reference/crates/core/` (`noko-workflow/src/model/transition.rs`,
  `noko-runner/src/runner/local_routes.rs`, `runner/execution/identity.rs`,
  `runner/execution/fanout_budget.rs`, `runner/execution/local_fanout_rounds.rs`,
  `runner/execution/local_fanout_settlement.rs`, `dispatch/agent.rs`). Dropping
  durable claims/reservations, budget epochs, dynamic/cross-workflow callees,
  expression evaluation, shell/plugin/git dispatch, and workspace merging in
  favor of a finite, single-invocation, fail-fast local dialect with monotone
  `u32` serials and nonrenewable shared budget is well-scoped and explicitly
  justified.
- **Adapter, `aicli`, and pinned `vendor/miko` alignment:** Checked every
  parameter against `odin/adapter/{types,plan,claude_darwin}.odin`,
  `odin/aicli/{run,host_darwin}.odin`, and `vendor/miko/claude/request.odin`:
  - Path/env/model bounds (`executable <= 4096`, `working_dir <= 1023`,
    `HOME <= 4096`, optional ASCII model `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}`,
    environment fixed to caller `HOME` + `PATH=/usr/bin:/bin`) match
    `adapter/plan.odin`.
  - Per-attempt `adapter.authorize(identity, .Claude_Code, .Deny_All)` passed
    once by pointer with decimal `run_id`, `step_id`, `node_id`, and
    `execution_index = serial >= 1` satisfies `adapter.identity_valid`.
  - Limits (`deadline_ms` in `1..86_399_000`, `max_result_bytes = 4096`,
    `max_stream_bytes = 1_048_576 >= 2 * 4096`, `max_events = 4096`) satisfy
    `adapter.resolve_limits`.
  - Joined compact JSON array worst-case size `2 + 8 * (2 + 6 * 4096) + 7 = 196_633`
    bytes fits within `adapter.MAX_PROMPT_BYTES` (`1_048_576`), and with Miko's
    `81`-byte stdin JSON envelope (`REQ_PREFIX` + `REQ_BLOCK_OPEN` +
    `REQ_BLOCK_CLOSE` + `REQ_SUFFIX`, bounded by `128`) and `<= 6x` string
    escaping fits strictly within `adapter.CLAUDE_FRAME_BYTES` (`8_388_608`).
  - Requiring `outcome.reason == .None`, `outcome.evidence == adapter.ALL_EVIDENCE`,
    `!outcome.cleanup_failed`, and valid nonblank NUL-free UTF-8 text (`1..4096`
    bytes) closes the gap where `adapter` permits NUL or whitespace-only text.
  - Package dependency boundary verified via `.agents/skills/odin-package-design/scripts/deps.py`:
    `odin/flowrun` imports only `odin/flowgraph`, `odin/adapter`, and
    `vendor/miko/{agent,claude,process,wire}`, forbidding `odin/cmd`,
    `odin/flowapi`, `odin/aicli`, `odin/pdfcli`, and `odin/cliargs`.
- **Ownership, bounded memory, and single-writer transitions (I2–I5):**
  Non-moving heap `Runner` with fixed `8 x 4096` child slots, two alternating
  `196_633`-byte text buffers, pre-reserved caller-owned final output buffer,
  strict separation of logical revocation from physical worker borrow/join,
  subtraction-only `u64` monotonic deadline guards (`now >= start`,
  `elapsed < budget`, never emitting `0`), and batch-open budget gating
  (`b <= limit - used`) with monotone `u32` serials (`<= 256 < 2^32`) match the
  Lean specification and Odin scheduler (`odin/flowrun/machine.odin`) 1-for-1.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-flowrun-session-4` |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0` |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/flowrun/proofs/Flowrun.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/flowrun-review.W42kFGdM/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/flowrun/proofs/Flowrun.lean (712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound)` |
| Co-proof log check | `.raven/noko-flowrun/co-proof.log` inspected; matches exact current proof SHA-256 and `exit 0` audit |
| Record / recheck logs | `.raven/noko-flowrun-record.log` and `.raven/noko-flowrun-check.log` absent in this fresh session checkout |
| Design file SHA-256 (preserved) | `418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6  odin/flowrun/design.md` |
| Proof file SHA-256 (preserved) | `71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f  odin/flowrun/proofs/Flowrun.lean` |
| Digest log | `.raven/flowrun-review.W42kFGdM/digests.log` |
| Forbidden-token scan | `.raven/flowrun-review.W42kFGdM/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only header comment line 47) |
| Package dependency check | `deps.py` passed (exit `0`) for both `odin/flowrun` (isolated from `cmd`/`flowapi`/`aicli`/`pdfcli`/`cliargs`) and `odin/cmd/noko` |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/flowrun/proofs/Flowrun.lean`, namespace `Flowrun`)

1. **Compact JSON join encoding bounds and headroom:**
   - `jsonEscapeByteLen_le_six`, `jsonBodyBytes_bound`, `jsonStringBytes_bound`,
     `jsonElemsBytes_bound`, `jsonArrayBytes_le_max` (proves any `1..8` items of
     `<= 4096` bytes encode within `196_633` bytes)
   - `jsonBodyBytes_replicate_one`, `jsonArrayBytes_exact_worst_case` (exact
     constructive `196_633`-byte witness)
   - `joined_fits_adapter_and_miko` (`196_633 <= 1_048_576` and
     `6 * 196_633 + 128 < 8_388_608`)
2. **Monotonic clock and `UInt64` remaining-time arithmetic (I2):**
   - `remainingU64_spec` (exact equivalence between guarded `UInt64` subtraction
     and `Nat` `remainingNat`)
   - `remainingU64_pos_and_bounded` (`1 <= rem <= budget <= 86_399_000`, never
     emits `0`)
   - `remainingU64_regression_none`, `remainingU64_expired_none`,
     `remainingU64_max_clock_safe` (regression and expiry return `none`; no wrap
     at `UInt64` max `2^64 - 1`)
3. **Batch budget guard and `UInt32` width relation (I2):**
   - `canOpenBatchU32_iff` (exact `UInt32` <-> `Nat` guard equivalence for
     `1 <= limit <= 256`, `used <= limit`, `b <= limit - used`)
   - `u32_issue_no_wrap` (`used + 1 <= limit <= 256 < 2^32`, no `UInt32` wrap)
   - `batch_open_funds_every_item` (every item `k < b` in an opened batch has
     `used + k < limit`)
4. **Physical borrow vs logical revocation and release (I4):**
   - `slotInit_inv`, `slotStep_preserves_inv`, `slotRun_preserves_inv`
   - `slot_never_released_while_borrowed`, `slot_revoke_preserves_borrow`,
     `slot_at_most_one_release`, `slot_released_absorbing`,
     `slot_teardown_sequence`
5. **Fanout result-slot commutativity and order-independent join (I3):**
   - `writeSlot_same`, `writeSlot_other`, `writeSlot_comm`
   - `applyCompletions_mem`, `readOrdered_order_independent` (any permutation of
     distinct-index completions covering `0 ..< n` yields the identical
     input-ordered join list)
6. **Single-writer scheduler state machine and inductive preservation (I1–I5):**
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
   - **I5 (finality of terminal states & concrete witness):**
     `terminal_absorbing_step`, `terminal_absorbing_trace`,
     `design_example_budget_witness` (verifies `design.md`'s 4-step fanout
     example at budgets 2, 3, and 4, plus post-terminal cancellation stuttering)

## Residual assumptions

- **Specification boundary:** Lean proves mathematical bounds, `UInt32`/`UInt64`
  arithmetic guards, slot borrow/revocation/release lifecycle, slot write
  commutativity, and single-writer scheduler transition invariants in
  `Flowrun.lean` without new FFI. It does not prove Odin compilation, native
  pointer stability, atomic/mutex synchronization, thread creation/teardown,
  allocator failure unwinding, strict UTF-8/JSON decoding, Darwin syscalls or
  signal delivery, or `vendor/miko` subprocess reaping. Those properties rely on
  standalone Quint `0.35.0` (`--backend rust`) checking, external Odin ITF
  replay with negative controls, native debug/optimized memory-failure tests,
  and production CLI offline-fixture tests.
- **Wave batch-open step accounting:** `Flowrun.lean` models opening a closed
  wave batch and issuing its lowest item (`batchStart`) atomically under
  `b <= limit - used`, followed by `issue` steps for remaining pending indices
  in `[batchStart, batchEnd)`. Native scheduler and Quint replay must keep the
  same zero-item refusal semantics when `b > limit - used`.
- **Dynamic result validation:** Because `odin/adapter` permits whitespace-only
  or NUL-containing UTF-8 text in `result_text`, the runner host must continue
  enforcing `design.md`'s text rule (`1..4096` UTF-8 bytes, no NUL, nonblank
  under `strings.trim_space`) alongside `reason == .None`,
  `evidence == adapter.ALL_EVIDENCE`, and `!cleanup_failed`.
- **Approval scope:** Strictly covers `odin/flowrun/design.md` (`418962ce…`) and
  `odin/flowrun/proofs/Flowrun.lean` (`71c6ac4c…`). Any edit to either file
  invalidates this approval and requires re-running `.raven/raven lean prove`
  and a fresh design review.
