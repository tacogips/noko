-- Dispatch obligations of the local GraphQL document entrypoint
-- (docs/migration/noko-graphql-document.md).
--
-- Scope: the pure decisions around one call. The grant, the exact operation
-- selection, admission against the profile and the private principal, and the
-- one attempt. Parsing, file and store I/O and the truth of a receipt are
-- native test obligations and are not modelled. No `sorry`, no admits, no
-- added axioms.

namespace Graphdoc

inductive Profile where
  | file
  | runtime
  deriving DecidableEq

/-- Exactly one grant: a file alone, or a session together with its store. -/
def grant : Bool → Bool → Bool → Option Profile
  | true, false, false => some .file
  | false, true, true => some .runtime
  | _, _, _ => none

theorem grant_file :
    ∀ f r s : Bool, grant f r s = some .file → f = true ∧ r = false ∧ s = false := by
  decide

theorem grant_runtime :
    ∀ f r s : Bool, grant f r s = some .runtime → f = false ∧ r = true ∧ s = true := by
  decide

/-- Operation names are opaque identifiers. Without a name the document must
hold exactly one operation. With a name the match is exact. -/
def selectOp (names : List Nat) : Option Nat → Option Nat
  | none =>
    match names with
    | [n] => some n
    | _ => none
  | some w => if w ∈ names then some w else none

theorem select_named (names : List Nat) (w r : Nat) (h : selectOp names (some w) = some r) :
    r = w ∧ w ∈ names := by
  by_cases hm : w ∈ names
  · simp [selectOp, hm] at h
    exact ⟨h.symm, hm⟩
  · simp [selectOp, hm] at h

theorem select_unnamed (names : List Nat) (r : Nat) (h : selectOp names none = some r) :
    names = [r] := by
  cases names with
  | nil => simp [selectOp] at h
  | cons n rest =>
    cases rest with
    | nil =>
      simp [selectOp] at h
      rw [h]
    | cons m more => simp [selectOp] at h

structure Call where
  grant : Option Profile
  spent : Bool
  reads : Nat

structure Request where
  principal : Bool
  profile : Profile
  names : List Nat
  wanted : Option Nat

def openCall (f r s : Bool) : Call := { grant := grant f r s, spent := false, reads := 0 }

def admit (c : Call) (q : Request) : Bool :=
  decide (c.grant = some q.profile) && q.principal && (selectOp q.names q.wanted).isSome

/-- One attempt: it is spent whether or not it is admitted. -/
def submit (c : Call) (q : Request) : Call :=
  { c with spent := true, reads := c.reads + (if !c.spent && admit c q then 1 else 0) }

def finish (c : Call) : Call := { c with spent := true }

inductive Reachable : Call → Prop where
  | opened (f r s : Bool) : Reachable (openCall f r s)
  | submitted (c : Call) (q : Request) : Reachable c → Reachable (submit c q)
  | finished (c : Call) : Reachable c → Reachable (finish c)

theorem admit_sound (c : Call) (q : Request) (h : admit c q = true) :
    c.grant = some q.profile ∧ q.principal = true ∧ (selectOp q.names q.wanted).isSome = true := by
  unfold admit at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1, h.1.2, h.2⟩

theorem refusal_adds_no_read (c : Call) (q : Request) (h : admit c q = false) :
    (submit c q).reads = c.reads := by
  simp [submit, h]

theorem spent_adds_no_read (c : Call) (q : Request) (h : c.spent = true) :
    (submit c q).reads = c.reads := by
  simp [submit, h]

/-- Every dispatch had an unspent call and was admitted: a valid grant of the
matching profile, the private principal and an exact selection. -/
theorem dispatch_sound (c : Call) (q : Request) (h : c.reads < (submit c q).reads) :
    c.spent = false ∧ c.grant = some q.profile ∧ q.principal = true ∧
      (selectOp q.names q.wanted).isSome = true := by
  cases hs : c.spent with
  | true =>
    rw [spent_adds_no_read c q hs] at h
    exact absurd h (Nat.lt_irrefl _)
  | false =>
    cases ha : admit c q with
    | false =>
      rw [refusal_adds_no_read c q ha] at h
      exact absurd h (Nat.lt_irrefl _)
    | true => exact ⟨rfl, admit_sound c q ha⟩

def Safe (c : Call) : Prop :=
  c.reads ≤ 1 ∧ (c.spent = false → c.reads = 0) ∧ (0 < c.reads → c.grant.isSome = true)

theorem reachable_safe (c : Call) (h : Reachable c) : Safe c := by
  induction h with
  | opened f r s => exact ⟨Nat.zero_le 1, fun _ => rfl, fun hp => absurd hp (Nat.lt_irrefl 0)⟩
  | finished c _ ih => exact ⟨ih.1, fun hf => (Bool.noConfusion hf), ih.2.2⟩
  | submitted c q _ ih =>
    obtain ⟨bound, fresh, granted⟩ := ih
    refine ⟨?_, fun hf => (Bool.noConfusion hf), ?_⟩
    · cases hs : c.spent with
      | true =>
        rw [spent_adds_no_read c q hs]
        exact bound
      | false =>
        cases ha : admit c q with
        | false =>
          rw [refusal_adds_no_read c q ha]
          exact bound
        | true =>
          have one : (submit c q).reads = 1 := by simp [submit, hs, ha, fresh hs]
          rw [one]
          exact Nat.le_refl 1
    · intro hp
      cases ha : admit c q with
      | false =>
        rw [refusal_adds_no_read c q ha] at hp
        exact granted hp
      | true =>
        show c.grant.isSome = true
        rw [(admit_sound c q ha).1]
        rfl

theorem read_bound (c : Call) (h : Reachable c) : c.reads ≤ 1 :=
  (reachable_safe c h).1

-- Concrete positive and negative evaluations.
example : grant true false false = some .file := by decide
example : grant false true true = some .runtime := by decide
example : grant true true true = none := by decide
example : grant false true false = none := by decide
example : selectOp [1, 2] (some 2) = some 2 := by decide
example : selectOp [1] (some 2) = none := by decide
example : selectOp [1, 2] none = none := by decide
example : (submit (openCall false true true) ⟨true, .runtime, [1], none⟩).reads = 1 := by decide
example : (submit (openCall false true true) ⟨false, .runtime, [1], none⟩).reads = 0 := by decide
example : (submit (openCall false true true) ⟨true, .file, [1], none⟩).reads = 0 := by decide
example : (submit (submit (openCall true false false) ⟨true, .file, [1], none⟩)
    ⟨true, .file, [1], none⟩).reads = 1 := by decide

end Graphdoc

#print axioms Graphdoc.grant_file
#print axioms Graphdoc.grant_runtime
#print axioms Graphdoc.select_named
#print axioms Graphdoc.select_unnamed
#print axioms Graphdoc.dispatch_sound
#print axioms Graphdoc.refusal_adds_no_read
#print axioms Graphdoc.read_bound
