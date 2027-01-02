-- Request trace of the sessionModels field (docs/migration/noko-graphql-models.md).
--
-- A request carries the engine facts (identity, principal, kind, field and
-- argument shape) and the local facts (read success and projection). `step`
-- admits at most one read per run. Engine preflight and the inspect snapshot
-- are assumptions that the Odin and loopback gates test separately.

namespace GraphqlModels

structure Req where
  identityOk : Bool
  principalOk : Bool
  isQuery : Bool
  fieldOk : Bool
  noArgs : Bool
  readOk : Bool
  projected : Bool

def admit (r : Req) : Bool :=
  r.identityOk && r.principalOk && r.isQuery && r.fieldOk && r.noArgs

structure St where
  reads : Nat
  published : Bool
  closed : Bool

def init : St := { reads := 0, published := false, closed := false }

-- A refused request closes the attempt and never reads. An admitted first
-- request reads once and publishes only after a successful read and projection.
-- A closed attempt or a second dispatch leaves the state unchanged.
def step (s : St) (r : Req) : St :=
  if s.closed = true ∨ 1 ≤ s.reads then s
  else if admit r = true then
    { reads := s.reads + 1, published := r.readOk && r.projected, closed := true }
  else { s with closed := true }

def run (s : St) : List Req → St
  | [] => s
  | r :: rs => run (step s r) rs

def inv (s : St) : Prop :=
  s.reads ≤ 1 ∧ (s.published = true → s.reads = 1) ∧ (1 ≤ s.reads → s.closed = true)

theorem init_inv : inv init := by
  simp [inv, init]

theorem step_closed (s : St) (r : Req) (hc : s.closed = true ∨ 1 ≤ s.reads) :
    step s r = s := by
  simp only [step, hc, ↓reduceIte]

theorem step_inv (s : St) (r : Req) (h : inv s) : inv (step s r) := by
  obtain ⟨h1, h2, h3⟩ := h
  by_cases hc : (s.closed = true ∨ 1 ≤ s.reads)
  · rw [step_closed s r hc]
    exact ⟨h1, h2, h3⟩
  · have hn := not_or.mp hc
    have hn1 : ¬ s.closed = true := hn.1
    have hn2 : ¬ 1 ≤ s.reads := hn.2
    by_cases ha : admit r = true
    · have e : step s r =
          { reads := s.reads + 1, published := r.readOk && r.projected, closed := true } := by
        simp only [step, hc, ha, ↓reduceIte]
      rw [e]
      refine ⟨?_, ?_, ?_⟩
      · show s.reads + 1 ≤ 1
        omega
      · intro _
        show s.reads + 1 = 1
        omega
      · intro _
        rfl
    · have ha' : admit r = false := by
        cases hv : admit r
        · rfl
        · exact absurd hv ha
      have e : step s r = { s with closed := true } := by
        simp only [step, hc, ha', Bool.false_eq_true, ↓reduceIte]
      rw [e]
      exact ⟨h1, h2, fun _ => rfl⟩

theorem run_inv (rs : List Req) : ∀ s, inv s → inv (run s rs) := by
  induction rs with
  | nil => intro s h; exact h
  | cons r rs ih => intro s h; exact ih _ (step_inv s r h)

-- Every trace keeps at most one read, and a publication implies that read.
theorem trace_at_most_one_read (rs : List Req) : (run init rs).reads ≤ 1 :=
  (run_inv rs init init_inv).1

theorem trace_publish_implies_read (rs : List Req) (h : (run init rs).published = true) :
    (run init rs).reads = 1 :=
  (run_inv rs init init_inv).2.1 h

-- A refused request never reads.
theorem refused_no_read (s : St) (r : Req) (h : admit r = false) : (step s r).reads = s.reads := by
  by_cases hc : (s.closed = true ∨ 1 ≤ s.reads)
  · rw [step_closed s r hc]
  · have hn := not_or.mp hc
    have hn1 : ¬ s.closed = true := hn.1
    have hn2 : ¬ 1 ≤ s.reads := hn.2
    simp only [step, hc, h, Bool.false_eq_true, ↓reduceIte]

-- A closed attempt, such as one after a refusal or a settled read, is absorbing.
theorem closed_no_effect (s : St) (r : Req) (h : s.closed = true) : step s r = s :=
  step_closed s r (Or.inl h)

-- Once closed, no later request can publish or change publication.
theorem closed_stays_unpublished (s : St) (rs : List Req) (h : s.closed = true) :
    (run s rs).published = s.published := by
  induction rs generalizing s with
  | nil => rfl
  | cons r rs ih =>
    simp only [run]
    rw [closed_no_effect s r h]
    exact ih s h

-- A failed read or projection never publishes from the initial state.
theorem failed_read_no_publication (r : Req) (h : r.readOk = false) :
    (step init r).published = false := by
  by_cases ha : admit r = true
  · simp [step, init, ha, h]
  · simp [step, init, ha]

theorem failed_projection_no_publication (r : Req) (h : r.projected = false) :
    (step init r).published = false := by
  by_cases ha : admit r = true
  · simp [step, init, ha, h]
  · simp [step, init, ha]

-- A foreign identity is refused.
theorem foreign_identity_refused (r : Req) (h : r.identityOk = false) : admit r = false := by
  simp [admit, h]

-- Boundary vectors against the native decision.
example : admit { identityOk := true, principalOk := true, isQuery := true, fieldOk := true, noArgs := true, readOk := true, projected := true } = true := by decide
example : admit { identityOk := false, principalOk := true, isQuery := true, fieldOk := true, noArgs := true, readOk := true, projected := true } = false := by decide
example : admit { identityOk := true, principalOk := true, isQuery := true, fieldOk := true, noArgs := false, readOk := true, projected := true } = false := by decide
example : admit { identityOk := true, principalOk := true, isQuery := false, fieldOk := true, noArgs := true, readOk := true, projected := true } = false := by decide

end GraphqlModels
