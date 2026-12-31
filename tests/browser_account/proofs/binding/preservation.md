# Account binding preservation

`Join.lean` proves `∀ v : Valuation, Reachable v → safe v` for the exact
translated relation by supplying `OneStep` to `reachable_safe` in the reviewed
embedding. The generated base remains conditional. The proof preserves
`I v.s → Step v w → I w.s ∧ safe w` for arbitrary old observables and reuses
`init_establishes`, the case equivalence and induction. The design and
completed assembly are supplementary to the
[census](../../../../docs/migration/account-binding-census.md). Slice B's
original exhaustive Veil gate remains open.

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

## Coordinator execution

Use Lean 4.36.0 and Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258` in the
pinned environment. Read the original evidence first. Reuse an intact pass
only when the inputs, full import closure, options and tools match. If the
base evidence is missing, follow the [README](README.md#coordinator-execution)
for extraction, translation, mapping controls and the conditional base audit.
Require these SHA-256 digests.

- `AccountBinding.lean` `9f1afe0f4c1ac4e0f4ba867d4ebe9bb20fd61eb6d845f3ddedd25f8befada5b5`
- `syntax.json` `07c6ca9a33e757de69aa0576a8f6c84d95c36ea367ff65ad0d056b111b423850`

The recipe below uses the command forms from the recorded coordinator runs.
Run it from the checkout root in Bash with `binding_run` set to the reviewed
generation directory from the README. `Common` imports `AccountBinding`, each
lane imports `Common`, and `Join` imports all five lanes. Prepare one module
per Raven invocation. `RAVEN_LEAN_SRC` points to a private directory containing
only that module. `LEAN_PATH` resolves the already frozen imports from the
object layer. Never point `RAVEN_LEAN_SRC` at the layer's source snapshot or
recursively rebuild local imports. Freeze each layer before proving its
consumers. `formal.py` fingerprints the target's source siblings and Lean
roots, so each proof target also gets its own directory.

```bash
set -eu
umask 077
unset RAVEN_LEAN_SRC RAVEN_LEAN_OLEAN LEAN_PATH
b=tests/browser_account/proofs/binding
d=$(mktemp -d .raven/binding-layer.XXXXXXXX)
D=$(cd "$d" && pwd -P)
mkdir -p "$D/base/src" "$D/base/obj" "$D/log"
cp "$binding_run/AccountBinding.lean" "$D/base/src/"
cp "$binding_run/syntax.json" "$D/"
layer="$D/base"

record() {
  local label=$1 status=0
  shift
  "$@" >"$D/log/$label.log" 2>&1 || status=$?
  printf '%s\n' "$status" >"$D/log/$label.exit"
  return "$status"
}
prepare_module() {
  local selected="$D/prepare/$1"
  mkdir -p "$D/prepare"
  mkdir "$selected"
  cp "$layer/src/$1.lean" "$selected/"
  test ! -e "$layer/obj/$1.olean"
  record "$1-prepare" env RAVEN_LEAN_SRC="$selected" \
    RAVEN_LEAN_OLEAN="$layer/obj" LEAN_PATH="$layer/obj" \
    python3 -B -c '
import subprocess
import sys

try:
    result = subprocess.run(sys.argv[1:], timeout=180)
except subprocess.TimeoutExpired:
    sys.exit(124)
sys.exit(result.returncode)
' \
    .raven/raven lean olean "$selected/$1.lean"
  test -f "$layer/obj/$1.olean"
}
prove_module() {
  mkdir -p "$D/check/$1"
  cp "$b/$1.lean" "$D/check/$1/$1.lean"
  record "$1-prove" env LEAN_PATH="$layer/obj" \
    python3 -B scripts/migration/formal.py --seconds 180 \
    --input odin/webauth/account_binding.qnt --input "$b/translate.py" \
    --input "$b/Semantics.lean.in" --input "$b/test_translate.py" \
    --input "$D/syntax.json" --input "$layer/src" \
    .raven/raven lean prove "$d/check/$1/$1.lean"
}
promote_module() {
  cmp "$b/$1.lean" "$D/check/$1/$1.lean"
  cp "$D/check/$1/$1.lean" "$layer/src/"
  cmp "$D/check/$1/$1.lean" "$layer/src/$1.lean"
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

Use fresh destination directories and exact reviewed sources. On resume
reuse matching frozen layers. Keep the original receipts and immutable layer
snapshots. Require exact resolved import paths, source and compiled closure
digests, no shadow modules, separate
positive Raven audit per module and independent review of the assembled
theorem types and dependencies. Allow only propext, Classical.choice and
Quot.sound. Reject placeholders, new axioms, unsafe or native reflection,
unchecked certificates, audit bypasses and limit changes. Split expensive
lemmas instead. Record commits, tools, options, keys, complete log paths and
digests, final exits, counts and verdicts including preparation. Missing or
incomplete evidence stays open.

The coordinator schedules foreground jobs, at most two heavy jobs machine-wide,
with 180 s per search. A timeout gives no verdict and bars an identical retry.
Retry a system kill once in isolation.

## Recorded evidence

The embedding was reviewed at `6dedcf56cd29c00a28ca944d13e3fc02e8275573`,
Common at `ee32143a090dad87f056052cf5679aec067a7d62`, and the five lanes at
`6bcf5231d38259c5df9bb4fe78bc109c5b6dad44`. The independent Join review at
`ddf3845cb690b0e603ff9586cba339eae5869d67` approved assembly over the frozen
source and object closure. The Join audit on Lean 4.36.0 covers all 17 imported lane
theorems and the four assembled theorems. Each depends only on `propext`,
`Classical.choice` and `Quot.sound`. The lane review matched the earlier
Insert, Session and Lifecycle passes byte for byte against the reviewed
inputs and import closure. The table records the original runs.

For the conditional base, the coordinator checked formal evidence key
`dc35f5c3c7606f46fa504690ae31ce5bfa7df04e101324d74ceb5d0b137dd562` with
final exit 0 and 519 declarations / 93 theorems. The supplied audit excerpt
`bcp-lean2.log` has SHA-256
`937da65cd6e0356f347cba020e5d412692ac9a005c5856434773aeb85345e298`.
The excerpt gives no elapsed time. The earlier 14 mapping controls passed
before the template repair. `bcpt2.log` records the passing
`test_pinned_tree_translates` rerun on the repaired template, one test in
0.010 s, with SHA-256
`9040a7e1457b26bcb1d8b0e97a9d0815c8498b7836536e0df1003030fac47180`.

### Module proof audits

Keys below identify the coordinator's module receipts. Elapsed time is
wall clock in seconds, and counts are declarations / theorems. The hashes
are SHA-256 of the complete raw logs named in the receipts.

| Module | Receipt key | Seconds | Final exit | Counts | Raw log | Raw log SHA-256 |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Common | `ecf74d134bd40ed16784a052e12437f34decb0c7e5767e6049c96d66e844480f` | 10.205 | 0 | 82 / 69 | `bccommon3.stdout` | `b59aa92d7793a00360c36ff88a1e0dab82aeba807b5c39d37f7839b9dbe6d25a` |
| Ceremony | `4b6a5de62e65cd65803272aa974d8523e7ba8fcdd5e351a81221271e3ffd370b` | 9.630 | 0 | 35 / 34 | `bclceremony3.stdout` | `ff9363d81fb3a85f4d1f35ed2907ec049fe26fe744f28ac21270bff13ea97630` |
| Commit | `976adbef8f49bb07300e713d6b5b3d8ca56dcc9f0027144ceef18f2b5a28ffa8` | 10.483 | 0 | 17 / 14 | `bclcommit3.stdout` | `ef5de46ca6535a3edb211c4cc792a30f5a2e34b48d20b7161497cee4a1f8263f` |
| Insert | `0dea001f9dd96e50b6f6ca465d77f750cc87a0f25370ae04cbdb38dac87bebaf` | 5.380 | 0 | 25 / 21 | `bclinsert2.stdout` | `eb1ddf8ecf3ea1cc8dc0c41859d12bef046b4cf7b788f3ab48b750c83cd4df8a` |
| Session | `fdff1945624b18e57ad51a7621c3087fc5bc9290cd335ee5c89b2b25eae3aeb5` | 5.351 | 0 | 41 / 34 | `bclsession1.stdout` | `5a6e145ca6c6ae487304888a6b76b48ced0065bf871dfd56b8d38f10fd969c59` |
| Lifecycle | `6cd231e78ef814e935815484742905a5397322769a9dd441b859764fd2ce3763` | 5.786 | 0 | 27 / 25 | `bcllifecycle2.stdout` | `83229065eb76a011c39d5f006f0293486e8a51081fd5abae2aa0a938bf7ed67e` |
| Join | `78d1e83dac1f8d8a3ed2e1dbcc30374335864694d2847bab3e31dcc0395e0de3` | 7.985 | 0 | 4 / 4 | `bcjoin1.stdout` | `d615a762a1d10c03f1d170ee78392d14f67fd04617a504a9dfbbb382427e34d0` |

### Import preparation

These receipts record one-module object preparation. Raven's definition
audit reports declarations. The separate proof audits above give theorem
counts. Raw log names and hashes come from the preparation receipts.

| Module | Receipt key | Seconds | Final exit | Declarations | Raw log | Raw log SHA-256 |
| --- | --- | ---: | ---: | ---: | --- | --- |
| AccountBinding | `3a8b391b2fcfa8e6b7f61d4f0e8be6a5e2c1c6e6158b9adea43074ff1e78fd6d` | 6.985 | 0 | 519 | `bcbaseobj1.stdout` | `0970246bb90dc30f996cdeb66f161f798e1b77d277cdc009b34bd6d95c7c83f7` |
| Common | `70b9e628b51afb5935ca2cb48906676648e8ac27f513ac2bbccf299c00f86afd` | 2.074 | 0 | 82 | `bccomobj1.stdout` | `c38ef988845c9ca03c7976196e693974e391833f855d734e3d12d37d97ab3e2c` |
| Ceremony | `ce5eb640244ee70f95d8974b58db4692a219a833d3a43f61f2f576430f3c0b25` | 3.037 | 0 | 35 | `bclceremony3obj.stdout` | `81574ac7e36635254eb500a6107c7a4500ce08a842517ae2f226e479b926193c` |
| Commit | `6f6098929a0c6c8c74bfea5d7b7f48e715a4d8445267abd6adfef12c6e51148e` | 2.842 | 0 | 17 | `bclcommit3obj.stdout` | `72b7717eeb3576229a0f6d6b85d232b16d6c5b3a922f2325533a3a649ceae409` |
| Insert | `1be5dabb923661bbe7b6314830581ae3db495a84c00cfa92f240cb72fb54abfd` | 2.848 | 0 | 25 | `bclinsert2obj.stdout` | `47f20ed4ac11380dfb31347de83704fcaeeff2a5d88ae8b979c57f80566a0ad0` |
| Session | `948f42399620c55af1617e8f08d333d68a259d32c84e5424d8f1f8372cf3c8c0` | 2.927 | 0 | 41 | `bclsession1obj.stdout` | `554e68339572934fbbebabe958af95cfe4314d24a4a13b100758a9cc27683f1a` |
| Lifecycle | `44da8fb4d711202176c3979842d5447148d2158bba1f41a6b2603fa93a26455a` | 2.865 | 0 | 27 | `bcllifecycle2obj.stdout` | `9abc0c3a98ee1b8bfdc7643d785a695f88274b36886abe94725ca1f0d41eba74` |

## Gate disposition

The original Slice B Veil run ended after 180.885 s with final exit 1 and
no verdict. Preserve the process-group cleanup error and the report that all
children were gone. The original run is recorded in
`bcb-pos1.summary.json` with raw log `bcb-pos1-safe-step.log`, SHA-256
`dd7b209ee131b8a41c2ac8ac4f0a32c68420a1fb73ad5245d08eb148cc830285`.
There was no basis for a system-kill retry.

The Lean result applies to the translated relation. Quint engine definedness,
the original exhaustive Veil check and correspondence with the current Odin
consumer remain separate obligations. Retain the 1,000 × 60 simulation,
33 nominal cases, two disabled cases, twelve mutant cases, named refutations,
current consumer replay and first-divergence checks. Slice B production,
integration, mount wiring and installed acceptance remain gated. Overall
migration remains open. Safety, package, release and full integration checks
remain with the coordinator.
