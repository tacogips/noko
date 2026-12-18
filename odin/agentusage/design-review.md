APPROVED

# Design review: `odin/agentusage/design.md` (per-turn provider accounting)

Independent design review and Lean 4 formal proof authoring for `odin/agentusage`
in Riela session `noko-agentusage-session-6`. Audited `odin/agentusage/design.md`
(`c75a3a70cce9c46b7f6bb362f54f0b062d1af35c293ef1f01ef1739fc87d5084`) line by line
against `AGENTS.md`, `odin-package-design`, `odin/flowrun/design.md`,
`vendor/miko/agent/{types,session}.odin`, `vendor/miko/claude/frames.odin`,
`vendor/miko/codex/frames.odin`, `odin/agentpolicy/usage.odin`,
`odin/agentpolicy/worker/execute.odin`, `odin/adapter/run.odin`,
`odin/codexturn/host_darwin.odin`, `odin/aicli/{decide,run}.odin`,
`odin/flowrun/{cli,decide,host_darwin,machine,run,types}.odin`,
`odin/cmd/noko/main.odin`,
`docs/migration/{README,recovery-cases,service,replacements}.md`,
`docs/migration/{references,riela,capabilities,cli-differences,assignments,deferred,replacements,service,issues}.tsv`,
and the archived durable sources under `.raven/durable/evidence.6pu_ekhj/noko/`
(`a5e62e1`) and `.raven/durable/evidence.6pu_ekhj/riela/` (`627cecc`).

`odin/agentusage/design.md` was preserved byte-for-byte. Only reviewer-owned
`odin/agentusage/design-review.md` and `odin/agentusage/proofs/Agentusage.lean`
were authored. No production package, vendor file, CLI, GraphQL service, or
repository gate was modified.

## Summary of decision

**Approved (`when.approved = true`), scoped strictly to the `design-review` and
Lean proof stage.** `odin/agentusage/design.md` defines a cohesive, idiomatic,
fail-closed Odin ledger contract for per-turn provider usage and reported-cost
accounting with zero blocking contradictions, soundness flaws, or scope leaks:

- **Package boundary and storage (`odin-package-design`):** One pure package
  `odin/agentusage` importing only `base`/`core` and `vendor/miko/agent` (for
  the shared `agent.Usage` value type), with private validation, reduction, and
  decimal helpers, zero global state, zero heap allocation, zero retained
  strings, and no dependency on drivers, processes, parsers, workers,
  `agentquota`, `flowrun`, CLI, clocks, or IO. Baseline `deps.py` confirms no
  circular or premature reverse edges. Struct sizing (`~352 B` per slot vs
  `1024 B` cap; `~90 KiB` vs `257 KiB` ledger cap; `~355 B` max formatted line
  vs `512 B` line cap; `131,072 B` total usage cap) has comfortable headroom.
- **Identity, fencing, and immutability:** `Key` binds `(run, serial, step,
  wave, item, generation, provider, transport, route_id)` with exact bounds
  (`serial 1..256`, `step 0..127`, `wave == 0 -> item == 0`,
  `wave != 0 -> wave < serial && item < 8`, nonzero `run`/`generation`/`route_id`,
  and closed `(Claude_Code, Claude_Stream)` / `(Codex, Codex_App_Server)`
  pairing) matching `odin/flowrun/machine.odin`'s `Ticket` and `aicli`'s
  single-turn identity. Slot ownership is immutable once reserved; sealed rows
  are absorbing; distinct serials commute unconditionally; and every refusal
  leaves the ledger bit-for-bit unchanged.
- **Interval reduction, presence, and reported-cost arithmetic:** Independent
  per-field presence distinguishes explicit zero (`some 0`) from absence
  (`none`) and never synthesizes totals or estimates prices. `Patch` and
  `Replace` handle cumulative snapshots and downward corrections without
  double-counting within an interval; only an explicit, authorized `Reset`
  (advancing `epoch` by 1) banks the prior interval. `u64` nanodollar
  conversion via exact binary64 significand/exponent scaling (`<= 53` bits ×
  `10^9` in `u128`, nearest integer ties to even, signed-zero canonicalization,
  `Range` on overflow or positive-rounded-to-zero) eliminates floating-point
  accumulation drift and prevents tiny positive spend from displaying as free.
  Exact width bounds (`256 × (2^24 + 1) = 4,294,967,552 > max(u32)` fitting
  `u64` summary interval counts, and sums `< 2^97` fitting `u128`) are sound
  and guarded against wrap (`Overflow`, unchanged).
- **Deterministic 5-stage failure precedence and replay semantics:** Checking
  ledger/serial/run/key/owner (Step 1) and sealed/sequence/duplicate/conflict/
  gap/limit (Step 2) before event/epoch (Step 3), usage/range (Step 4), and
  atomic candidate reduction (Step 5) guarantees that replaying a `Reset` at its
  own sequence returns `Duplicate` rather than `Bad_Epoch`, that invalid
  evidence at an equal sequence never matches as `Duplicate`, and that no
  refusal mutates state.
- **Host integration alignment:** Every referenced line in
  `vendor/miko/claude/frames.odin:643–717`, `vendor/miko/codex/frames.odin:628–668,740`,
  `vendor/miko/agent/session.odin:515–524`, `odin/adapter/run.odin`,
  `odin/agentpolicy/usage.odin`, `odin/agentpolicy/worker/execute.odin:219–231`,
  `odin/codexturn/host_darwin.odin:497–503,522–559`, `odin/aicli/run.odin`, and
  `odin/flowrun/{host_darwin,run}.odin` was independently verified and matches
  the design's stated boundaries.

Stage approval authorizes advancing to implementation, Quint modeling, external
Odin ITF replay, semantic negative controls, and native tests inside
`odin/agentusage` only. All implementation, host CLI integration (`adapter`,
`aicli`, `flowrun`), GraphQL, and restart recovery gates remain **open**.

## Non-blocking implementation notes

1. **Gauges on `Discard`:** Because `Discard` suppresses all intervals (including
   the current/last interval), clear both additive fields (`sum = 0`, `known = 0`,
   preserving `epoch` as denominator) **and** both gauges (`context_used`,
   `context_window` absent) when sealing with `Discard`.
2. **Equal-sequence replay vs Step 3/4 validation:** Perform canonicalization
   (enum validity, disposition/mode legality, empty-mask requirement on
   `None`/`Discard`, valid usage mask, finite non-negative in-range USD) inside
   Step 2's equal-sequence comparison so invalid evidence can never match as
   `Duplicate` (returning `Conflict`), while valid identical `Reset` replays at
   `ev.seq == slot.seq` return `Duplicate` before Step 3's `Bad_Epoch` rule.
3. **Zero-as-invalid input enums and absent-field canonicalization:** Reserve
   zero as invalid for all public input enums (`Provider`, `Transport`,
   `Filter`, `Disposition`, `Event_Kind`, `Final_Mode`), ignore caller storage
   for fields omitted from `agent.Usage.present` (including garbage or `NaN`),
   and zero absent fields when storing `last_event` so replay comparisons are
   independent of uninitialized stack bytes.
4. **Binary64 nanodollar shift boundaries:** As proved in `Agentusage.lean`,
   normal binary64 values with exponent `>= -17` unconditionally exceed
   `max(u64)` nanodollars (`Range`), and positive 53-bit significands with
   exponent `<= -84` unconditionally round to `0` (`Range`). Guarding shifts at
   these exact boundaries avoids any `u128` shift UB.
5. **Read-only replay snapshot vs `read`:** Keep `read(l, serial)` strictly for
   sealed rows (`Empty`/`Pending` otherwise) and expose a separate read-only
   value-copy snapshot procedure (validating nil/uninitialized ledger and serial
   bounds without mutating state) solely for Quint ITF replay of pending state
   and `last_event`; never pass pending snapshots to `render`.
6. **Future host integration notes (outside this `odin/agentusage` stage):**
   When authorized host changes later integrate `agentusage` into `odin/aicli`
   and `odin/flowrun`:
   - Widen the usage formatting buffers in `odin/aicli/run.odin:288` and
     `odin/flowrun/cli.odin:136` from `[256]u8` to `[512]u8` so `u128` totals
     and 9-digit USD never hit `Short_Buffer`.
   - Widen `aicli.RUN_ITEMS` (`odin/aicli/decide.odin:25`, used in
     `odin/cmd/noko/main.odin:38`) when admitting `--usage` on the Claude path,
     preserving existing discovery and help bytes.
   - Replace both Codex-only writes in `odin/flowrun/run.odin:319,344` with the
     shared coordinator prevalidation + post-acceptance commit path.
7. **Inventory completeness note (editorial):** `docs/migration/replacements.tsv:377`
   also lists `vemna-reference:gateways-c.md` (`evidence` gate) alongside the
   four `vemna-feature:gateways-c.md:*` rows tabulated in `design.md:352–355`;
   like the 19 listed IDs, it carries zero inherited waiver and remains **open**.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-agentusage-session-6` |
| Checkout `HEAD` | `037b0c03f9396c43f37e52cfb46e0510c5cc7560` |
| Submodule pins | `vendor/miko` `ab350540…`, `vendor/odin-graphql` `0eb0e4f3…`, `vendor/odin-http-client` `28b13d65…`, `vendor/raven` `bebee8a5…` |
| Toolchain | Lean `4.36.0` (`arm64-apple-darwin24.6.0`), `raven-cli 1` |
| `design.md` SHA-256 (preserved) | `c75a3a70cce9c46b7f6bb362f54f0b062d1af35c293ef1f01ef1739fc87d5084` |
| `proofs/Agentusage.lean` SHA-256 | `3af025588b04af83d2e18fc76d1b492db1d57957480a8fb2c88e56169e21aa9c` |
| Lean prove & axiom audit | Foreground `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/agentusage/proofs/Agentusage.lean` in checkout-hashed isolated scratch (`python3 -B scripts/odin_paths.py`, cleaned on exit). Complete log: `.raven/agentusage-review/prove.log`, exit `0`: `axiom audit ok: odin/agentusage/proofs/Agentusage.lean (1137 declarations, 484 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | `.raven/agentusage-review/tokens.log`, exit `0`: zero forbidden declarations (`sorry`/`admit`/`axiom`/`native_decide`/`implemented_by`/`extern`/`unsafe`/`opaque`/`partial` matched only prose/comments on lines 40, 2256, 2257) |
| Digests log | `.raven/agentusage-review/digests.log`, exit `0` |
| Baseline package dependencies | `.raven/agentusage-review/deps.log`, exit `0`: verified `odin/adapter`, `odin/agentpolicy`, `odin/agentpolicy/worker`, `odin/codexturn`, `odin/aicli`, and `odin/flowrun` (no premature `agentusage` edge or reverse cycle) |
| Independent inventory audit | `.raven/agentusage-review/inventory.log`, exit `0`: verified SHA-256 hashes of all 17 cited archived docs (`10` Noko `references.tsv` + `7` Riela `riela.tsv`), all `19` replacement/deferred IDs, and all `4` P6 `service.tsv` assignments (`errors=[]`) |
| Prior design check log | `.raven/agentusage-design.y72E2TEV` inspected (`exit=0`, `design sha256 c75a3a70…`) |
| Prior record / check logs | `.raven/noko-agentusage-record.log` and `.raven/noko-agentusage-check.log` absent (initial review pass; no prior compilation failures) |

## Theorem coverage (`odin/agentusage/proofs/Agentusage.lean`, namespace `Agentusage`)

1. **Identity, route pairing, and unsigned width bounds:**
   - `routePairValid_mismatched_claude`, `routePairValid_mismatched_codex`,
     `routePairValid_invalid_provider`, `routePairValid_invalid_transport`,
     `routePairValid_provider_cases`
   - `aiKey_claude_valid`, `aiKey_codex_valid`,
     `key_wave_nonzero_implies_serial_ge_two`, `key_valid_provider_cases`
   - `slot_seq_fits_u32`, `slot_epoch_fits_u32`, `slot_sum_lt_pow89`,
     `slot_sum_fits_u128`, `summary_intervals_gt_u32`,
     `summary_intervals_fits_u64`, `summary_sum_lt_pow97`,
     `summary_sum_fits_u128`, `checked_add_u128_iff`
2. **Integer rounding contract (separate from native binary64 decoding):**
   - `roundHalfEvenDivPow2_zero`, `roundHalfEvenDivPow2_nearest`
     (exact nearest-integer optimality), `roundHalfEvenDivPow2_tie_even`
     (exact ties-to-even parity), `roundHalfEvenDivPow2_exact`,
     `roundHalfEvenDivPow2_mono`, `roundHalfEvenDivPow2_half_is_zero`
   - `costFromSigExp_zero` (signed-zero canonicalization),
     `costFromSigExp_pos_bounds` (positive spend never rounds to zero and fits `u64`),
     `costFromSigExp_normal_ge_neg17_range`, `costFromSigExp_small_exp_range`
   - Exact witnesses: `cost_witness_1_1024` (`976562`),
     `cost_witness_3_1024` (`2929688`), `cost_witness_quarter` (`250000000`),
     `cost_witness_tiny_range` (`.range`)
3. **Normalized sample, presence of zero, replacement, and interval history:**
   - `zero_distinct_from_absent`, `Sample.eqb_iff`, `Sample.empty_bounded`,
     `Sample.applyPatch_present_add`, `Sample.applyPatch_absent_add`,
     `Sample.applyPatch_bounded`, `CanonicalEvent.eqb_iff`
   - `histSum_replicate_empty`, `histKnown_replicate_empty`,
     `histKnown_le_len`, `histSum_le_known_mul_max`
4. **Single-writer ledger state machine over arbitrary finite traces:**
   - Stuttering & init: `step_refusal_stutters`, `init_reinit_refused`,
     `step_preserves_initialized`, `step_preserves_runId`
   - Locality & commutativity: `step_slot_locality`, `step_target_eq`,
     `distinct_serials_commute` (exact ledger and status-pair commutativity for
     any two operations on distinct serials)
   - Absorbing settlement & ownership: `stepSlot_sealed_never_applied`,
     `sealed_absorbs_step`, `sealed_absorbs_trace`,
     `sealed_invalid_finish_cannot_duplicate`, `ownership_immutable_step`,
     `ownership_immutable_trace`, `reserve_duplicate_even_after_seal`,
     `reserve_wrong_owner_refused`
   - Inductive preservation & conservation: `emptyLedger_inv`,
     `applyObs_preserves_slotInv`, `applyFin_preserves_slotInv`,
     `step_preserves_inv`, `runTrace_preserves_inv`, `slotInv_bounds`,
     `reachable_slot_bounds` (at-most-once sealing, exact conservation between
     incremental banked accumulators and the interval history list, `Unknown`
     discard zeroing, and `u32`/`u128` bounds)
5. **Summary projection, streaming privacy, completeness, and witnesses:**
   - `classifyField_absent_iff`, `classifyField_complete_iff`,
     `classifyField_partial_iff` (exact partition requiring `>= 1` interval and
     `0` pending rows for `Complete`)
   - `summaryN_invariant_under_observe`, `summary_invariant_under_observe`
     (streaming observations never alter `summary`)
   - `summaryN_tail_empty`, `summaryN_bounds`, `summary_bounds`,
     `summaryN_all_eq_claude_plus_codex`, `summary_all_eq_claude_plus_codex`
   - Executable witnesses: `worked_example_witness`,
     `downward_correction_without_reset_witness`,
     `reset_replay_duplicate_witness`, `rc3_reverse_and_duplicate_witness`

### Proof scope vs native behavior

`Agentusage.lean` proves abstract mathematical properties of the ledger state
machine, interval conservation, integer rounding contract, ownership/sealing
invariants, commutativity, and summary width bounds without new FFI. It does
**not** verify Odin compilation, native IEEE-754 binary64 bit decoding, memory
layout/size caps (`<= 1024 B` slot, `<= 257 KiB` ledger, `<= 4 KiB` scratch),
zero-allocation hot paths, ASCII formatting/buffer boundaries, Miko driver
wire behavior, host CLI flags/output, GraphQL projections, or crash recovery.
Those remain mandatory obligations of the Quint (`--backend rust`) model,
external Odin ITF replay with semantic negative controls, debug/optimized
native tests, `deps.py` audits, and offline linked CLI/service integration tests.

## Migration stage report and source mapping

| Index & archived docs (`a5e62e1` / `627cecc`) | Inspected Rust crates & Riela Swift sources | Replacement decision, alternatives & remaining gaps |
| --- | --- | --- |
| `references.tsv` rows `32` (`design-workflow-runner.md`), `277` (`p4-loop-convergence.md`) | `crates/core/noko-runner/src/usage.rs:25–110` (`TokenUsage` merge, `i64::MAX` clamp on `execution.tokens`, `tokio::task_local!` collector), `crates/core/noko-loop/src/budget.rs:10–59` | Replace saturating `i64` scalar persistence and task-local ambient merging with an explicit single-writer keyed ledger, explicit per-field presence, checked `u128` sums, and `Overflow` refusal. Rejected alternative: saturating counters or implicit ambient state (masks accounting loss and breaks concurrent fanout isolation). Remaining gap: loop budget enforcement stays outside `agentusage`. |
| `riela.tsv` rows `54` (`design-loop-engineering-application-gap-closure.md`), `485` (`loop-engineering-application-gap-closure.md`) | `Sources/RielaCore/LoopCostAccumulator.swift:17–86`, `LoopCostEvidence.swift:63–97`, `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:653,696,711–729` | Preserve last-value-wins cumulative semantics within an interval and honest partial coverage tracking; extend from step-level missingness to per-field, per-interval coverage separating `Patch` from `Replace` and explicit `Reset`. Remaining gap: duration tracking, persistent loop cost summaries, and service projections stay open. |
| `references.tsv` rows `216` (`p2-01-workspace-core-contracts.md`), `222` (`p2-08-http-utilities.md`); `issues.tsv` `GAP-BATCH20261203-109, 110, 112` | `crates/ai-agents/noko-ai-agents/src/{core/types.rs:179–193, driver/codex/mapper.rs:111–126, driver/pi_rpc/session.rs:493–505,543–551}`, `crates/services/noko-adapter/src/worker_exec.rs:182` | Preserve vendor-reported `total_tokens` verbatim (never derived from `input + output`) and separate reported cost from model price catalogs. Rejected alternative: bundled/cached/remote rate estimation (conflates estimated bills with reported provider spend). Remaining gap: Pi RPC transport and live/catalog price lookup stay open. |
| `references.tsv` rows `18` (`design-muse-acp-and-unified-usage.md`), `182` (`muse-04-unified-usage.md`); `riela.tsv` rows `76`, `511` (`open-model-provider-routing`), `137` (`design-workflow-usage-discovery.md`) | `vendor/miko/{agent,claude,codex}` and `odin/agentpolicy/usage.odin` | Keep subscription/quota readers in `odin/agentquota`, callable workflow discovery (`cli:workflow usage`) separate, and provider+transport bound before launch with no silent fallback. |
| `references.tsv` rows `19`, `279` (`node-stall-recovery`); `riela.tsv` rows `17`, `518` (`prompt-overflow-guard`) | Cross-checked against `recovery-cases.md` RC3, RC5, RC6 | Distinct serials and generations per attempt ensure retries and failed-attempt evidence account independently without double charging or prompt leakage. |

## Ledger cross-checks (`capabilities.tsv`, `cli-differences.tsv`, `replacements.tsv`, `deferred.tsv`)

- **`capabilities.tsv`:** Rows `595` (subscription usage reader -> `agentquota`),
  `596` (model catalog & pricing -> separate open catalog work), `673–674`
  (vendor execution & process ownership), and `291` (`cli:workflow usage`
  callable workflow discovery) are accurately distinguished and remain **open**
  for end-to-end Odin verification.
- **`cli-differences.tsv:58–59` & `assignments.tsv:288`:** `noko model show`
  and `noko provider save` remain open in catalog/configuration stages; no new
  command root is introduced.
- **`replacements.tsv` & `deferred.tsv`:** All 19 tabulated excluded/deferred
  IDs (all 9 `provider`-gate rows, all 5 `agent-gateway.md` `evidence`-gate
  rows, and 5 Phase 8 deferred rows across `control`, `bundle`, `authoring`,
  and `service`), plus `vemna-reference:gateways-c.md` (`replacements.tsv:377`,
  `evidence`), retain their exact legacy IDs, required consumers, and
  discriminating fixtures, with **zero inherited exclusions** and every
  downstream outcome explicitly **open**.

## Recovery cases (`docs/migration/recovery-cases.md`)

- **`RC3` (Prompt overflow during stall recovery — directly applicable):**
  *Current package checks (pending implementation):* two distinct serials and
  generations for the same step, verified failed attempt (`$0.25`) + successful
  retry (`$0.00` / omitted / absent / withheld), delivered in both orders and
  replayed twice, asserting two sealed rows, exact known-cost counts, sum
  `250000000`, one success line, and zero prompt sentinel in any diagnostic
  (core ledger invariant proved in `rc3_reverse_and_duplicate_witness`).
  *Pending consumer tests:* linked CLI/host oversized-prompt zero-launch,
  provider-rejection single-launch, authorized smaller retry, and `runstate`/
  `runhost` restart allowance checks.
- **`RC5` (Deadline after a partial write — local terminal fencing):**
  *Current package checks (pending implementation):* terminal immutability,
  `Unknown/Discard` mandatory pairing, and refusal of late/conflicting finishes.
  *Pending consumer tests:* `runstore`/`runhost` crash between dispatch and
  receipt, wall-clock expiry across restart, and external reconciliation.
- **`RC6` (Resume attempt or derive new run):**
  *Current package checks (pending implementation):* fresh serial per retry and
  `Wrong_Run` cross-run refusal. *Pending consumer tests:* durable provenance,
  artifact digest verification, and CLI/GraphQL rerun receipt comparison.
- **`RC1`, `RC2`, `RC4`, `RC7`:** Separate history, suspended-answer, timer
  transfer, and review-publication gates outside `odin/agentusage`.

## P6 service and plugin gates (`docs/migration/service.md` and `service.tsv`)

- **`impl-plans/active/p6-plugin-host-catalog.md:325` (`dispatch`, reconciled at
  `:1221`):** Controlled close timeout leaves original cause unknown; `design.md`
  enforces `Unknown/Discard` and preserves primary vs cleanup failure separation
  locally while keeping durable reconciliation open.
- **`impl-plans/active/p6-plugin-host-catalog.md:721–722` (`provider`):**
  Line `721` records synthetic loopback tests for pricing/decisions/generation/
  transcription while line `722` keeps live AI pricing and provider checks open;
  both remain outside this reported-cost ledger stage.
- **`impl-plans/active/p6-plugin-host-catalog.md:1162` (`dispatch`, later
  corrected by `:1171` Array Gather durable recovery and `:1221` reconciliation)
  and `impl-plans/active/p6-server-http-graphql.md:903` (`dispatch`, later
  corrected by `:905` owned Work ingress and `:969` citation corrections):**
  Pure `odin/agentusage` package tests cannot establish durable receipt
  recovery, authenticated CLI/GraphQL parity, competing-owner fencing across
  restart, bounded pagination, or cross-profile isolation. All CLI, GraphQL,
  and restart P6 gates remain **open** downstream.
