# Production Review: `odin/runstate`

**Verdict: APPROVED**

**Reviewer:** Gemini 4 Neon (independent production review, Riela session `noko-runstate-session-2`, review after `verify-attempt-2-exec-91`)
**Scope reviewed:** Full current production sources (`admission.odin`, `journal.odin`, `transition.odin`, `rebuild.odin`), native test suite (`admission_test.odin`, `cuts_test.odin`, `rebuild_test.odin`, `revocation_test.odin`, `takeover_test.odin`), external consumer (`consumer/{main,branch,waves,capacity,clock}.odin`), formal artifacts and harnesses (`proofs/Runstate.lean`, `vectors/{Priority.lean,main.odin}`, `model.qnt`, `replay/main.odin`, `trace_coverage.py`, `check.py`), stage docs (`design.md`, `design-review.md`, `implementation.md`, `tests.md`), `odin/flowrun/{design.md,types.odin,machine.odin,run.odin}`, `mise.toml`, `scripts/{verify-design.sh,migration/verify.py}`, migration ledgers (`docs/migration/{README,implementation-order,recovery-cases,service,replacements}.md` and `{references,riela,capabilities,cli-differences,deferred,replacements,service}.tsv`), archived reference sources under `.raven/durable/evidence.diar1eba/{noko,riela}/`, and fresh `.raven/noko-runstate-check.log` (`2026-12-17 07:12:55`, strictly newer than every file in `odin/runstate/`).
**Files written by this review:** `odin/runstate/review.md` only (no implementation, proof, design, gate, vendor, or git edits).

---

## Executive Summary

All blocking findings from the prior review pass are resolved, and the fresh session-2 verification run in `.raven/noko-runstate-check.log` passed every required gate with exit `0` and zero regressions:

1. **Prior Finding 1 RESOLVED (`odin/runstate/implementation.md`, `odin/runstate/tests.md`):** Both files removed the stale "incomplete / not ready" disclaimers and now accurately record the verified kernel behavior, exact verification commands, complete log/artifact paths, exit statuses, Lean 4 proof scope vs. finite Quint bounds, all 25 per-case `trace_coverage.py` counts, archived reference mappings, RC1–RC4, P6 service lines, and non-inherited historical exclusions, while honestly reporting the sandbox-blocked repository-wide `mise run test` runs as separate/open.
2. **Prior Finding 2 RESOLVED (`odin/runstate/rebuild_test.odin:8-51`):** `test_capacity_and_fail_replay_guards` now tests (a) rejection of caller-submitted `Stop(.Exhausted)` in `prepare` at revision `MAX_REVISION - 1` (`4095`) with empty record and unchanged head (`s^ == saved^`), (b) rejection with candidate buffer revocation (`scratch.revision == 0`) in `apply_record` for `Stop(.Exhausted)` at `4095` under regressed (`now_ms = 1`), expired (`100`), and stalled (`12`) timestamps, and (c) rejection with candidate revocation in `apply_record` for a forged `Complete(.Success)` record on a `.Fail` node. Native test count rose from `13/13` to `14/14` passing in both `-o:none` and `-o:speed`.

Approval is strictly scoped to the `odin/runstate` pure transition kernel stage. Downstream `runstore`, `runhost`, CLI, GraphQL, and cross-process restart coverage remain explicitly open for their respective stages.

---

## Fresh Verification Evidence (`.raven/noko-runstate-check.log`)

- **Check log timestamp:** `2026-12-17 07:12:55` (newer than latest package files: `implementation.md` / `tests.md` at `07:06:04`, `design-review.md` at `06:23:00`, `rebuild_test.odin` at `03:54:38`).
- **Session-2 approval snapshot (`.raven/design-runstate-noko-runstate-session-2.sha256`):** Matches current files byte-for-byte:
  - `f746868ca341dcec35623da69b2b40b54c6d398f7e35311dd4427f30c334e716  odin/runstate/design.md`
  - `4ba512fff9fc330f339f3c0918379471c3b4225305c63ecdeebb9d0805c2ef5b  odin/runstate/design-review.md`
  - `7f6cb86ce39210f3ebabdf3c5e824fcbc2436d1a48c2a0376d3aae8105c0de3a  odin/runstate/proofs/Runstate.lean`
- **Artifact directories from the authoritative `verify-attempt-2-exec-91` run:**
  - Native test binaries: `.raven/runstate.bovh1ebz/`
  - Replay traces: `.raven/traces.6903422594/` (1,000 traces, 60 steps, seed `12345`)
  - Kernel vectors, consumer, negative traces, and semantic mutants: `.raven/runstate-kernel.l5x2iu4s/`

| Gate in `.raven/noko-runstate-check.log` | Exit | Observed Result |
| --- | --- | --- |
| `sh scripts/verify-design.sh runstate recheck` (pre-check & post-check) | `0` / `0` | `axiom audit ok: odin/runstate/proofs/Runstate.lean (1037 declarations, 492 theorems, only propext/Classical.choice/Quot.sound)`; all 3 SHA-256 checks `OK` |
| `deps.py odin/runstate --require odin/flowrun --forbid odin/flowapi --forbid odin/cmd --forbid vendor/raven` | `0` | `odin/{adapter,flowgraph,flowrun,runstate}`, `vendor/miko/{agent,claude,process,wire}` |
| `deps.py odin/runstate/replay --require odin/runstate --require vendor/raven/quint-odin` | `0` | Same sources plus `odin/runstate/replay` and `vendor/raven/quint-odin` |
| `odin test odin/runstate -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` | `0` | `Finished 14 tests in 2.117708s. All tests were successful.` |
| `odin test odin/runstate -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` | `0` | `Finished 14 tests in 2.380589s. All tests were successful.` |
| `.raven/raven quint check odin/runstate/model.qnt` | `0` | Clean model type/syntax check |
| `quint test odin/runstate/model.qnt --backend rust --match '_run$'` | `0` | `12 passing (1022ms)` (`reverse`, `forward`, `takeover`, `duplicate`, `stall`, `timeout`, `cancel`, `lost`, `regression`, `sampled`, `progress`, `budget`) |
| `python -B odin/runstate/trace_coverage.py` | `0` | `Replayed 1000 traces (runstate) leaks=0 bad_frees=0`; positive hits across all 25 required buckets (`clock_regress: 26`, `cancel_success: 35`, `lost: 37`, `progress: 102`, `replacement: 184`, `forward_join: 29`, `reverse_join: 30`, `terminal.1..7` all positive) |
| `python -B odin/runstate/check.py` | `0` | Both `none` and `speed`: `3200` unique Lean/Odin `decide_priority` vectors match byte-for-byte (`lean.log`, `{none,speed}-vectors.log`), consumer outputs `runstate consumer ok: 5 allocation sites, 196633 bytes`, 12 directed traces replay with `leaks=0 bad_frees=0`, 7 malformed trace negative controls reject cleanly, and all 3 semantic mutants (`fence`, `ambiguous`, `order`) run pristine -> exact `STATE_MISMATCH` field oracle -> byte-verified restore -> restored baseline |
| `mise run build:noko` | `0` | Application binary builds cleanly; `odin/flowrun`, `mise.toml`, `scripts/`, and `vendor/` untouched |

**Proof vs. finite-model boundary:** `Runstate.lean` proves the stated mathematical transition, fencing, priority, capacity (`<= 4096` revisions / `<= 8190` attempts), and join properties under explicit `schedTicketValid` assumptions; it does not prove Odin compilation, memory layout, SHA-256, allocator behavior, storage durability, clock continuity, or host processes. Those are tested separately by compile-time `#assert` bounds (`Workspace <= 512 KiB`, `Record <= 2 KiB`), native `-o:none`/`-o:speed` bad-memory tests, `model.qnt` (`id in {1,2}`, `budget in {2,3,4}`, `deadline=40`, `stall=5`, 4-ticket DAG, 1,000 × 60-step traces, seed `12345`), external `replay/`, and external `consumer/`.

**Repository-wide `mise run test` status (outside `odin/runstate`):** `implementation.md` and `tests.md` accurately note that full-suite `mise run test` failed in the sandbox at `odin/pdfcli/tests/check.py:248` (`AF_UNIX` `sock.bind` `Operation not permitted`, `.raven/runstate-full-test.log`) and was interrupted during `test:aicli` in later attempts (`.raven/runstate-session-2-full-test-current.log`, `.raven/runstate-terra-full-test.log`). That environment/sandbox limit is outside `odin/runstate` and is not misrepresented as a pass.

---

## Source & Contract Audit Summary

- **Single-scheduler composition (`admission.odin`, `journal.odin`, `transition.odin`):** Composes `flowrun.Sched`, `flowrun.Ticket`, `flowrun.Plan`, `flowrun.Route`, and public operations (`sched_init`, `sched_issue`, `sched_stop`, `sched_is_live`, `sched_settle_success`, `sched_settle_fail`, `plan_node_kind`, `plan_literal`, `plan_route`, `plan_item`, `text_valid`, `remaining_ms`) with zero duplicate queue, graph walker, batch cursor, or budget.
- **Identity, revision, and monotone attempt fencing (`admission.odin:44-127`, `transition.odin:131-249`):** Strict guard order (`Rejected_Identity` -> `Rejected_Revision` -> `Frozen` -> counter bounds -> `check_command` / `worker_slot` full `Key` + `Active_Phase` + `sched_is_live` check) runs before inspecting worker payloads or timestamps. Rejections never mutate `current`. `replacement_wave` sorts ascending by serial and allocates fresh run-wide attempts atomically, permanently fencing superseded keys.
- **Claim-before-effect and no automatic ambiguous retry (`transition.odin:38-128, 172-249`):** Strict `Reserved` -> `Dispatched` separation with no backward edge. `freeze` closes `.Reserved` entries as `.Unlaunched` and `.Dispatched` entries as `.Uncertain` (recording `Terminal.uncertain` in ascending serial order and `r.closed` in ascending serial order). `Recover` with any `.Dispatched` commits `.Ambiguous` (Priority 4); `Complete(.Lost)` freezes `.Ambiguous` with the lost key marked `.Uncertain`. `apply_record` and `rebuild` are pure and confer zero launch authority.
- **Priority precedence & journal cap (`admission.odin:75-94`, `transition.odin:172-248`):** Strict Priority 1 (`Cancel`) > 2 (`Clock_Lost` / regression / expiry -> `Timeout`, high-water `last_ms`) > 3 (`Stalled`, lowest expired serial) > 4 (`Recover` with `Dispatched` -> `Ambiguous`) > 5 (nonterminal at revision `4095` -> discarded and committed as `Stop(.Exhausted)` at `4096`). Normalization preserves replay determinism without discarded proposals or invalid agent bytes.
- **Deterministic ordered fanout join & bounded memory (`journal.odin:78-194`, `transition.odin:98-127`, `rebuild.odin`):** `join_items` matches `flowrun.join_array` byte-for-byte (`"`, `\` escaped, `0x01..0x1f` as `\u00xx`, `/` and UTF-8 unchanged, max `196,633` bytes), triggered only when `scheduler.joins` increments. Zero heap allocations in transitions; `#assert(size_of(Workspace) <= 512*1024)` and `#assert(size_of(Record) <= 2048)`; revoked views guarded on `s == nil || s.revision == 0` and slice bounds; `apply_record` / `rebuild` revoke candidate/both buffers on any failure.
- **Serialization-independent recovery & external consumer (`cuts_test.odin`, `rebuild_test.odin`, `takeover_test.odin`, `consumer/*.odin`):** Reconstructs from field-wise header/record copies after every transition (including 72 crash cuts across `Before`/`Lost_Ack`/`After` and sibling overlap, failed staging, missing/forged blobs, 27 corrupt-record variants, gaps, duplicates, reorders, post-terminal records, surplus/truncation, and rejections). External consumer exercises the full `design.md:293-305` matrix via the opaque public API only, with direct `flowrun.Sched` comparison, zero hot-path allocations, poisoned borrows, and 5-site `Fail_Alloc` injection (`live == 0`).

---

## Archived Reference Mapping, Alternatives & Replacement Decisions

Archived plans and checkboxes were inspected as evidence only, never as completion claims or executable instructions. All referenced files were verified under `.raven/durable/evidence.diar1eba/{noko,riela}/`.

- **Noko `a5e62e1` (`references.tsv` -> `.raven/durable/evidence.diar1eba/noko/`):**
  - `references.tsv:19` (`design-docs/specs/design-node-stall-recovery.md`), `references.tsv:279` (`impl-plans/active/p4-node-stall-recovery.md`), `crates/core/noko-runner/src/{stall/decision.rs,runner/execution/recovery.rs}`: Rust distinguishes progress from heartbeats and prevents claimed handover orphans from redispatching, while also supporting escalating `Nudge`/`Rerun`/`HandoverRestart` policies. **Replacement decision:** `odin/runstate` preserves non-heartbeat strictly-later `Progress` and fail-closed uncertainty, and explicitly replaces automatic post-dispatch nudges/reruns with an absorbing `Stalled` / `Ambiguous` terminal commit carrying `Uncertain` receipts. **Remaining gap:** Redacted handover synthesis and monitored adapter teardown belong downstream in `agentpolicy`/`codexturn`/`runhost`.
  - `references.tsv:282` (`impl-plans/active/p4-session-store.md`), `crates/core/noko-session/src/{claim.rs,store.rs,local_fanout.rs}`, `crates/core/noko-runner/src/runner/execution/{claimed_launch.rs,local_fanout_settlement.rs}`: `ClaimedSessionStore` enforces exact expected-snapshot/generation fencing and pinned fanout waves. **Replacement decision:** Replaces Rust's SQLite schema and nested-session machinery in this package with a serialization-independent `Header` + `Record` journal over `flowrun.Sched` and SHA-256 `Ref` digests, leaving durable CAS writes to `runstore` and launch/process ownership to `runhost`. **Remaining gap:** Physical CAS store, exclusive root locks, nested sessions, and cross-process fanout recovery remain open in `runstore`/`runhost`.
- **Riela `627cecc` (`riela.tsv` -> `.raven/durable/evidence.diar1eba/riela/`):**
  - `riela.tsv:25,44,390` (`design-docs/specs/design-bounded-fanout-join-workflow-execution.md`, `design-fanout-dependency-waves-and-change-evidence.md`, `impl-plans/completed/bounded-fanout-join-workflow-execution.md`) and `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`: Riela validates fanout graphs before dispatch and aggregates branch results in original item order regardless of completion order. **Replacement decision:** Preserves ordered aggregation via `flowrun`'s bounded fail-fast wave (`1..8` items, width `1..2`, compact JSON array join) rather than Riela's multi-step branch subpaths, dynamic JSON Pointer inputs, dependency waves, or `collect-all` policy.
  - `riela.tsv:125` (`design-docs/specs/design-work-runtime-consolidation.md`) and `Sources/RielaCore/{DeterministicWorkflowRunner+Recovery,WorkflowRuntimePersistenceSnapshot,SQLiteWorkflowRuntimePersistenceStore}.swift`: Riela checks workflow identity on resume, separates persistence snapshots from runtime handles, separates reservation from launch, and returns terminal output on resume, while allowing `--retry-failed-step` / budget reopening in place. **Replacement decision:** `odin/runstate` retains identity checks, snapshot/handle separation, reservation/dispatch separation, and terminal receipt preservation, but makes every terminal state strictly absorbing (reruns require a fresh `run_id` and explicit authorization).

---

## Migration Ledger, Exclusions & Deferred Items

No historical exclusion is inherited as satisfied by `odin/runstate`. All downstream consumer fixtures remain explicitly open:

- **`capabilities.tsv`:** `vemna-plan:active:run06a-fanout.md` (`replaced`; consumer `runstate`+`runhost`, cross-process fanout fixture **open**); `vemna-plan:active:{p4-core-node-stall-recovery,run05-runevent-stall,run05-runner-stall-watchdog,run05-stall-model-validate}.md` (`replaced`; host watchdog/handover fixtures **open**); `vemna-feature:core-b.md:15. Fanout scheduling and change evidence` and `vemna-feature:core-a.md:Nested sessions: ...` (`ported`; nested/git change evidence **open**); `cli:session {list,continue,rerun,resume,status,progress,health,reconcile}` (CLI/host/store surfaces **open**).
- **`replacements.tsv` / `replacements.md` (excluded IDs — not inherited, all unresolved):**
  - `subsystem:CRielaSQLite3` (`replacements.tsv:61`, gate `storage`) and `vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported)` (`replacements.tsv:111`, gate `storage`) -> consumer `runstore`, torn-transaction & reopen fixture (**open**).
  - `vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6)` (`replacements.tsv:137`, gate `storage`) -> consumer `runstore` + `catalog`, persistence & history coding fixture (**open**).
  - `vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions` (`replacements.tsv:104`, gate `workflow`) and `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve` (`replacements.tsv:106`, gate `workflow`) -> consumer `runhost` + `catalog` + CLI + GraphQL, catalog fanout reload fixture (**open**).
  - `cli:bot resume` (`replacements.tsv:50`, `cli-differences.tsv:27`, gate `topic`) -> consumer `topic`, MainBot topic resume fixture (**open**).
- **`cli-differences.tsv` & `deferred.tsv`:** `noko worker status` and `noko gql {inspect-session,session,session-health,session-progress,workflow-session}` (`cli-differences.tsv:47,51,53-56`) and Phase 8 deferred surfaces `desktop:run-detail`, `vemna-feature:app-web.md:S3...`, `desktop:ops-run` (`deferred.tsv:28,38,62`) remain outside `odin/runstate` and **open**.

---

## Recovery Cases (`docs/migration/recovery-cases.md`, RC1–RC7)

- **RC1 (New work with damaged history):** Package checks cover permanent nonzero `run_id` binding, contiguous revision replay, digest-verified blob hydration, and fail-closed rejection/revocation on missing, truncated, reordered, or corrupted records/blobs (`rebuild_test.odin`, `cuts_test.odin`). **Pending:** `runstore`/`catalog`/`runhost` reservation-index separation, pruning survival, zero-prior-payload-read fresh launch, and damaged-index refusal.
- **RC2 (Waiting for an answer across process loss):** Package checks cover preserving completed fanout siblings across `Recover`, fencing superseded reservations with fresh attempts, and atomic settlement + continuation (`cuts_test.odin`, `takeover_test.odin`, `model.qnt`). **Pending:** Typed suspended question contracts, empty-resume redisplay, and concurrent CLI/service answer consumption in `flowplan`/`planhost`/`runstore`/`runhost`/service.
- **RC3 (Prompt overflow during stall recovery):** Package checks cover strictly-later `Progress` on exact dispatched `Key` (equal-timestamp `Idle`), lowest-serial `Stalled` citation, stale/late-attempt rejection, and no automatic post-dispatch retry (`admission_test.odin`, `consumer/clock.odin`, `model.qnt`, `Runstate.lean`). **Pending:** Prompt-size guards, redacted handover assembly, explicit smaller-input retry with renewed authorization, and per-attempt cost deduplication in `agentpolicy`/`codexturn`/`agentusage`/`runhost`.
- **RC4 (Timer fires during ownership transfer):** Package checks cover fencing `Dispatch` on exact `(Identity, Ticket, attempt)` and expected revision, atomic `Recover` replacement of `Reserved` entries, and `Ambiguous` freeze on `Dispatched` entries (`takeover_test.odin`, `cuts_test.odin`, `Runstate.lean`). **Pending:** Paused-timer ownership transfer, schedule occurrence deduplication, remote-only grant isolation, and cross-process lease/CAS locks in `runstore`/`catalog`/scheduler/remote workers.
- **RC5 (Deadline after a partial write; added in `8a1ec1c`):** Package checks cover rejecting impossible budgets before admission (`test_create_rejects_invalid_headers`), fake-clock expiry and backward clock regression -> `Timeout` (`test_priority_dispatched_deadlines`, `consumer/clock.odin`, `regression_run`/`timeout_run`), persisting `Header`/`used`/`Terminal`, and `Clock_Lost` -> `Timeout` blocking automatic retry when elapsed time is unavailable (`consumer/clock.odin`, `rebuild_test.odin`). **Pending:** Connector retry delays/backoffs, partial-write commit-before-disconnect, and process kill/reopen reconciliation in `runstore`/`runhost`/`connectors`.
- **RC6 (Resume an attempt or derive a new run; added in `8a1ec1c`):** Package checks cover racing acceptance against expiry with one absorbing terminal decision, zero post-terminal launches, and stale delivery rejection (`takeover_test.odin`, `consumer/clock.odin`, `Runstate.lean`). **Pending:** Read-only retry policy, derived-run artifact provenance, digest/grant validation before run creation, and CLI/GraphQL receipt comparison in `planhost`/`runstore`/`runhost`/`catalog`/service.
- **RC7 (Review requests changes during unattended execution; added in `8a1ec1c`):** Package enforces immutable plan identity and fail-closed revision/terminal transitions. **Pending:** Typed gate routing, source/pin/command/approval binding, canonical finding-set comparison across restart, and blocking-visit vs. consecutive-rejection streak tracking in `flowplan`/`runhost`/`runstore`/service.

---

## Service & Plugin P6 Gates (`docs/migration/service.md`, `docs/migration/service.tsv`)

- **`impl-plans/active/p6-server-http-graphql.md`:** Historical `dispatch` line `903` (`service.tsv:63`) precedes owned catalog Work ingress at lines `905–909` and the P6C-11 citation corrections at line `969` (P6C-12 final gate).
- **`impl-plans/active/p6-plugin-host-catalog.md`:** Historical `dispatch` line `1162` (`service.tsv:111`) precedes durable Array Gather recovery at lines `1171–1174` and P6C-11e gate reconciliation at line `1221`.
- **Coverage boundary:** `odin/runstate` package tests, Lean proofs, Quint checks, ITF replay, and external consumer checks establish in-process transition, fencing, join, and reconstruction parity only. They do **not** establish CLI dispatch, authenticated loopback GraphQL control, durable CAS storage (`runstore`), or cross-process restart (`runhost`); those remain pending downstream stages.

---

## Non-Blocking Notes (Optional Follow-up)

1. `odin/runstate/implementation.md:44-48` cites RC1–RC4 from before commit `8a1ec1c` (`06:32:03`) added RC5–RC7 to `docs/migration/recovery-cases.md`; the `runstate`-scoped RC5–RC7 checks and pending consumer boundaries are documented in this review above.
2. `odin/runstate/implementation.md:72-78` and `odin/runstate/tests.md:49-60` contain a minor duplicate paragraph describing the interrupted `test:aicli` full-suite runs; `tests.md` records Terra's pre-handoff `verify.py` artifact dirs (`.raven/runstate.ieylz_3e/`, `.raven/runstate-kernel.kf6dvubd/`, `.raven/traces.9448699902/`), while Riela's subsequent independent `verify` step produced `.raven/noko-runstate-check.log` with `.raven/runstate.bovh1ebz/`, `.raven/runstate-kernel.l5x2iu4s/`, and `.raven/traces.6903422594/` (matching identically across all 14 tests, 25 coverage counts, 3,200 vectors, and 3 mutants).
3. `odin/runstate/consumer/waves.odin:16-17`: optionally adding `/` to `FIRST_TEXT` would also explicitly exercise unescaped slash in the consumer (already covered by `join_items` / `Runstate.lean` and consistent with `flowrun.join_array`).
