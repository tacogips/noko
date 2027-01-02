-- Eligibility obligations for odin/servicemanifest.
--
-- Scope: the pure decision over a selected commitment and the current tuple. The
-- independent predicate `Eligible` is stated as a conjunction and the verdict
-- function mirrors the production order of checks. The theorems show the verdict is
-- `eligible` exactly when the predicate holds, so exact commitment equality, current
-- grant coverage, a trusted origin and a shipped supported connector are all needed.
-- External and stale selections cannot qualify. Decoding, hashing, ownership and
-- transport stay with the native tests. No `sorry`, no admits, no added axioms.

namespace ServiceManifest

inductive Decision where
  | eligible
  | denied
  | stale
  | external
  | unavailable
  deriving DecidableEq

structure Cur where
  commitment : Nat
  granted : List Nat
  required : List Nat
  trusted : Bool
  builtin : Bool
  supported : Bool

/-- Same order of checks as `decide` in odin/servicemanifest/decide.odin. -/
def verdict (sel : Nat) (c : Cur) : Decision :=
  if ¬ (∀ x ∈ c.required, x ∈ c.granted) then .denied
  else if sel ≠ c.commitment then .stale
  else if c.trusted = false then .stale
  else if c.builtin = false then .external
  else if c.supported = false then .unavailable
  else .eligible

/-- Independent statement of eligibility. -/
def Eligible (sel : Nat) (c : Cur) : Prop :=
  sel = c.commitment ∧ (∀ x ∈ c.required, x ∈ c.granted) ∧
    c.trusted = true ∧ c.builtin = true ∧ c.supported = true

theorem verdict_eligible_iff (sel : Nat) (c : Cur) :
    verdict sel c = .eligible ↔ Eligible sel c := by
  unfold verdict Eligible
  by_cases h1 : ∀ x ∈ c.required, x ∈ c.granted
  · have e2 : (∀ x ∈ c.required, x ∈ c.granted) = True := eq_true h1
    simp only [e2, not_true_eq_false, ↓reduceIte, true_and]
    by_cases h2 : sel = c.commitment
    · cases ht : c.trusted <;> cases hb : c.builtin <;> cases hs : c.supported <;>
      simp [h2]
    · simp [h2]
  · simp [h1]

theorem external_never_eligible (sel : Nat) (c : Cur) (h : c.builtin = false) :
    verdict sel c ≠ .eligible := by
  intro e
  have q := ((verdict_eligible_iff sel c).mp e).2.2.2.1
  simp [h] at q

theorem stale_never_eligible (sel : Nat) (c : Cur) (h : sel ≠ c.commitment) :
    verdict sel c ≠ .eligible := by
  intro e
  exact h ((verdict_eligible_iff sel c).mp e).1

theorem ungranted_never_eligible (sel : Nat) (c : Cur)
    (h : ¬ (∀ x ∈ c.required, x ∈ c.granted)) : verdict sel c ≠ .eligible := by
  intro e
  exact h ((verdict_eligible_iff sel c).mp e).2.1

theorem untrusted_never_eligible (sel : Nat) (c : Cur) (h : c.trusted = false) :
    verdict sel c ≠ .eligible := by
  intro e
  have q := ((verdict_eligible_iff sel c).mp e).2.2.1
  simp [h] at q

theorem unsupported_never_eligible (sel : Nat) (c : Cur) (h : c.supported = false) :
    verdict sel c ≠ .eligible := by
  intro e
  have q := ((verdict_eligible_iff sel c).mp e).2.2.2.2
  simp [h] at q

/-- Positive witness. -/
theorem witness :
    verdict 7 { commitment := 7, granted := [1, 2], required := [2],
                trusted := true, builtin := true, supported := true } = .eligible := by
  decide

end ServiceManifest

#print axioms ServiceManifest.verdict_eligible_iff
#print axioms ServiceManifest.external_never_eligible
#print axioms ServiceManifest.stale_never_eligible
#print axioms ServiceManifest.ungranted_never_eligible
#print axioms ServiceManifest.witness
