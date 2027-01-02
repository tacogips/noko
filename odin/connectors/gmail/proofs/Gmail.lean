-- Proofs for the page transition of `odin/connectors/gmail`:
--   1. A valid, authorized commit with a fresh cursor yields exactly the union
--      by message key of the old rows and the page, and advances the
--      generation exactly once.
--   2. Every refusal returns no state, so rows, head and generation stay.
--      The stale guard, the cycle guard, authority, cancellation and
--      completion each refuse. `stale_refused` names the stale guard.
--   3. By induction over any sequence of steps the head never repeats a
--      consumed cursor, the generation never drops and rows never shrink.
-- Rows and consumed cursors are sets (characteristic functions), so uniqueness
-- by key holds by construction. This proves the model of the decision only.
-- The Quint replay compares the Odin code with the same model. No holes, no
-- new axioms.

namespace Gmail

structure St where
  rows : Nat → Bool
  gen : Nat
  head : Nat
  done : Bool
  hist : Nat → Bool

structure Pg where
  gen : Nat
  cur : Nat
  ids : List Nat
  next : Nat

def addAll (rows : Nat → Bool) (ids : List Nat) : Nat → Bool :=
  fun x => rows x || ids.contains x

def setTo (f : Nat → Bool) (k : Nat) : Nat → Bool :=
  fun x => f x || decide (x = k)

def commitState (s : St) (p : Pg) : St :=
  { rows := addAll s.rows p.ids, gen := s.gen + 1, head := p.next,
    done := decide (p.next = 0), hist := if p.cur = 0 then s.hist else setTo s.hist p.cur }

def step (s : St) (auth cancel : Bool) (p : Pg) : Option St :=
  if auth = false then none
  else if cancel = true then none
  else if s.done = true then none
  else if p.gen ≠ s.gen ∨ p.cur ≠ s.head then none
  else if p.next ≠ 0 ∧ (p.next = p.cur ∨ s.hist p.next = true) then none
  else some (commitState s p)

def applyStep (s : St) (auth cancel : Bool) (p : Pg) : St :=
  (step s auth cancel p).getD s

/-! ## Refusals -/

theorem stale_refused (s : St) (p : Pg) (h : s.done = false) (hs : p.gen ≠ s.gen) :
    step s true false p = none := by
  simp [step, h, hs]

theorem denied_refused (s : St) (c : Bool) (p : Pg) : step s false c p = none := by
  simp [step]

theorem cancelled_refused (s : St) (p : Pg) : step s true true p = none := by
  simp [step]

theorem complete_refused (s : St) (a c : Bool) (p : Pg) (h : s.done = true) :
    step s a c p = none := by
  cases a <;> cases c <;> simp [step, h]

theorem refusal_preserves (s : St) (a c : Bool) (p : Pg) (h : step s a c p = none) :
    applyStep s a c p = s := by
  simp [applyStep, h]

/-! ## The commit -/

theorem step_some (s t : St) (a c : Bool) (p : Pg) (h : step s a c p = some t) :
    a = true ∧ c = false ∧ s.done = false ∧ p.gen = s.gen ∧ p.cur = s.head ∧
    (p.next = 0 ∨ (p.next ≠ p.cur ∧ s.hist p.next = false)) ∧ t = commitState s p := by
  unfold step at h
  split at h
  · cases h
  · rename_i h1
    split at h
    · cases h
    · rename_i h2
      split at h
      · cases h
      · rename_i h3
        split at h
        · cases h
        · rename_i h4
          split at h
          · cases h
          · rename_i h5
            have hs : commitState s p = t := Option.some.inj h
            have hg : p.gen = s.gen := by
              by_cases e : p.gen = s.gen
              · exact e
              · exact absurd (Or.inl e) h4
            have hc : p.cur = s.head := by
              by_cases e : p.cur = s.head
              · exact e
              · exact absurd (Or.inr e) h4
            refine ⟨?_, ?_, ?_, hg, hc, ?_, hs.symm⟩
            · simpa using h1
            · simpa using h2
            · simpa using h3
            · by_cases hz : p.next = 0
              · exact Or.inl hz
              · right
                have hn : ¬ (p.next = p.cur ∨ s.hist p.next = true) := fun hh => h5 ⟨hz, hh⟩
                refine ⟨fun e => hn (Or.inl e), ?_⟩
                cases hb : s.hist p.next
                · rfl
                · exact absurd (Or.inr hb) hn

theorem commit_rows_exact (s t : St) (a c : Bool) (p : Pg) (h : step s a c p = some t) :
    ∀ x, t.rows x = (s.rows x || p.ids.contains x) := by
  obtain ⟨_, _, _, _, _, _, ht⟩ := step_some s t a c p h
  subst ht
  intro x
  rfl

theorem commit_gen_once (s t : St) (a c : Bool) (p : Pg) (h : step s a c p = some t) :
    t.gen = s.gen + 1 := by
  obtain ⟨_, _, _, _, _, _, ht⟩ := step_some s t a c p h
  subst ht
  rfl

theorem commit_not_cycle (s t : St) (a c : Bool) (p : Pg) (h : step s a c p = some t) :
    p.next = 0 ∨ (p.next ≠ p.cur ∧ s.hist p.next = false) := by
  obtain ⟨_, _, _, _, _, hg, _⟩ := step_some s t a c p h
  exact hg

/-! ## Induction over steps -/

def Inv (s : St) : Prop := s.head = 0 ∨ s.hist s.head = false

theorem step_inv (s t : St) (a c : Bool) (p : Pg) (h : step s a c p = some t) : Inv t := by
  obtain ⟨_, _, _, _, _, hg, ht⟩ := step_some s t a c p h
  subst ht
  unfold Inv
  show p.next = 0 ∨ (if p.cur = 0 then s.hist else setTo s.hist p.cur) p.next = false
  rcases hg with hz | ⟨hne, hh⟩
  · exact Or.inl hz
  · right
    by_cases hc : p.cur = 0
    · simp [hc, hh]
    · simp [hc, setTo, hh, hne]

theorem applyStep_inv (s : St) (a c : Bool) (p : Pg) (hi : Inv s) : Inv (applyStep s a c p) := by
  unfold applyStep
  cases hs : step s a c p with
  | none => exact hi
  | some t => exact step_inv s t a c p hs

theorem applyStep_gen (s : St) (a c : Bool) (p : Pg) :
    (applyStep s a c p).gen = s.gen ∨ (applyStep s a c p).gen = s.gen + 1 := by
  unfold applyStep
  cases hs : step s a c p with
  | none => exact Or.inl rfl
  | some t => exact Or.inr (commit_gen_once s t a c p hs)

theorem applyStep_rows_mono (s : St) (a c : Bool) (p : Pg) (x : Nat) (hx : s.rows x = true) :
    (applyStep s a c p).rows x = true := by
  unfold applyStep
  cases hs : step s a c p with
  | none => exact hx
  | some t =>
    have e := commit_rows_exact s t a c p hs x
    show t.rows x = true
    rw [e, hx]
    rfl

def run : St → List (Bool × Bool × Pg) → St
  | s, [] => s
  | s, x :: xs => run (applyStep s x.1 x.2.1 x.2.2) xs

theorem run_inv (xs : List (Bool × Bool × Pg)) : ∀ s, Inv s → Inv (run s xs) := by
  induction xs with
  | nil => intro s hs; exact hs
  | cons x xs ih => intro s hs; exact ih _ (applyStep_inv s x.1 x.2.1 x.2.2 hs)

theorem run_gen_mono (xs : List (Bool × Bool × Pg)) : ∀ s, s.gen ≤ (run s xs).gen := by
  induction xs with
  | nil => intro s; exact Nat.le_refl _
  | cons x xs ih =>
    intro s
    have h1 := ih (applyStep s x.1 x.2.1 x.2.2)
    have h2 := applyStep_gen s x.1 x.2.1 x.2.2
    show s.gen ≤ (run (applyStep s x.1 x.2.1 x.2.2) xs).gen
    omega

theorem run_rows_mono (xs : List (Bool × Bool × Pg)) :
    ∀ s x, s.rows x = true → (run s xs).rows x = true := by
  induction xs with
  | nil => intro s x hx; exact hx
  | cons y ys ih => intro s x hx; exact ih _ x (applyStep_rows_mono s y.1 y.2.1 y.2.2 x hx)

end Gmail
