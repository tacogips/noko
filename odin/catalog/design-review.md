APPROVED

# Independent D39 design re-review · Riela noko-catalog-session-14

Approved for the catalog design and initial proof. No unresolved P0/P1
design blocker was found. The reviewed design, proof and authoritative
initial proof log match the session-13 coordinator snapshot.

| Reviewed input | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

## Proof and proposed checks

The coordinator's complete `.raven/noko-catalog-initial-proof.log` postdates
both `odin/catalog/design.md` and `odin/catalog/proofs/Catalog.lean` and ends
with `proof exit 0`. The Raven axiom audit covered 501 declarations and 155
theorems using only `propext`, `Classical.choice` and `Quot.sound`.

The Lean model connects current-head validation directly to batch publication:
`stageChange` and `stageBatch` derive each candidate from current rows, reject
empty batches, duplicate IDs or any failing member, and `applyBatch` commits
them atomically with a single high-water increment and receipt.
`winning_update_blocks_stale_batch`, `publication_preserves_history_and_reservations`,
`staged_restore_uses_retained_snapshot`, `precommit_cut_preserves_store` and
`committed_batch_replays` establish stale-edit rejection, history and ordinal
preservation, same-ID restore provenance, atomic cuts and inert receipt replay.

The admission and deletion theorems (`admission_binds_current_plan`,
`writer_close_allows_edit_with_live_pins`, `edit_preserves_selection`,
`deletion_requires_exclusion`, `pinned_delete_refused`,
`stale_serial_preserves_reused_slot`) preserve the admitted plan across edits
and fence deletion until physical drain, matching the borrower lifetime in
`odin/flowrun/design.md`. The `InitState` theorems require durable reservation
before schema commit, permit reopen after reply loss and refuse substituted
identities. `rejected_leaf_prevents_batch_publication` guards leaf admission.
Fixtures A–E cover the SQLite, OS flock, descriptor, crash-cut and CLI/GraphQL
assumptions outside the Lean model.

## Historical and recovery dispositions

- Noko `references.tsv` (436 indexed files under `.raven/evidence.i6qdmf8k/noko/`)
  maps the D39 config database design and D39-02/D39-08 plans to
  `crates/core/noko-store-sqlite/src/workflows/{schema,admission,model,history_bridge,ephemeral}.rs`
  and `src/commands/workflow/versions.rs`. Exact-byte SQLite snapshots,
  single-writer ownership, per-ID deletion fences and invocation-private plans
  preserve these outcomes without generation-15 migration or temporary overlays.
- Riela `riela.tsv` (1,117 indexed files under `.raven/evidence.i6qdmf8k/riela/`)
  maps the mutable registry and definition store designs and plans to
  `Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift` and
  `Sources/RielaCore/WorkflowDefinitionStore.swift`. Explicit import/update,
  expected-version CAS, audit reasons and diff comparison replace automatic
  source synchronization.
- Catalog assignments in `docs/migration/assignments.tsv` (including
  `noko workflow versions --before-snapshot` and the project-root,
  working-directory and ID filesystem safety progress records), open issues
  (`GAP-FANOUT-01/02`, `GAP-P716C3A-01`, `GAP-P716B3-01/02`) and all 23 exact
  IDs in the [replacement and deferral ledger](#replacement-and-deferral-ledger)
  remain explicitly tracked with no inherited exclusions.
- Recovery cases RC1 and RC5 map to fixture D (allocation metadata and local
  commit reconciliation); RC4 and RC6 map to fixtures A/C (pin lifetime and
  revision provenance). Downstream timer transfer, external partial effects and
  durable rerun remain with later consumers.
- P6 server lines (830, 841–845, 853–856, 903→905, 969–971) and plugin lines
  (853, 1162→1171, 1221–1223) plus Riela's add-on authoring design remain
  accounted for across fixture B (CLI discovery and in-process GraphQL schema)
  and pending fixture F (mixed-origin resolution); listener and restart parity
  remain separate gates.

## Verification disposition

The foreground evidence audit exited 0. Complete log
`$TMPDIR/catalog-design-session-14.6ki76107`. It verified the initial proof
status and timestamps, reviewed file digests, all 436 Noko and 1,117 Riela
indexed archive digests (0 mismatches), the 23 ledger IDs and catalog
assignment rows.

Design-stage approval is scoped to `odin/catalog/design.md`,
`odin/catalog/proofs/Catalog.lean` and `.raven/noko-catalog-initial-proof.log`.
The coordinator's `.raven/noko-catalog-check.log` (design recheck, `-o:none`
and `-o:speed` package tests, Quint checks, 1,000-trace replay, `check.py` and
`build:noko`) ends with `exit 0`, `.raven/noko-catalog-complete.log` ends with
`aggregate exit 0`, and `.raven/catalog-tui-baseline.log` ends with
`coordinator native test:tui exit 0`. Implementation verification and final
approval remain owned by the final review stage.

## Previous review evidence

# Independent D39 design re-review · Riela noko-catalog-session-13

Approved for the catalog design and initial proof. No unresolved P0/P1
design blocker was found. The reviewed design and proof match the
session-12 coordinator snapshot.

| Reviewed input | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

## Proof and proposed checks

The coordinator's complete `.raven/noko-catalog-initial-proof.log` ends with
`proof exit 0`. The Raven audit covered 501 declarations and 155 theorems
with only `propext`, `Classical.choice` and `Quot.sound`. The proof
log postdates both reviewed inputs.

The earlier stale-publication blocker stays resolved. `stageBatch` derives
each candidate from current rows, rejects duplicates and refuses publication
if any member fails. `winning_update_blocks_stale_batch` applies the commit
rule twice and proves equality of the winning store after a stale write.
The history and reservation lemmas preserve prior entries and ordinals.
Restore witnesses retained same-ID bytes and records the target.
Precommit cuts preserve the entire store, and a matching receipt makes
retry inert. Fixture A checks these outcomes through the package API.

The admission model preserves the selected plan across an edit and refuses
deletion with a live pin. Fixture C checks the OS fence and plan ownership
at the shipped CLI handoff using the borrower lifetime in
`odin/flowrun/design.md`. Fixture D checks that a fresh owner recovers the
committed binding after reply loss and refuses an uncommitted or substituted
database. Fixture B requires an unwritten FIFO to yield prompt
`Invalid_Input_File` without writes or launches. These fixtures exercise
the SQLite, descriptor and host assumptions in the Lean model.

## Historical and recovery dispositions

- Noko `references.tsv` rows 10, 131 and 138 map under
  `.raven/evidence.i6qdmf8k/noko/` to the D39 config database design and
  schema and CLI plans. D39-08 line 75 preserves the pinned-deletion guard.
  `crates/core/noko-store-sqlite/src/workflows/schema.rs` defines catalog
  authority, `history_bridge.rs:86–119` couples guarded publication and
  history under a savepoint, and `src/commands/workflow/versions.rs:130–141`
  verifies cursor membership. The system SQLite owner, exact authored
  bytes, per-ID fences and invocation-private plans preserve these outcomes
  across A–D. They replace the generation-15 layout, JSON re-encoding
  and ephemeral SQLite overlays. Holding the writer throughout execution
  would prevent fixture C's concurrent edit.
- Riela `riela.tsv` rows 68, 128, 209 and 500 map under
  `.raven/evidence.i6qdmf8k/riela/` to the mutable registry and definition
  store designs and the efficient history and mutable registry plans.
  `Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift:260,371–407`
  separates pinned lookup from audited editing.
  `Sources/RielaCore/WorkflowDefinitionStore.swift:506–528` checks the
  expected version in the transaction. Explicit import and update replace
  automatic source synchronization. A/B require conflict, audit and
  comparison through the common compiler and authorized schema.
- The nine catalog assignment rows include the historical
  `noko workflow versions --before-snapshot` discrepancy for A/B and
  the three project-root, working-directory and ID filesystem safety Riela
  records for B. GAP-FANOUT-01/02 remain open for diagnostic parity and
  zero launches. GAP-P716C3A-01 and GAP-P716B3-01/02 remain open for
  history discovery and the export and help contract. The retained
  [replacement and deferral ledger](#replacement-and-deferral-ledger)
  records the exact IDs, consumers, fixtures and unresolved outcomes
  checked against capabilities, replacements and deferred tables.
  Every historical exclusion and journey remains open at this stage.
- RC1 and RC5 apply to D's reservation integrity and local receipt
  reconciliation. RC4 and RC6 apply to C's pin lifetime and A/C's
  revision provenance. Timer transfer, external partial effects and
  durable rerun remain with their downstream consumers. Existing
  `mise run test:planhost` and `mise run test:flowapi` are package
  checks. Catalog CLI, GraphQL and fresh-process outcomes remain due.
- The P6 server journal at 830 is followed by retained mixed snapshots
  at 841–845 and the package-parent HTTP fixture at 853–856. The ingress
  limitation at 903 precedes the owned ingress continuation at 905
  and citation corrections at 969–971. Plugin WO-5 remains open at 853.
  Gather recovery at 1171 follows 1162, with historical gate
  reconciliation at 1221–1223. The Riela add-on authoring design
  `design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md:24–38`
  preserves references and host-held authority. Fixture B proposes
  CLI discovery and schema parity. F remains open for mixed origins,
  with listener and restart coverage pending.

## Verification disposition

The foreground evidence audit exited 0. Complete log
`$TMPDIR/catalog-design-session-13.Y6N2Sddh`. It checked the coordinator
proof status, reviewed file digests, 436 Noko and 1,117 Riela archive
digests, 23 ledger IDs and nine catalog assignments.

The complete `.raven/noko-catalog-check.log` records successful design
recheck, both package test builds and the directed Quint tests, followed
by production replay exit 1 at
`.raven/traces.5955094347/240.itf.json`, seed 12345, step 42, restore.
The model expected true for `accepted` and `reply`, while replay returned
false for both. That remains an implementation verification failure.
`.raven/catalog-tui-baseline.log` records `coordinator native test:tui exit 0`.
The full-suite log is absent. Package replay, CLI and GraphQL consumers,
fresh-process recovery and authoritative full-suite success remain required
for final approval.

## Previous review evidence

# Independent D39 design re-review · Riela noko-catalog-session-12

Approved for the catalog design and initial proof. No P0/P1 design blocker
remains. The inputs match the session-11 coordinator snapshot.

| Evidence | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

## Design and proof

The authoritative initial proof postdates both inputs. Its complete log
ends with `proof exit 0` and the Raven audit covers 501 declarations and
155 theorems using only `propext`, `Classical.choice` and `Quot.sound`.

The earlier stale publication counterexample is addressed by computing
each candidate through `stageChange` against the current store.
`stageBatch` refuses duplicate IDs and any rejected candidate before
`applyBatch` publishes. `winning_update_blocks_stale_batch` applies the
same publication rule twice and proves equality of the entire store
after the stale write. The append and restore lemmas preserve retained
history and existing ordinals and witness same-ID restore provenance.
The precommit and receipt replay lemmas preserve the committed state.

Fixture C opens a second CLI owner during a paused execution, updates
the head, requires fenced deletion to fail, drains the old plan and
runs the new revision. This uses the owned plan lifetime in
`odin/flowrun/design.md`. Fixture D requires fresh-process reopen after a
committed Init with lost reply and refusal of uncommitted or substituted
stores. Fixture B requires a prompt domain error from a FIFO with no
writer and unchanged durable state. These are proposed native checks of
the filesystem, SQLite and consumer behaviors assumed in the proof.

## Migration evidence

- `references.tsv` lines 10, 131 and 138 map into
  `.raven/evidence.i6qdmf8k/noko/`. The D39 config database design and D39-02
  schema plan require database-owned admission. D39-08 line 75 fences
  deletion of a pinned definition. The Rust
  `crates/core/noko-store-sqlite/src/workflows/schema.rs` defines catalog
  authority and `history_bridge.rs:86–119` pairs guarded version publication
  with catalog writes under a savepoint. `src/commands/workflow/versions.rs:130–141`
  verifies cursor membership. Fixtures A–D preserve those outcomes with
  exact-byte snapshots and per-ID fences. The proposed system SQLite
  owner replaces the generation-15 layout, while invocation-private
  plans replace temporary SQLite overlays.
- `riela.tsv` lines 68, 128, 209 and 500 map into
  `.raven/evidence.i6qdmf8k/riela/`. The mutable registry and definition
  store designs and the efficient-history and mutable registry plans
  preserve pinning across edits. In
  `Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift:260`,
  pinned lookup is separate from the audited update at 371–407.
  `Sources/RielaCore/WorkflowDefinitionStore.swift:506–528` checks the
  expected version inside the transaction. Explicit import and update
  replace automatic source synchronization from the November drift
  amendment. Fixtures A/B cover version conflicts, audited edits and
  comparison through planhost and the authorized flowapi boundary.
- The nine catalog assignments include the triaged
  `noko workflow versions --before-snapshot` operation in A/B and the
  project-root, working-directory and ID filesystem safety progress
  records in B. GAP-FANOUT-01/02 stay open for shared diagnostics and zero
  dispatch. GAP-P716C3A-01 stays open for discovery. GAP-P716B3-01/02 stay
  open for export and help parity. The retained
  [replacement and deferral ledger](#replacement-and-deferral-ledger)
  records each exact ID, consumer, fixture and outstanding outcome
  against the capabilities, replacements and deferred inventories.
  No journey or exclusion is accepted.
- RC1 and RC5 apply to D's allocation metadata and local commit
  reconciliation. RC4 and RC6 apply to C's pin lifetime and A/C's
  revision provenance. Timer transfer, external partial effects and
  durable rerun require their downstream consumers. Existing
  `mise run test:planhost` and `mise run test:flowapi` cover their current
  package consumers. Catalog CLI, GraphQL and restart evidence remains due.
- The P6 catalog rows in `service.tsv` map to the server plan at 830
  and the plugin plan at 853. The server's limitation at 830 is followed
  by retained mixed snapshots at 841–845 and the package-parent HTTP
  fixture at 853–856. The ingress gap at 903 precedes the owned ingress
  continuation at 905 and citation corrections at 969–971. Plugin WO-5
  remains open at 853. Gather recovery at 1171 follows the historical
  limitation at 1162, with gate reconciliation at 1221–1223.
  Riela's `design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md:24–38`
  supports editable references and host-held authority. Fixture B
  proposes CLI discovery and in-process schema parity. Fixture F stays
  open for mixed origins, and actual listener and restart parity remain due.

## Verification disposition

- The foreground evidence audit exited 0. Complete log
  `$TMPDIR/catalog-design-session-12.3lKnygQd`. It checked the incoming
  snapshot, proof status and timestamps, 436 Noko and 1,117 Riela archive
  digests, 23 ledger IDs and nine triage assignments. The earlier audit
  exited 1 because its ledger reader included the table separator.
  Complete log `$TMPDIR/catalog-design-session-12.YWnKLu7r`.
- The current coordinator `.raven/noko-catalog-check.log` records exit 0
  for the design recheck, both native test builds and the directed Quint
  tests. Seed 12345 simulated 1,000 traces. Production replay exited 1 at
  `.raven/traces.5955094347/240.itf.json`, step 42, restore. Both
  `accepted` and `reply` were false where the model expected true.
  This package failure remains open for implementation verification.
  It supersedes the earlier package compile failure in the incoming
  review. The complete log is `.raven/noko-catalog-check.log`.
- `.raven/catalog-tui-baseline.log` ends with
  `coordinator native test:tui exit 0`. The catalog full-suite log is
  absent. Authoritative package replay, CLI and GraphQL consumer checks,
  fresh-process recovery and the full suite remain required for final
  approval.

## Previous review evidence

# Independent D39 design re-review · Riela noko-catalog-session-11

Approved for the catalog design and initial Lean proof. The incoming
review and both reviewed inputs matched the session-10 coordinator
snapshot. No unresolved P0 or P1 design blocker was found.

| Reviewed input | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

The authoritative initial proof postdates both inputs and ended with
`proof exit 0`. Its complete log is `.raven/noko-catalog-initial-proof.log`.
Raven audited 501 declarations and 155 theorems with the three standard
axioms `propext`, `Classical.choice` and `Quot.sound`.

`stageChange` computes each candidate using the current head and
`stageBatch` rejects duplicate IDs or any failed candidate before
`applyBatch` publishes. `winning_update_blocks_stale_batch` runs that
publication rule twice and establishes equality of the whole store after
the losing write. The append, restore and publication lemmas cover fresh
keys, retained bytes and ordinals, and same-ID restore provenance. The
cut and replay lemmas establish unchanged state before commit and on a
matching retry. Fixture C puts the old plan through physical drain with
its shared per-ID fence while a fresh writer commits an edit. It tests
that deletion is refused and the next run observes the new revision.
Fixture D tests reopening across the trusted reservation and schema
commit cuts, including reply loss and file substitution. Fixture B tests
prompt refusal of a FIFO before writes. The native fixtures exercise
platform behavior beyond the Lean model.

## Migration evidence

- Noko `references.tsv` lines 10, 131 and 138 map under
  `.raven/evidence.i6qdmf8k/noko/` to the config database design and the
  D39-02 and D39-08 implementation plans. D39-08 line 75 protects pinned
  definitions from deletion.
  `crates/core/noko-store-sqlite/src/workflows/history_bridge.rs:86–119`
  couples validation and history publication in a savepoint.
  `src/commands/workflow/versions.rs:130–141` checks cursor membership.
  Fixtures A–D carry these outcomes through exact-byte SQLite snapshots,
  conditional writes and independent per-ID fences. The proposed store
  replaces the directory registry and temporary overlay, and the fence
  permits edits without holding the writer through execution.
- Riela `riela.tsv` lines 68, 128, 209 and 500 map under
  `.raven/evidence.i6qdmf8k/riela/` to the mutable registry and definition
  store designs and the efficient-history and mutable registry plans.
  `Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift` separates
  pinned lookup from expected-version updates.
  `Sources/RielaCore/WorkflowDefinitionStore.swift:506–528` rechecks the
  head inside the transaction. Explicit imports replace the November
  source drift amendment's auto-sync. A/B exercise conflict, audited
  edits and comparison. The finite runner uses the owned plan across
  drain, consistent with `odin/flowrun/design.md`.
- The nine catalog assignments include five capability rows, the
  `noko workflow versions --before-snapshot` CLI row and the project-root,
  working-directory and workflow-ID filesystem progress records.
  A/B retain cursor membership and B tests host-selected root and
  input admission. The exact IDs, consumers, fixtures and gaps in the
  [replacement and deferral ledger](#replacement-and-deferral-ledger)
  were cross-checked again. GAP-FANOUT-01/02 remain open for diagnostics
  and zero dispatch. GAP-P716C3A-01 and GAP-P716B3-01/02 remain open for
  history discovery and export gates. All journeys and exclusions remain open.
- RC1 and RC5 apply to D's reservation and local commit reconciliation.
  RC4 and RC6 apply to C's pin lifetime and A/C's revision provenance.
  Timer transfer, external effect recovery and durable rerun remain
  downstream. For P6, server line 830 is followed by retained mixed
  snapshots at 841–845 and package-parent HTTP at 853–856. The ingress
  gap at 903 is followed by 905 and the citation corrections at 969–971.
  Plugin WO-5 remains open at 853. Gather recovery at 1171 follows the
  historical 1162 limitation, with gates reconciled at 1221–1223.
  B carries CLI and in-process schema parity, and F remains open for
  mixed-origin resolution. Listener and restart coverage remain pending.

## Verification disposition

- The foreground scope and evidence audit exited 0. Complete log
  `$TMPDIR/catalog-design-session-11.jWwcNI3n`. It checked the incoming
  snapshot, the initial proof, 436 Noko and 1,117 Riela indexed digests,
  23 ledger entries and nine assignments. The first audit exited 1
  because it omitted the capabilities table as a source for the replaced
  package-manager plan. Complete log
  `$TMPDIR/catalog-design-session-11.j3OFrdPg`.
- `odin/catalog/tests.md` records a focused package test with 36 tests
  and exit 0 in `$TMPDIR/catalog-test.3S3WGi4g`. The authoritative
  `.raven/noko-catalog-check.log` records design recheck exit 0 and
  package compile exit 1 for an unused `core:os` import in
  `candidate.odin`. The catalog full-suite log was absent.
  The native TUI baseline ended with exit 0 in
  `.raven/catalog-tui-baseline.log`. Native package verification,
  CLI, GraphQL, fresh-process recovery and the full suite remain
  implementation and final-review gates.

## Session-10 independent review evidence

# Independent D39 design re-review · Riela noko-catalog-session-10

Approval covers the catalog design and initial Lean proof. The reviewed
design and proof match the incoming session-9 snapshot. Re-review found
no unresolved P0/P1 blocker.

| Reviewed input | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

## Stage checks

- The authoritative foreground proof ended with `proof exit 0` in
  `.raven/noko-catalog-initial-proof.log` and postdates both reviewed inputs.
  Raven audited 501 declarations and 155 theorems with only `propext`,
  `Classical.choice` and `Quot.sound`. This supersedes the worker
  permission failure documented in the design.
- The foreground evidence audit exited 0. Complete log
  `$TMPDIR/catalog-design-audit-session-10.G1x4QPtM`. It checked the incoming
  snapshot, proof result and timestamps, the digests of 436 Noko and
  1,117 Riela indexed files, all 23 ledger entries and the catalog assignment
  rows. An earlier invocation exited 1 after the evidence scan when zsh
  rejected assignment to its read-only `status` variable. Its scan output
  is preserved at `$TMPDIR/catalog-design-session-10.m3A8RFcC`. The retry
  recorded a complete terminal exit.
- The coordinator's native TUI baseline ended with
  `coordinator native test:tui exit 0`. Complete log
  `.raven/catalog-tui-baseline.log`.

## Prior findings

- `stageChange` and `stageBatch` derive staged rows from the current head.
  `winning_update_blocks_stale_batch` exercises two applications of the
  publication rule and establishes complete store equality after the losing
  request. The append and publication theorems preserve retained bytes and
  ordinals. The restore, precommit and replay theorems cover same-ID retained
  content, unchanged precommit state and idempotent replay.
- The writer interval ends before the first effect. The shared per-ID fence
  follows the admitted plan through physical drain and excludes deletion.
  A concurrent edit can commit under a fresh writer while the old plan
  remains live. The exact-head, ordinal and slot theorems cover the modeled
  transitions. Fixture C tests the real CLI handoff and competing process.
- The trusted authority record precedes schema commit. The reservation and
  reopen theorems cover both cuts and substituted identities. Fixture D
  exercises a fresh process with an independent binding. The nonblocking
  leaf open and descriptor checks precede reads and write transactions.
  The rejected-leaf theorem covers the modeled refusal and B checks prompt
  FIFO failure with zero durable writes.

## Migration disposition

The source mappings and exact [replacement and deferral ledger](#replacement-and-deferral-ledger)
below were rechecked for this session. No journey or historical exclusion
is accepted by this design gate. The D39 design and D39-02/D39-08 plans agree
with the Rust savepoint and cursor paths on guarded publication, lossless
access and deletion protection. Explicit SQLite ownership and byte snapshots
replace the directory registry, re-encoding and temporary overlay.
Riela's pinned reads and two-level conditional update support the same
observable conflict behavior. Explicit import and update replace source
auto-sync. The finite runner borrows the owned plan from `planhost.open`
until drain. A/B cover current-head conflicts, exact bytes, shared compiler
diagnostics and discovery. F keeps mixed-origin resolution open.

RC1 reservation integrity and RC5 local commit reconciliation belong to D.
RC4 pin lifetime belongs to C. RC6 retained provenance belongs to A/C.
Timer transfer, external effect receipts and durable rerun remain downstream.
The P6 plan line corrections below are historical evidence. B carries the
current CLI and schema parity obligations and F carries resolver parity.

The catalog package has focused fixture evidence in `implementation.md`
and the catalog tests for conflict rollback, pin fencing, independent root
directories, receipt rollback and commit-hook cancellation. The authoritative
`.raven/noko-catalog-check.log` and `.raven/noko-catalog-complete.log` were
absent during this review. Package verification, shipped CLI, in-process
GraphQL, fresh-process crash and restart coverage, and the external full
suite remain later gates.

## Session-9 and earlier independent review evidence

# Independent D39 catalog design review

Approved for the design and initial proof stage in Riela session
`noko-catalog-session-9`. No P0/P1 blockers remain. The design, proof
and incoming review matched
`.raven/design-catalog-noko-catalog-session-8.sha256` before this update.
The design and proof are byte-identical to the previously approved inputs.

| Reviewed input | SHA-256 |
| --- | --- |
| `odin/catalog/design.md` | `722149e5a1b5f921e0afa4af4cb21a3cfad50d4e41997af9d6842305d40a8d5d` |
| `odin/catalog/proofs/Catalog.lean` | `8e2717de01366bbbf283cbc35001b7366c95b070bd9af9cd2262a393f8fb938c` |
| `.raven/noko-catalog-initial-proof.log` | `f59864b13c1a81326c7bf7a73d996a2e7ce902380b4dc945765f4e5d7b3bfd36` |

## Verification

- The session-9 foreground evidence audit exited 0. Complete log
  `$TMPDIR/catalog-design-session-9.zyUGvwYX` in the queue-private run.
  It checked the incoming snapshot, the current proof log, all 436 Noko
  and 1,117 Riela indexed file digests, and the dispositions of all 23
  entries in the replacement and deferral ledger. The five deferred
  catalog IDs and the replaced package source plan retain their named
  consumers and open outcomes.
- The authoritative foreground proof log at
  `.raven/noko-catalog-initial-proof.log` ends with `proof exit 0` and
  postdates both inputs. Raven audited 501 declarations and 155 theorems,
  allowing only `propext`, `Classical.choice` and `Quot.sound`. The
  initial-proof failure recorded in the design predates this result.
- The session-8 foreground evidence check exited 0. Complete log
  `$TMPDIR/catalog-design-session-8.IuVpt7Uu`. It verified the incoming
  snapshot, the authoritative proof log, 436 indexed Noko files and
  1,117 indexed Riela files by digest, and the classification of 22
  replacement or deferral IDs plus the replaced package source plan.
  Three earlier evidence-check attempts exited 1 while parsing the
  report table or reading the disposition column. Their complete logs
  are `$TMPDIR/catalog-design-session-8.PGcfTv8E`,
  `$TMPDIR/catalog-design-session-8.iibNgJER` and
  `$TMPDIR/catalog-design-session-8.WTLydvY0`. The successful retry
  checked the table and inventory together.
- The baseline `.raven/catalog-tui-baseline.log`
  ends with `coordinator native test:tui exit 0`.
  `.raven/noko-catalog-check.log` and `.raven/noko-catalog-complete.log`
  were absent during this re-review. The focused package and compile checks recorded in
  `implementation.md` are implementation increment evidence. Catalog
  package verification, linked CLI, GraphQL, fresh-process recovery and
  the full suite remain later gates.

The current package fixtures include `apply_revision_conflicts_and_rollback`,
`pin_fences_delete`, `root_binding_open_enforces_independent_directories`,
`sqlite_receipt_write_rollback` and
`sqlite_commit_hook_cancellation_rolls_back`. The shipped CLI, GraphQL
schema, paused CLI run and fresh-process crash fixtures still require native
consumer verification. The coordinator's catalog checks and final
independent review remain required.

The common compiler seam is `odin/planhost/planhost.odin`'s `open`,
which compiles and admits one owned plan. The design passes that same plan
to the finite runner through drain, consistent with `odin/flowrun/design.md`.
Fixture B requires matching invalid-input diagnostics and zero writes or
launches across CLI and schema. C requires a concurrent edit to commit
while the first plan is running, with deletion fenced through drain.
D requires fresh-process recovery on either side of commit.

## Prior blocker resolved

The prior counterexample supplied arbitrary replacement rows to
`applyBatch` and could publish two different revision-2 contents from
head 1. `stageChange` at proof line 358 now derives candidate rows from
the current heads. `stageBatch` at line 384 rejects repeated IDs and any
failed candidate. `applyBatch` at line 392 takes typed changes and
publishes only successful staging with a fresh request and counter
capacity.

`winning_update_blocks_stale_batch` at line 627 exercises two consecutive
applications of that same rule and proves complete store equality after
the losing request. `batch_publication` at line 441 connects accepted
changes to the receipt and bounded counter increment.
`publication_preserves_history_and_reservations` at line 570 preserves
existing rows and ordinals across publication. The restore, precommit cut
and replay theorems at lines 594, 615 and 660 cover exact retained content,
rollback and lost reply. This resolves the stale-publication blocker at
the modeled boundary.

The earlier findings remain resolved in the design. The writer releases
before dispatch while the per-ID shared fence remains live through drain.
The trusted authority reservation precedes the SQLite schema commit.
Nonblocking leaf open and descriptor checks precede reads and every write
transaction. The selection, initialization and rejected-leaf theorems
cover the abstract guards. Fixtures B–D must establish the native behavior.
SQLite durability, file identity, the exclusive OS fence through commit,
compilation, ordinal allocation and host authentication remain boundary
assumptions for Lean. Production replay and negative controls remain
mandatory later checks.

The selection model checks stale admission, retention across edit, and
drain-gated release of the exact slot serial. The initialization model
requires both reservation and committed identity. The leaf model makes
an inadmissible descriptor preserve the complete store. Fixture B checks
the actual nonblocking open and zero durable writes. Fixtures C and D
exercise the OS ownership and fresh-process boundaries. The initial Lean
gate establishes these modeled obligations. The coordinator owns the
native package, CLI and full-suite gates.

## Migration evidence and remaining coverage

- The Noko `references.tsv` rows resolve under
  `.raven/evidence.i6qdmf8k/noko/` at `a5e62e1aa6e2`.
  `design-docs/specs/design-config-db-workflows.md` and
  `impl-plans/active/d39-02-sqlite-workflows-schema.md` establish database
  authority. `impl-plans/active/d39-08-cli-workflow-commands.md:75`
  establishes deletion protection for active pins.
  `crates/core/noko-store-sqlite/src/workflows/history_bridge.rs:86–119`
  couples guarded history publication and catalog writes in a savepoint.
  `src/commands/workflow/versions.rs:130–141` checks cursor membership.
  The Odin design chooses conditional writes with one receipt, exact-byte
  export and invocation-private plans with per-ID fences. Its alternatives
  were file-backed registration, re-encoding, the temporary overlay and
  a writer retained through execution. The proposed outcomes are stable
  pinned inputs, byte-exact export and a visible conflict for stale edits.
  Fixtures A–D carry the consumer evidence. The design and plans map to
  `references.tsv` lines 10, 131 and 138.
- The Riela `riela.tsv` rows resolve under
  `.raven/evidence.i6qdmf8k/riela/` at `627cecc50f38`.
  `design-docs/specs/design-workflow-definition-store.md` and
  `design-docs/specs/design-mutable-workflow-registry.md`, with
  `impl-plans/completed/mutable-workflow-registry.md` and
  `impl-plans/active/efficient-history-04-definition-history.md`,
  distinguish pinned reads and mutable heads.
  `Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift:260`
  loads a pinned version. Lines 665 and 724 detect stale updates and
  `Sources/RielaCore/WorkflowDefinitionStore.swift:506–528` rechecks
  the head in its transaction. Explicit import and update replace
  automatic source synchronization. The audit reason and compare operation
  preserve operator visibility into edits. Fixtures A/B remain pending.
  The design and plans map to `riela.tsv` lines 68, 128, 209 and 500.
- The five catalog capability assignments are the two Riela registry
  records, the importer/bootstrap feature, the replaced package source
  plan and the app instance importer. Their individual fixtures and open
  outcomes appear in the table below. The assignments and CLI differences row
  `noko workflow versions --before-snapshot` maps to A/B. The Riela
  progress rows `root-data-dir-project-root-scoping.json`,
  `workflow-execution-working-directory.json` and
  `workflow-id-filesystem-safety.json` map to B. The issues ledger keeps
  `GAP-FANOUT-01` and `GAP-FANOUT-02` open for diagnostics and zero
  dispatch, `GAP-P716C3A-01` for discovery and `GAP-P716B3-01` and
  `GAP-P716B3-02` for export and help parity. The `noko gql schema`
  row in `cli-differences.tsv:52` maps to B's discovery and handler
  comparison. No journey is closed.
- RC1 and RC5 use D for damaged allocation metadata and ambiguous local
  commits. RC4’s catalog contribution is the pin through drain in C.
  RC6’s catalog contribution is retained provenance in A/C. The existing
  `mise run test:planhost` and `mise run test:flowapi` target the current
  compiler and service consumers. The catalog package checks, shipped
  CLI, in-process GraphQL schema and fresh-process cuts remain pending.
  Scheduler ownership transfer, external receipts and durable resume
  remain with their downstream consumers.
- P6 server plan `impl-plans/active/p6-server-http-graphql.md:830`
  is refined at 841–845 by retained mixed-origin snapshots and at 853–856
  by the package-parent HTTP fixture. The dispatch row at 903 precedes
  the owned ingress continuation at 905 and citation corrections at
  969–971. Plugin plan `impl-plans/active/p6-plugin-host-catalog.md:853`
  leaves WO-5 open. The Gather continuation at 1171 follows the dispatch
  limitation at 1162, and 1221–1223 reconcile historical gate results.
  Riela `design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md:24–38`
  supports editable references and host-owned grants. B covers discovery
  and authorization at the schema entry. Listener, process restart and
  mixed-origin resolution in F remain open.

## Replacement and deferral ledger

The exact IDs below were checked against the capabilities, replacements
and deferred tables and the replacement gates. Each retains the proposed
consumer, fixture and unresolved outcome from the reviewed design. The
package-manager source plan is classified as replaced and remains pending
at resolver F. The five app and desktop exclusions are deferred catalog
journeys. This stage accepts no historical exclusion.

| ID | Consumer, fixture and remaining gap |
| --- | --- |
| vemna-feature:runtime-libs.md:RielaWorkflowRegistry | owner A/D, pruning and source reconciliation open |
| vemna-feature:delta-53f3a229.md:4.6 RielaWorkflowRegistry (4 files) | CLI A/B, prompt-specific edits and undo/redo open |
| vemna-feature:cli-4.md:Part A - task handover, retention, TTS, voice, worker JSONL, entry point | journal C, voice and retention across pinned run IDs pending |
| vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions | CLI/schema A–D, listener and restart pending |
| vemna-feature:cli-4.md:Part C - package manager, registry commands, history sidecars, improvement digest | owner D/F, package sync, asset round-trip and improvement pending |
| vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve | CLI A–C, self-improve and durable resume pending |
| vemna-feature:core-b.md:Detail: workflow model and validation (components 7-11) | compiler B, wider dialect pending |
| vemna-feature:core-b.md:Detail: persistence, definition store, history coding (components 2-6) | owner D, retention pending |
| vemna-feature:core-b.md:Detail: surface catalog, events, diagnostics, registry models (components 18-25) | schema B, events pending |
| vemna-feature:runtime-libs.md:RielaWork | journal C, handover pending |
| vemna-feature:delta-53f3a229.md:Workflow editor changes | editor A/B, stale save reload and selection pending |
| vemna-feature:cli-3.md:K4. Web workflow-editor runtime shell and assistant vendor resolution | editor B, host routing pending |
| vemna-feature:cli-4.md:Web workflow editor and configured-launch HTTP handlers | service B/C, configured launch pending |
| vemna-feature:delta-53f3a229.md:11.1 What the package is | package F, origin discovery pending |
| vemna-feature:delta-53f3a229.md:11.2 Workflow structure | resolver F, inherited closure pending |
| vemna-feature:delta-53f3a229.md:11.3 Runtime features relied on | runner C/F, package runtime pending |
| vemna-feature:delta-53f3a229.md:11.5 Use as a conformance fixture | service F, end-to-end fixture pending |
| vemna-plan:completed:p5-pkgmanager-sources.md | resolver F, package acquisition pending |
| vemna-feature:app-web.md:S7. Import, install, marketplace, default profile bootstrap | importer A/B, marketplace and bootstrap deferred |
| vemna-plan:active:p8-app-instance-importer.md | app importer A/D, profile migration deferred |
| vemna-plan:active:p8-app-discovery.md | app B, instance discovery deferred |
| desktop:workflow-detail | editor A, stale selection UI deferred |
| desktop:workflows | desktop B, paged presentation deferred |

## Previous independent review

REJECTED

# Independent D39 catalog design review

Reviewed `odin/catalog/design.md` at SHA-256
`a795e0889f34fcc0b9384a479ed249d74469b83166a6b10f5850eacd7bfa90d0`
and `odin/catalog/proofs/Catalog.lean` at SHA-256
`eb4f95e25f1eafcbe1eb8c0ca459775f510cdcc81caea5e93659387fd052986b`.

## P1 · The checked commit model accepts stale publication

Two distinct requests that staged different revision-2 contents from head 1
can both publish through the checked batch model. The second overwrites the
modeled content at the same revision and gets a new durable receipt. This
violates both the single-winner invariant at design lines 10–14 and the
required induction over commits at lines 343–346.

`second_edit_conflicts` at proof line 46 establishes rejection for the
isolated `advance` function. The commit transition `applyBatch` at lines
319–326 receives arbitrary staged rows. It checks receipt freshness and the
global high-water bound, then publishes the supplied rows via `recover`.
It has no expected-head input or premise connecting the staged rows to
legal transitions from the current state. `recovery_is_atomic` checks
publication of the supplied rows as a unit. That theorem still holds if the
supplied rows overwrite an immutable revision. Similarly, the isolated
restore lookup establishes where bytes came from without constraining the
batch that publishes them.

A pinned Lean evaluation of the reviewed definitions staged two edits
from head 1 with different request keys. It returned
`((2, 200), 2, (2, 300), 3, 3)`. The first edit publishes revision 2 with
content marker 200 and commit 2. The second publishes revision 2 with
marker 300 and advances the commit and receipt count to 3. This evaluation
exposes the missing property in the design-stage proof. The proposed SQL
transaction already calls for expected-head checks.

**Minimum correction.** Carry validated per-ID changes tied to the current
store into the modeled publication step, either as checked transitions or
explicit staging premises connected to `advance` and the other operation
rules. Establish composable preservation over successful commits and
refusals, including that a distinct request against the stale head leaves
heads, history, reservations, counter and receipts unchanged. Submit the
revised proof to the coordinator's authoritative initial-proof gate.

## Evidence and disposition

- The authoritative `.raven/noko-catalog-initial-proof.log` records
  `proof exit 0` and a successful axiom audit. Its SHA-256 is
  `7754ba87887d4fb7cfde12308a935d020a05c05c989318ebd968699688f85403`.
  The proof audit establishes the validity of the stated theorems. The
  commit counterexample above is consistent with those theorems.
- Pinned Lean evaluation exited 0. Complete log
  `$TMPDIR/catalog-design-review-probe.VH4YnbJb`. The earlier wrapper exited
  1 when assigning its final result to a read-only zsh variable. Both the
  pinned archive inventory and Lean evaluation had exited 0 before that
  wrapper error. Retained output `$TMPDIR/catalog-design-review.cRY27DeZ`.
  The archive comparison matched 436 Noko and 1,117 Riela files against
  their indexed digests.
- The three prior design findings remain resolved by the proposed
  contracts. Fixture C runs the real CLI across a writer release with the
  independent deletion fence held. Fixture D separates trusted authority
  publication from SQLite commit and tests reopening and substitution.
  Fixture B checks nonblocking admission of a FIFO before any writes.
  These are proposed implementation checks.
- The native baseline `.raven/catalog-tui-baseline.log` records
  `coordinator native test:tui exit 0`. The prior sandbox aggregate is
  historical evidence. Catalog package, linked CLI, GraphQL and
  fresh-process coverage remain implementation gates. The catalog check
  and complete logs were absent at review. No aggregate was rerun.

## Migration cross-check

`references.tsv` maps to `.raven/evidence.i6qdmf8k/noko/`.
`design-docs/specs/design-config-db-workflows.md` and
`impl-plans/active/d39-02-sqlite-workflows-schema.md` establish
database-owned admission. `d39-08-cli-workflow-commands.md:75` fences
deletion against active pins. In
`crates/core/noko-store-sqlite/src/workflows/history_bridge.rs`,
`commit_with_catalog` and `restore_with_catalog` bind validated catalog
rows to guarded history publication under a savepoint.
`src/commands/workflow/versions.rs:130–141` checks cursor membership.
The replacement preserves the observable authority, version and
lossless export contracts with exact bytes, conditional transaction
updates, invocation-private plans and per-ID fences. It replaces
generation-15 storage, the temporary SQLite overlay and bundle export
with the closed compiler inputs and stdout export in the current scope.

`riela.tsv` maps to `.raven/evidence.i6qdmf8k/riela/`.
`design-docs/specs/design-workflow-definition-store.md` §4.1 and
`design-mutable-workflow-registry.md`, along with
`impl-plans/completed/mutable-workflow-registry.md` and
`impl-plans/active/efficient-history-04-definition-history.md`, distinguish
pinned history from editing the head. The actual
`Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift:260`
resolves pinned versions independently of the expected-version update at
lines 371–407. The design retains pinned lookup, audited conflict and diff
while adopting explicit import and update in place of automatic source
sync. Current `odin/planhost/planhost.odin` supplies shared compile/admit
and `odin/flowapi/service.odin` supplies the existing service boundary.

The triage row `noko workflow versions --before-snapshot` belongs to A/B.
The issues ledger keeps GAP-FANOUT-01/02 open for B's shared diagnostic and
zero-dispatch observations, GAP-P716C3A-01 for history discovery, and
GAP-P716B3-01/02 for export/help parity. The project root, working directory,
and ID filesystem safety progress assignments belong to B. The exact
replacement and deferred IDs, consuming surfaces, fixtures and pending
outcomes are recorded in [the design ledger](design.md#open-migration-outcomes).
For example, `vemna-feature:runtime-libs.md:RielaWorkflowRegistry` maps to
owner A/D with pruning and source reconciliation pending.
`vemna-feature:cli-4.md:Part B - workflow catalog, definition store CLI, GraphQL providers, history persistence, directory transactions`
maps to CLI/schema A–D with listener and restart pending.
`vemna-plan:completed:p5-pkgmanager-sources.md` maps to resolver F with
package acquisition pending. No journey or historical exclusion is accepted.

RC1 and RC5 are assigned to D for catalog allocations and ambiguous local
commit receipts. A/C cover the catalog contribution to RC4 and RC6 through
retained plans and revision provenance. Existing `mise run test:planhost`
and `mise run test:flowapi` cover their current consumers. Catalog CLI,
GraphQL and fresh-process observations remain pending. Timer authority
transfer, external effects and durable rerun remain with their consumers.

For P6, Noko's `impl-plans/active/p6-server-http-graphql.md:830` was
superseded by mixed snapshots at 841–845 and package-parent HTTP at
853–856. Compare the ingress decision at 903 with the continuation at 905
and citation corrections at 969–971. `p6-plugin-host-catalog.md:853` keeps
WO-5 parity open. The Gather entry at 1171 follows the earlier limitation
at 1162, and 1221–1223 reconcile historical gates. Riela's
`design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md:24–38`
supports keeping editable references and host-owned grants. B proposes
current surface discovery and authorization. F remains open for the
mixed-origin resolver. A schema fixture cannot supply listener or restart
evidence.

## Prior review record

VERIFICATION BLOCKED

# Independent D39 catalog design review

## Re-review of the revised design

Reviewed `odin/catalog/design.md` at SHA-256
`e4cae424ad496538e23c84a78ddfb6f43154109c748ba8ffc61f460ca73903f5`.
The contract and proof arguments match those in the verification copy
with report SHA-256
`6528923ee32ad4e3c97a8b39d08da393632380e385d935a047b198b3ea05c09b`.
All three prior P1 design findings are resolved in the proposed contract.

1. Selection acquires a shared per-ID fence before releasing the writer.
   Fixture C requires another CLI process to commit an update while the
   original run is paused, an exact-head delete to return `In_Use`, and
   the next run to execute the new revision. The old run must still
   produce the output from its admitted plan.
2. Init durably publishes the trusted authority and database file identity
   before starting the schema transaction. Fixture D requires a fresh CLI
   to refuse the uncommitted store, reopen the committed store after reply
   loss, and reject a substituted file with the binding intact.
3. Import and update open the leaf without following symlinks and with
   nonblocking I/O, then validate its type and filesystem before reading.
   Fixture B requires the shipped CLI to return the specified input error
   for a FIFO with no writer and preserve heads, history, counter and
   receipts. A harness timeout fails the check.

The D39-02 and D39-08 archive paths below support the ownership and
deletion rules. The Riela definition-store drift amendment and
`WorkflowDefinitionService.swift` distinguish pinned lookup from changes
to the head. Explicit import and update preserve that boundary for this
stage. The exact replacement IDs, consumers, fixtures and pending
outcomes are listed in [the design ledger](design.md#open-migration-outcomes).
None of the historical exclusions is accepted by this review.

RC1 and RC5 remain assigned to package fixture D for allocation metadata
and ambiguous local commits. A/C cover catalog revision stability and
provenance for RC4 and RC6. Scheduler transfer and durable rerun remain
with their later consumers. Existing planhost and flowapi checks cover
their current consumers. Catalog CLI, GraphQL and fresh-process restart
fixtures remain pending at the implementation gates. The P6 lines and
later corrections below supply historical evidence. Fixture F remains
pending with the resolver.

The required suite still blocks stage approval. The private verification
copy resolved the linker failure. The suite reached `test:tui`, where
`tests/tui.py:22` could not prepare its durable run. Its CLI returned
`noko: workflow run: clock`. The retained executable reproduced the failure
through the same fixture with a fresh store. The sandbox denied the
`kern.bootsessionuuid` read that `odin/runhost/main_darwin.odin:46` requires
via `odin/flowrun/pool_darwin.odin:66`. The minimum correction is to rerun
the complete foreground suite with writable checkout-scoped Raven output
and permission for the native boot identity read. No P0/P1 design findings
remain.

- `MISE_OFFLINE=1 RAVEN_KEEP_TEST_SCRATCH=1 RAVEN_QUINT_KEEP_ALL=1 mise run test`
  exited 1 in the private verification copy. Complete log
  `$TMPDIR/catalog-design-placement-suite.Gx1oJJY0`.
- The independent boot identity probe and `test:tui` reproduction each
  exited 1. Complete log `$TMPDIR/catalog-design-rereview-tui.hQNqALtR`.
  An initial direct CLI probe omitted the fixture's store directory and
  exited 1 with `missing_acquire`. Complete log
  `$TMPDIR/catalog-design-rereview-clock.hls42z52`.
- The independent pinned Python archive and contract comparison exited 0.
  All 436 Noko and 1,117 Riela entries matched. Complete log
  `$TMPDIR/catalog-design-rereview-audit.ihtqyZEL`.
- `.raven/noko-catalog-check.log` and `.raven/noko-catalog-record.log`
  were absent. Lean proof authoring remains contingent on acceptance.

## First review evidence

Reviewed `odin/catalog/design.md` in Riela session `noko-catalog-session-1`.
The reviewed bytes have SHA-256
`f00226eb99e28fb07ffcb448abddc35330da15dadff3f058010aff6363b0e191`.

### Original blocking findings

1. **P1. The supported entry points cannot edit a catalog during a registered
   execution.** The design permits edits during execution (lines 83–85), but
   CLI run holds its owner through selection drain (lines 43–44), and the owner
   holds an exclusive store lock until close (lines 94–100). A second CLI
   invocation receives Busy, and the server cannot start the run (line 193)
   or acquire the store while CLI run holds it. Fixture C deliberately moves
   the overlap into a linked harness (lines 223–230), so it can pass while the
   authoring checkpoint in `docs/migration/README.md` remains unreachable
   through supported entry points. Define a supported path in which an edit
   commits under the same single-writer authority while an existing run is
   paused. Exercise that path and require the old run to retain its exact plan,
   deletion to remain fenced and the next run to observe the new revision.
2. **P1. A committed initialization can strand the catalog after process
   loss.** Init creates a fresh random authority and Existing requires an
   independently trusted expected value (lines 19 and 39). The recovery
   contract only covers interrupted Init without a committed identity
   (lines 101–104). If the first process dies after committing SQLite but
   before delivering or recording the generated authority, a fresh process
   has no specified trusted value for Existing. Reading the expected value
   from the candidate database would defeat the authority check. Specify a
   recoverable initialization handoff, such as durably reserving the authority
   in trusted host state before the database commit. Drive a fresh CLI
   invocation across that cut and require reopen of the original authority
   and rejection of a substituted store.
3. **P1. CLI import can hang before validating a special file.** The path
   walk requires a regular file (lines 58–62), but has no nonblocking leaf
   open rule. A FIFO with no writer blocks a normal read-only open before a
   descriptor is available for the regular-file check. The five-second
   budget for item and SQLite work (lines 168–170) does not reach that blocking
   call. Open the leaf relative to the verified parent without following
   symlinks and with nonblocking and no-controlling-terminal flags. Verify
   the opened descriptor before reading. The existing Darwin snapshot
   routine uses this order in `odin/flowrun/host_darwin.odin:177`. Add an
   actual CLI import fixture for a FIFO without a writer that terminates
   with the input error and leaves the catalog unchanged.

### Migration evidence

The archive roots are `.raven/evidence.i6qdmf8k/noko/` for Noko at
`a5e62e1` and `.raven/evidence.i6qdmf8k/riela/` for Riela at `627cecc`.
The Noko references map the D39 spec and D39-02/D39-08 plans to
`crates/core/noko-store-sqlite/src/workflows/{schema,admission,model,history_bridge,ephemeral}.rs`
and `src/commands/workflow/versions.rs`. In particular,
`history_bridge.rs` validates and publishes the current definition and
history together, while the versions command resolves a cursor against the
selected workflow history. The proposed exact-byte SQLite snapshots and
invocation-private plans preserve those outcomes without generation-15
migration or a TEMP overlay. The Riela index maps the definition store and
mutable registry designs and plans to
`Sources/RielaWorkflowRegistry/WorkflowDefinitionService.swift` and
`Sources/RielaCore/WorkflowDefinitionStore.swift`. The pinned lookup and
expected-version edit use separate paths. Explicit import and update retain
that distinction while replacing automatic source synchronization.

The exact replacement and deferral IDs, proposed consumers and fixture
assignments remain in `design.md` under Open migration outcomes. The
`noko workflow versions --before-snapshot` triage intent belongs to A/B.
The GAP-FANOUT-01/02 diagnostic and zero-dispatch checks in B and the
GAP-P716C3A-01 and GAP-P716B3-01/02 discovery and export issues remain open.
RC1 and RC5 use package fixture D for allocation and receipt recovery.
RC4 and RC6 use A/C for revision stability and provenance. Real CLI,
GraphQL and restart evidence is pending. Timer transfer, durable
rerun and external receipt recovery belong to their later consumers.

For P6, server lines 830, 841–845 and 853–856 distinguish the initial
limitation from retained mixed snapshots and the package-parent HTTP
fixture. Lines 903–905 and 969–971 concern later ingress and citation
corrections. The plugin plan keeps WO-5 open at 853, records durable Gather
recovery at 1171 after the earlier 1162 entry, and reconciles historical
gates at 1221–1223. The current closed-input compiler and the proposed
schema fixtures do not establish listener, mixed-origin or restart parity.
No journey is closed.

### Verification

- Independent pinned Python archive audit exited 0. All 436 Noko and 1,117
  Riela indexed files matched. Complete log
  `$TMPDIR/catalog-design-review-index.OLAoARVU` in the queue-private run.
- `MISE_OFFLINE=1 RAVEN_KEEP_TEST_SCRATCH=1 RAVEN_QUINT_KEEP_ALL=1 mise run test`
  exited 1. The linker received Operation not permitted opening
  `.raven/raven-boot` during `build:cli`. Complete log
  `$TMPDIR/catalog-design-review-suite.wGbooRfo` in the queue-private run.
  The suite requires a writable checkout-scoped Raven output and a passing
  rerun. It stopped before the suite ran tests.
- `.raven/noko-catalog-check.log` and `.raven/noko-catalog-record.log` were
  absent. Proof authoring remains contingent on design acceptance.
