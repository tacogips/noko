# Production Review: `odin/runstore`

**Verdict: APPROVED**

**Reviewer:** Gemini 4 Neon (independent production review, Riela session `noko-runstore-session-5`, review after `verify-attempt-2-exec-462`)
**Approval scope:** Strictly `odin/runstore` package stage against `odin/runstore/design.md` and `odin/runstore/design-review.md`. Downstream consumers (`catalog`, `runhost`, CLI, GraphQL, restart/retention) and repository-wide `mise run test` remain open integration stages.
**Scope reviewed:** All 37 production Odin files and 31 native test files (`130` `@(test)` procedures) in `odin/runstore/`, external consumer (`consumer/main.odin`), ITF replay harness (`replay/main.odin`), Quint models (`model.qnt`, `publication.qnt`), Lean proof and size oracle (`proofs/Runstore.lean`, `tests/Sizes.lean`), verification scripts (`check.py`, `replay_control.py`, `tests/contention.py`, `tests/cuts.py`, `tests/publication_link.py`, `tests/mutations.py`), stage reports (`design.md`, `design-review.md`, `implementation.md`, `tests.md`), `odin/runstate/rebuild.odin`, `odin/flowrun/design.md`, migration ledgers (`docs/migration/{README,recovery-cases,service,replacements,assignments}.md` and `{references,riela,capabilities,cli-differences,deferred,replacements,service,issues,assignments}.tsv`), archived Noko `a5e62e1` and Riela `627cecc` trees under `.raven/durable/evidence.9sl63on6/`, and fresh `.raven/noko-runstore-check.log` (all `85` entries in `.raven/runstore.vw3b9bh4/inputs.json` matching workspace mode and SHA-256 byte-for-byte, with `0` files newer than the log and `0` modifications outside `odin/runstore/`).
**Files written by this review:** `odin/runstore/review.md` only (no implementation, test, proof, design, gate, vendor, or git edits).

---

## Executive Summary

All three blocking findings from the prior session-5 review (`verify-attempt-1-exec-457`) have been resolved cleanly, without weakening invariants or modifying `odin/runstate`, `odin/flowrun`, proofs, or gates:

1. **Resolved (former Finding 1 — public `append_internal` / `Select_Fn` / `Sync_Fn` backdoor):**
   - `append_internal`, `Select_Fn` (`append_darwin.odin:10-11,34-35`), `Sync_Fn` (`prepare_pending_darwin.odin:9-10`), and `create_internal` (`create_darwin.odin:15-16`) are all marked `@(private)`.
   - Export audit across all 37 production `.odin` files confirms the only public write/mutating entry points are `acquire`, `close`, `create`, `append`, and `recover` (plus read-only `inspect`, `rebuild`, `resolve_initial`, `resolve`, pure wire/size/comparison helpers, and contract types).
   - Independent external compilation probe (`odin check` with `-collection:noko`) confirms `append_internal`, `create_internal`, `Select_Fn`, and `Sync_Fn` all fail compilation outside `package runstore` (`is not exported by 'rs'`). Both `replay/main.odin` and `consumer/main.odin` compile cleanly against the public API alone.
2. **Resolved (former Finding 2 — `model.qnt` `safe` violations, unreachable `loseAckMiss`, and `replay/main.odin`):**
   - `model.qnt:82,90-93` now admits the `loseAckMiss` intermediate state (`Ready`, `lost`, `proposed == head + 1`, `owner == 0`) and the metadata-only `resolve -> Not_Selected` transition (all durable fields unchanged, `lost = false`, `proposed = 0`, `acknowledged == head`).
   - All 6 directed runs (`finish_run`, `interrupted_run`, `replace_run`, `missed_run`, `succeeded_run`, `terminal_run`) assert `.expect(safe)` after every step (`model.qnt:95-207`).
   - `action step` (`model.qnt:61`) now exercises `loseAckMiss`, hitting it `202` times across `169` of `1,000` random traces in `.raven/traces.9961144730/` (seed `12345`), alongside `loseAck` (`204`), `beforeSelect` (`192`), and `resolve` (`406`: `204` `Selected` + `202` `Not_Selected`).
   - Independent Python audit of all `61,056` states across all `1,006` ITF traces (`6` directed + `1,000` random) confirms `0` violations of `safe`.
   - `replay/main.odin:271-286,315-364` removes the fabricated `{0=42}` digest: `beforeSelect` and `loseAckMiss` stage genuine `Reserve` successors through public `store.append` cancelled at the `.Select` sample (`cancel_at_select`, verifying exact phase `.Select`, `revision == head + 1`, and non-zero real digest) and resolve them via public `store.resolve` (`.Not_Selected`); `loseAck` commits through public `store.append`, reopens under the contending actor, and resolves `.Selected`. All `1,000` random traces and `6` directed traces replay with `leaks=0 bad_frees=0`.
3. **Resolved (former Finding 3 — reverse-fanout join check, public ACL non-poisoning, and T4/T5 fixtures):**
   - **Reverse-fanout join & partial-sibling recovery (`fanout_reverse_test.odin:10-135`):** Item `0` produces `"left-out"` and item `1` produces `"right-out"`; item `1` is dispatched and completed first, owner is closed/reacquired/rebuilt mid-wave, `recover` renews only the reserved item `0` with a higher attempt while rejecting the prior attempt as `.Stale`, item `0` completes, and `rs.terminal_result` is asserted equal to `["left-out","right-out"]` on both live and rebuilt heads.
   - **Real clock-regression `.Timeout` commit/replay (`cuts_test.odin:446-486`):** `clock_regression_prepare_commits_timeout_and_replays` prepares a real `rs.prepare` clock-regression record (`now_ms = 3 < 5`), commits it through public `append`, and verifies `inspect`, `rebuild`, and `rs.terminal_result` report `.Timeout`.
   - **Public extended ACL non-poisoning (`acl_test.odin:82-147`):** `public_extended_acl_rejected_as_policy_without_poisoning_owner` sets real Darwin extended ACLs (`acl_set_fd_np`) on `journal` and the run directory, verifies `inspect`, `append`, and `rebuild` return `.Policy` without poisoning the live owner, and confirms `inspect`, `rebuild`, `recover`, and `append` succeed once the ACL is cleared.
   - **`create` fault injection & real `pubstage` / `cuts.py` (`cuts_test.odin:492-588`, `consumer/main.odin:196-227`, `tests/cuts.py:108-115`):** Package-private `create_internal` tests verify sync failure (`.IO`, `!owner.poisoned`, `resolve_initial` -> `.Incomplete`), pre-rename selection failure (`.Unknown_Commit`, `owner.poisoned`, `resolve_initial` -> `.Incomplete`, ID fenced against re-create), and post-rename selection failure (`.Unknown_Commit`, `owner.poisoned`, `resolve_initial` -> `.Selected`, rev-1 replay). Consumer `pubstage`/`pubcheck` interrupts a real `store.append` at `.Select`, asserts exact `store.image_size(2)` unpromoted `pending` bytes, and `publication_link.py` verifies subsequent cleanup and rev-2 publication. `tests/cuts.py` exercises `SIGKILL` at acks `1, 3, 9, 30` and full completion to `terminal rev=31`.

No blocking defects remain.

---

## Fresh Verification Evidence (`.raven/noko-runstore-check.log`)

- **Manifest integrity (`.raven/runstore.vw3b9bh4/inputs.json`):** All `85` files match workspace mode and SHA-256 byte-for-byte (`checked=85 missing=[] mismatches=[] extra=[]`, `files newer than check.log: []`).
- **Scope integrity (`git status --short`):** Zero edits outside `odin/runstore/`; `odin/runstate`, `odin/flowrun`, `vendor/`, and `scripts/` are clean.
- **Design approval snapshot:** Verified byte-for-byte intact in both pre-check and post-check `verify-design.sh runstore recheck` (`design.md`, `design-review.md`, `proofs/Runstore.lean`: `722` declarations, `289` theorems, only `propext/Classical.choice/Quot.sound`).
- **Artifact directories from `verify-attempt-2-exec-462`:**
  - Verification snapshot: `.raven/runstore.vw3b9bh4/inputs.json`
  - Seeded Quint traces: `.raven/traces.9961144730/` (`1,000` traces, `60` steps, seed `12345`; `loseAckMiss=202` in `169` traces, `loseAck=204`, `beforeSelect=192`, `resolve=406`)
  - Supplemental checks: `.raven/runstore-check.bb_kxu1g/`
- **Independent reviewer checks (isolated checkout-hashed temp run dir via `scripts/odin_paths.py`, cleaned on exit):**
  - External visibility probe (`odin check` with `-collection:noko`): `probe_rc=1`, confirming `append_internal`, `create_internal`, `Select_Fn`, and `Sync_Fn` are all unexported (`is not exported by 'rs'`).
  - Default 10-thread `odin test odin/runstore -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`: `130/130` passed in `-o:none` (`1.545857s`, seed `156909204100878`) and `-o:speed` (`996.203ms`, seed `156974061074590`), exit `0`.
  - `quint test odin/runstore/model.qnt --backend rust --match _run$`: `6 passing (845ms)`, exit `0`.
  - Independent Python `safe`-invariant checker across all `61,056` states of `1,006` ITF traces (`6` directed + `1,000` random): `0` violations.

| Gate in `.raven/noko-runstore-check.log` | Exit | Observed Result |
| --- | --- | --- |
| `sh scripts/verify-design.sh runstore recheck` (pre & post) | `0` / `0` | `axiom audit ok: odin/runstore/proofs/Runstore.lean (722 declarations, 289 theorems, only propext/Classical.choice/Quot.sound)`; all 3 SHA-256 checks `OK` |
| `odin test odin/runstore -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` | `0` | `Finished 130 tests in 3.713878s. All tests were successful.` (seed `156205993609225`) |
| `odin test odin/runstore -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` | `0` | `Finished 130 tests in 1.320035s. All tests were successful.` (seed `156272934852637`) |
| `.raven/raven quint check odin/runstore/model.qnt` | `0` | Clean syntax/type check |
| `quint test odin/runstore/model.qnt --backend rust --match _run$` | `0` | `6 passing (1353ms)` with per-step `.expect(safe)` across all 6 directed runs |
| `.raven/raven quint test odin/runstore/model.qnt safe 1000 60 12345` | `0` | `No violation found (25696ms at 39 traces/second)`; `Replayed 1000 traces (runstore) leaks=0 bad_frees=0`; all ops positively covered |
| `python -B odin/runstore/check.py` | `0` | `production`/`replay`/`consumer` `deps.py`, `publication.qnt` (6 witnesses + 1,000 samples), 4,102 Lean/Odin `image_size` vectors, 2-process `contention` (`release`/`kill`), `cuts` (acks `1,3,9,30` + terminal `31`), `publication_link` (`pubstage` rev-2 candidate + `allocfail`), 6 directed replays + 4 replay controls, 3 code mutations (`none` & `speed`) |
| `mise run build:noko` | `0` | Clean build; no edits outside `odin/runstore/` |

---

## Blocking Findings

None.

---

## Non-Blocking Notes

1. **`storage_darwin.odin:3-13` `x86_64` Darwin ABI portability:** Reading `uint32_t` at byte offset `64` (`__DARWIN_STRUCT_STATFS64.f_flags`) is exact on `arm64` Darwin (`MNT_LOCAL = 0x1000`), but on `x86_64` Darwin `fstatfs` without `$INODE64` returns the legacy struct where `f_flags` sits at offset `80`. Updating the comment and linking `fstatfs$INODE64` on `amd64` (plus probing `fullsync(lock)` during `acquire`) would harden portability.
2. **Missing `cancel` forwarding in `resolve_darwin.odin:28,58`:** `resolve_initial` and `resolve` forward `cancel, cancel_ctx` to `validate_selected` but omit them on the second `validate_stream_prefixes_checked` call.
3. **`open_lock_darwin.odin:31-39` error classification:** Classifying `ELOOP` (`62`) from `openat` as `.Policy` and transient `fd_metadata` failure (`!ok`) as `.IO` would align it further with `open_run_darwin.odin` and `open_selected_image`.
4. **Test-only hygiene cleanups:**
   - `coverage_root` (`stage_coverage_test.odin:24-36`) does not remove its `.raven/<prefix>XXXXXX` directory on `defer`;
   - `public_fanout_reverse_order_completion_joins` (`fanout_reverse_test.odin:44-86`) does not `defer close(&owner, token)` for the reacquired second owner handle;
   - `create_sync_failure_leaves_reservation_unresolved` (`cuts_test.odin:492-500`) does not unlink `0000000000000007/pending` before `rmdir`;
   - `acl_test.odin` tests extended ACL non-poisoning on `journal` and the run directory (while abandoned `pending` exercises the same `named_binding_reason` path at `cleanup_pending_darwin.odin:37` and FIFO rejection at `stage_coverage_test.odin:113`, adding an explicit `pending` ACL case in a follow-up would complete the triad).
5. **Stage-report wording:** `implementation.md:13-14` retains an earlier parenthetical saying `model.qnt` was *"preserved unchanged"* before lines `122-137` accurately record the session-5 `model.qnt` edits; both `implementation.md` and `tests.md` note that `.raven/noko-runstore-check.log` predated the tree because they were authored before `verify-attempt-2-exec-462` produced the fresh passing log.
6. **Explicit stage boundaries (not defects):** Power-loss durability rests on honored local `fsync`/`F_FULLFSYNC` (gated by `MNT_LOCAL` and errno classification) plus process-kill and seam-injected barrier faults (no hardware power-cut rig in this environment); `publication.qnt` is linked at fixture level; `allocfail` covers `fr.plan_compile` under a tracking allocator; and full `mise run test` (which includes loopback `odin/flowapi/check.py`) remains an integration gate outside this no-network package stage.

---

## Archived Reference Mapping, Alternatives & Replacement Decisions

Archived plans and checkboxes under `.raven/durable/evidence.9sl63on6/` were inspected strictly as historical evidence, never as completion claims or executable instructions.

- **Noko `a5e62e1` (`docs/migration/references.tsv` -> `.raven/durable/evidence.9sl63on6/noko/`):**
  - `design-docs/specs/{design-workflow-runner,design-node-stall-recovery}.md`, `impl-plans/active/{p4-session-store,p4b-02-noko-session-contracts,p4b-03-noko-store-sqlite-extensions}.md`, `crates/core/noko-session/src/{store,claim,publication,inbox,contracts}.rs`, `crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_settlement}.rs`:
    - *Replacement decision:* Preserve claim-before-launch, expected-revision CAS, attempt fencing, and ordered fanout receipts via `odin/runstate` records and sealed copy-on-write publication rather than SQLite session/inbox tables or automatic stall nudges.
    - *Observable outcome / remaining gap:* Single-writer CAS, `rs.rebuild` streaming replay, reverse-order fanout join with partial-sibling recovery, clock-regression `.Timeout` replay, and `Ambiguous` takeover freeze pass in `odin/runstore`; multi-process runner loop, provider execution, and stall handover remain pending `runhost`.
  - `impl-plans/active/{d39-10-cli-run-session-task-commands,d39-13b-tests-session-task-gc-services,d39-14-d39-e2e-regression-suite}.md`, `crates/core/noko-store-sqlite/src/{tx,journal,attempt_proof,root_recovery,payload,definition_history,manager_control,backend_events}.rs`:
    - *Replacement decision:* Replace SQLite transactions with whole-image copy-on-write `pending` -> `renameat` -> `journal` while keeping metadata inspectable independently of agent blobs; keep catalog history, manager messages, backend events, and family GC in separate downstream packages.
    - *Observable outcome / remaining gap:* Public `inspect` (blob-free terminal metadata, rehashed terminal/active rejection, FIFO/oversized/ACL non-poisoning), `create` sync/selection fault resolution, and multi-run isolation with corrupt neighbor pass; downstream catalog/GC/CLI session commands remain open.
- **Riela `627cecc` (`docs/migration/riela.tsv` -> `.raven/durable/evidence.9sl63on6/riela/`):**
  - `design-docs/specs/shared-session-store-contention.md`, `impl-plans/fresh-run-identity-hydration.md`, `Sources/RielaCLI/{CLIWorkflowSessionStore.swift:375-400,BoundedSessionStoreIO.swift}`:
    - *Replacement decision:* Replace startup tombstone hydration and abandoned timeout threads with exclusive per-ID `mkdirat` reservation fencing, immediate nonblocking `flock` returning `.Busy`, and caller-owned synchronous I/O.
    - *Observable outcome / remaining gap:* Standalone `fork-owner`, two-process `Busy`/`Stale` contention (`tests/contention.py`), loop-kill cuts (`tests/cuts.py`), and multi-run isolation with abandoned reservation pass; catalog retention/pruning remains open.
  - `design-docs/specs/design-work-runtime-consolidation.md:74-86`, `impl-plans/completed/ssg2-02-fragment-hydration.md:51-52,86`, `Sources/RielaCore/SQLiteWorkflowRuntimePersistenceStore+{SessionFamily,NestedInvocations}.swift`, `DeterministicWorkflowRunner+{Recovery,RerunCarryover}.swift`:
    - *Replacement decision:* Retain typed digest validation, all-or-nothing `rs.rebuild`, and recovery fencing without porting historical fragment schemas or implicit rerun carryover.
    - *Observable outcome / remaining gap:* Public `rebuild` distinguishes missing, tampered, and invalid-UTF-8 agent blobs while `inspect` retains terminal metadata and zero secret bytes appear in the journal image; nested invocations and rerun carryover remain downstream.

---

## Migration Ledgers, Triage Assignments, Exclusions, RC1–RC7 & P6 Service Gates

- **Parity (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`):** `vemna-feature:core-a.md:9. Runtime session model and store`, `vemna-feature:cli-3.md:S5. Session execution lock, id reservation, retention guards`, `vemna-feature:cli-4.md:Live session persistence during a run`, `cli:session {list,resume,continue,rerun}`, uncatalogued `noko gql` session leaves (`inspect-session`, `session`, `session-health`, `session-progress`, `workflow-session`), and deferred `subsystem:RielaApp` / `vemna-feature:app-web.md:S5...` remain **open** pending downstream consumers.
- **Triage assignments (`docs/migration/assignments.md`, `assignments.tsv`, `issues.tsv`):** `store`-journey triage rows (`subsystem:CRielaSQLite3`, `vemna-feature:runtime-libs.md:{Risks and hard parts...,RielaSQLite...}`, `vemna-plan:completed:p0-foundation-fs.md`, and `issues.tsv` lines `19/21/33/37/38` `GAP-KV-01`, `GAP-KV-03`, `GAP-CACHE-04`, `GAP-CACHE-08`, `GAP-CACHE-09`) remain **open** at the journey level: `odin/runstore` delivers the shared single-writer journal, while KV scope isolation and disposable cache ownership remain pending downstream alongside catalog/service.
- **Historical exclusions (`docs/migration/replacements.tsv`, `replacements.md` — zero inherited, all 12 remain open until their named downstream consumers/fixtures close):**
  1. `subsystem:CRielaSQLite3` (`storage`, `replacements.tsv:61`) — `runstore` T4 torn-transaction/reopen package fixtures pass (no shim dependency); remains **open** until downstream storage/catalog integration closes the gate.
  2. `vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported)` (`storage`, `replacements.tsv:111`) — `runstore` T2/T4 competing-owner & durable-reopen package fixtures pass; remains **open** at gate level.
  3. `vemna-feature:runtime-libs.md:SQLite access: current state and Go driver choice` (`storage`, `replacements.tsv:144`) — `runstore` T3/T4 pass; catalog conditional write/sync fixture remains **open**.
  4. `vemna-feature:runtime-libs.md:Risks and hard parts: RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion` (`storage`, `replacements.tsv:119`) — `runstore` T1/T4 pass; memory and expression consumers remain **open**.
  5. `vemna-feature:runtime-libs.md:RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion` (`storage`, `replacements.tsv:152`) — `runstore` T1 passes; catalog/memory/evaluator consumers remain **open**.
  6. `vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6)` (`storage`, `replacements.tsv:137`) — `runstore` T5 passes; catalog revision restore after interrupted update remains **open**.
  7. `subsystem:CRielaXML2` (`storage`, `replacements.tsv:62`) — journal accepts no XML; storage importer malformed/oversized XML fixture remains **open**.
  8. `vemna-feature:services.md:Component: CRielaXML2 (libxml2 module map) - dropped` (`storage`, `replacements.tsv:112`) — service importer XML fixture across reopen remains **open**.
  9. `vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions` (`workflow`, `replacements.tsv:104`) — catalog/service fanout edit-during-execution remains **open**.
  10. `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve` (`workflow`, `replacements.tsv:106`) — runhost/CLI validate/inspect/launch/resume remains **open**.
  11. `cli:gql` (`service`, `replacements.tsv:15`) — authenticated GraphQL session queries & stale-revision denial after restart remain **open**.
  12. `cli:bot resume` (`topic`, `replacements.tsv:50`) — MainBot topic resume with isolated authority remains **open**.
- **Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7 — none closed here):**
  - **RC1:** `odin/runstore` package checks cover per-ID reservation fencing, abandoned reservation `Incomplete`, multi-run isolation with a corrupt neighbor, FIFO/oversized/ACL rejection without owner poisoning, and blob-free `inspect`; catalog pruning, damaged allocator index refusal, and `runhost` third launch remain pending.
  - **RC2:** `odin/runstore` package checks cover preserving a completed fanout sibling across interruption and renewing only the reserved sibling; waiting question/answer `rs.Operation` and CLI/service restart replies remain pending.
  - **RC3:** `odin/runstore` package checks cover blob-free journal secret scan, attempt fencing, and `rs.rebuild` replay; stall handover, prompt overflow guards, provider retries, and usage accounting remain pending downstream.
  - **RC4:** `odin/runstore` package checks cover standalone `fork-owner`, copied-handle rejection, two-process `Busy`/`Stale` contention, loop-kill cuts, and `model.qnt` lost-ack/reopen replay; scheduler occurrence deduplication, visible loser receipts, and remote leases remain pending.
  - **RC5:** `odin/runstore` package checks cover `dispatch_takeover_recover_is_ambiguous_and_frozen`, deadline-equality `.Timeout`, real `rs.prepare` clock-regression `.Timeout` commit/replay, and `create`/`append` sync/selection fault cuts; connector partial writes, reboot elapsed time, and `runhost` reconciliation remain pending.
  - **RC6:** `odin/runstore` package checks cover `rebuild` distinguishing missing/tampered/invalid-UTF-8 agent blobs while `inspect` retains terminal metadata; derived-run provenance and CLI/GraphQL comparison remain pending.
  - **RC7:** Preserves immutable identity only; source/pin/command/approval binding and review convergence remain pending.
- **P6 service gates (`docs/migration/service.md`, `service.tsv`, `issues.tsv` — all open):**
  - `records` gate (`impl-plans/active/p6-plugin-host-catalog.md` historical lines `392, 518, 581, 625, 751`, `service.tsv:77,91,101,102,109`) and open major issues `GAP-P705C-01` (`issues.tsv:93`, line `738`, pinned fd writes), `GAP-P705C-03` (`issues.tsv:95`, line `754`, policy vs. transient errno diagnosis including public ACL non-poisoning), and `GAP-P705C-04` (`issues.tsv:96`, line `762`, bounded contention reporting) are satisfied at the `odin/runstore` package boundary and remain **open** pending dedicated service owner, deletion CAS, bounded query scans, and cache rebuild.
  - `dispatch` gate (`impl-plans/active/p6-server-http-graphql.md` historical line `903` [`service.tsv:63`] preceding owned ingress at `905` and corrections at `969–971`; `impl-plans/active/p6-plugin-host-catalog.md` historical line `1162` [`service.tsv:111`] preceding durable Gather at `1171–1174` and gate reconciliation at `1221–1223`) remains **open**.
  - **Coverage distinction:** Package Lean proofs, Quint models/replays, and native T1–T6 tests verify `odin/runstore` only; CLI integration, authenticated loopback GraphQL, catalog indexing, and `runhost` process-restart coverage remain explicitly pending downstream stages.
