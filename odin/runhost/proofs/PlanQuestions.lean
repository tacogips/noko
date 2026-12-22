-- Typed boolean question admission and pin decision
-- (docs/migration/noko-plan-questions.md, "Proof and integration").
--
-- Scope:
--   1. The compiler is chosen from the source form and binding version only.
--      A diagnostic never selects a second compiler.
--   2. An accepted typed question implies strict success, the required
--      boolean shape, agent permission, a Plan_1 binding and equality of both
--      committed digests.
--   3. Strict refusal cannot select the older compiler.
--   4. Changing either digest alone disables reopen.
--   5. Witnesses keep the statements nonvacuous.
--
-- This proves decision logic only. Parsing, hashing, persistence and memory
-- have native and process tests. There are no axioms or placeholders.

namespace PlanQuestions

inductive Form where
  | typed
  | oldWait
  | other
deriving DecidableEq

inductive Version where
  | create
  | legacy
  | plan1
deriving DecidableEq

structure Digest where
  rev : Nat
  inst : Nat
deriving DecidableEq

structure Req where
  form : Form
  version : Version
  strictOk : Bool
  shapeOk : Bool
  permitted : Bool
  oldOk : Bool
  pin : Digest
  live : Digest

inductive Mode where
  | refused
  | strict (question : Bool)
  | oldWait
deriving DecidableEq

/-- Strict admission of one captured source. -/
def strict (r : Req) (question : Bool) : Mode :=
  if r.strictOk && (!question || (r.shapeOk && r.permitted)) then
    if question && r.version = .legacy then .refused
    else if r.version = .plan1 ∧ r.pin ≠ r.live then .refused
    else .strict question
  else .refused

/-- The single decision for one captured source. -/
def decide' (r : Req) : Mode :=
  match r.form with
  | .typed => strict r true
  | .other => strict r false
  | .oldWait =>
    if r.version = .plan1 then .refused
    else if r.oldOk && r.permitted then .oldWait else .refused

/-- Versions a created run is published under. -/
def published : Mode → Option Version
  | .refused => none
  | .strict _ => some .plan1
  | .oldWait => some .legacy

theorem strict_question (r : Req) (q b : Bool) (h : strict r q = .strict b) :
    q = b ∧ r.strictOk = true ∧ (q = true → r.shapeOk = true ∧ r.permitted = true ∧ r.version ≠ .legacy) ∧
    (r.version = .plan1 → r.pin = r.live) := by
  unfold strict at h
  split at h
  next hok =>
    split at h
    next => cases h
    next hleg =>
      split at h
      next => cases h
      next hpin =>
        cases h
        simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hok
        refine ⟨rfl, hok.1, ?_, ?_⟩
        · intro hq
          subst hq
          cases hok.2 with
          | inl hf => cases hf
          | inr hs =>
            refine ⟨hs.1, hs.2, ?_⟩
            intro hv
            apply hleg
            simp [hv]
        · intro hv
          exact Classical.byContradiction fun hne => hpin ⟨hv, hne⟩
  next => cases h

/-- The main invariant. -/
theorem accepted_typed_question (r : Req) (h : decide' r = .strict true) :
    r.form = .typed ∧ r.strictOk = true ∧ r.shapeOk = true ∧ r.permitted = true ∧
    r.version ≠ .legacy ∧ published (decide' r) = some .plan1 ∧
    (r.version = .plan1 → r.pin.rev = r.live.rev ∧ r.pin.inst = r.live.inst) := by
  have hp : published (decide' r) = some .plan1 := by rw [h]; rfl
  unfold decide' at h
  split at h
  next hf =>
    obtain ⟨_, hok, hshape, hpin⟩ := strict_question r true true h
    obtain ⟨a, b, c⟩ := hshape rfl
    refine ⟨hf, hok, a, b, c, hp, ?_⟩
    intro hv
    rw [hpin hv]
    exact ⟨rfl, rfl⟩
  next =>
    have := (strict_question r false true h).1
    cases this
  next =>
    split at h
    next => cases h
    next => split at h <;> cases h

theorem strict_never_old (r : Req) (q : Bool) : strict r q ≠ .oldWait := by
  unfold strict
  split
  · split
    · intro h; cases h
    · split
      · intro h; cases h
      · intro h; cases h
  · intro h; cases h

/-- Strict refusal cannot select the older compiler. -/
theorem old_only_by_form (r : Req) (h : decide' r = .oldWait) :
    r.form = .oldWait ∧ r.version ≠ .plan1 ∧ r.permitted = true := by
  unfold decide' at h
  split at h
  next => exact absurd h (strict_never_old r true)
  next => exact absurd h (strict_never_old r false)
  next hf =>
    split at h
    next => cases h
    next hv =>
      split at h
      next hok =>
        simp only [Bool.and_eq_true] at hok
        exact ⟨hf, hv, hok.2⟩
      next => cases h

/-- Changing either digest alone disables a Plan_1 reopen. -/
theorem changed_pin_refused (r : Req) (hv : r.version = .plan1)
    (h : r.pin.rev ≠ r.live.rev ∨ r.pin.inst ≠ r.live.inst) : decide' r = .refused := by
  have hne : r.pin ≠ r.live := by
    intro e
    rw [e] at h
    cases h with
    | inl a => exact a rfl
    | inr b => exact b rfl
  have s : ∀ q, strict r q = .refused := by
    intro q
    unfold strict
    split
    · split
      · rfl
      · split
        · rfl
        next hn => exact absurd ⟨hv, hne⟩ hn
    · rfl
  unfold decide'
  split
  · exact s true
  · exact s false
  · split
    · rfl
    next hn => exact absurd hv hn

def base : Req :=
  { form := .typed, version := .create, strictOk := true, shapeOk := true,
    permitted := true, oldOk := true, pin := ⟨1, 2⟩, live := ⟨1, 2⟩ }

theorem typed_reachable : decide' base = .strict true := by decide
theorem typed_reopen_reachable : decide' { base with version := .plan1 } = .strict true := by decide
theorem old_reachable : decide' { base with form := .oldWait } = .oldWait := by decide
theorem legacy_typed_refused : decide' { base with version := .legacy } = .refused := by decide
theorem refusal_does_not_fall_back : decide' { base with strictOk := false } = .refused := by decide
theorem downgrade_refused : decide' { base with shapeOk := false } = .refused := by decide

end PlanQuestions
