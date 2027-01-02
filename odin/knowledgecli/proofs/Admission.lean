-- Proofs for the pure admission of `odin/knowledgecli` (see admit.odin):
--   1. Admission implies every consent equality (verb, ID, scope, version,
--      revision, peer), the observed version, an eligible target in the exact
--      scope and eligible peer, and both current revisions.
--   2. Any stale or mismatched input, or an ineligible (hidden, protected,
--      cross-scope, deleted) target or peer, refuses; because a payload may be
--      opened only when admission succeeds, each such case forbids transfer.
--   3. Bounded accumulation: the checked chunk accumulator never exceeds its
--      limit, and the largest limit plus the one-byte excess probe fits a u64
--      with room to spare, so no sum can overflow.
--   4. Non-vacuity: a concrete matching command is admitted and each single
--      field mutation of it is refused.
-- Out of scope: Odin compilation, file and store effects. The replay and the
-- real CLI children exercise those against compiled code. No holes, no axioms.

namespace Admission

structure Req where
  verb : Nat
  id : Nat
  scope : Nat -- library, notebook and topic presence and value, encoded
  ver : Nat
  rev : Nat
  peer : Nat

structure Confirm where
  verb : Nat
  id : Nat
  scope : Nat
  ver : Nat
  rev : Nat
  peer : Nat

structure Facts where
  ver : Nat
  eligible : Bool
  rev : Nat
  peerEligible : Bool
  peerRev : Nat

def consent (r : Req) (c : Confirm) : Bool :=
  r.verb == c.verb && r.id == c.id && r.scope == c.scope && r.ver == c.ver && r.rev == c.rev && r.peer == c.peer

/-- Consent first, then the store version, the target, its revision, the peer
and the peer revision; a payload may be opened exactly when this is true. -/
def admit (r : Req) (pr : Nat) (c : Confirm) (f : Facts) : Bool :=
  consent r c && r.ver == f.ver && f.eligible && r.rev == f.rev && f.peerEligible && pr == f.peerRev

/-! ## 1. Soundness -/

theorem consent_sound {r : Req} {c : Confirm} (h : consent r c = true) :
    r.verb = c.verb ∧ r.id = c.id ∧ r.scope = c.scope ∧ r.ver = c.ver ∧ r.rev = c.rev ∧ r.peer = c.peer := by
  simp only [consent, Bool.and_eq_true, beq_iff_eq] at h
  obtain ⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩ := h
  exact ⟨h1, h2, h3, h4, h5, h6⟩

theorem admit_sound {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : admit r pr c f = true) :
    consent r c = true ∧ r.ver = f.ver ∧ f.eligible = true ∧ r.rev = f.rev ∧
      f.peerEligible = true ∧ pr = f.peerRev := by
  simp only [admit, Bool.and_eq_true, beq_iff_eq] at h
  obtain ⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩ := h
  exact ⟨h1, h2, h3, h4, h5, h6⟩

/-- Admission implies every consent equality and eligible scope. -/
theorem admit_implies_equalities {r : Req} {pr : Nat} {c : Confirm} {f : Facts}
    (h : admit r pr c f = true) :
    r.verb = c.verb ∧ r.id = c.id ∧ r.scope = c.scope ∧ r.ver = c.ver ∧ r.rev = c.rev ∧ r.peer = c.peer ∧
      c.ver = f.ver ∧ f.eligible = true ∧ f.peerEligible = true := by
  obtain ⟨hc, hv, he, _, hp, _⟩ := admit_sound h
  obtain ⟨a1, a2, a3, a4, a5, a6⟩ := consent_sound hc
  exact ⟨a1, a2, a3, a4, a5, a6, by rw [← a4]; exact hv, he, hp⟩

/-! ## 2. Refusals forbid transfer -/

theorem stale_version_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.ver ≠ f.ver) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (admit_sound hh).2.1 h

theorem stale_revision_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.rev ≠ f.rev) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (admit_sound hh).2.2.2.1 h

theorem stale_peer_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : pr ≠ f.peerRev) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (admit_sound hh).2.2.2.2.2 h

/-- Hidden, protected, cross-scope and deleted targets are never eligible. -/
theorem hidden_target_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : f.eligible = false) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true =>
    have h1 := (admit_sound hh).2.2.1
    rw [h] at h1
    exact absurd h1 (by decide)

theorem hidden_peer_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : f.peerEligible = false) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true =>
    have h1 := (admit_sound hh).2.2.2.2.1
    rw [h] at h1
    exact absurd h1 (by decide)

theorem consent_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : consent r c = false) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true =>
    have h1 := (admit_sound hh).1
    rw [h] at h1
    exact absurd h1 (by decide)

theorem verb_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.verb ≠ c.verb) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).1 h

theorem id_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.id ≠ c.id) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).2.1 h

theorem scope_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.scope ≠ c.scope) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).2.2.1 h

theorem version_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.ver ≠ c.ver) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).2.2.2.1 h

theorem revision_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.rev ≠ c.rev) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).2.2.2.2.1 h

theorem peer_mismatch_refuses {r : Req} {pr : Nat} {c : Confirm} {f : Facts} (h : r.peer ≠ c.peer) :
    admit r pr c f = false := by
  cases hh : admit r pr c f with
  | false => rfl
  | true => exact absurd (consent_sound (admit_sound hh).1).2.2.2.2.2 h

/-! ## 3. Bounded accumulation -/

/-- One checked step of the bounded reader: the total never passes the limit. -/
def accumulate (used chunk limit : Nat) : Option Nat :=
  if used + chunk > limit then none else some (used + chunk)

theorem accumulate_bounded {used chunk limit total : Nat} (h : accumulate used chunk limit = some total) :
    total ≤ limit := by
  unfold accumulate at h
  split at h
  · cases h
  · injection h with h'
    omega

/-- The excess probe reads at most one byte past the limit; the largest limit
(32 MiB) plus a 1 MiB chunk and the probe fits a u64 many times over. -/
theorem sums_fit : 32 * 1024 * 1024 + 1024 * 1024 + 1 < 9223372036854775808 := by decide

theorem probe_fits (limit used : Nat) (hl : limit ≤ 32 * 1024 * 1024) (hu : used ≤ limit + 1) :
    used + 1024 * 1024 < 9223372036854775808 := by
  have h := sums_fit
  omega

/-! ## 4. Non-vacuity -/

def good : Req := { verb := 3, id := 7, scope := 11, ver := 5, rev := 2, peer := 8 }
def goodConfirm : Confirm := { verb := 3, id := 7, scope := 11, ver := 5, rev := 2, peer := 8 }
def goodFacts : Facts := { ver := 5, eligible := true, rev := 2, peerEligible := true, peerRev := 4 }

example : admit good 4 goodConfirm goodFacts = true := by decide
example : admit good 4 { goodConfirm with verb := 4 } goodFacts = false := by decide
example : admit good 4 { goodConfirm with id := 6 } goodFacts = false := by decide
example : admit good 4 { goodConfirm with scope := 12 } goodFacts = false := by decide
example : admit good 4 { goodConfirm with ver := 4 } goodFacts = false := by decide
example : admit good 4 { goodConfirm with rev := 3 } goodFacts = false := by decide
example : admit good 4 { goodConfirm with peer := 9 } goodFacts = false := by decide
example : admit good 4 goodConfirm { goodFacts with ver := 6 } = false := by decide
example : admit good 4 goodConfirm { goodFacts with eligible := false } = false := by decide
example : admit good 4 goodConfirm { goodFacts with rev := 3 } = false := by decide
example : admit good 4 goodConfirm { goodFacts with peerEligible := false } = false := by decide
example : admit good 5 goodConfirm goodFacts = false := by decide
example : accumulate 10 5 20 = some 15 := by decide
example : accumulate 10 11 20 = none := by decide

/-! ## 5. Named local source transitions and disclosure -/

namespace Sources

structure Key where
  uid : Nat
  device : Nat
  inode : Nat
  name : String
  deriving DecidableEq

structure Scope where
  library : String
  notebook : String
  topic : Option String
  deriving DecidableEq

inductive Operation where
  | create | rotate | revoke
  deriving DecidableEq

structure Consent where
  actor : String
  op : Operation
  key : Key
  generation : Nat
  scope : Option Scope
  deriving DecidableEq

structure Entry where
  generation : Nat
  scope : Option Scope -- none is a durable tombstone
  deriving DecidableEq

abbrev Catalogue := Key → Option Entry

def maxGeneration : Nat := 18446744073709551615

def predecessor (entry : Option Entry) : Nat :=
  (entry.map Entry.generation).getD 0

def applicable (request : Consent) (entry : Option Entry) : Bool :=
  match request.op, entry, request.scope with
  | .create, none, some _ => true
  | .rotate, some ⟨_, some _⟩, some _ => true
  | .revoke, some ⟨_, some _⟩, none => true
  | _, _, _ => false

def accept (request confirmation : Consent) (old : Option Entry) : Prop :=
  request.actor = "user" ∧ request = confirmation ∧
    request.generation = predecessor old ∧ request.generation < maxGeneration ∧
    applicable request old = true

instance (request confirmation : Consent) (old : Option Entry) :
    Decidable (accept request confirmation old) := by
  unfold accept
  infer_instance

def transition (cat : Catalogue) (request confirmation : Consent) : Option Entry :=
  if accept request confirmation (cat request.key) then
    some ⟨request.generation + 1, request.scope⟩
  else none

def replace (cat : Catalogue) (key : Key) (entry : Entry) : Catalogue :=
  fun k => if k = key then some entry else cat k

def apply (cat : Catalogue) (request confirmation : Consent) : Catalogue :=
  match transition cat request confirmation with
  | some entry => replace cat request.key entry
  | none => cat

theorem accepted_write {cat : Catalogue} {r c : Consent} {entry : Entry}
    (h : transition cat r c = some entry) :
    r.actor = "user" ∧ r = c ∧ r.generation = predecessor (cat r.key) ∧
    entry.generation = predecessor (cat r.key) + 1 ∧ entry.generation ≤ maxGeneration := by
  unfold transition at h
  split at h
  · rename_i accepted
    obtain ⟨ha, hc, hp, hb, _⟩ := accepted
    cases h
    exact ⟨ha, hc, hp, by rw [hp], by exact Nat.succ_le_of_lt hb⟩
  · contradiction

theorem other_keys {cat : Catalogue} {r c : Consent} {key : Key}
    (other : key ≠ r.key) : apply cat r c key = cat key := by
  unfold apply
  cases transition cat r c <;> simp_all [replace]

theorem refusal_preserves {cat : Catalogue} {r c : Consent}
    (h : transition cat r c = none) : apply cat r c = cat := by
  simp [apply, h]

theorem tombstone_permanent {cat : Catalogue} {r c : Consent} {gen : Nat}
    (h : cat r.key = some ⟨gen, none⟩) : apply cat r c = cat := by
  apply refusal_preserves
  cases op : r.op <;> cases scope : r.scope <;>
    simp [transition, accept, applicable, h, op, scope]

structure Pin where
  key : Key
  generation : Nat
  scope : Option Scope
  version : Nat
  deriving DecidableEq

def deliver (first last : Pin) (row : Scope) : Prop :=
  first.key = last.key ∧ first.generation = last.generation ∧
    first.scope = last.scope ∧ first.version = last.version ∧ last.scope = some row

theorem disclosure {first last : Pin} {row : Scope}
    (h : deliver first last row) : first = last ∧ last.scope = some row := by
  obtain ⟨key, gen, scope, version, live⟩ := h
  cases first
  cases last
  simp_all

theorem revoke_forbids {first last : Pin} {row : Scope}
    (h : last.scope = none) : ¬ deliver first last row := by
  intro emits
  have live := (disclosure emits).2
  simp [h] at live

theorem rotate_forbids {first last : Pin} {row : Scope}
    (h : last.generation = first.generation + 1) : ¬ deliver first last row := by
  intro emits
  have same := emits.2.1
  omega

def exampleKey : Key := ⟨501, 1, 2, "alpha"⟩
def east : Scope := ⟨"lib", "book", some "east"⟩
def creation : Consent := ⟨"user", .create, exampleKey, 0, some east⟩
def empty : Catalogue := fun _ => none

example : transition empty creation creation = some ⟨1, some east⟩ := by decide
example : transition empty creation { creation with generation := 1 } = none := by decide
example : transition (fun _ => some ⟨2, none⟩) creation creation = none := by decide
example : deliver ⟨exampleKey, 1, some east, 2⟩ ⟨exampleKey, 1, some east, 2⟩ east := by
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

end Sources

end Admission
