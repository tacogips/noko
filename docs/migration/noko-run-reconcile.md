# R2-F2 durable workflow reconciliation

First design. Implementation waits for explicit approval from read-only design review.
This extends runtime R2 and the uncertain write cases in RC5. Follow the runstate
order in implementation-order.md. Keep the reviewed package contracts and gates.

## Compatibility and identity

Add an opt-in creation form `noko workflow run --store ROOT --run-id ID --pause-uncertain ...`.
Keep the existing suffix grammar. Select the contract once at creation.
Bind version 2 into the immutable hashed runstore header and host binding.
Use distinct versioned framing and seal validation. Cover the version in the
chain from revision one. Reject unknown versions, mixed frames, noncanonical
fields, incomplete history and binding disagreement before any effect.
Never infer mode from argv on reopen. Never upgrade in place.
Keep version one bytes, APIs, report shapes and terminal Ambiguous replay,
including `decide_priority` and `transition`. Keep standalone run unchanged.

Use the canonical lowercase hex SHA-256 of a fixed domain tag
`noko-operation-v2`, the initial header digest and the full original runstate
Key in canonical store field order and widths. Hash bytes without padding.
The key includes identity, ticket and attempt. Commit the ID with Dispatch
and recompute it on replay. Reject reuse or collisions within the run.
Owner, process, current revision and recovery time never rename it.
Scope lookup to the validated private store and pinned run. Keep RC1
reservation checks. Never allocate a new identity to repair a damaged run.

## Checked decisions

For every valid history prefix, each operation has at most one acknowledged
launch right and at most one accepted settlement. Recovery and reconciliation
produce zero rights. No unresolved effect supplies output or advances a join.

| Durable fact | Allowed decision |
| --- | --- |
| Reserved only | Never issued. Keep normal takeover with a fresh attempt and the same ticket charge. |
| Dispatch committed | Possibly issued even before spawn. Only the original live coordinator can consume the right once after final checks. |
| Confirmed completion | Rebuild the exact receipt and verified output or failure. Never repeat the call. |
| Open dispatch on takeover or lost effect result | Project nonterminal `Paused_Uncertain` from the journal. Revoke launch rights and block scheduling, substitution and late settlement. |
| Confirmed reconciliation | Record a distinct operator failure decision. Freeze Failed with the selected key, no output and external effect still unknown. |

Pause on takeover is a durable projection. It needs no extra write or clock reset.
For live loss append an explicit versioned loss event and drain children.
Treat partial writes, disconnects and unreadable external acknowledgements
as loss when issuance cannot be excluded. Keep definite worker failures
and proven nonlaunch distinct. Damaged local committed evidence is corruption.
Never synthesize a loss or success to bypass validation.

Keep existing cancellation, clock loss, timeout and stall precedence at
mutation boundaries. Replace only the ambiguity branch on recovery.
Preserve original budgets, elapsed time, progress and spent steps.
Status never samples a new terminal decision. A winning stop freezes its
original cause and lists all unresolved keys. Never reopen a terminal.
Reserve capacity through physical join. Fence stale owners and late children.

List every unresolved dispatch in ticket serial order with its attempt,
ID, dispatch revision and chain digest. Preserve completed siblings and
reserved siblings separately. Never publish around a missing earlier item.
Support failure reconciliation only for one unresolved dispatch.
With several, report all IDs and reject reconciliation without mutation.
Allow existing safety stops. On failure close remaining reservations as
unlaunched and retain uncertain effect evidence. Never fabricate sibling results.

## CLI and commit boundary

Extend verified version two `workflow status` and paused `workflow resume`
with state, pending list, head revision and digest. Status exits 0.
Paused resume exits 1 and never retries. Repeated inspection leaves history,
receipts and counters unchanged. Structural fallback cannot authorize a decision.
Keep `session status` on its confirmed receipt contract.

    noko workflow reconcile --store ROOT --run-id ID --revision REV --digest HEAD \
      --operation OP --dispatch-revision N --dispatch-digest HASH --confirm-failure [GRANT]

Accept exactly this order with canonical positive decimal numbers and
64 lowercase hex digits per digest or ID. Require explicit confirmation.
Use the existing resume grant grammar. Reject missing, duplicate, extra,
overflowing or malformed arguments as usage before store access.
The evidence is the actual selected Dispatch frame and its verified chain
prefix through N. Recompute the digest, verify the ID and input binding,
and replay through HEAD to prove absence of settlement. A supplied hash
alone proves nothing. The operator elects to fail the workflow because
confirmation is unavailable. This does not attest remote failure or success.
No arbitrary output, success override or retry option exists.

Acquire the private writer lock and rebuild under a fresh owner token.
Recheck root, binding, immutable definition, inputs, blobs, policy, model,
profile and fresh matching authority as for continued execution. Deny
changed grants or provider selection. Match run, generation, cursor,
expected revision and digest under lock. Revalidate before publication.
Reject wrong evidence, stale heads, repeated decisions and unsupported
states with exit 1 and no append. Sample stops before accepting failure.
Check all size, count, budget, attempt and revision bounds without wrap.
Keep terminal-only final revision and existing exhaustion rules.

Use a narrow checked runstore entry through the recovery fence. Ordinary
append cannot submit reconciliation or bypass takeover. Prepare in scratch.
Append one canonical chained event at revision plus one with key, ID,
dispatch coordinates, confirmation kind and terminal projection. Validate
the same decision during rebuild. Swap only on definite commit. Publish
the usual guarded host receipt. Report the winning revision and disposition
on reopen. Exit 0 only for a confirmed reconciliation command with successful
reporting. The workflow itself failed. Keep existing stop exit codes.

On lost publication acknowledgement report unknown with both candidate
coordinates. Stop and resolve against the selected sealed image under
fresh ownership. Accept only the exact predecessor or successor. The former
requires a fresh explicit command. The latter already won. Reject divergence.
Receipt repair or output failure cannot repeat a decision. Never hold a
publication transaction across a worker call. No side journal or delivery guarantee.

## Ownership and integration

* Put pure version two classification, evidence checks and settlement in
  dedicated runstate files. Share scheduler and receipt rules. Expose the
  checked production decision to external replay. Keep IO out.
* Keep framing, prefix validation, recovery fencing and atomic selection
  in dedicated runstore files. Reuse existing lock, stamp, append and
  resolve machinery. Keep descriptors private and close once on every path.
* Keep argv, grant checks, loss mapping, coordinator integration and reports
  in runhost. Route the new verb through the real odin/cmd/noko workflow
  dispatch. Keep changes to existing switches and call sites small.
  Borrow argv and views only during the call. Copy bounded evidence before
  workspace reuse. Use caller-owned head and scratch. Defer allocator cleanup
  and join before releasing job backing. Test rollback on every allocation failure.

## Acceptance and proof

1. Exercise public transitions before and after reservation, dispatch,
   launch, completion and publication. Include mixed phases, reverse sibling
   completion, late delivery, stale generation, cancellation and expiry races,
   lost clock, exact caps and overflow. Replay unchanged legacy stores and
   contract vectors including terminal Ambiguous. Reject damaged target
   history, forged IDs, mixed versions and missing blobs before launch.
2. Run the real persistent CLI in separate processes in debug and `-o:speed`.
   Use a local fixture that records each actual child entry and a partial
   effect independently of host counters. Synchronize a crash after dispatch
   before spawn and another after the first effect before receipt. Expect
   zero and one launches respectively. Reopen twice with status and resume.
   Compare all pending IDs, head bytes and counts. Repeat with disconnect,
   unreadable reply and crash after committed completion. Only the last
   recovers confirmed output. Drain and reap every fixture.
3. Try missing confirmation, stale or foreign ID, wrong prefix, malformed
   evidence, changed inputs or grants, duplicate and conflicting requests.
   Race two writers and cancel against confirmation. Require one winner
   and no stale append. Inject storage loss, disk full, failure before
   selection and lost acknowledgement after selection. Check both resolve
   paths and receipt repair. Reopen the one-effect case after confirmed
   failure. Require one reconciliation, one terminal, no output, one total
   fixture launch and no further revision on repeated resume.
4. Prove in runnable Lean by induction over accepted steps that after
   Dispatch no recovery suffix grants another launch for that ID and
   confirmed failure consumes pending membership once. Prove rejection
   preserves it and excludes success from unknown. Use no proof holes or
   new axioms. Run independent boundary vectors against production before
   mutation tests. Treat correct storage and physical launch as native obligations.
5. Check a bounded Quint model with two owners and two siblings. Record
   init and every action input. Require deterministic witnesses for every
   branch above plus seeded traces. Replay decoded inputs through public
   production decisions. Compare state, IDs, rights, evidence verdict,
   revision, ordered receipts and terminal after every step including init.
   Require semantic mismatches for mutants that retry, accept stale evidence,
   drop a sibling, double settle or turn unknown into success. Fail on missing
   witnesses or broken runners. Retain seed and minimized regression under tests.
6. Add `verify:run-reconcile` in mise.toml and the test aggregate.
   Include the above checks, checked Odin memory tests in both modes and
   external consumer builds. Use deps.py to require runstore to import
   runstate and runhost to import both. Forbid host, CLI and Raven imports
   from production state and storage. Require replay to import production.
   Preserve all existing design checks, proofs, evidence and dependency pins.

Use pinned mise tools only. Fail closed on missing prerequisites. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` per run for synthetic HOME, TMPDIR, TMP,
TEMP and fixtures. Separate build and trace directories under .raven.
Clean only owned scratch. Use no live providers, credentials, personal
workspaces, network services or UI.

After approval and implementation the verification node owns these foreground checks.
Record each exit status and complete log path. Incomplete logs fail acceptance.

    git diff --check HEAD
    mise run --jobs 1 verify:run-reconcile ::: test:runstate ::: test:runstore ::: test:runhost

The coordinator runs `mise run test` on integrated sources. Keep RC1 catalog
start, RC2 questions, provider setup, RC5 retry timers, RC6 rerun and carryover,
remote outcome queries and broader R2 storage and service work open.

## Implementation status

Landed in the first increment. Pure version two decisions are in
`odin/runstate/reconcile.odin`. They cover operation ID derivation, pending
listing, the `Paused_Uncertain` projection, the evidence check and the single
failure reconcile with fail closed rejection of several pending dispatches.
`Operation.Reconcile` is rejected unless the workspace came from `create_v2` or
`rebuild_v2`. Version one recovery still freezes Ambiguous. Ordinary runstore
append rejects Reconcile. Tests are in `reconcile_test.odin` and run through
`verify:run-reconcile` in both optimization modes.

Landed in the second increment, production runstore. Version two has its own
header, frame and seal tags (`NOKORUN2`, `NOKOREC2`, `NOKOEND2`) and a numeric
version that must match the tag. The header digest and every frame chain cover
them from revision one. Version one bytes are unchanged and remain the zero
value of `Contract`. `Binding.contract` must equal the hashed header on create,
rebuild and append. Mixed frames, a Reconcile tag in version one and forged
decisions fail before any effect. The operation ID is not stored in a frame. It
is recomputed from the initial header digest and the Dispatch key, so the chain
commits it. A fresh owner that rebuilds an open version two dispatch sets
`Owner.paused_uncertain`. Only Stop, Recover and the reconcile entry may commit
until the run is terminal. Recover is idle for a paused run. `reconcile`
rereads the selected image, checks the Dispatch frame and its chain digest,
recomputes the ID and commits through the recovery fence. Unknown_Commit
carries both candidate coordinates and `resolve` classifies them.
Tests are in `odin/runstore/reconcile_test.odin` and run in
`verify:run-reconcile`.

Landed in the third increment, runhost and the CLI route. `--pause-uncertain`
parses only as the first token after the run id of a new run and is refused with
model or profile grants. The host binding hashes the version two runstore header
and `decode_binding_any` reports the contract. Reopen reads it from the binding
and passes it to the store, and a version two binding with a model or profile
magic is refused. `noko workflow reconcile` parses the exact order, calls
`st.reconcile` under a fresh owner after the grant gate, with no grant-free
safety exception, and swaps only on a definite commit. Version two status and
resume views add `contract`, `state`, and `pending` rows with the key, operation
ID, dispatch revision and the Dispatch chain digest read from the selected
image. Version one views are unchanged. A dispatch without a live right in this
coordinator stops `drive`, and an unverified worker reply on a version two run
drains children and reports the paused view instead of freezing Ambiguous. The
verb is routed in `odin/cmd/noko/main.odin`.

Landed in the fourth increment, the explicit live loss event. `Operation.Loss`
(wire tag 11, version two only; tags 7 to 9 stay Park and the two answers) names one open dispatch with the `Lost` outcome
and no stop reason or payload. It closes nothing, marks the entry lost and grants
no right. A repeated loss, and late progress or settlement of a lost entry, are
stale. Reconcile still settles it once. Stops in the sample win as before.
Version one codecs and replay reject it, canonical checks reject a wrong outcome
or key, and rebuild replays it through the same transition. `Pending.lost`
reports it. A definite failure stays `Complete` with `Failed` and a proven
nonlaunch stays `Complete` with `Internal`. Neither is mapped to loss. In the
coordinator an unverified reply on a version two run commits Loss, stops and
joins every sibling in ticket serial order, settles a verified sibling normally,
commits Loss for the others, then reports the paused view.

Landed in the fifth increment, proofs and model replay. The runnable Lean file
is `odin/runstate/proofs/Reconcile.lean`. It follows one operation identity
through accepted steps and proves by induction that no suffix after Dispatch
(takeover, loss, stop or reconcile included) grants another launch, that a
confirmed failure settles once and leaves no pending member, that refused
commands, wrong evidence and several pending dispatches preserve state, and
that an unknown effect never succeeds. It has no proof holes and no new axioms.
The Quint model is `odin/runstate/reconcile.qnt`. It has two owners, two
siblings, mixed reservations and dispatch, explicit loss, takeover, evidence
verdicts, stale generation, cancel, timeout, stall and clock races, and fifteen
directed `_run` witnesses. The import-only adapter
`odin/runstate/reconcile_replay/main.odin` drives the exported `create_v2`,
`prepare`, `record_loss` and `reconcile_failure` and reads back state, pending
IDs, receipts, grants, revision and terminal after every step including init.
`odin/runstate/reconcile_check.py` builds the Lean file, replays the directed
and seeded traces in both modes, checks coverage, and runs five source mutants
(retry, stale evidence, dropped sibling, double loss, unknown turned into
success) that must each produce the named semantic mismatch.

Landed in the sixth increment, process acceptance and gate wiring. The runner is
`tests/run_reconcile/check.py`. It drives the built binaries in separate
processes against the offline Claude fixture, in debug and `-o:speed`. It covers
help and usage grammar, a driver crash after Dispatch before spawn (zero
launches), a real SIGKILL of the host after the fixture's first recorded effect
(one launch), two reopens with status and resume comparing pending IDs, head and
journal bytes, disconnect, unreadable reply, crash after result sync (paused)
and crash after the committed receipt (output recovered), denied and malformed
reconcile requests, several pending dispatches, two racing writers, cancel
against confirmation, one reconcile with one terminal, no output and one total
launch, and receipt repair. Fixture children are killed and reaped by pid.
Crashes use the compile-time driver barriers only, never a production hook.
`verify:run-reconcile` now also runs `reconcile_check.py`, the runhost
dependency check, eight named runhost tests in both modes and the runner. It is
in the `test` aggregate.

Landed in the seventh increment, registration and regression. The operator
registry has `noko.workflow.reconcile` appended at ordinal 72 in the durable
group with the exact flag order, a store write grant and no launch effect. The
operator unit test, the independent consumer, `odin/operator/tests/check.py`
(root index, `reconcile --help` and help before effect) cover it, and no earlier
ordinal or entry changed. The retained regression is
`tests/run_reconcile/regression/timeout.json`. It holds seed 12345 and the
action schedule that the model decodes for `reconcile_timeout`, a reconcile that
samples the time budget with one open dispatch and a reserved sibling.
`reconcile_check.py` decodes the generated trace, requires equality with the
fixture, replays that trace through production in debug and `-o:speed`, and
requires a copy with the timeout sample removed to fail on the final reconcile in
both modes. It also replays all 1000 seeded traces (60 steps, seed 12345)
through the `-o:speed` build after the debug replay inside the Raven run.

Still open. No Lean, Quint, Odin or runner command has run against the new
files, so the first run may need repairs, notably to exit codes and view fields
asserted in the runner. Disk full, storage loss, failure before selection and
lost acknowledgement after selection cannot be injected through the real CLI
without a production seam, so they stay with the runstore tests.
The store gate that blocks worker operations after takeover is a native
obligation for runstore tests, not part of the model.
