# Local instance execution and command history

First design against 8560d038. Neon approval is required before implementation.
All proof, replay and native checks below are pending.

Later change: [agent workflows and node settings](noko-instance-agents.md)
replaces the statements below that Create, reload and run admit compute plans
only and reject agents and every configuration. Assistant agent steps are
admitted, the stored node settings are applied or refused by name, and a run
with agents needs an explicit launch grant. Questions, dependencies, reviewers,
environment settings, per-node models, overlap and background runs stay
refused or open. That change has not been built or tested.

## Evidence and limits

At a5e62e1a, `src/commands/services/instance.rs` routes these four commands
to an application or server. In `src/composition/instances`, `control.rs`
reserves before launch, counts starting and running as active, keeps the last
100 settled runs per key in memory and validates reload after optional
interrupt and wait. `execution.rs` rejects mismatched workflows and settings
it cannot apply. `remote.rs` checks the bootstrap profile before the query
`instanceExecutions` or mutations `instanceRun`, `instanceCancel` and
`instanceReload`.

Pin the observations in `tests/integration/cli_instance.rs` for completed
and failed waits, newest two of three sessions, overlap refusal, targeted
cancellation with reason and reload. The suspended exit 5 comes from a mock.
`cli_run_instance.rs` covers separate direct-run overrides and persistence.
`src/composition/execution_factory_instance_tests.rs` checks drift on recovery
and actual loop outcomes. These are distinct from command admission.

This is a foreground local CLI. It needs no app socket. Rust's absent-app
error, asynchronous launch, disconnect and polling behavior, overlap opt-in,
interrupting reload, plugin actions, suspension, remote fields and direct-run
overrides are outside this contract. Reject their options, including server
and token files, before opening anything. Preserve all existing CLI forms,
GraphQL schemas and grants, web routes, generation receipts and volatile web
plans. No cross-host control or combined web history is claimed.

## CLI contract

Extend `instance_main` with the existing ordered prefix
`noko instance VERB --store ROOT --profile P --scope user|project --identity I`.
Use the existing identifier and canonical revision parsers. Proposed tails
are in argument order. Help exits 0, syntax errors 2 before I/O and
operational errors 1. Emit bounded JSON and fixed safe errors.

| Verb | Tail | Successful observation |
| --- | --- | --- |
| reload | `--if-revision R --definition FILE` | identity, reloaded true, row revision and selected plan digest after idle publication |
| run | `--if-revision R [--wait]` | Wait in either form. Return the confirmed session, row revision and selected digest. Completed exits 0, failed or cancelled exits 1 |
| executions | `[--limit N]` | Array in decreasing admission order, default 100, canonical decimal 1 through 100 |
| cancel | `--if-revision R --session S [--reason LABEL]` | Return the matching session and whether cancellation was requested. Only confirmed settlement may report cancelled |

Use canonical nonzero run IDs as decimal sessionId strings. Include status,
nullable exitCode and nullable reason on session rows. Use public label bounds
for operator reasons. Never print private configuration, paths, tokens or
engine diagnostics. An accepted request exits 0 even if settlement is pending.
Reject duplicate, missing, misplaced and unknown operands. Reject unsupported
settings explicitly. Never consult ambient profiles, credentials or env files.

## One owner and one execution

* `instances` owns the private Hako SQLite image and writer lock. Extend its
  guarded publication to include selected source and an ordered command index.
  Preserve old images on reads and all new records on ordinary CRUD writes.
  Decode old rows as unselected with empty history. Keep SQL handles private.
  Use the existing owner, local volume, mode, link, size and replacement
  checks. Pin root identity and recheck at each write. No Turso or new pins.
* Key by pinned root, profile, instance scope and identity. Check the live
  row, workflow selector, full birth binding and expected row revision under
  lock. Keep row revision, selection, admission ordinal and journal revision
  distinct. Preserve tombstones and signed revision bounds. An update makes
  selection stale. Keep history across updates. Isolate recreations by birth
  row revision. Preserve CRUD preconditions even during a run. Keep the
  reservation across edits and removal until its owner settles. Allow its
  owner to cancel by the original revision and session after an edit or
  removal only against that pinned reservation. Never transfer control to
  a recreated row. Other keys remain independent.
* Create stores digests only. Require an explicit first reload. Read FILE
  once through the private definition reader and share Create's Compute
  admission. First selection must match both birth digests. Later explicit
  reload may select changed bytes for that same workflow and selector.
  Bind the selection to the current row revision. Revalidate under lock and
  atomically replace owned bytes and both digests only when idle. Identical
  selection is unchanged. Never rewrite birth data or increment row revision.
  Reject ambiguous sources, dependencies, agents, questions, external actions
  and unapplied configuration including nonempty environment maps. A failed
  reload preserves the previous selection. Run recompiles the saved bytes,
  verifies both digests and uses that exact plan without reopening FILE.
* `instanceexecution` owns a pure typed decision over authority, key,
  revision, selection, reservation, session, cancellation and outcome.
  Keep it free of SQLite, host, provider and transport imports. The Darwin
  CLI composes it with `instances` and `runhost`. Borrow inputs through return,
  copy locked projections before release and never reenter the store in a
  visitor. Preallocate before publication. Release caller-owned results,
  statements, plans, locks and workers once on every path after drain.
* Serialize reservation under the writer lock before dispatch. Allocate a
  unique session and increasing ordinal without wrap. Bind the reservation
  to the exact row and plan. Recheck before start. Starting, running and
  cancelling all exclude another run and reload. A second CLI run while
  active is busy. Only an exact replay of an existing acceptance may reuse
  its receipt. Never treat a fresh run after settlement as a retry.
* Release the image lock during execution. Use the production runhost create
  and drive path with the pinned plan, private owner-generated per-session
  run root, runstore owner token, runstate transitions, one-use start
  acceptance and existing deadline and cancellation checks. No second
  interpreter or child CLI. Confirm the actual journal identity, plan pin,
  head revision and chain against the receipt before publishing settlement
  for the same reservation. Keep the engine authoritative for outcomes.
* Cancel checks R against the owned reservation and its pinned binding. Use the
  existing runhost cancellation fence and validated busy marker only once
  the matching journal exists. Before that return unavailable without a
  marker. Serialize intent with settlement, preserve the first reason and
  make repeats harmless. Reject foreign, stale or settled targets without
  writes. If completion wins, preserve it. A marker alone proves no outcome.
  Keep guarded GraphQL control's busy refusal intact.
* Index only genuine sessions for listing. Filter before limiting. Verify
  receipts read-only without repair, owner creation, launch or migration.
  A live instance with no runs returns an empty array. Missing or conflicting
  evidence for an indexed session fails closed. Bound the visible settled
  window to 100 and keep active reservations. Never delete run journals.
  Roll back definite prelaunch failure. Preserve confirmed failures. On a
  crash between stores, uncertain commit or lost confirmation, block reuse
  until explicit owner reconciliation against the exact journal. Never
  retry automatically, infer idle or promise atomicity across stores.
* Stored history is bounded per key. Every command write drops the settled rows
  of removed births and all but the newest 100 settled rows of the current one,
  in the same publication. Reservations are never dropped. A dropped session id
  is never reused and reads as absent, so a cancellation of it is `NotFound`.
  The 4,096-row limit therefore counts reservations and listed runs only.
* A listing does not show a starting or running reservation whose journal
  certainly does not exist yet. A cancellation is accepted only with a journal,
  so a cancelling row without one fails the listing as `Corrupt`. Every other
  listed row must be confirmed by its saved run.

## Acceptance before merge

1. Prove in pinned Lean by induction from idle that each key has at most one
   outstanding reservation, only its matching settlement releases it and
   cancellation cannot change a terminal result or another session. Prove
   denied and stale steps preserve state and emit no effect. Cover equality,
   zero and exhaustion without admits or new axioms. This proves the decision
   only. Storage, authority checks and engine wiring require native evidence.
2. Model two keys and two versions independently in Quint. Record init and
   every operation and input in post-state. Generate deterministic witnesses
   for reload, duplicate start, denial, stale completion, cancel races,
   settlement, reopen and uncertain publication. Replay inputs alone through
   the public production Odin decision from a separate consumer. Compare
   state, selected version, order, reason and effects at every step. Run a
   compiled mutant that drops session equality and require the wrong-session
   witness to diverge at cancellation. Reject build or decode failure as
   evidence. Retain seed and minimized replayable regression under tests.
3. Run the real CLI in checked and speed builds with bad memory fatal.
   Create a named instance, reload a private inert literal Compute workflow,
   change the source on disk and prove run still executes the selected graph.
   Explicitly reload a second version with different steps and outcome.
   Check actual dispatch and completion records, digests, exits and receipts.
   After three runs reopen in fresh processes, assert newest two by returned
   IDs and compare complete history twice. Check unchanged files, contents
   and revisions, including empty history. Vary names, scopes and profiles.
4. Hold a real admitted run at a deterministic production boundary with a
   test barrier. Observe active history, race a second admission, refuse
   reload, cancel through the command, release and verify durable cancellation
   and reason. Repeat after settlement and against a later session. Check
   completion winning, stale row, removed and recreated identity, invalid
   limits, unsafe roots, wrong authority, unsupported flags and plans, corrupt
   evidence, allocation failure and interrupted publication. Assert zero
   forbidden calls and scan for synthetic secrets. Exercise existing GraphQL
   CRUD and web consumers unchanged. Preserve private import and transitive
   package guards, historical assertions, counts, models and mutants.
5. Reach all new checks through `verify:workflow-instances` and normal
   `mise run test`. Keep `verify:instance-console` and
   `verify:web-instance-actions` independent. Use pinned mise tools and
   synthetic fixtures only. Resolve `root=$(python3 -B scripts/odin_paths.py)`
   before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated
   HOME, TMPDIR, TMP and TEMP. Keep generated traces and binaries under
   .raven and clean only that run. Verification owns the supplied foreground
   diff, scope and serial gates with final exit statuses and complete log
   paths. The coordinator owns integration. Incomplete evidence stays open.
   Neon reviews hardcoding, readability, product behavior and proof and test
   integrity independently and reports remaining gaps separately.
