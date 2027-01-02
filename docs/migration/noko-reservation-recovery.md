# Reservation fences during uncertain recovery

Design pending independent Neon approval. HEAD `8560d038` plus
`reconcilewindow` and `fenceres` retains [RC1](noko-reservation-boundaries.md),
[R2-F2](noko-run-reconcile.md) and the [four framing contracts](noko-reconcile-window-contracts.md).
The older discovery ordinal 100 already belongs to `noko.events.occurrence`.

## Creation and recovery

For each private root and canonical run ID, either host name H or journal
name J permanently excludes creation. An open V2 Dispatch permanently
excludes reissuing that operation. Failure confirmation releases neither
fence. A reservation alone permits normal takeover with a fresh attempt
and the same ticket charge.

* In runhost `execute.odin`, observe both names under the exclusive owner.
  Only no-follow ENOENT proves absence. Bound EINTR retries, refuse unknown
  or occupied names at Reserve and preserve specific ownership errors.
  Require fresh `owner_bound` and `reservation_permitted` before
  `before_create`. Keep exclusive H creation, parent sync, binding check,
  `after_create` identity persistence and the driver `synced_host` cut.
  Keep J's independent owner, exclusive creation and sync checks. Never
  repair a singleton, scan neighbours or remove a surviving fence.
* Require committed Dispatch, live original launch right and final owner,
  pinned directory, inputs, grant and stop checks before external work.
  Drain and join on loss. On takeover, project `Paused_Uncertain` even
  without explicit Loss. Preserve charges, completed siblings and all
  pending keys in ticket order. Block substitution, late settlement and
  relaunch even when the crash preceded spawn.
* Accept `workflow reconcile` only with explicit `--confirm-failure`,
  the complete matching grant when required and exactly one unresolved
  Dispatch in a nonterminal paused V2 ordinary legacy run. Under fresh
  ownership rebuild the sealed history, check run, binding, source,
  policy, token, epoch, stamp and active head. Match revision and digest,
  recompute the stable operation ID from the initial header and full Key,
  verify the Dispatch revision and prefix digest and exclude later
  settlement. Recheck the host binding in `reconcile_run` and the recovery
  fence in `st.reconcile`. Preserve stop precedence and checked bounds.
* Reject stale, foreign, ambiguous or repeated decisions without append.
  A winning confirmation appends one Reconcile at the next revision,
  freezes Failed with the selected key and Uncertain receipt, closes
  unlaunched reservations in order and supplies no output. Swap scratch
  only on definite commit, then publish the guarded receipt. On unknown
  commit resolve only the exact predecessor or successor under fresh
  ownership. Only the predecessor permits a fresh explicit decision.
  Reporting or receipt failure never authorizes replay of the effect.

## Reopen and diagnosis

Keep V1 Normal, monitored V1, V1 Window and V2 Normal distinct by checked
header, binding, frames and seal. Preserve V1 Ambiguous, answers, monitored
replacement, derived manifest and window validator, pin and capacity rules.
Keep both binding decoders and their callers. Runstore replay uses named
Binding fields with explicit Normal mode and default V1.

Both handoffs touch `session_read_darwin.odin`. Apply the separate
`sys_openat` change even though the marker covers stream validation.
Preserve flags, typed Identity_Mismatch and Stale precedence and CLI
mapping on both monitored and ordinary reads. Require exact receipt,
header, contract, mode, head and terminal agreement and final descriptor
checks. Finish the checked fold over every ordinary record, including
off-page records, using derived manifest and base usage where applicable.
Keep monitored V1 on its committed observer path. Publish only confirmed
views across all passes and both diff sides. Structural diagnosis grants
no authority. Session observers stay read-only. Workflow status keeps
owner acquisition and the existing-lock check before historical profile
diagnosis. Never create a lock before ruling out that history. Diagnosis
cannot repair evidence, append, sample a new terminal decision or launch.

Keep runstate pure and runhost using public runstore and sessiondiff APIs.
Copy borrowed evidence before workspace reuse. Session frees buffers and
closes host handles once, runstore releases lock and root duplicates on
token close. In `main_darwin.odin` bracket the existing profile-aware
`execute_with` and rendering with driver evidence, retaining the render
exit code. Keep probes, faults and cuts driver-only.

## Discovery

Preserve HEAD's ordered 119 IDs through Worker_Inspect at 118. Append
only `.Workflow_Reconcile` as `noko.workflow.reconcile` at 119, count 120.
Derive RECONCILE_BASE from WORKER_BASE and the worker reference length.
Keep every prefix assertion. Pin Durable, Store_Write, exactly Reads_Store
and Writes_Store, Json and the decimal and lowercase hex limits.

Update operator.odin, operator_test.odin, rerun_test.odin, tests/check.py
and the external operator_consumer together. Keep executable example,
offline help, exact ordered flags, grant forms, help ordering, malformed
usage and all existing command checks. In discovery.qnt bound Worker to
115–118, assert reconcile membership and pin every field. Require full
lookup and select witnesses in tests/quint_check.py and production
operator/replay/main.odin comparison from init onward. Keep 118 and 119
hits, misses at -1, 120 and 121, near misses and independent mutants.

## Acceptance after approval

1. In `odin/runhost/reservation_recovery_darwin_test.odin` add `#+test`
   and native `@(test)` cases through parse_request and execute on a real
   private store. Reuse the lost-effect fixture. Observe one child entry,
   reopen twice with status and paused resume, compare head, pending
   evidence and fence identities. Retry creation for the same ID and
   require stale_reserve. Reject a stale head, then confirm the exact
   evidence once. Reopen Failed, reject repetition and verify exactly one
   new decision, unchanged Dispatch count and no further child entry.
2. On a separate paused control replace the pinned host directory before
   the final binding check. Require Ownership_Lost at Validate, unchanged
   selected history and no receipt publication or start. Exercise confirmed
   observation beside damaged evidence, including off-page failure with no
   published rows. Retain independent pre-spawn and post-effect crash,
   multiple pending, lost lock, singleton, unknown lookup and fresh
   neighbour controls. Check allocation rollback and descriptor balance.
3. Limit resolution to the nine indexed conflicts and directly affected
   operator references, runhost tests and identity/reconcile fixtures.
   Preserve every prior test name, assertion, negative control, task,
   pin and CLI path including SQLite, Hako, Miko, odin-graphql and storage
   doctor. Keep Lean proofs separate from Quint witnesses, public production
   replay and native filesystem evidence.
4. Verification owns the supplied manifest guard, nine preflights,
   `verify:discovery`, `verify:run-reconcile`, `verify:run-identity`,
   `test:runstore`, `verify:durable-window` and linked CLI checks. Require
   checked memory, debug and speed, ordinary and driver coverage. Record
   foreground exit statuses and complete log paths. Missing evidence keeps
   acceptance open. Neon reviews the whole candidate for correctness,
   omissions, unexplained constants and readability.
