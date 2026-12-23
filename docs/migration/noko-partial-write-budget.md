# RC5 local dispatch and partial writes

First design for read-only review. Require explicit approval before implementation.
All checks below are pending. Track [RC5](recovery-cases.md#rc5-deadline-after-a-partial-write)
separately from RC3 replacement and RC6 rerun.

## Invariant

One admitted local operation has one immutable deadline and one attempt limit.
Every transport call consumes a distinct committed dispatch. Each dispatch
authorizes at most one call in the committing process. At every prefix
`calls <= committed dispatches = spent attempts <= limit`. Only a joined,
retryable rejection that guarantees **nothing applied anywhere in this
attempt** can authorize another dispatch. Unknown effects forbid enqueue,
launch, substitution and success publication even with time and attempts left.
At most one result can be accepted.

## Ownership and integration

* Add a pure `odin/partialbudget` value transition for admission, queue,
  dispatch, observation, join, stop and reopen. Share it with importing
  replay. Keep storage, clocks, processes and transport out of this package.
  Follow the sticky elapsed checks in `agentpolicy/clock.odin`. Do not
  create another reservation or restart its clock per attempt.
* Add separate `partial_budget` files in `odin/runhost`. One synchronous
  production entry drives a fixed offline operation over bounded local
  bytes in an already pinned private directory. The operation records two
  ordered, fixed-name local parts under the operation identity. Create each
  exclusively and never overwrite a prior part. Bind it to an admitted
  local identity. Keep the single-call transport, clock, interruptible
  wait and join procedures private and injectable in package tests.
  The importing subprocess consumer calls the production entry. Give it
  no arbitrary destination, command, writer, callback or override flag.
  No CLI route or new grant. Leave catalog resolution, service eligibility,
  external write and network denials intact.
* Use a versioned typed production receipt chain owned by this host operation.
  Keep one exclusive owner and one selected head for its lifetime. Reuse
  runstore ownership and durable selection conventions. Keep the existing
  run journal, terminal receipt and monitored progress formats unchanged.
  Like `progress_store_darwin.odin`, select by committed revision and digest.
  Never infer authority from the newest file. Keep this operation outside
  `mon_dispatch`, progress replacement and adapter retry paths.
* `runprogress.map_outcome` can report `None_Outstanding` for completed
  work. That value cannot certify non-application. Preserve its mapping,
  the changed-input Retry rule and recovery proofs. No generic timeout,
  refusal, progress signal or HTTP status grants another call.

## Checked transitions

1. Before queue admission validate the run, step, operation, input digest,
   route, owner generation, policy revision and existing authority. Reject
   zero attempts, invalid caps, missing samples, expired or impossible
   budgets and arithmetic overflow. Use checked unsigned milliseconds.
   Bound the budget by the parent remainder and `flowrun.MAX_DEADLINE_MS`.
   Bind wall expiry, initial elapsed sample, clock epoch, budget, limit
   and delay policy once. Queue time counts from admission.
2. At dequeue, before and after waiting, before committing dispatch, at
   actual handoff and before acceptance, check cancellation first. Then
   reject lost or regressing samples, changed epoch and expiry. Persist
   last samples and a nondecreasing time debit. Charge at least elapsed
   since admission and any wall advance against the original expiry.
   Remaining is the smaller of positive wall time left and unspent elapsed
   budget. Equality stops. Never subtract before checking order. A backward
   wall jump stops conservatively. A frozen wall cannot extend elapsed time.
   Reopen needs trusted continuous elapsed history including downtime.
   Require a current cancellation source with continuity too. Loss of an
   unacknowledged stop must never look like permission to resume.
   Otherwise fence automatic work even if the wall looks early.
3. Commit a unique queued ticket for the next ordinal. Duplicate delivery,
   wait, wake and reopen spend no attempts. Consume the matching ticket
   and increment spent in one durable Dispatch transition before invoking
   transport. Record effects pending. Recheck the selected head and live
   controls after commit. Never refund or redeliver that ordinal, even on
   a pre-call stop. Pass only the remaining budget. Disable all inner
   retries, redirects, fallback and independent sleeps.
4. Bind each observation to the exact dispatch and generation. Latch any
   applied prefix. A complete verified success may settle once after join
   while live. A definitive whole-request negative receipt with no prefix
   may settle as NotApplied. Only a transient rejection qualifies for retry.
   A partial effect followed by any failure overrides even a negative claim.
   Ambiguous delivery, missing or unreadable evidence, conflicting facts,
   lost cleanup and reopen of unsettled Dispatch give Unknown. Keep stop
   cause separate from effect knowledge. A stale response cannot settle
   another attempt or reopen a terminal decision.
5. After joined NotApplied, require a spare attempt and live authority.
   Accept an optional bounded unsigned Retry-After duration in milliseconds.
   Absence means zero. Refuse malformed, overflowing or over-policy values
   without shortening them. Set one elapsed due point from rejection plus
   `max(local backoff, retry-after)`. Persist it with the ticket. Deduct
   time already spent joining or queued. Require residual delay strictly
   less than remaining before scheduling or sleeping. Check again on wake.
   Early wakes wait only the residual. Zero delay still requires live time.
   Persist cancellation as a stop invalidating the ticket before acknowledging
   it. No timer or other queue owner may revive it.
6. Stop blocks publication immediately. Signal the child and retain its
   slot, owned input, output and handles through physical join. Drain late
   output without granting success. Release once. Missing join evidence
   keeps the slot fenced. Borrow callback data only through return. Copy
   retained values with the host allocator. Unwind acquisition failures
   in reverse order. Never discard a committed charge on allocation failure.

Persist identity, predecessor digest, revision, ticket, ordinal, counters,
clock facts, due point, effect, stop, join and acceptance in the same
bounded record. Validate the transition against the locked head. Sync
record bytes before atomic selection and complete directory and file
barriers before acting. Poison an indeterminate owner. Reopen under fresh
ownership and validate the entire selected chain. Reject gaps, stale heads,
wrong bindings and corrupt history without creating fresh work. Missing
history on resume is an error. A committed dispatch alone is never a ticket.
Reconciliation requires independent definitive evidence for that exact
effect and proof of teardown. No reconciliation issuer ships here.
Unknown stays fenced across restart. Never switch providers.

## Offline regression oracle

Use fake wall and elapsed samples, synthetic bytes and counted local calls.
Drive the real coordinator and reopen its actual receipts in a fresh process.
Use bounded pipes and foreground private child fixtures with explicit join.
Have the importing consumer run normal execution and reopen. For crash cuts
run the same coordinator in a package test child. Pause at a selected
barrier, confirm the revision over a pipe and terminate only that child.
Wait for its exit before takeover. Count actual part files independently
of reported effects. Keep a delayed worker distinct from the crashed owner.
Keep probes in tests. No network including loopback, live provider, secret,
user workspace, UI, external service or background timer.

| Ordered input | Required observation |
| --- | --- |
| Limit two, local 500 ms, guaranteed untouched throttle 3000 ms at zero, then success | Calls at 0 and 3000 ms. One delay, two charges, one acceptance. Reverse the delays for the same spacing. |
| Exactly 3000 ms left for 3000 ms, then separate cases with 2999 and 3001 | First two refuse without sleep or retry. Last permits one call with 1 ms left. Limit one never waits. |
| Duplicate queue delivery, trusted reopen 1000 ms into the wait, stale owner wake | Wait only 2000 ms. Spend ordinal two once. Cold reopen without continuity makes zero new calls. |
| Expire in initial queue, jump wall forward during sleep, regress either clock, freeze wall through elapsed expiry, cancel during wait then reopen | No subsequent launch. Observe distinct stop causes and no restored budget. |
| Commit one local sub-operation then throttle, disconnect or supply unreadable receipt in separate runs | Reopen each as Unknown. Preserve one effect and one charge. Reject duplicate delivery, fresh queue entry and changed provider. |
| Exit child process after synced Dispatch before call and again after effect before receipt | Reopen both as Unknown with one charge. Observe zero and one effects respectively. No resend. |
| Delay worker past stop, deliver late success twice, then join | No early slot reuse or acceptance. Release once. Also replay duplicate success after normal acceptance and retain one publication. |
| Fail allocation, sync, selection, receipt decode or join. Race duplicate owners and substitute stale evidence | No uncommitted call or false success. Verify selected state after reopen, bounded cleanup and unchanged unrelated receipts. |

## Acceptance and handoff

* Prove in runnable pinned Lean that reachable prefixes preserve the charge
  bound and that retry implies joined NotApplied, no prefix, spare capacity
  and strict time fit. Derive unknown exclusion and equality refusal.
  Include reopen and stop in the induction. Check executable boundary
  vectors against Odin. No admits, new axioms or claims about OS durability.
* Model the independent transition relation in Quint. Record init, action
  and all inputs. Require deterministic witnesses for every row above where
  modeled and seeded random traces. Compare initial and every subsequent
  production decision, ticket, clocks, counters, effect, stop, join and
  publication from decoded inputs alone. Require compiling mutants to fail
  at the intended observation for prefix loss, equality, shorter delay,
  double charge, restart refund, stale wake, clock reset, route swap,
  early release and duplicate publication. Save seed and minimized real
  divergences under tests after confirming them on both versions.
* Add `verify:partial-budget` in `mise.toml` following `verify:run-progress`
  and add it to `test`. Include checked allocator and fault cases, native
  subprocess integration and real debug and `-o:speed` Noko binaries.
  Exercise existing local document behavior, discovery and denied routes
  with zero forbidden calls. CLI smoke cases alone cannot prove dispatch.
  Check public imports from an independent consumer, private seam rejection
  and transitive dependencies before and after with the package helper.
  Keep the pure decision free of host, store, provider and transport imports.
* Use pinned mise and Raven only. Fail on missing tools, witnesses, missing
  logs or skipped controls. Resolve `root=$(python3 -B scripts/odin_paths.py)`
  before HOME changes. Use `mktemp -d "$root/run.XXXXXXXX"` per run for
  TMPDIR, TMP, TEMP and private fixture data. Separate build, trace and
  scratch paths under `.raven`. Clean only owned transient paths.
  Retain complete logs and final exit statuses for both foreground checks.

```sh
git diff --check HEAD
mise run --jobs 1 verify:partial-budget ::: verify:recovery
```

The verification node owns these checks. The integration coordinator runs
`mise run test` on combined sources. Keep release gates, dependency pins,
provider models, GraphQL, CLI grammar and progress controls unchanged.
Record each RC5 result independently. Cross-package flowplan and runstate
admission, operator end-to-end recovery, reconciliation and unattended
external writes remain open. This offline gate cannot enable them.

## Implementation status

Sources and the gate exist. The implementing turn could not run `odin` or
`mise`. Nothing here has been compiled or tested by it.

* The pure transition is `odin/partialbudget`. Its model, proof and replay
  runner are beside it.
* The host entries are `partial_budget_run` and `partial_budget_resume` in
  `odin/runhost`. No existing host file changed.
* The gate is `tests/partial_budget/check.py`. The mise task also depends on
  the existing document and discovery checks.
* A production resume has no durable cancellation source. It fences a queued
  retry. It never resumes one.
* The native transport has no throttle receipt. Retry behavior is exercised
  through the private port in package tests only.
* A stop seen after a committed Dispatch and before the call leaves the
  effect Unknown with its charge.
* The early release control covers missing cleanup evidence. Route swap is a
  host control because the pure value has no route.

### Integration notes

* `mise.toml` adds `verify:partial-budget` and lists it in `test`.
* New host names use the `partial_`, `Partial_`, `pb_` and `PB_` prefixes.
* Operation directories are `pb-RUN-STEP-OPERATION` under the caller's root.
  They are never deleted.
* No test injects a sync failure. The store has no seam for it.
* Reopen does not detect a head rolled back to an older valid revision. The
  public entries still make no call because run refuses the directory and
  resume has no cancellation source.
* No minimized divergence or regression trace has been saved yet.
* The Lean machine abstracts clocks and storage. It does not prove them.
* Still open for RC5 are flowplan and runstate admission, operator recovery,
  reconciliation and unattended external writes.
