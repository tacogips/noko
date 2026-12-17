APPROVED

# Design review: `odin/runstore/design.md` (durable local single-writer run journal)

Independent design review and Lean 4 formal proof verification for
`odin/runstore` in Riela session `noko-runstore-session-3`.

`odin/runstore/design.md` was independently audited against
`odin/runstate/{admission,journal,rebuild,transition}.odin`,
`odin/flowrun/{design.md,types.odin,plan.odin,machine.odin,run.odin}`,
`docs/migration/{README,runtime,implementation-order,recovery-cases,service,replacements}.md`,
`docs/migration/{references,riela,capabilities,cli-differences,deferred,replacements,service,issues}.tsv`,
the pinned Noko `a5e62e1` sources under `.raven/durable/evidence.diar1eba/noko/`,
the pinned Riela `627cecc` sources under `.raven/durable/evidence.diar1eba/riela/`,
`.raven/noko-runstore-session-3-design.log`, and
`.agents/skills/odin-package-design/SKILL.md`.
No prior `odin/runstore/design-review.md`, `odin/runstore/proofs/Runstore.lean`,
`.raven/noko-runstore-check.log`, or `.raven/noko-runstore-record.log` existed
on entry. No production code, `odin/runstate`, `odin/flowrun`, vendor files,
gates, or git state were modified.

## Rationale

`odin/runstore/design.md` defines a sound, implementable, bounded single-writer
local journal contract with no blocking contradictions or missing safety
invariants:

- **Direct `odin/runstate` consumption without state-model forking:**
  `odin/runstore` imports `../runstate` (`rs`) and `../flowrun` (`fr`) and
  delegates all transition legality, normalization, priority ordering, and
  replay to `rs.header_valid`, `rs.create`, `rs.prepare`, `rs.apply_record`,
  `rs.rebuild`, `rs.head_revision`, and `fr.text_valid`. Production code stays
  isolated from `cmd`, `flowapi`, `vendor/raven`, SQLite, and catalog queries,
  preserving the `odin-package-design` boundary so a future catalog can refresh
  by `(identity, revision, digest)` via `inspect` without gaining write or
  dispatch authority.
- **Exact version-1 binary format and enum bijection verified:** Independent
  byte-width verification against `odin/runstate/journal.odin` and
  `odin/flowrun/{machine,plan}.odin` confirms every unpadded little-endian
  region:
  - `Identity = 72`, `Ticket = 24`, `Key = 104`, `Ref = 36`, `Receipt = 78`,
    `Terminal = 445`.
  - `Body = 96 + 107 + 212 + 160 + 22 + 445 = 1,042` bytes.
  - `Header = 112 + 32 = 144` bytes (`NOKORUN1`, `D1`), `Frame = 14 + 1,042 + 32 = 1,088`
    bytes (`NOKOREC1`, `Di = SHA-256(D(i-1) || frame[0..1056])`), `Seal = 48 + 32 = 80`
    bytes (`NOKOEND1`, `r`, `Dr`, `SHA-256(seal[0..48])`).
  - Exact file length `224 + (r - 1) * 1088` bytes for `1 <= r <= 4096`, ranging
    from `224` bytes (`r = 1`) to `4,455,584` bytes (`r = 4096`), well within
    `i64` (`off_t`) and `u64` bounds.
  - All seven tag enumerations (`Operation`, `Outcome`, `Stop_Reason`, `Cause`,
    `Disposition`, `Route_Kind`, `Boolean`) match `odin/runstate/journal.odin`
    and `odin/flowrun/plan.odin` verbatim and are explicitly decoupled from
    future Odin enum reordering.
  - Domain-separated chained SHA-256 digests (`D1`, `Di`, seal digest) together
    with retained `(revision, digest)` checkpoint prefix comparison detect
    accidental corruption, truncation, splicing, and prefix divergence without
    accepting shorter valid-looking prefixes.
- **Exclusive ownership, handle safety, and Darwin durability barriers:**
  - Caller-allocated, address-stable, noncopyable `Owner` verified on every call
    by self-address, PID (rejecting post-`fork` calls and closing inherited
    descriptors without calling `flock(LOCK_UN)` so a parent's BSD `flock` is
    never dropped), live state, and checked monotone `u64` generation token.
  - Single active cursor per owner bound to `(owner_gen, cursor_seq, identity,
    revision, digest, workspace_ptr)` with a fresh `u64` sequence even on
    `rebuild` at an unchanged revision, recovery gating on reopened nonterminal
    heads, and owner poisoning on `UnknownCommit` or descriptor ambiguity.
  - Pinned `openat` directory-relative operations (`O_NOFOLLOW`, `O_CLOEXEC`,
    `O_NONBLOCK`), pre-open `fstatat(AT_SYMLINK_NOFOLLOW)` special-file
    rejection, post-open `fstat` `(dev, ino)` match, `0700`/`0600` private
    modes, `nlink == 1`, UID and no-ACL verification, exact spelling checks, and
    non-local/unsupported mount rejection.
  - Copy-on-write replacement (`pending` exclusive create -> streaming copy with
    chain re-verification -> readback verify -> `fsync` + Darwin `F_FULLFSYNC`
    -> single `close` -> same-directory `renameat` -> `fsync(run_dir)` +
    retained regular-file `F_FULLFSYNC`) plus reopen barriers before exposing an
    observed previously unacknowledged selection, with zero silent downgrade on
    barrier failure.
- **Explicit resource and sensitive-payload bounds:** Two caller-owned
  `rs.Workspace` buffers (`<= 512 KiB` each), `<= 64 KiB` fixed working storage
  (sufficient for frame buffers, `rs.Record`, SHA-256 contexts, and the `4,096`-byte
  agent result buffer), `<= 5` owned descriptors (`root`, `lock`, `run_dir`,
  `selected`, `pending`), `<= 4,095` transitions, `<= 256` agent result reads,
  `<= 3` full image passes per append, and zero sensitive payloads (prompts,
  outputs, credentials, paths, provider errors, or workspace images) in the
  journal or diagnostics.

## Archived reference mapping, alternatives, and replacement decisions

Archived plan statuses and checkboxes are treated as historical evidence only,
never as completion claims or executable instructions. All cited paths below
were verified directly under `.raven/durable/evidence.diar1eba/`.

### Noko `a5e62e1` (`docs/migration/references.tsv` -> `.raven/durable/evidence.diar1eba/noko/`)

- **`design-docs/specs/{design-workflow-runner,design-node-stall-recovery}.md`,
  `impl-plans/active/{p4-session-store,p4b-02-noko-session-contracts,p4b-03-noko-store-sqlite-extensions}.md`,
  and Rust `crates/core/noko-session/src/{store,claim,publication,inbox,contracts}.rs`,
  `crates/core/noko-runner/src/runner/execution/{claimed_launch,local_fanout_settlement}.rs`:**
  - *Evidence:* Separates claims from publication, enforces atomic expected-generation
    CAS before mutations, and pins launch and ordered fanout settlement.
  - *Replacement decision:* Preserves claim-before-launch, CAS fencing, and
    ordered receipts through `rs.Record` commits and exclusive copy-on-write
    journal selection; omits automatic stall nudges, handover restarts, and
    SQLite inbox/session-table layouts.
  - *Observable outcome / remaining gap:* Single winning revision per
    predecessor and exact replay in `odin/runstore`; multi-process runner loop,
    provider execution, and stall handover remain pending `runhost`.
- **`impl-plans/active/{d39-10-cli-run-session-task-commands,d39-13b-tests-session-task-gc-services,d39-14-d39-e2e-regression-suite}.md`
  and Rust `crates/core/noko-store-sqlite/src/{tx,journal,attempt_proof,root_recovery,payload,definition_history,manager_control,backend_events}.rs`:**
  - *Evidence:* Groups atomic transactions, immutable attempt evidence,
    root recovery, and payload/identity separation inside SQLite.
  - *Replacement decision:* Replaces SQLite transactions in `runstore` with
    sealed whole-image copy-on-write publication (`pending` -> `renameat` ->
    `journal`) while keeping identity/metadata inspectable independently of
    agent result blobs; keeps definition catalog history, manager control,
    backend events, and family GC in separate downstream packages.
  - *Observable outcome / remaining gap:* T1–T6 verify sealed durability,
    identity isolation, and blob-free inspection; catalog/GC/CLI session
    commands remain pending.

### Riela `627cecc` (`docs/migration/riela.tsv` -> `.raven/durable/evidence.diar1eba/riela/`)

- **`design-docs/specs/shared-session-store-contention.md`,
  `impl-plans/fresh-run-identity-hydration.md`, and Swift
  `Sources/RielaCLI/CLIWorkflowSessionStore.swift:375-400`,
  `Sources/RielaCLI/BoundedSessionStoreIO.swift`:**
  - *Evidence:* `CLIWorkflowSessionStore.swift:375-400` hydrates existing IDs
    and `session_retention_tombstones` at startup; `BoundedSessionStoreIO.swift`
    spawns a `Thread` and abandons it on timeout when `open(2)` stalls.
  - *Replacement decision:* Replaces startup tombstone hydration and abandoned
    timeout threads with exclusive per-ID directory reservations (`mkdirat`
    fencing non-reuse without reading unrelated histories), immediate
    nonblocking `flock` returning `Busy` with host contention counting, and
    caller-owned synchronous I/O with zero abandoned helper threads.
  - *Observable outcome / remaining gap:* T2 and T6 verify contention reporting
    and zero prior-payload reads; catalog retention/GC pruning stays open.
- **`design-docs/specs/design-work-runtime-consolidation.md:74-86`,
  `impl-plans/completed/ssg2-02-fragment-hydration.md:51-52,86`, and Swift
  `Sources/RielaCore/SQLiteWorkflowRuntimePersistenceStore+{SessionFamily,NestedInvocations}.swift`,
  `DeterministicWorkflowRunner+{Recovery,RerunCarryover}.swift`:**
  - *Evidence:* Distinguishes durable reservations from launches, requires
    all-or-nothing hydration, and separates resume from rerun derivation.
  - *Replacement decision:* Preserves typed digest verification, all-or-nothing
    `rebuild`, and recovery gating without porting historical fragment schemas
    or implicit rerun carryover.
  - *Observable outcome / remaining gap:* T5 verifies replay and blob-refusal
    boundaries; nested invocations and rerun carryover remain pending `runhost`
    and `catalog`.

## Parity, exclusions, recovery cases, and P6 service gates

- **Parity (`capabilities.tsv`, `cli-differences.tsv`, `deferred.tsv`):**
  - `capabilities.tsv` rows `vemna-feature:core-a.md:9. Runtime session model and store`,
    `vemna-feature:cli-3.md:S5. Session execution lock, id reservation, retention guards`,
    and `vemna-feature:cli-4.md:Live session persistence during a run` are
    partially motivated at the storage layer by T2, T4, and T6; retention guards
    and live host/CLI commands (`cli:session list`, `cli:session resume`,
    `cli:session continue`, `cli:session rerun`) remain pending `catalog` and
    `runhost`.
  - `cli-differences.tsv` uncatalogued `noko gql` leaves (`inspect-session`,
    `session`, `session-health`, `session-progress`, `workflow-session`) remain
    pending the service layer and restart parity checks.
  - `deferred.tsv` rows (`shell` -> `subsystem:RielaApp`, `control` ->
    `vemna-feature:app-web.md:S5. Single-instance lock and local control channel`)
    remain outside `runstore`; an exclusive journal lock does not close either.
- **Historical exclusions (`replacements.tsv`, `replacements.md`):** All 8
  `storage`-gate exclusions plus 4 related `workflow`/`service`/`topic`
  exclusions cited in `odin/runstore/design.md` lines 389–402 are verified
  verbatim against `docs/migration/replacements.tsv`, with zero inherited
  exclusions and all 12 rows explicitly open pending passing fixtures:
  1. `subsystem:CRielaSQLite3` (`storage`) — pending T4 torn transaction/reopen.
  2. `vemna-feature:runtime-libs.md:S3: CRielaSQLite3 system-library shim (not ported)` (`storage`) — pending T2/T4 exclusive owner and reopen.
  3. `vemna-feature:runtime-libs.md:SQLite access: current state and Go driver choice` (`storage`) — pending T3/T4 and catalog conditional write/sync.
  4. `vemna-feature:runtime-libs.md:Risks and hard parts: RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion` (`storage`) — pending T1/T4 plus separate memory/expression fixtures.
  5. `vemna-feature:runtime-libs.md:RielaSQLite, RielaMemory, RielaJavaScript, RielaVersion` (`storage`) — pending T1 plus catalog/memory/evaluator fixtures.
  6. `vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6)` (`storage`) — pending T5 plus catalog revision restore.
  7. `subsystem:CRielaXML2` (`storage`) — journal accepts no XML; storage importer malformed/oversized XML fixture remains open.
  8. `vemna-feature:services.md:Component: CRielaXML2 (libxml2 module map) - dropped` (`storage`) — service importer XML fixture across reopen remains open.
  9. `vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions` (`workflow`) — catalog/service fanout edit-during-execution remains open.
  10. `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve` (`workflow`) — runhost/CLI validate/inspect/launch/resume remains open.
  11. `cli:gql` (`service`) — authenticated GraphQL session queries and stale-revision denial after restart remain open.
  12. `cli:bot resume` (`topic`) — MainBot topic resume with isolated authority remains open.
- **Recovery cases (`docs/migration/recovery-cases.md`, RC1–RC7):**
  - **RC1:** `runstore` T6 contributes isolated per-ID reservation fencing and
    zero prior-payload reads; catalog pruning, damaged allocator index refusal,
    and `runhost`'s third launch stay open.
  - **RC2:** No waiting question/answer `rs.Operation` exists yet; upstream plan
    rejection, atomic answer consumption, and CLI/service restart replies stay open.
  - **RC3:** `runstore` T5 contributes stall and attempt-fencing persistence;
    overflow guards, redacted handover, provider retries, and usage accounting stay open.
  - **RC4:** `runstore` T2 and T4 contribute exclusive ownership transfer and
    stale-writer fencing; scheduler occurrence deduplication, visible loser
    receipts, and remote leases stay open.
  - **RC5:** `runstore` T4 and T5 contribute post-dispatch unknown uncertainty
    and expiry persistence; partial provider writes, throttling, reboot elapsed
    time, physical join, and reconciliation stay open.
  - **RC6:** `runstore` T5 contributes immutable provenance and stale-delivery
    rejection; authorized read retry, two-artifact derivation, and failed
    prerequisite checks stay open.
  - **RC7:** `runstore` preserves immutable identity only; source/dependency
    attestations, command exits, review convergence, and approval invalidation
    stay open. None of RC1–RC7 closes in this stage.
- **P6 service gates (`docs/migration/service.md`, `service.tsv`, `issues.tsv`):**
  - `records` gate in `impl-plans/active/p6-plugin-host-catalog.md` at historical
    lines `392, 518, 581, 625, 751` (`service.tsv` rows `77–109`) and open major
    issues `GAP-P705C-01` (`738`, pinned fd writes), `GAP-P705C-03` (`754`,
    policy vs transient errno diagnosis without quarantining valid data on
    transient I/O), and `GAP-P705C-04` (`762`, bounded contention reporting)
    inform T1–T4 directly; dedicated service owner, deletion CAS, bounded query
    scans, and cache rebuild remain open.
  - `dispatch` gate in `impl-plans/active/p6-server-http-graphql.md` (historical
    line `903` preceding owned ingress at `905` and corrections at `969–971`)
    and `impl-plans/active/p6-plugin-host-catalog.md` (historical line `1162`
    preceding durable Gather recovery at `1171–1174` and gate reconciliation at
    `1221–1223`) align with `runstore`'s trusted-vs-uncertain reopen boundary.
  - **Coverage boundary:** `odin/runstore` package proofs, Quint checks, and
    native T1–T6 tests verify the local single-writer journal package only.
    CLI integration, authenticated loopback GraphQL control, catalog selection,
    and full `runhost` restart journeys remain explicitly pending downstream stages.

## Non-blocking implementation notes

These details do not contradict `odin/runstore/design.md` and should be honored
during implementation (Terra):

1. **`recover(...)` public contract alongside the 6-row summary table:**
   `recover(owner, token, stamp, sample, scratch)` (lines 113–114) lifts the
   reopen recovery gate either by committing the `Prepared` `Recover`/terminal
   record (`Committed` + successor stamp -> caller swaps `current`/`scratch`) or
   by observing `rs.Status.Idle` with zero active entries (`Idle` / `NoChange` +
   gate lifted with fresh/valid stamp -> caller retains `current`). Return an
   explicit tagged result so callers never guess whether to swap workspaces.
2. **Clock-regression `now_ms` during structural validation:** In
   `odin/runstate/transition.odin:183, 190-196, 247`, a non-`Clock_Lost` clock
   regression (`sample.now_ms < current.last_ms`) produces a valid terminal
   `.Timeout` record whose `r.now_ms` is strictly less than the previous
   `last_ms`. Structural frame decoding in `inspect`/`append` must therefore
   not reject `r.now_ms < prev_now_ms`; exact temporal semantics are enforced
   by `rs.apply_record`.
3. **Propagating proposed `(revision, digest)` on `UnknownCommit`:** Include the
   proposed `(revision, digest)` in the `UnknownCommit` commit result (after
   `renameat` is attempted) so the host can execute the prefix-resolution check
   on reopen (lines 236–238) directly without re-encoding the record externally.
4. **`owner.lock` creation race on `acquire`:** Between `fstatat(root,
   "owner.lock", AT_SYMLINK_NOFOLLOW)` returning `ENOENT` and `openat(...,
   O_CREAT | O_EXCL, 0o600)`, a racing contender may create `owner.lock`
   (`EEXIST`). Handle `EEXIST` with one bounded fallback to the existing-file
   stat/open/verify path before taking `flock(LOCK_EX | LOCK_NB)`.
5. **Post-`renameat` `F_FULLFSYNC` target and APFS spelling check:** Use
   `owner.lock` (retained regular file on the same pinned volume, staying within
   the 5-descriptor budget) or the pinned `journal` descriptor for the volume
   `F_FULLFSYNC` after `fsync(run_dir)`. On case-insensitive APFS, verify exact
   on-disk basename spelling (e.g., via `F_GETPATH` or `getattrlist`
   `ATTR_CMN_NAME`) for `owner.lock`, the 16-lowercase-hex run directory,
   `pending`, and `journal`.
6. **Abandoned `pending` unlink preconditions:** Before unlinking an abandoned
   `pending` entry, verify the owner/directory/selected-`journal` bindings and
   check that `pending` itself is a regular, private (`0600`), single-link,
   non-symlink file within `4,455,584` bytes; reject unsafe entries with
   `Policy` without unlinking them.

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-runstore-session-3` |
| Toolchain | Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` |
| Prior logs inspected | `.raven/noko-runstore-session-3-design.log` (exit `0`, static doc checks only); `.raven/noko-runstore-check.log` and `.raven/noko-runstore-record.log` absent (initial review) |
| Prove command | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" .raven/raven lean prove odin/runstore/proofs/Runstore.lean` (foreground, isolated run dir from `python3 -B scripts/odin_paths.py`, cleaned on exit) |
| Prove log | `.raven/runstore-review/prove.log` |
| Prove exit status | `0` |
| Axiom audit | `axiom audit ok: odin/runstore/proofs/Runstore.lean (722 declarations, 289 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | `.raven/runstore-review/tokens.log` (`sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial` matched only doc comments on lines 43 and 848; zero forbidden constructs) |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |
| Design file SHA-256 | `8ebf1c6a3972a6a485b0f2c59b3d38e6d3e3fa6a9aa5ed835ab49dd483a24237  odin/runstore/design.md` |
| Proof file SHA-256 | `ca4205c0b630def2ca242a5ae00a3c32418a0eb5d6f5be242d50c7029af9b705  odin/runstore/proofs/Runstore.lean` |
| Digest log | `.raven/runstore-review/digests.log` |

## Theorem coverage (`odin/runstore/proofs/Runstore.lean`, namespace `Runstore`)

1. **Version-1 format widths and checked non-wrapping `UInt64` arithmetic:**
   - `component_sizes_exact`, `body_regions_exact`, `image_regions_exact`
     (header `144`, body `1,042`, frame `1,088`, seal `80`, min `224`, max
     `4,455,584` bytes).
   - `imageBytes_bounds`, `imageBytes_strictMono`, `imageBytes_injective`,
     `sealOffset_add_seal`, `frameOffset_within_image`, `max_image_fits_i64`.
   - `checkedImageBytesU64_spec`, `checkedFrameOffsetU64_spec`,
     `checkedNextU64_spec`, `checkedAdvanceIOU64_spec` (guards checked before
     subtraction, multiplication, or addition, covering revision `4096`, `off_t`
     bounds, non-wrapping owner/cursor counters, and positioned I/O).
2. **Hash chains and checkpoint prefix verification (under explicit `CollisionFree`):**
   - `foldChain_append`, `chainDigest_snoc`, `foldChain_snoc_inj`,
     `chainDigest_injective`, `checkpoint_prefix_match_implies_eq`.
3. **Inductive replay correspondence and streaming `rebuild` (under explicit `RunstateSem`/`SemSound`):**
   - `replayHistory_base`, `replayHistory_snoc`, `replayHistory_append`,
     `replayHistory_prefix_some`, `replayHistory_inv` (contiguous
     identity-matching `r - 1` successors, `expected = i + 1`,
     `revision = i + 2`, no post-terminal records, revision-`4096` terminal
     closure).
   - `replayHistory_unique_revisions`, `replayHistory_deterministic`,
     `replayHistory_terminal_absorbing`, `replayHistory_max_rev_absorbing`.
   - `runRebuild_eq_replayHistory`, `rebuildLoop_rejects_missing_eof`,
     `rebuildLoop_rejects_surplus`, `rebuildLoop_rejects_premature_eof`.
4. **Exclusive ownership, CAS, reservations, staging, crashes, and zero-launch safety:**
   - `emptyStore_inv`, `storeStep_preserves_inv`, `storeTrace_preserves_inv`.
   - `cas_preconditions_necessary_and_sufficient`,
     `second_append_at_old_revision_cannot_win`.
   - `storeStep_counters_monotone`, `storeTrace_counters_monotone`,
     `revocation_invalidates_old_token`, `rebuild_invalidates_old_stamp`.
   - `storeStep_reservation_monotone`, `storeTrace_reservation_monotone`,
     `reservation_non_reuse`.
   - `shortWrite_private_prefix_only`,
     `renameSelect_requires_complete_synced_closed`,
     `crash_before_selection_preserves_slots`,
     `crash_across_unacked_yields_whole_old_or_new`,
     `acknowledged_prefix_preserved_forever`, `after_ack_preserved_forever`.
   - `storeStep_emits_zero_launches`, `storeTrace_emits_zero_launches`,
     `poisoned_owner_cannot_append`, `recovery_gate_blocks_ordinary_append`.
5. **Executable differential witnesses:**
   - `witness_image_sizes_and_bounds`, `witness_frame_offsets`,
     `witness_checked_counters_and_io`.

## Specification boundary and remaining work

- **Premises outside Lean:** Canonical little-endian byte encoding, SHA-256
  collision resistance, deterministic native `rs.apply_record`, cooperative
  exclusive `flock`, same-directory atomic `renameat`, Darwin `fsync` /
  `F_FULLFSYNC` media durability, descriptor/ACL/symlink enforcement, and
  Odin memory/allocator behavior are explicit premises outside the Lean proof
  and must be checked independently by Quint (`--backend rust`), external Odin
  ITF replay with semantic negative controls, `deps.py`, and native T1–T6
  crash/contention tests.
- **Approval scope:** Strictly covers `odin/runstore/design.md` (`8ebf1c6a…`),
  `odin/runstore/design-review.md`, and `odin/runstore/proofs/Runstore.lean`
  (`ca4205c0…`) for `noko-runstore-session-3`. Any subsequent change to
  `design.md` or `Runstore.lean` invalidates this approval and requires
  re-proving and fresh independent review. Implementation, Quint modeling,
  T1–T6, `scripts/verify-design.sh runstore record`, and final review remain
  pending the subsequent workflow stages.
