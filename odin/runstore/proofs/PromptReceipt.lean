/-
The selected prefix fold of the prompt receipt chain (prompt_receipt.odin).
Digests are abstract numbers. File IO, hashing and the truth of host
observations are native obligations and are not modelled here.
-/
namespace PromptReceipt

inductive Kind where
  | carry
  | park
  | repair
  deriving DecidableEq

structure State where
  stepLimit : Nat
  ceiling : Nat
  revision : Nat
  journal : Nat
  receipt : Nat
  parked : Bool
  retried : Bool
  charged : Nat

structure Entry where
  kind : Kind
  revision : Nat
  previousJournal : Nat
  previousReceipt : Nat
  digest : Nat
  hash : Nat
  used : Nat
  renewal : Nat
  sealedLimit : Nat

/-- Mirrors prompt_charge_ok. -/
def chargeOk (used limit ceiling renewal sealedLimit : Nat) : Bool :=
  if used < limit then
    (renewal == 0) && (sealedLimit == limit)
  else
    decide (limit < renewal) && decide (renewal ≤ ceiling) && decide (used < renewal) &&
      (sealedLimit == renewal)

def Charge (used limit ceiling renewal sealedLimit : Nat) : Prop :=
  (used < limit ∧ renewal = 0 ∧ sealedLimit = limit) ∨
  (limit ≤ used ∧ limit < renewal ∧ renewal ≤ ceiling ∧ used < renewal ∧ sealedLimit = renewal)

theorem chargeOk_iff (used limit ceiling renewal sealedLimit : Nat) :
    chargeOk used limit ceiling renewal sealedLimit = true ↔
      Charge used limit ceiling renewal sealedLimit := by
  unfold chargeOk Charge
  split
  · rename_i h
    rw [Bool.and_eq_true, beq_iff_eq, beq_iff_eq]
    constructor
    · intro hh
      exact Or.inl ⟨h, hh.1, hh.2⟩
    · intro hh
      cases hh with
      | inl a => exact a.2
      | inr b => exact absurd h (Nat.not_lt.mpr b.1)
  · rename_i h
    rw [Bool.and_eq_true, Bool.and_eq_true, Bool.and_eq_true, decide_eq_true_eq,
      decide_eq_true_eq, decide_eq_true_eq, beq_iff_eq]
    constructor
    · intro hh
      exact Or.inr ⟨Nat.le_of_not_lt h, hh.1.1.1, hh.1.1.2, hh.1.2, hh.2⟩
    · intro hh
      cases hh with
      | inl a => exact absurd a.1 h
      | inr b => exact ⟨⟨⟨b.2.1, b.2.2.1⟩, b.2.2.2.1⟩, b.2.2.2.2⟩

def Linked (s : State) (e : Entry) : Prop :=
  e.revision = s.revision + 1 ∧ e.revision ≤ 512 ∧
  e.previousJournal = s.journal ∧ e.previousReceipt = s.receipt

instance (s : State) (e : Entry) : Decidable (Linked s e) := by
  unfold Linked
  exact inferInstance

def kindOk (s : State) (e : Entry) : Bool :=
  match e.kind with
  | .carry => true
  | .park => !s.parked
  | .repair =>
    s.parked && !s.retried && chargeOk e.used s.stepLimit s.ceiling e.renewal e.sealedLimit

def KindSpec (s : State) (e : Entry) : Prop :=
  match e.kind with
  | .carry => True
  | .park => s.parked = false
  | .repair =>
    s.parked = true ∧ s.retried = false ∧
      Charge e.used s.stepLimit s.ceiling e.renewal e.sealedLimit

def admits (s : State) (e : Entry) : Bool :=
  decide (Linked s e) && kindOk s e

theorem kindOk_iff (s : State) (e : Entry) : kindOk s e = true ↔ KindSpec s e := by
  unfold kindOk KindSpec
  cases e.kind with
  | carry => exact ⟨fun _ => trivial, fun _ => rfl⟩
  | park =>
    show (!s.parked) = true ↔ s.parked = false
    cases s.parked <;> decide
  | repair =>
    show (s.parked && !s.retried &&
        chargeOk e.used s.stepLimit s.ceiling e.renewal e.sealedLimit) = true ↔
      (s.parked = true ∧ s.retried = false ∧
        Charge e.used s.stepLimit s.ceiling e.renewal e.sealedLimit)
    rw [Bool.and_eq_true, Bool.and_eq_true, chargeOk_iff]
    cases s.parked <;> cases s.retried <;> simp

/-- The executable check accepts exactly the link and charge conditions. -/
theorem admits_iff (s : State) (e : Entry) : admits s e = true ↔ Linked s e ∧ KindSpec s e := by
  unfold admits
  rw [Bool.and_eq_true, decide_eq_true_eq, kindOk_iff]

def isPark : Kind → Bool
  | .park => true
  | _ => false

def isRepair : Kind → Bool
  | .repair => true
  | _ => false

def chargeOf : Kind → Nat
  | .repair => 1
  | _ => 0

def advance (s : State) (e : Entry) : State :=
  { s with
    revision := e.revision
    journal := e.digest
    receipt := e.hash
    parked := s.parked || isPark e.kind
    retried := s.retried || isRepair e.kind
    charged := s.charged + chargeOf e.kind }

def step (s : State) (e : Entry) : Option State :=
  if admits s e then some (advance s e) else none

def applyEntry (s : State) (e : Entry) : State := (step s e).getD s

theorem refused_entry_changes_nothing (s : State) (e : Entry) (h : admits s e = false) :
    applyEntry s e = s := by
  unfold applyEntry step
  rw [h]
  rfl

def run : State → List Entry → Option State
  | s, [] => some s
  | s, e :: es =>
    match step s e with
    | none => none
    | some t => run t es

theorem step_some (s : State) (e : Entry) (t : State) (h : step s e = some t) :
    admits s e = true ∧ t = advance s e := by
  unfold step at h
  split at h
  · rename_i c
    exact ⟨c, (Option.some.inj h).symm⟩
  · cases h

theorem run_preserves_limits (es : List Entry) (s t : State) (h : run s es = some t) :
    t.stepLimit = s.stepLimit ∧ t.ceiling = s.ceiling := by
  induction es generalizing s with
  | nil =>
    simp only [run] at h
    cases h
    exact ⟨rfl, rfl⟩
  | cons e es ih =>
    simp only [run] at h
    cases hs : step s e with
    | none =>
      rw [hs] at h
      cases h
    | some u =>
      rw [hs] at h
      have later := ih u h
      have now := (step_some s e u hs).2
      subst now
      exact later

def repairs : List Entry → Nat
  | [] => 0
  | e :: es => chargeOf e.kind + repairs es

theorem run_charges_exactly (es : List Entry) (s t : State) (h : run s es = some t) :
    t.charged = s.charged + repairs es := by
  induction es generalizing s with
  | nil =>
    simp only [run] at h
    cases h
    rfl
  | cons e es ih =>
    simp only [run] at h
    cases hs : step s e with
    | none =>
      rw [hs] at h
      cases h
    | some u =>
      rw [hs] at h
      have later := ih u h
      have now := (step_some s e u hs).2
      subst now
      have one : (advance s e).charged = s.charged + chargeOf e.kind := rfl
      show t.charged = s.charged + (chargeOf e.kind + repairs es)
      omega

def budgetLeft (s : State) : Nat :=
  match s.retried with
  | true => 0
  | false => 1

theorem budget (s : State) (e : Entry) (h : admits s e = true) :
    chargeOf e.kind + budgetLeft (advance s e) ≤ budgetLeft s := by
  have keep : isRepair e.kind = false → (advance s e).retried = s.retried := by
    intro quiet
    show (s.retried || isRepair e.kind) = s.retried
    rw [quiet]
    exact Bool.or_false _
  cases hk : e.kind with
  | carry =>
    have same := keep (by rw [hk]; rfl)
    unfold budgetLeft
    rw [same]
    exact Nat.le_of_eq (Nat.zero_add _)
  | park =>
    have same := keep (by rw [hk]; rfl)
    unfold budgetLeft
    rw [same]
    exact Nat.le_of_eq (Nat.zero_add _)
  | repair =>
    have fresh : s.retried = false := by
      cases hr : s.retried with
      | false => rfl
      | true =>
        unfold admits kindOk at h
        rw [hk, hr] at h
        simp at h
    have spent : (advance s e).retried = true := by
      show (s.retried || isRepair e.kind) = true
      rw [hk, fresh]
      rfl
    unfold budgetLeft
    rw [spent, fresh]
    exact Nat.le_refl 1

theorem run_repairs_within_budget (es : List Entry) (s t : State) (h : run s es = some t) :
    repairs es ≤ budgetLeft s := by
  induction es generalizing s with
  | nil => exact Nat.zero_le _
  | cons e es ih =>
    simp only [run] at h
    cases hs : step s e with
    | none =>
      rw [hs] at h
      cases h
    | some u =>
      rw [hs] at h
      have later := ih u h
      have now := step_some s e u hs
      have one := budget s e now.1
      rw [now.2] at later
      show chargeOf e.kind + repairs es ≤ budgetLeft s
      omega

/-- At most one repair is ever consumed by an accepted prefix. -/
theorem run_consumes_at_most_once (es : List Entry) (s t : State) (h : run s es = some t) :
    repairs es ≤ 1 := by
  have bound := run_repairs_within_budget es s t h
  have small : budgetLeft s ≤ 1 := by
    unfold budgetLeft
    cases s.retried with
    | false => exact Nat.le_refl 1
    | true => exact Nat.zero_le 1
  omega

/-- The sealed limit never drops below L and only a renewal exceeds it. -/
theorem charge_bounds (used limit ceiling renewal sealedLimit : Nat)
    (h : Charge used limit ceiling renewal sealedLimit) :
    used < sealedLimit ∧ limit ≤ sealedLimit ∧ (sealedLimit = limit ∨ sealedLimit ≤ ceiling) := by
  cases h with
  | inl a =>
    obtain ⟨a1, _, a3⟩ := a
    exact ⟨by omega, by omega, Or.inl a3⟩
  | inr b =>
    obtain ⟨_, b2, b3, b4, b5⟩ := b
    exact ⟨by omega, by omega, Or.inr (by omega)⟩

/- The rows of prompt_charge_boundary_vectors. -/
example : chargeOk 3 4 6 0 4 = true := by decide
example : chargeOk 3 4 6 5 5 = false := by decide
example : chargeOk 3 4 6 0 5 = false := by decide
example : chargeOk 4 4 6 0 4 = false := by decide
example : chargeOk 4 4 6 4 4 = false := by decide
example : chargeOk 4 4 6 5 5 = true := by decide
example : chargeOk 4 4 6 6 6 = true := by decide
example : chargeOk 4 4 6 7 7 = false := by decide
example : chargeOk 5 4 6 5 5 = false := by decide
example : chargeOk 4 4 6 5 6 = false := by decide
example : chargeOk 18446744073709551615 4 6 6 6 = false := by decide

#print axioms admits_iff
#print axioms refused_entry_changes_nothing
#print axioms run_preserves_limits
#print axioms run_charges_exactly
#print axioms run_consumes_at_most_once
#print axioms charge_bounds

end PromptReceipt
