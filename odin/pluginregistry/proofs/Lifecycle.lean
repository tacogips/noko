-- Contract of the owner lifecycle transition of `odin/pluginregistry`.
-- A map keyed by (owner, project scope flag, identifier). Proved here: a
-- refusal is the identity, a success preserves every other key, another owner
-- is refused, drift is never re-approved, and elevated approval after a
-- replacement comes only from a fresh confirmation for the new identity.
-- Filesystem behavior and digest strength are not modelled here.

namespace Lifecycle

inductive Tier where
  | read
  | write
  | emit
  deriving DecidableEq

inductive Kind where
  | installed
  | linked
  deriving DecidableEq

inductive Verb where
  | install
  | link
  | unlink
  | uninstall
  | update
  | trust
  deriving DecidableEq

structure Identity where
  root : Nat
  digest : Nat
  deriving DecidableEq

structure Record where
  kind : Kind
  identity : Identity
  tier : Tier
  deriving DecidableEq

structure Intent where
  verb : Verb
  candidate : Identity
  tier : Option Tier
  confirmed : Bool
  current : Bool

abbrev Key := Nat × Bool × Nat
abbrev Store := Key → Option Record

def chosen (i : Intent) : Tier := i.tier.getD .read

def confirmation (i : Intent) : Bool := i.tier.isNone || i.confirmed

-- `none` is a refusal. `some entry` is the new content of the target key.
def transition (entry : Option Record) (i : Intent) : Option (Option Record) :=
  if confirmation i = false then none
  else
    match i.verb, entry with
    | .install, none => some (some ⟨.installed, i.candidate, chosen i⟩)
    | .link, none => some (some ⟨.linked, i.candidate, chosen i⟩)
    | .unlink, some r => if r.kind = .linked then some none else none
    | .uninstall, some r => if r.kind = .installed ∧ i.current = true then some none else none
    | .update, some r =>
      if r.kind = .installed ∧ i.current = true then
        some (some ⟨.installed, i.candidate, chosen i⟩)
      else none
    | .trust, some r =>
      match i.tier with
      | some t => if i.current = true then some (some { r with tier := t }) else none
      | none => none
    | _, _ => none

def step (s : Store) (actor : Nat) (k : Key) (i : Intent) : Store × Bool :=
  if actor = k.1 then
    match transition (s k) i with
    | none => (s, false)
    | some entry => (fun j => if j = k then entry else s j, true)
  else (s, false)

theorem refusal_identity (s : Store) (a : Nat) (k : Key) (i : Intent)
    (h : (step s a k i).2 = false) : (step s a k i).1 = s := by
  by_cases ha : a = k.1
  case neg => simp [step, ha]
  cases ht : transition (s k) i with
  | none => simp [step, ha, ht]
  | some e => simp [step, ha, ht] at h

theorem other_keys_preserved (s : Store) (a : Nat) (k j : Key) (i : Intent) (hj : j ≠ k) :
    (step s a k i).1 j = s j := by
  by_cases ha : a = k.1
  case neg => simp [step, ha]
  cases ht : transition (s k) i with
  | none => simp [step, ha, ht]
  | some e => simp [step, ha, ht, hj]

theorem foreign_owner_refused (s : Store) (a : Nat) (k : Key) (i : Intent) (ha : a ≠ k.1) :
    step s a k i = (s, false) := by
  simp [step, ha]

theorem drift_is_never_approved (s : Store) (a : Nat) (k : Key) (i : Intent)
    (hv : i.verb = .trust) (hd : i.current = false) : step s a k i = (s, false) := by
  have ht : transition (s k) i = none := by
    unfold transition
    cases s k with
    | none => simp [hv]
    | some r =>
      cases i.tier with
      | none => simp [hv]
      | some t => simp [hv, hd]
  simp [step, ht]

theorem replacement_needs_fresh_confirmation (s : Store) (a : Nat) (k : Key) (i : Intent)
    (r : Record) (hv : i.verb = .update) (h : (step s a k i).2 = true)
    (hr : (step s a k i).1 k = some r) (he : r.tier ≠ .read) :
    i.confirmed = true ∧ i.tier = some r.tier ∧ r.identity = i.candidate := by
  by_cases ha : a = k.1
  case neg => simp [step, ha] at h
  cases ht : transition (s k) i with
  | none => simp [step, ha, ht] at h
  | some e =>
    have hk : e = some r := by simpa [step, ha, ht] using hr
    rw [hk] at ht
    cases hc : confirmation i with
    | false => simp [transition, hc] at ht
    | true =>
      cases hs : s k with
      | none => simp [transition, hc, hv, hs] at ht
      | some old =>
        by_cases hg : old.kind = .installed ∧ i.current = true
        case neg => simp [transition, hc, hv, hs, hg] at ht
        simp [transition, hc, hv, hs, hg] at ht
        subst ht
        cases hi : i.tier with
        | none => simp [chosen, hi] at he
        | some t =>
          simp [confirmation, hi] at hc
          simp [chosen, hi, hc]

end Lifecycle
