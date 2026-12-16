APPROVED

# Design review: `odin/runstate/design.md` (restartable local runs)

Independent design review and Lean 4 formal proof authoring for `odin/runstate`
in Riela session `noko-runstate-session-1`. `odin/runstate/design.md` was
independently audited against `odin/flowrun/{design.md,types.odin,plan.odin,machine.odin,run.odin}`,
`.raven/reference/{impl-plans/active/p4-session-store.md,crates/core/noko-session/src/claim.rs,crates/core/noko-runner/src/runner/execution/{claimed_launch.rs,recovery.rs},Sources/RielaCore/{DeterministicWorkflowRunner+Recovery.swift,WorkflowRuntimePersistenceSnapshot.swift},design-docs/specs/design-node-stall-recovery.md}`,
and `odin-package-design`. `odin/runstate/design.md` was preserved byte-for-byte;
only reviewer-owned `odin/runstate/design-review.md` and
`odin/runstate/proofs/Runstate.lean` were authored.

## Rationale

`odin/runstate/design.md` satisfies every safety, durability, bounded-memory,
replay, `flowrun`-composition, and downstream (`runstore`/`runhost`) usability
requirement with no contradictions or missing invariants:

- **Single-scheduler composition and `flowrun` API alignment:** `odin/runstate`
  reuses `flowrun.Sched`, `flowrun.Ticket`, `flowrun.Plan`, `flowrun.Route`, and
  exact public operations (`sched_init`, `sched_issue`, `sched_stop`,
  `sched_is_live`, `sched_settle_success`, `sched_settle_fail`,
  `plan_node_kind`, `plan_literal`, `plan_route`, `plan_item`, `text_valid`,
  `remaining_ms`) and exact constants (`MAX_BUDGET=256`, `MAX_STEPS=128`,
  `MAX_ITEMS=8`, `MAX_CONCURRENCY=2`, `MAX_TEXT_BYTES=4096`,
  `MAX_JOINED_BYTES=196633`, `MAX_DEADLINE_MS=86399000`) without creating a
  second queue, graph walker, batch cursor, or budget, and without modifying
  `odin/flowrun`. Because `flowrun.plan_compile` enforces that every entry step
  is `.Literal` or `.Fail` (`odin/flowrun/plan.odin:906`) and every literal,
  item, and valid agent result has `1..4096` bytes, every accepted success
  (`Literal`, `Pass`, `Agent`) produces a strictly positive byte count
  (`1..196633`), guaranteeing `Ref`'s positive-length invariant. Retaining
  `flowrun`'s transitive Darwin/adapter imports is explicitly documented per
  `odin-package-design`, while transition logic performs zero IO, clock,
  storage, or heap allocation.
- **Identity, revision, and monotone attempt fencing (I1–I3):** Nonzero `u64`
  `run_id` paired with nonzero SHA-256 digests of admitted definition bytes and
  immutable execution policy binds each run permanently. Guards execute in
  strict order (identity, revision, frozen terminal, command/key/phase/live
  eligibility) before inspecting worker payloads or applying worker timestamps,
  and all rejections leave every logical field and output buffer unchanged.
  `Recover` on reservations replaces active reservations in ascending serial
  order with fresh run-wide attempts, permanently fencing superseded keys.
- **Claim-before-effect and no automatic ambiguous retry (I2, I5):** Separating
  `Reserved` from `Dispatched` with no backward edge distinguishes provably
  unlaunched work (`Reserved` -> `Unlaunched` receipt) from post-dispatch
  uncertainty (`Dispatched` -> `Uncertain` receipt and inclusion in
  `Terminal.uncertain_keys`). Only definite durable commit of a fresh `Dispatch`
  authorizes one invocation; crash after `Dispatch` or a `Lost` completion
  freezes `Ambiguous` without automatic retry, consistent with the reference
  decision to exclude automatic nudges/handover/reruns under unverified local
  teardown.
- **Priority precedence, normalization, and replay determinism:** Strict priority
  order (1: cancellation -> `Cancelled`, 2: `ClockLost` / clock regression /
  deadline expiry -> `Timeout`, 3: stall citing lowest expired serial ->
  `Stalled`, 4: `Recover` with any `Dispatched` -> `Ambiguous`, 5: revision 4095
  nonterminal -> `Exhausted` at 4096) and record normalization (`Stop(Cancel)`,
  `Poll`, `ClockLost`, `Stop(Exhausted)`, malformed agent output -> `Failed`)
  allow `apply_record` to re-run the exact production decision without needing
  discarded proposals or untrusted invalid payloads, hydrating only accepted
  agent success blobs verified by size, `text_valid`, and SHA-256.
- **Explicit resource bounds verified:**
  - **4,096-revision journal cap** (creation at revision 1, terminal-only at
    revision 4096): a maximal 256-step run needs `3 * 256 = 768` core revisions
    (`Reserve`, `Dispatch`, `Complete`), leaving >5x headroom for `Recover` and
    `Progress` records while bounding replay cost and guaranteeing
    `highest_attempt <= 2 * (rev - 1) <= 8190 << 2^64`.
  - **512 KiB workspace budget and 2 KiB record budget:** fixed storage of one
    `196,633`-byte current/final buffer, eight `4,096`-byte child slots
    (`229,401` bytes combined), `256` fixed `Receipt` entries (~`22.5` KiB), and
    head/scheduler/active/terminal metadata (~`1.5` KiB) totals ~`254` KiB,
    leaving >250 KiB headroom inside `512` KiB. A logical `Record` with up to
    two `Key`s, two closed `Receipt`s, and `Terminal` fits in ~`1.1` KiB
    (`<= 2` KiB).
- **Ordered fanout join and reference alignment (I4):** Capturing `wave.n` and
  `sched.joins` around child settlement, indexing child outputs by `ticket.item`,
  encoding the compact JSON array only when `sched.joins` increments, and
  committing terminal receipts atomically matches the `noko-session`/`noko-runner`
  and `RielaCore` separation of pure reconstructible evidence from storage and
  runtime handles while staying strictly within the finite local dialect.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-runstate-session-1` |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/runstate/proofs/Runstate.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/runstate-review.qVFxuED2/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/runstate/proofs/Runstate.lean (1037 declarations, 492 theorems, only propext/Classical.choice/Quot.sound)` |
| Record / recheck logs | `.raven/noko-runstate-record.log` and `.raven/noko-runstate-check.log` absent (initial review turn) |
| Design file SHA-256 (preserved) | `f746868ca341dcec35623da69b2b40b54c6d398f7e35311dd4427f30c334e716  odin/runstate/design.md` |
| Proof file SHA-256 | `7f6cb86ce39210f3ebabdf3c5e824fcbc2436d1a48c2a0376d3aae8105c0de3a  odin/runstate/proofs/Runstate.lean` |
| Digest log | `.raven/runstate-review.qVFxuED2/digests.log` |
| Forbidden-token scan | `.raven/runstate-review.qVFxuED2/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only English word `partial` in 3 doc comments on lines 12, 427, 448) |
| `flowrun` dependency baseline | `deps.py odin/flowrun` passed (exit `0`), confirming isolation from `cmd`/`flowapi`/`aicli`/`pdfcli`/`cliargs` |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/runstate/proofs/Runstate.lean`, namespace `Runstate`)

1. **Bounds, `UInt64` clock/stall guards, and nonwrapping counters:**
   - `jsonEscapeByteLen_le_six`, `jsonBodyBytes_bound`, `jsonElemsBytes_bound`,
     `jsonArrayBytes_le_max`, `jsonArrayBytes_exact_worst_case` (proves compact
     JSON join bound `<= 196,633` bytes and exact constructive witness)
   - `remainingU64_spec`, `remainingU64_pos_and_bounded`,
     `remainingU64_regression_none`, `remainingU64_max_clock_safe`
   - `stalledU64_spec`, `stalledU64_disabled_false`, `stalledU64_max_clock_safe`
     (subtraction guarded by `lastProg <= now`, zero disables, safe at `2^64 - 1`)
   - `canAdvanceRevU64_spec`, `canAllocAttemptsU64_spec`,
     `attempt_headroom_for_pair` (subtraction-before-increment guarantees no
     `UInt64` wrap for `rev <= 4096` and `highest_attempt <= 8190`)
2. **Indexed fanout join completeness and permutation independence:**
   - `writeSlot_same`, `writeSlot_other`, `writeSlot_comm`, `joinComplete_iff`
   - `publishJoin_refuses_partial` (any missing index `< n` blocks publication)
   - `applyCompletions_mem`, `publishJoin_complete_and_permutation_independent`
     (any two distinct-index completion orders covering `0 ..< n` publish the
     exact same input-ordered list of length `n`)
3. **Inductive preservation of `KernelInv` under explicit `flowrun` scheduler assumptions (`schedTicketValid`):**
   - `kernelInit_inv`, `commitTerminal_preserves_inv`, `kernelStep_preserves_inv`,
     `runTrace_preserves_inv`
4. **Exact identity, revision, and attempt fencing:**
   - `wrong_identity_rejected`, `stale_revision_rejected`,
     `stale_dispatch_rejected`, `stale_progress_rejected`,
     `stale_complete_rejected`, `noncommit_preserves_state`
   - `recover_fences_prior_attempts` (every replaced reservation strictly exceeds
     prior `highestAttempt`, fencing all old keys)
5. **Monotonicity, dispatch predecessor, and at-most-once dispatch uniqueness:**
   - `kernelStep_monotone`, `reachable_revision_and_attempt_bounds`
   - `reachable_dispatch_predecessor_and_uniqueness` (across every finite trace
     from `kernelInit`, every dispatched key was previously reserved, every
     reservation has a unique attempt, each logical ticket crosses the dispatch
     boundary at most once, and no dispatched ticket can ever re-enter `active`
     as `Reserved`)
6. **Terminal absorption, priority precedence, ambiguity freeze, and capacity gate:**
   - `terminal_absorbing_step`, `terminal_absorbing_trace`,
     `max_revision_is_absorbing`
   - `cancel_precedes_all`, `timeout_precedes_stall_and_recover`,
     `stall_precedes_recover_and_cites_lowest_serial`
   - `recover_with_dispatched_freezes_ambiguous`, `complete_lost_freezes_ambiguous`
   - `last_slot_dispatch_commits_exhausted`, `last_slot_sink_complete_succeeds`
7. **Executable witnesses (connectable to native cases in `check.py`):**
   - `two_sibling_recovery_and_ambiguity_witness`, `priority_precedence_witness`

## Non-blocking implementation notes and residual assumptions

- **Non-blocking note (`join_array` visibility):** `odin/runstate/design.md`
  line 213 refers to `flowrun`'s "private `join_array`"; in
  `odin/flowrun/run.odin:202`, `join_array` is public (unannotated). Implementing
  an identical `u32`-length encoder inside `runstate` (or calling
  `flowrun.join_array` with checked conversions) satisfies the byte-for-byte
  requirement.
- **Non-blocking note (canonical fields during implementation):** Enforce
  rejecting non-empty supplied bytes for local nodes (`Literal`, `Pass`, `Fail`)
  and `Ok` on `Fail` as `Invalid`, and maintain deterministic ascending-serial
  ordering for `Active`, `uncertain_keys`, and `closed_receipts` across both
  `prepare` and `apply_record`.
- **Specification boundary:** `Runstate.lean` proves the stated mathematical
  transition, fencing, priority, capacity, and join properties under explicit
  `flowrun` ticket assumptions (`schedTicketValid`). Odin compilation, memory
  layout/size bounds, SHA-256 verification, zero hot-path allocation,
  poisoned-borrow safety, serialization-independent reconstruction, and storage
  CAS/host behavior remain outside the Lean proof and must be verified by
  Quint (`model.qnt`), external Odin ITF replay with semantic negative controls,
  and native consumer/recovery tests.
- **Approval scope:** Strictly covers `odin/runstate/design.md` (`f746868c…`),
  `odin/runstate/design-review.md`, and `odin/runstate/proofs/Runstate.lean`
  (`7f6cb86c…`). Any edit to `design.md` or `Runstate.lean` invalidates this
  approval and requires re-running `.raven/raven lean prove` and fresh review.
