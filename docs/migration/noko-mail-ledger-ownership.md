# Gmail ledger ownership

Reviewed design at `8560d038`. Implemented, with verification pending. The new
scenarios run inside existing ledger tests because the gate pins test counts.
The deferred key cannot reach the connection that `run_collect` opens, so a
second reader forces its failed commits and reconciliation is tested directly.

## Invariant

`run_collect` owns the open store and borrows the collection key until
`execute` releases temporary storage. Only a run-local ledger may borrow
both. No host state, result or callback retains either borrow. An inactive
ledger holds neither. Every return leaves the host's empty `Env.ledger` empty.
Keep the original `Env` for request and byte counts, clock advances and
cancellation. Never reset the whole environment or suppress escape diagnostics.

Today `ledger_begin` writes through `&env.ledger` before `BEGIN IMMEDIATE`.
The cleanup in `run_collect` starts only after success. Enforce both boundaries
independently in `odin/connectors/gmail`.

1. Clear the destination before initialization, including on reuse. Begin,
   insert, recover pending charges and validate usage without publishing.
   On failed begin leave any outer transaction alone. After begin use
   `tx_finish` for rollback or commit. Every failure, including failed commit,
   leaves the entire ledger zero. Only after successful commit assign the
   live store, key, loaded generation and recovered epoch together with
   `active` true, `open` false and zero held bytes.
2. Keep that destination local to `run_collect`. Pass it synchronously through
   list and detail fetches, `stage_part` and its exact attachment fetch,
   both settlement paths and `ledger_refs`. Standalone routes retain inactive
   pass-through. End the borrow before store close on every exit. Before
   `reconcile_commit` closes the handle, detach the borrow. Resume only on a
   verified reopened head, preserving epoch without another recovery. Advance
   generation only after confirmed page commit. Stop on reopen or reconcile failure.
3. Preserve generation, completion and epoch checks, all ceilings, reservation
   before dispatch, actual or full failure charges, recovery exactly once and
   duplicate reference charges even over limit. Cleanup never refunds durable
   use or advances the page prefix. Preserve statuses, output and public imports.

## Acceptance

Use private synthetic SQLite files and existing package helpers. Assert the
intended failure stage, exact status, complete ledger fields and durable rows.

- Start with a populated destination. Force nested begin failure, abort insert
  and recovery separately with triggers, and reject corrupt usage. Force a real
  commit failure with foreign keys enabled and a trigger inserting a deferred
  foreign key violation. Demonstrate successful statements and failed commit
  in a control transaction. Check rollback, unchanged pending charges and
  successful retry on the same handle after removing each fault.
- Check successful publication and reserve, settle and reference accounting.
  Exercise stale generation and recovered epoch with two handles. After failed
  initialization reserve returns the requested allowance and settle and refs
  succeed without SQL. Check unchanged totals from a fresh connection.
- Reuse one host across admission denial, missing resume, initialization
  failure, completed resume, cancellation, budget refusal, later fetch,
  settlement, reference and page faults, reconciliation and multi-page success.
  Check empty host ledger after each return, expected counter and clock deltas,
  exact dispatches, output and reopened prefix and budgets. Include failed
  reservation commit with zero dispatch and retry without lingering locks.
  Use existing local fixtures only. Use named limits and explain fault values.

Lean covers page transitions and Quint exercises production replay. Native
SQLite and memory checks establish lifetime evidence. Keep independent failure
controls, package checks and both debug and speed builds intact.

Verification alone runs the following in foreground and records revision,
final exit status and complete log path per command. Missing evidence stays open
for independent review.

```sh
git diff --check HEAD
mise exec -- odin check odin/connectors/gmail -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:mail-collection
```
