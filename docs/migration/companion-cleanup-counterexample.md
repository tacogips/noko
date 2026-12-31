# Companion cleanup counterexample

**Invariant.** Cleanup records the selected attempt's pre-cleanup scratch in
`event.input`. Only a stopped owner with a definite refusal or conflict and
current binding may remove it. Removal leaves scratch absent. Preservation
leaves it equal to the input. Uncertainty and creator crash forfeit authority
even if binding is current. See [design](standalone-companions.md)
and [publication obligations](https://github.com/tacogips/noko/blob/788ce386327507bcaefa5c25691be5d4f2ca5174/tests/standalone_companions/publication.md).

**Decision.** Keep the failed positive gate open at Noko
`331e1ea9e0eb84cf9b2a3622cf324e3ac3917a6c`. Escalate the inconsistent
successor to Raven. No Noko change is justified. Keep dependent transaction
work blocked.

## First divergence

Supplied evidence under `.riela/incoming/` (no new execution) includes
`hpub-pos1.log` recording exit 1 in 16.027 s and the full witness in
`hpub-pos1-safe_exclusive_completeAtPublish_preservePrior_successRequiresDurability_outcomes_recoveryRequiresAbsence_cleanupPreservesUnowned-step.log`.
It reports `violated safe: veil, 4 states` on ordinary `step`.

| State | Action | First phase / outcome / scratch | Event input → observed |
| --- | --- | --- | --- |
| 0 | init absent | new / none / absent | absent → absent |
| 1 | begin 1 A authenticated | copy / none / absent | authenticated → admitted |
| 2 | copy 1 failed | done / refused / partial | copy_failed → partial |
| 3 Veil | cleanup 1 current | done / refused / absent | **absent** → removed |
| 3 source | cleanup 1 current | done / refused / absent | **partial** → removed |

Throughout, second is unused, recovery clear, prior A, destination absent,
owner 0, no foreign entry or rename, all attempt flags false. First retains
ordinary admission and build A from state 1. The cleanup event's build is
`none`. Only its input disagrees.

In [publication.qnt](https://github.com/tacogips/noko/blob/788ce386327507bcaefa5c25691be5d4f2ca5174/odin/companion/publication.qnt) lines 260–274,
`a = attempt(1)` reads state 2. Partial is owned, refusal definite and
bypass false. Removal is authorized. The spread changes only the next
attempt. The separate `note` takes `a.scratch` from state 2. Through
`advance` and `record` (81–97), both primed assignments share one
pre-state. No intermediate `then` exists. An already absent scratch would
disable cleanup. The displayed row fails precisely the owned-input set
membership at line 389, hence `cleanupPreservesUnowned` and `safe`.
The other six obligations hold on these rows by inspection. This witness
shows a false record of what was removed, with no evidence of unauthorized
deletion.

The supplied Rust `definite_failure_cleanup_run.itf.json` agrees at 0–2.
Row 3 chooses **unconfirmed**, preserving slot 1's partial tree. Rows 4–5
admit B and fail its copy in slot 2. Row 6 removes slot 2 under **current**
with input partial, second absent and first still partial. This supports
the source rule on another slot. It cannot exclude reading the wrong slot
because both were partial. `hpub2.log` summarizes 16 directed and 1,016
total traces. Neither sampling nor this directed run settles the Veil verdict.

## Isolate upstream before repair

The displayed successor is impossible under the source relation. Its input
equals both the updated slot and the untouched slot. Sequential evaluation
of an inlined projection after assignment, wrong selection, or a discrepancy
between checked and printed states remain distinguishable hypotheses.
The gitlink is `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. Only an
external symlink is present under `vendor/raven`. No local compiler source,
generated relation or raw checker state establishes the faulty stage.

Propose a standalone two-state compiler fixture. Initialize first scratch
to partial, second to foreign and event to init. In one enabled action bind
the selected record locally, pass its spread with scratch absent and a
separate cleanup event carrying the old projection through a helper assigning
both slots and event together. Stutter thereafter. Assert the literal
post-tuple (absent, foreign, partial) for first, second and event input,
independently of the helper. Mirror the slots and reverse assignment order.
Absent input suggests a post-write read, foreign suggests wrong selection.
Require a deliberate absent-input mutant to violate the same assertion.
Also capture the exact four-row slot 1 path above on both engines.

Retain original evidence. Compare generated expressions, raw successor,
evaluated predicate and rendered trace at the first difference. Repair only
the demonstrated upstream fault. For a lowering error, preserve pre-state
reads across simultaneous writes and true sequencing across `then`. A
printer fix alone cannot explain away a failing verdict.

Require coordinator comparison on original and reviewed upstream main pins
with identical source/import hashes, options, bounds and tool versions
apart from the documented change. Keep full log paths, exits, traces and
all verdict differences. Require the fixture, unchanged exhaustive `safe`
and seven clauses, all six required refutations including both cleanup
controls, directed and random checks at the documented settings, and
separate current Odin replay. No pin update or acceptance here.
