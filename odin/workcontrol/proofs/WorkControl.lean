-- Obligations of `noko work serve --write-once`
-- (docs/migration/noko-graphql-work-control.md, "Acceptance plan").
--
-- Scope: the decision logic of odin/workcontrol over arbitrary event lists.
-- (1) Every event list keeps
--   replies <= confirmed <= applies <= dispatches <= attempts <= 1.
-- (2) A dispatch consumes a live, fully matched grant at most once. An accepted
-- dispatch carries every binding, including the revision, and a second
-- dispatch is refused.
-- (3) A reply implies a dispatch and a confirmation of the same generation, so
-- success implies the exact confirmation.
-- (4) Retirement is terminal for reserve, dispatch, apply and reply.
-- This proves the decision logic only. Links to production are the native
-- tests and the Quint replay of odin/workcontrol. Every theorem has a complete
-- proof and adds no assumptions.

namespace WorkControl

structure St where
  attempts : Nat
  dispatches : Nat
  applies : Nat
  confirmed : Nat
  replies : Nat
  closed : Bool
  retired : Bool

/-- Every binding the host compares before the store is opened. -/
structure Match where
  live : Bool
  scope : Bool
  proof : Bool
  action : Bool
  version : Bool
  revision : Bool
  entry : Bool
  fresh : Bool

def Match.ok (m : Match) : Bool :=
  m.live && m.scope && m.proof && m.action && m.version && m.revision && m.entry && m.fresh

inductive Ev where
  | reserve (live : Bool)
  | dispatch (m : Match)
  | handoff (fresh : Bool)
  | settle (ok : Bool)
  | reply (fresh : Bool)
  | retire

def init : St := { attempts := 0, dispatches := 0, applies := 0, confirmed := 0, replies := 0, closed := false, retired := false }

def inv (s : St) : Prop :=
  s.replies ≤ s.confirmed ∧ s.confirmed ≤ s.applies ∧
  s.applies ≤ s.dispatches ∧ s.dispatches ≤ s.attempts ∧ s.attempts ≤ 1

/-- A refused event leaves the state unchanged. -/
def step (s : St) : Ev → St
  | .reserve live =>
    if live = true ∧ s.retired = false ∧ s.attempts = 0 then { s with attempts := 1 } else s
  | .dispatch m =>
    if m.ok = true ∧ s.retired = false ∧ s.attempts = 1 ∧ s.dispatches = 0
    then { s with dispatches := 1 } else s
  | .handoff fresh =>
    if fresh = true ∧ s.retired = false ∧ s.dispatches = 1 ∧ s.applies = 0
    then { s with applies := 1 } else s
  | .settle ok =>
    if s.dispatches = 1 ∧ s.closed = false ∧ (ok = false ∨ s.applies = 1)
    then { s with closed := true, confirmed := if ok = true then 1 else s.confirmed } else s
  | .reply fresh =>
    if fresh = true ∧ s.retired = false ∧ s.confirmed = 1 ∧ s.replies = 0
    then { s with replies := 1 } else s
  | .retire => { s with retired := true }

def run (s : St) (es : List Ev) : St := es.foldl step s

theorem init_inv : inv init := by
  unfold inv
  exact ⟨by decide, by decide, by decide, by decide, by decide⟩

theorem step_inv (s : St) (e : Ev) (h : inv s) : inv (step s e) := by
  unfold inv at h ⊢
  obtain ⟨h1, h2, h3, h4, h5⟩ := h
  cases e with
  | reserve live =>
    simp only [step]
    split
    · next c =>
      obtain ⟨c1, c2, c3⟩ := c
      dsimp only
      omega
    · exact ⟨h1, h2, h3, h4, h5⟩
  | dispatch m =>
    simp only [step]
    split
    · next c =>
      obtain ⟨c1, c2, c3, c4⟩ := c
      dsimp only
      omega
    · exact ⟨h1, h2, h3, h4, h5⟩
  | handoff fresh =>
    simp only [step]
    split
    · next c =>
      obtain ⟨c1, c2, c3, c4⟩ := c
      dsimp only
      omega
    · exact ⟨h1, h2, h3, h4, h5⟩
  | settle ok =>
    cases ok
    · simp only [step]
      split
      · next c =>
        obtain ⟨c1, c2, c3⟩ := c
        dsimp only
        try simp only [Bool.false_eq_true, ↓reduceIte]
        omega
      · exact ⟨h1, h2, h3, h4, h5⟩
    · simp only [step]
      split
      · next c =>
        obtain ⟨c1, c2, c3⟩ := c
        have ha : s.applies = 1 := by
          rcases c3 with c3 | c3
          · exact absurd c3 (by decide)
          · exact c3
        dsimp only
        try simp only [↓reduceIte]
        omega
      · exact ⟨h1, h2, h3, h4, h5⟩
  | reply fresh =>
    simp only [step]
    split
    · next c =>
      obtain ⟨c1, c2, c3, c4⟩ := c
      dsimp only
      omega
    · exact ⟨h1, h2, h3, h4, h5⟩
  | retire =>
    exact ⟨h1, h2, h3, h4, h5⟩

/-- The ordering invariant holds after every event list. -/
theorem run_inv (es : List Ev) : ∀ s, inv s → inv (run s es) := by
  induction es with
  | nil => intro s h; exact h
  | cons e rest ih =>
    intro s h
    exact ih (step s e) (step_inv s e h)

theorem run_init_inv (es : List Ev) : inv (run init es) :=
  run_inv es init init_inv

/-- At most one dispatch and one attempt, over arbitrary event lists. -/
theorem run_at_most_one (es : List Ev) :
    (run init es).dispatches ≤ 1 ∧ (run init es).attempts ≤ 1 := by
  have h := run_init_inv es
  unfold inv at h
  omega

/-- A reply implies a confirmation, an apply, a dispatch and an attempt. -/
theorem run_reply_implies_dispatch (es : List Ev) (h : (run init es).replies = 1) :
    (run init es).confirmed = 1 ∧ (run init es).applies = 1 ∧
    (run init es).dispatches = 1 ∧ (run init es).attempts = 1 := by
  have i := run_init_inv es
  unfold inv at i
  omega

/-- An accepted dispatch carries every binding, including the revision. -/
theorem dispatch_implies_full_match (s : St) (m : Match)
    (h : (step s (.dispatch m)).dispatches = 1) (z : s.dispatches = 0) : m.ok = true := by
  simp only [step] at h
  split at h
  · next c => exact c.1
  · omega

theorem match_requires_revision (m : Match) (h : m.ok = true) : m.revision = true := by
  unfold Match.ok at h
  simp only [Bool.and_eq_true] at h
  exact h.1.1.2

theorem match_requires_proof (m : Match) (h : m.ok = true) : m.proof = true := by
  unfold Match.ok at h
  simp only [Bool.and_eq_true] at h
  exact h.1.1.1.1.1.2

/-- A spent dispatch is never spent again. -/
theorem second_dispatch_refused (s : St) (m : Match) (h : s.dispatches = 1) :
    step s (.dispatch m) = s := by
  simp only [step]
  split
  · next c =>
    have := c.2.2.2
    exfalso
    omega
  · rfl

/-- A retired grant refuses every spending event. -/
theorem retired_refuses (s : St) (h : s.retired = true) :
    (∀ l, step s (.reserve l) = s) ∧ (∀ m, step s (.dispatch m) = s) ∧
    (∀ f, step s (.handoff f) = s) ∧ (∀ f, step s (.reply f) = s) := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · intro l; simp only [step]; split
    · next c =>
      have h2 := c.2.1
      rw [h] at h2
      exact absurd h2 (by decide)
    · rfl
  · intro m; simp only [step]; split
    · next c =>
      have h2 := c.2.1
      rw [h] at h2
      exact absurd h2 (by decide)
    · rfl
  · intro f; simp only [step]; split
    · next c =>
      have h2 := c.2.1
      rw [h] at h2
      exact absurd h2 (by decide)
    · rfl
  · intro f; simp only [step]; split
    · next c =>
      have h2 := c.2.1
      rw [h] at h2
      exact absurd h2 (by decide)
    · rfl

/-- Retirement is monotone over every event list. -/
theorem retired_stays (es : List Ev) : ∀ s, s.retired = true → (run s es).retired = true := by
  induction es with
  | nil => intro s h; exact h
  | cons e rest ih =>
    intro s h
    have key : (step s e).retired = true := by
      cases e with
      | reserve l => simp only [step]; split <;> exact h
      | dispatch m => simp only [step]; split <;> exact h
      | handoff f => simp only [step]; split <;> exact h
      | settle ok => simp only [step]; split <;> exact h
      | reply f => simp only [step]; split <;> exact h
      | retire => rfl
    exact ih (step s e) key

end WorkControl
