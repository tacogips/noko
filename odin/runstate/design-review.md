APPROVED

# Design review: `odin/runstate/design.md` (restartable local runs)

Independent design review and Lean 4 formal proof re-verification for
`odin/runstate` in Riela session `noko-runstate-session-2` (renewing design
approval after session rotation from `noko-runstate-session-1`, where
`proof-recheck` exited `1` in `.raven/noko-runstate-recheck.log` and
`.raven/noko-runstate-check.log` because
`.raven/design-runstate-noko-runstate-session-2.sha256` was absent).

`odin/runstate/design.md` and `odin/runstate/proofs/Runstate.lean` were
independently re-audited against `odin/flowrun/{design.md,types.odin,plan.odin,machine.odin,run.odin}`,
`docs/migration/{README,runtime,implementation-order,recovery-cases,service,replacements,assignments}.md`,
`docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,service,issues}.tsv`,
the pinned Noko `a5e62e1` sources under `.raven/durable/evidence.diar1eba/noko/`,
the pinned Riela `627cecc` sources under `.raven/durable/evidence.diar1eba/riela/`,
and `.agents/skills/odin-package-design/SKILL.md`.

Previously accepted `odin/runstate/design.md` (`f746868c…`) and
`odin/runstate/proofs/Runstate.lean` (`7f6cb86c…`) remain sound and were
preserved byte-for-byte. Only reviewer-owned `odin/runstate/design-review.md`
was updated for `noko-runstate-session-2` to record fresh proof/dependency
evidence and full migration-ledger, recovery-case, and P6-service traceability.
No production Odin code, `odin/flowrun`, vendor file, gate script, or git state
was modified.

## Rationale

`odin/runstate/design.md` satisfies every safety, durability, bounded-memory,
replay, `flowrun`-composition, and downstream (`runstore`/`runhost`) usability
requirement for this stage with no blocking contradictions or missing invariants:

- **Single-scheduler composition and `flowrun` API alignment:** `odin/runstate`
  reuses `flowrun.Sched`, `flowrun.Ticket`, `flowrun.Plan`, `flowrun.Route`, and
  exact public operations (`sched_init`, `sched_issue`, `sched_stop`,
  `sched_is_live`, `sched_settle_success`, `sched_settle_fail`,
  `plan_node_kind`, `plan_literal`, `plan_route`, `plan_item`, `text_valid`,
  `remaining_ms`, `join_array`) and exact constants (`MAX_BUDGET=256`,
  `MAX_STEPS=128`, `MAX_ITEMS=8`, `MAX_CONCURRENCY=2`, `MAX_TEXT_BYTES=4096`,
  `MAX_JOINED_BYTES=196633`, `MAX_DEADLINE_MS=86399000`) verified against
  `odin/flowrun/{types,machine,run}.odin` without creating a second queue, graph
  walker, batch cursor, or budget, and without modifying `odin/flowrun`.
  Retaining `flowrun`'s transitive Darwin/adapter imports is explicitly
  documented per `odin-package-design`, while transition logic performs zero IO,
  clock, storage, or heap allocation.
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
  freezes `Ambiguous` without automatic retry.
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
    leaving >250 KiB headroom inside `512` KiB. A logical `Record` fits within
    `2` KiB.
- **Ordered fanout join (I4):** Capturing `wave.n` and `sched.joins` around
  child settlement, indexing child outputs by `ticket.item`, encoding the
  compact JSON array only when `sched.joins` increments, and committing terminal
  receipts atomically guarantees complete, permutation-independent ordered joins.

## Archived reference mapping, alternatives, and replacement decisions

Archived statuses and checkboxes are treated as evidence only, never as
completion claims or executable instructions.

### Noko `a5e62e1` (`docs/migration/references.tsv` -> `.raven/durable/evidence.diar1eba/noko/`)

- **`references.tsv` row `19` (`design-docs/specs/design-node-stall-recovery.md`),
  row `279` (`impl-plans/active/p4-node-stall-recovery.md`), row `298`
  (`impl-plans/active/p4b-08-noko-runner-core-watchdog.md`), and Rust
  `crates/core/noko-runner/src/stall/{decision,progress}.rs`,
  `crates/core/noko-runner/src/runner/execution/recovery.rs`:**
  - *Evidence:* Rust separates non-heartbeat progress events from keepalive
    heartbeats (`is_heartbeat`), enforces `LegacyTeardownPolicy::Unverified`
    fail-closed termination when external teardown cannot be proved, and
    prevents claimed handover orphans from being redispatched (`recovery.rs:37-63`).
  - *Alternative and replacement decision:* Rust's escalating `Nudge`, `Rerun`,
    and `HandoverRestart` policies require verified monitored adapter teardown
    and conversational backend session IDs. For the local `runstate` transition
    kernel, automatic nudges, handover restarts, and post-dispatch reruns are
    explicitly excluded: a stall or post-dispatch takeover freezes `Stalled` or
    `Ambiguous` with explicit `Uncertain` receipts and requires a fresh run ID
    and explicit operator/host authorization to retry.
  - *Observable outcome / remaining gap:* Progress requires authenticated,
    strictly-later timestamps on the exact dispatched `Key`; heartbeats never
    reset stall timers. Redacted handover synthesis and monitored-adapter
    teardown remain downstream in `agentpolicy`/`codexturn`/`runhost`.
- **`references.tsv` row `282` (`impl-plans/active/p4-session-store.md`), row
  `292` (`impl-plans/active/p4b-02-noko-session-contracts.md`), row `293`
  (`impl-plans/active/p4b-03-noko-store-sqlite-extensions.md`), row `280`
  (`impl-plans/active/p4-runner-core.md`), row `281`
  (`impl-plans/active/p4-runner-nested-fanout.md`), row `299`
  (`impl-plans/active/p4b-09-noko-runner-nested-fanout-e1.md`), row `417`
  (`impl-plans/completed/wave5-lean-nested-distributed.md`), and Rust
  `crates/core/noko-session/src/{claim,store,local_fanout}.rs`,
  `crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_rounds,local_fanout_settlement}.rs`:**
  - *Evidence:* `ClaimedSessionStore` (`claim.rs:8-160`) enforces atomic exact
    expected-snapshot/generation fencing, separates pure session state from
    SQLite (`p4-session-store.md:9`), pins fanout waves before child admission,
    and requires digest-verified ordered receipts. `claimed_launch.rs:57-99`
    verifies fresh snapshot preconditions before running under a claim.
  - *Alternative and replacement decision:* Instead of porting Rust's SQLite
    generation-13/14 row/JSONB schema, dynamic JSON fanout pointers, or nested
    child sessions directly into `runstate`, `odin/runstate` defines a
    serialization-independent `Header` + `Record` journal over `flowrun.Sched`
    with fixed-width fields and SHA-256 `Ref` digests, delegating atomic CAS
    storage and crash durability to `runstore` and process/grant ownership to
    `runhost`.
  - *Observable outcome / remaining gap:* Every transition checks identity,
    expected revision, terminal freeze, and live key equality before payload
    inspection, and reconstructs identically from `Header` + `Record` + verified
    blobs. Physical CAS persistence, exclusive root locks, nested sessions, and
    cross-process fanout recovery remain pending `runstore`/`runhost`.
- **`references.tsv` rows `140` (`impl-plans/active/d39-10-cli-run-session-task-commands.md`),
  `143` (`impl-plans/active/d39-13b-tests-session-task-gc-services.md`), `194`
  (`impl-plans/active/p0-11-noko-cron.md`), `312`
  (`impl-plans/active/p6-plugin-host-catalog.md`), and `314`
  (`impl-plans/active/p6-server-http-graphql.md`):**
  - *Evidence:* Define cross-package recovery, retention, cron admission, and P6
    service/plugin boundaries; mapped under RC1–RC4 and P6 gates below.

### Riela `627cecc` (`docs/migration/riela.tsv` -> `.raven/durable/evidence.diar1eba/riela/`)

- **`riela.tsv` rows `25` (`design-docs/specs/design-bounded-fanout-join-workflow-execution.md`),
  `44` (`design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md`),
  `390` (`impl-plans/completed/bounded-fanout-join-workflow-execution.md`), and
  Swift `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`:**
  - *Evidence:* Riela validates fanout graphs before dispatch, aggregates
    indexed branch outputs strictly in original item order regardless of
    completion order, and requires reducer acceptance even for a successful
    subprocess.
  - *Alternative and replacement decision:* Rather than multi-step branch
    sub-paths, JSON Pointer `itemsFrom` resolution, dependency edges between
    siblings, or `collect-all` failure policies, `odin/runstate` preserves
    `flowrun`'s bounded fail-fast local wave (`1..8` literal items, concurrency
    `1..2`, single worker step per item, compact JSON array join) so there is
    one scheduler and no dialect drift.
- **`riela.tsv` row `125` (`design-docs/specs/design-work-runtime-consolidation.md`,
  lines `74–86`) and Swift
  `Sources/RielaCore/{DeterministicWorkflowRunner+Recovery,WorkflowRuntimePersistenceSnapshot,SQLiteWorkflowRuntimePersistenceStore}.swift`:**
  - *Evidence:* `DeterministicWorkflowRunner+Recovery.swift:48-99` checks
    workflow identity on resume and returns existing terminal results
    immediately without relaunching; `WorkflowRuntimePersistenceSnapshot.swift:3-80`
    separates reconstructible persistence evidence from runtime handles;
    `design-work-runtime-consolidation.md:79-82` separates reservation
    (`reserveDispatch`) from fenced launch (`SpecialistDispatchLaunchPhase`).
  - *Alternative and replacement decision:* Unlike Riela's `--retry-failed-step`
    and budget-failure reopening (`DeterministicWorkflowRunner+Recovery.swift:62-75`),
    `odin/runstate` makes every terminal state strictly absorbing (no reopening
    failed/exhausted runs or budget resets in place); reruns require a fresh
    `run_id` and explicit caller authorization.
- **`riela.tsv` rows `17` (`design-docs/specs/design-agent-prompt-overflow-guard.md`),
  `456` (`impl-plans/completed/instance-control-05-child-admission-gate.md`),
  `457` (`impl-plans/completed/instance-control-06-parent-admission-runtime.md`),
  `518` (`impl-plans/completed/prompt-overflow-guard-04-failure-kind-consumers.md`),
  `576` (`impl-plans/completed/ssg2-02-fragment-hydration.md`), `609`
  (`impl-plans/completed/wh-02-runner-suspend.md`), and `670`
  (`impl-plans/fresh-run-identity-hydration.md`):**
  - *Evidence:* Inform RC1–RC4 cross-package invariants; all storage/host/UI
    mechanics remain outside `odin/runstate`.

## Migration ledger, exclusions, and deferred items

No historical exclusion is inherited as satisfied by `odin/runstate`.

| Ledger / Row | Exact ID | Rust disposition / Gate | Consumer & Fixture | Status in `odin/runstate` |
| --- | --- | --- | --- | --- |
| `capabilities.tsv:1500` | `vemna-plan:active:run06a-fanout.md` | `replaced` | `runstate` + `runhost` / cross-process ordered fanout fixture | Kernel ordered join & recovery specified; cross-process restart fixture **open** |
| `capabilities.tsv:1331,1497,1499,1580` | `vemna-plan:active:{p4-core-node-stall-recovery,run05-runevent-stall,run05-runner-stall-watchdog,run05-stall-model-validate}.md` | `replaced` | `runstate` + `runhost` + `agentpolicy` / stall watchdog & handover fixture | Kernel progress/stall fencing specified; host watchdog & handover **open** |
| `capabilities.tsv:723,726` | `vemna-feature:core-b.md:15. Fanout scheduling and change evidence`; `vemna-feature:core-a.md:Nested sessions: ...` | `ported` | `runstate` + `runhost` + `flowplan` / nested/fanout fixture | Bounded local wave only; nested sessions, git change evidence & cross-workflow **open** |
| `capabilities.tsv:70,166-168,250-252,257` | `cli:session {list,continue,rerun,resume,status,progress,health,reconcile}` | `ported` | CLI + `runhost` + `runstore` / session CLI fixtures | Kernel exposes pure status/terminal/recover transitions; CLI surface **open** |
| `replacements.tsv:61,111` (`capabilities.tsv:614`) | `subsystem:CRielaSQLite3`; `vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported)` | `excluded` (`c_shim`) -> `storage` | `runstore` / torn-transaction & reopen fixture | Out of scope for pure kernel; **open** in `runstore` |
| `replacements.tsv:137` (`capabilities.tsv:655`) | `vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6)` | `excluded` (`superseded_d25`) -> `storage` | `runstore` + `catalog` / persistence & history coding fixture | Kernel defines pure `Header`/`Record` contract; durable storage **open** |
| `replacements.tsv:104,106` (`capabilities.tsv:557,559`) | `vemna-feature:cli-4.md:Part B - ... history persistence ...`; `Part D - resolution, workflow run, validate/inspect ...` | `excluded` (`superseded_d25`) -> `workflow` | `runhost` + `catalog` + CLI + GraphQL / catalog fanout reload fixture | Kernel consumes compiled `flowrun.Plan`; catalog/CLI/GraphQL **open** |
| `replacements.tsv:50` (`capabilities.tsv:103`, `cli-differences.tsv:27`) | `cli:bot resume` (`noko bot resume`) | `excluded` (`superseded_d25`) -> `topic` | `topic` / MainBot topic resume fixture | Out of scope for `runstate`; **open** |
| `cli-differences.tsv:47,51,53-56` | `noko worker status`, `noko gql {inspect-session,session,session-health,session-progress,workflow-session}` | `missing_catalog_paths` / `uncatalogued_live_leaves` | Catalog + CLI + GraphQL service / discovery & parity fixtures | Out of scope for `runstate`; **open** |
| `deferred.tsv:28,38,62` | `desktop:run-detail` (`lifecycle`), `vemna-feature:app-web.md:S3. ...` (`supervision`), `desktop:ops-run` (`operations`) | Phase 8 deferred | Desktop/web operator surfaces | Out of scope for `runstate`; **open** |
| `issues.tsv:2,3,93,95,96,140-143` | `GAP-FANOUT-01..02`, `GAP-P705C-01,03,04`, `GAP-P722C-01..04` | Open historical defects | `runstore` (pinned fd, policy vs transient IO, lock wait), authoring/service (fanout diagnostics), formal specs | `runstate` enforces pure fail-closed replay & join proofs; storage/service gaps **open** |

## Recovery cases (`docs/migration/recovery-cases.md`)

- **RC1 (New work with damaged history):** `odin/runstate` design and Lean
  proofs enforce permanent nonzero `run_id` binding, contiguous revision
  folding, digest-verified result hydration, and fail-closed rejection on any
  missing, truncated, reordered, or corrupted record/blob. Separating identity
  reservations from bulk payloads, surviving pruning, counting zero prior
  payload reads on fresh launch, and refusing allocation on damaged indices
  remain **pending** in `runstore`, `catalog`, and `runhost`.
- **RC2 (Waiting for an answer across process loss):** `odin/runstate` preserves
  completed fanout siblings across `Recover`, fences superseded reservations
  with fresh attempts, and commits settlement and continuation atomically.
  Suspended question nodes, typed response contracts pinned to revision, empty
  resume redisplay, and concurrent CLI/service answer consumption are outside
  the finite local dialect and remain **pending** in `flowplan`, `planhost`,
  `runstore`, `runhost`, and service.
- **RC3 (Prompt overflow during stall recovery):** `odin/runstate` requires
  authenticated strictly-later `Progress` on the exact dispatched `Key`
  (heartbeats and duplicate timestamps are `Idle`), cites the lowest expired
  serial on `Stalled`, rejects late completions from fenced attempts, and never
  retries an uncertain/dispatched attempt automatically. Prompt-size guards,
  redacted handover assembly, explicit smaller-input retry with renewed
  authorization, and per-attempt cost deduplication remain **pending** in
  `agentpolicy`, `codexturn`, `agentusage`, and `runhost`.
- **RC4 (Timer fires during ownership transfer):** `odin/runstate` fences
  `Dispatch` on exact `(Identity, Ticket, attempt)` and expected revision,
  replaces only `Reserved` entries atomically on `Recover`, and freezes
  `Ambiguous` when any entry is `Dispatched`. Paused-timer ownership transfer,
  recurring schedule occurrence deduplication, remote-only grant isolation, and
  cross-process CAS/lease locks remain **pending** in `runstore`, `catalog`,
  scheduler, and remote workers.

## Service and plugin P6 gates (`docs/migration/service.md`, `docs/migration/service.tsv`)

- **`impl-plans/active/p6-server-http-graphql.md`:** Historical open `dispatch`
  line `903` (`service.tsv` row `63`: pre-admission queue, catalog listener
  wiring, shutdown join, custody on uncertain publisher failure) preceded owned
  catalog Work ingress at lines `905–909` and the P6C-11 citation corrections at
  line `969` (superseding `:492`, `:517/:518`, and `:586`; P6C-12 final gate).
  Historical `dispatch` and `replay` lines `384–873` (`service.tsv` rows `4–61`)
  likewise remain open for Odin.
- **`impl-plans/active/p6-plugin-host-catalog.md`:** Historical open `dispatch`
  line `1162` (`service.tsv` row `111`: mixed-route/external Array Gather
  recovery) preceded durable Array Gather recovery at lines `1171–1174`
  (trusted-stop reopen vs uncertain-stop refusal) and P6C-11e gate
  reconciliation at line `1221` (mapping remaining catalog gaps without proving
  closure). Historical `records` lines `392–751` (`service.tsv` rows `77–109`)
  remain open for Odin `runstore`.
- **Coverage boundary:** `odin/runstate` package tests, Lean proofs, Quint
  checks, ITF replay, and external consumer tests establish pure in-process
  transition/fencing/join/rebuild parity only. They do **not** establish CLI
  dispatch, authenticated loopback GraphQL control, SQLite/journal crash
  durability (`runstore`), or real cross-process restart (`runhost`); all of
  those remain explicitly pending their respective downstream stages.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-runstate-session-2` (re-verifying `noko-runstate-session-1` design & proof) |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` |
| Prior logs inspected | `.raven/noko-runstate-recheck.log` (`Missing or changed approval for odin/runstate in noko-runstate-session-2`), `.raven/noko-runstate-check.log` (exit `1`, same missing session-2 snapshot), `.raven/noko-runstate-record.log` (Session 1 record OK, 0 compilation failures) |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/runstate/proofs/Runstate.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/runstate-review.yi71cV9O/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/runstate/proofs/Runstate.lean (1037 declarations, 492 theorems, only propext/Classical.choice/Quot.sound)` |
| `deps.py` (`odin/runstate`) | Exit `0` (`.raven/runstate-review.yi71cV9O/deps-runstate.log`): `odin/{adapter,flowgraph,flowrun,runstate}`, `vendor/miko/{agent,claude,process,wire}` (isolated from `flowapi`, `cmd`, `vendor/raven`) |
| `deps.py` (`odin/runstate/replay`) | Exit `0` (`.raven/runstate-review.yi71cV9O/deps-replay.log`): same plus `odin/runstate/replay`, `vendor/raven/quint-odin` |
| Design file SHA-256 (preserved) | `f746868ca341dcec35623da69b2b40b54c6d398f7e35311dd4427f30c334e716  odin/runstate/design.md` |
| Proof file SHA-256 (preserved) | `7f6cb86ce39210f3ebabdf3c5e824fcbc2436d1a48c2a0376d3aae8105c0de3a  odin/runstate/proofs/Runstate.lean` |
| Digest log | `.raven/runstate-review.yi71cV9O/digests.log` |
| Forbidden-token scan | `.raven/runstate-review.yi71cV9O/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only English word `partial` in 3 doc comments on lines 12, 427, 448; zero forbidden constructs) |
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
7. **Executable witnesses (connected to native differential cases in `check.py`):**
   - `two_sibling_recovery_and_ambiguity_witness`, `priority_precedence_witness`

## Non-blocking notes, specification boundary, and remaining gaps

- **Non-blocking note (`join_array` visibility):** `odin/runstate/design.md`
  line 213 refers to `flowrun`'s "private `join_array`"; in
  `odin/flowrun/run.odin:202`, `join_array` is public (unannotated). Using an
  identical `u32`-length encoder inside `runstate` or calling
  `flowrun.join_array` with checked conversions satisfies the byte-for-byte
  requirement.
- **Non-blocking note (canonical fields during implementation):** Enforce
  rejecting non-empty supplied bytes for local nodes (`Literal`, `Pass`, `Fail`),
  rejecting `Complete(.Success)` on `.Fail`, rejecting caller-submitted
  `Stop(.Exhausted)` in `prepare`, and maintaining deterministic
  ascending-serial ordering for `Active`, `uncertain_keys`, and
  `closed_receipts` across both `prepare` and `apply_record`.
- **Specification boundary:** `Runstate.lean` proves the stated mathematical
  transition, fencing, priority, capacity, and join properties under explicit
  `flowrun` ticket assumptions (`schedTicketValid`). Odin compilation, memory
  layout/size bounds, SHA-256 verification, zero hot-path allocation,
  poisoned-borrow safety, serialization-independent reconstruction, and storage
  CAS/host behavior remain outside the Lean proof and are verified separately
  by Quint (`model.qnt`, `--backend rust`), external Odin ITF replay with
  semantic negative controls, native debug/optimized tests, and consumer tests.
- **Remaining stage gaps:** Session-2 approval recording
  (`scripts/verify-design.sh runstate record`), fresh session-2 command
  verification (`check.py`, `trace_coverage.py`, `odin test`, `mise run build:noko`),
  and independent implementation review remain owned by the subsequent Riela
  gates; downstream `runstore`, `runhost`, CLI, GraphQL, RC1–RC4 end-to-end,
  and P6 service checks remain open outside `odin/runstate`.
- **Approval scope:** Strictly covers `odin/runstate/design.md` (`f746868c…`),
  `odin/runstate/design-review.md`, and `odin/runstate/proofs/Runstate.lean`
  (`7f6cb86c…`) for `noko-runstate-session-2`. Any edit to `design.md` or
  `Runstate.lean` invalidates this approval and requires re-running
  `.raven/raven lean prove` and fresh review.
