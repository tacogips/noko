# Account binding preservation

Prove `∀ v : Valuation, Reachable v → safe v` by supplying the missing
`OneStep` to `reachable_safe` in the reviewed 6dedcf56c embedding. Keep
`I v.s → Step v w → I w.s ∧ safe w` for arbitrary old observables. Reuse
`init_establishes`, the case equivalence and induction unchanged. This is a
design for the [census](../../../../docs/migration/account-binding-census.md)
supplement. B still has no exhaustive verdict.

## Sufficiency of I

I found no counterexample on the generated relation. In particular, I already
requires an active work ID to be consumed, reserved work to have a modeled
hash and positive current highWater on an empty slot, and both owned-row
equivalences. No extra persistent predicate appears necessary. Three false
generalizations explain why the action wrappers matter.

* From cold, applying reserveInput noWork "hashA" directly succeeds with
  phase reserved but ID "none" and no committed bit. reserveSlot requires
  **old** committed phase. Similarly verifyInput noWork "none" "verified" 0
  could check idle work. verifyFinish requires taken and the chooser also
  excludes that challenge.
* From cold set started to {A1}, highWater to 1, rowB to owned and slot to
  (live, hashB, login, request with slotId 1, subjectU) in field order.
  This satisfies I. An unconditional device load destroys ownership.
  observeExistingRow tests empty started and absent rowB before the write.
* Change that slot to provisional. Exact delivery with fault "other", before
  and acquired activates but violates deliveryBeforeActivation. The real
  deliveries domain and the three fixed-complete families exclude it.

These are counterexamples to enlarged relations only. Do not assume stable
subject, a valid ticket in every work item, owner exact while running,
registered iff redeemed, or exclusion of concurrent work and a held slot.
If a real I-edge fails, retain the valuation and choices and reopen design.
A stronger J would need Init → J, J → I and every edge from J to J ∧ safe
plus induction on Reachable. It cannot instantiate the old OneStep by fiat.

## Shared interface

Freeze Common first in namespace AccountBinding.Preservation. Use generated
types throughout. Each independent file exports one theorem per named action
`a`, named `a_ok : Pres G a`. Use `Running` for running-only actions and
`Both` for shared ones. Specialize row loading at the two literal arguments.

```lean
def Running (p : State) : Prop := ¬ p.stopped
def Both (_ : State) : Prop := True
def Good (w : Valuation) : Prop := I w.s ∧ safe w
def Pres (G : State → Prop) (a : State → Action) : Prop :=
  ∀ (p : State) (w : Valuation), I p → G p → Holds w (a p) → Good w
def Cut (p : State) (i : Input) : Prop :=
  ∀ w : Valuation, Holds w (applyInput p i "none") → Good w
```

Define `post (p : State) (i : Input) (c : Change) : Valuation` with
s = c.after, inp = i, result = c.result, effect = c.effect and observed =
c.observed updated first with stopped = p.stopped, then owner = c.observed.owner
if ¬observesOwner i, else i.rawClass for observeOwner, else p.owner. Prove once

```lean
Holds w (applyInput p i "none") ↔
  (¬ samplesInvitation p i ∨ invitationTimeAtLeast p.inviteAge i.inviteTime) ∧
  w = post p i (AccountBinding.decide p i "none")
```

Use the five write equalities and record cases both ways. Rewrite to this
post before splitting decisions. Common exports the following lemmas
(universal closure, p : State, i : Input, h : String, c : Change).

```lean
sample_I : I p → I (sampleInvitationTime p i)
clear_I : I p → I { p with work := noWork }
retire_I : I p → p.slot.phase ≠ "empty" → I (retire p)
erase_I : I p → p.slot.phase ≠ "empty" → I (eraseOwned p)
owned_at : I p → hashes h →
  (rowAt p h = "owned" ↔ p.slot.hash = h ∧ p.slot.phase ≠ "empty")
loss_ok : I p → observesOwner i → Good (post p i (latchOwnerLoss p))
finish_cut : AccountBinding.decide p i "none" = c → Good (post p i c) → Cut p i
```

For loss cancel both ceremonies and work, stop, retire exactly live/provisional,
and derive acquired host from observation. For ordinary operations first
exclude pin operations, then split observing a nonexact owner (loss_ok)
before local dispatch. Pin sampling has priority and uses the sampled state.
Only options and commit sample age, even on some refusals. Prove projections
unchanged except inviteAge. Preserve the guard even when a stronger lemma
works for every age. With host acquired but no observation, check the actual
facts (e.g. unavailable store gives noEvidence owner "none"). Never infer
observation from host alone.

Share a constructor for Good from post-I and the remaining event conditions
of literal safe. Derive history inclusions, redemption and water bounds,
stopped cleanup and slot restrictions, row equations (propext) and slot
bounds from post-I. Keep event parts of doubleRedeemSafe, committedAfterTake,
ownedRows and authorityLossSafe. Discharge inactive implications by concrete
tags, including possible result strings from inputs. Split only local guards,
use pointwise setUnion membership, two-ID/hash lemmas and small Int goals.
Keep Action abstract in Holds eliminators for any, tested all and choose.
Avoid reducing the dependent Branch tree or normalizing all of decide at once.

## Independent proofs after Common

Each lane eliminates its generated Holds hypotheses, retaining memberships,
tests and shared post, then proves Cut for the constructed input. No lane
imports a sibling. Cover every refusal, unchanged return and latch.

| File | Exports and decisive reasoning |
| --- | --- |
| Ceremony | optionsStep (Both), takeStep, verificationStep. Options needs fresh started and current request. Use consumed ⊆ started, distinct current A/B identities and preserve the other pending and work. Take from idle on all five lease choices removes present pending and adds consumed even on bad time or wrong kind after authority checks. Previously unconsumed excludes committed. Only taken installs current work. Verify taken to checked or clear, retaining challenge, raw and counter domains. |
| Commit | commitStep. Keep the outer 13-cut witness and checked/committed test on both alternatives, including checked register with empty/last/full override. Input ID, lease and kind come from old work. A committed retry cannot commit again. On success use consumed, zero prior commits, both locks, owner, incarnation and before deadline. Register needs exact before invitation, enabled U, room in capacity and zero redemptions. Login uses all sameKey fields, equal prior counter and countAllowed (including zero/zero). Use pre-write evidence, then union committed and update phase and subject. |
| Insert | reservationStep, insertionStep. From committed require empty and highWater below 2 for success, increment strictly and carry the new ID. From reserved recover committed and hence started. Keep all seven insertion alternatives including combined faults and restrict non-before result to clock_failure or ttl_overflow. Show absent selected row, other row unchanged, all locks, time, capacity, sameKey and lease facts for both provisional confirmed and retired uncertain writes. Clear work on local failures. |
| Session | deliveryStep, cookieStep, eligibilityStep, logoutStep. Keep all four alternatives each for delivery, cookie and eligibility with their exact nonempty/live tests, exclusions and stale variants. Stale delivery precedes clean erase, which precedes host failure. Derive complete by elimination, provisional owned row and exact lease for activation. Mapping needs matching live owned slot unchanged. Reconstruct lease equality by all four fields for both matches, login only for successor. Retire on specified failures or matching logout, keep none hash and lock choices. |
| Lifecycle | deletionStep, ownerStep, crashRestart, idleCut (Both), externalStep, loadPriorRow and device load (Running). Delete only modeled hashes. Owned nonheld returns retirement_required before unconfirmed, excluding live revival. Confirmed/absent erases held or clears a nonowned row. Distinguish replace from observe across all pins. Preserve subject-from-stored, registered-only revocation without redemption reset, invite and nested owner. Prior/device guards force empty slot. Restart only from incarnation 1 strands held row, clears pending/work/slot and resets authority, retaining history and highWater. Idle rewrites observables. |

Join proves `step_ok : Pres Both step` by splitting the two tests and their
right-nested alternatives in source order. Stopped uses idle, owner, options,
delete, restart. Running uses options, take, verify, commit, reserve, insert,
deliver, cookie, eligibility, delete, logout, external, prior, device, restart,
idle. Apply step_ok at v.s to obtain `production : OneStep`, then
`production_cases : OneStepCases := one_step_iff_case_obligations.mp production`
and `all_safe (v : Valuation) (h : Reachable v) : safe v := reachable_safe production h`.
Print axioms for all exports and these closed results. No assumed lane proofs.

## Coordinator only

Use Raven 9fb5bc05a5e8e5299daec843e15e59b1f72c0258 in the pinned environment.
Read original evidence first. The supplied bcp-lean2.log reports 519 declarations
and 93 theorems for the conditional target. bcpt2.log covers the template-sensitive
test. Match the independent embedding review, README pins and controls. Reuse
intact matching evidence. If absent, follow README extraction, translation,
controls and base audit before proceeding. Require AccountBinding.lean SHA-256
`9f1afe0f4c1ac4e0f4ba867d4ebe9bb20fd61eb6d845f3ddedd25f8befada5b5`.

Use a private retained .raven directory D (absolute path) with reviewed
syntax.json and base/src/AccountBinding.lean. Future Common.lean imports AccountBinding,
each lane imports Common, Join.lean imports all five. Stage exact reviewed
files only. Build private imports once in dependency order with Raven olean
(preparation only). Freeze each dependency layer before proving its consumers.
formal.py hashes source siblings and all Lean roots, so isolate each target
and never write into a fingerprinted import tree during a check. From root
in a clean pinned shell, with D set and no ambient Lean paths, use Bash:

```bash
set -eu
b=tests/browser_account/proofs/binding
layer="$D/base"
mkdir -p "$layer/obj"
prepare_module() {
  RAVEN_LEAN_SRC="$layer/src" RAVEN_LEAN_OLEAN="$layer/obj" LEAN_PATH="$layer/obj" \
    .raven/raven lean olean "$layer/src/$1.lean"
}
prove_module() {
  mkdir -p "$D/check/$1"
  cp "$b/$1.lean" "$D/check/$1/$1.lean"
  LEAN_PATH="$layer/obj" python3 -B scripts/migration/formal.py \
    --input odin/webauth/account_binding.qnt --input "$b/translate.py" \
    --input "$b/Semantics.lean.in" --input "$b/test_translate.py" \
    --input "$D/syntax.json" --input "$layer/src" \
    .raven/raven lean prove "$D/check/$1/$1.lean"
}
promote_module() {
  cmp "$b/$1.lean" "$D/check/$1/$1.lean"
  cp "$D/check/$1/$1.lean" "$layer/src/"
  prepare_module "$1"
}
prepare_module AccountBinding
prove_module Common
cp -R "$layer" "$D/shared"
layer="$D/shared"
promote_module Common
for m in Ceremony Commit Insert Session Lifecycle; do prove_module "$m"; done
cp -R "$layer" "$D/assembly"
layer="$D/assembly"
for m in Ceremony Commit Insert Session Lifecycle; do promote_module "$m"; done
prove_module Join
```

Use fresh destination directories. On resume reuse matching frozen layers.
Retain immutable layer snapshots for reuse. Require exact resolved import
paths, source and compiled closure digests, no shadow modules, separate
positive Raven audit per module and independent review of the assembled
theorem types and dependencies. Allow only propext, Classical.choice and
Quot.sound. Reject placeholders, new axioms, unsafe or native reflection,
unchecked certificates, audit bypasses and limit changes. Split expensive
lemmas instead. Record commits, tools, options, keys, complete log paths and
digests, final exits, counts and verdicts including preparation. Missing or
incomplete evidence stays open.

Coordinator schedules foreground jobs, at most two heavy jobs machine-wide,
180 s per search, no identical timeout retry, one isolated system-kill retry.
Keep the original Veil timeout and cleanup error, 1,000 × 60 simulation,
33 nominal, two disabled, twelve mutant cases and named refutations, current
consumer replay and first-divergence checks separate. No gate changes or
production authorization. Safety, package, release and full integration
checks remain with the coordinator.
