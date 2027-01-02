-- Request trace of the workflowSession read
-- (docs/migration/noko-graphql-session-snapshot.md).
--
-- A request carries the engine facts (subject, kind, field and argument), the
-- frozen authority facts and the local facts (confirmation, returned identity,
-- projection and live settlement). `step` admits at most one read per run.
-- Truthful engine and reader observations are assumptions that the native and
-- loopback gates test separately.

namespace GraphqlSessionSnapshot

def idOk (n : Nat) : Bool :=
  decide (1 ≤ n) && decide (n ≤ 18446744073709551615)

structure Req where
  subject : Bool
  session : Bool
  reservation : Bool
  owner : Bool
  root : Bool
  grant : Bool
  query : Bool
  field : Bool
  oneString : Bool
  arg : Nat
  confirmed : Bool
  returned : Nat
  projected : Bool
  settled : Bool

def admit (frozen : Nat) (r : Req) : Bool :=
  idOk frozen && r.subject && r.session && r.reservation && r.owner && r.root &&
    r.grant && r.query && r.field && r.oneString && decide (r.arg = frozen)

def release (frozen : Nat) (r : Req) : Bool :=
  r.confirmed && decide (r.returned = frozen) && r.projected && r.settled

structure St where
  reads : Nat
  published : Bool

def init : St := { reads := 0, published := false }

def step (frozen : Nat) (s : St) (r : Req) : St :=
  if admit frozen r = true ∧ s.reads < 1 then
    { reads := s.reads + 1, published := s.published || release frozen r }
  else s

def run (frozen : Nat) (s : St) : List Req → St
  | [] => s
  | r :: rs => run frozen (step frozen s r) rs

def inv (s : St) : Prop :=
  s.reads ≤ 1 ∧ (s.published = true → s.reads = 1)

theorem init_inv : inv init := by
  simp [inv, init]

theorem step_inv (f : Nat) (s : St) (r : Req) (h : inv s) : inv (step f s r) := by
  obtain ⟨h1, h2⟩ := h
  unfold step
  split
  · rename_i hc
    have hlt : s.reads < 1 := hc.2
    refine ⟨?_, ?_⟩
    · show s.reads + 1 ≤ 1
      omega
    · intro _
      show s.reads + 1 = 1
      omega
  · exact ⟨h1, h2⟩

theorem run_inv (f : Nat) (rs : List Req) : ∀ s, inv s → inv (run f s rs) := by
  induction rs with
  | nil => intro s h; exact h
  | cons r rs ih => intro s h; exact ih _ (step_inv f s r h)

-- Every request prefix makes at most one source call.
theorem prefix_at_most_one_read (f : Nat) (rs : List Req) : (run f init rs).reads ≤ 1 :=
  (run_inv f rs init init_inv).1

theorem publication_implies_read (f : Nat) (rs : List Req)
    (h : (run f init rs).published = true) : (run f init rs).reads = 1 :=
  (run_inv f rs init init_inv).2 h

-- A dispatch happens only with the exact grant.
theorem dispatch_needs_admission (f : Nat) (s : St) (r : Req)
    (h : (step f s r).reads ≠ s.reads) : admit f r = true := by
  unfold step at h
  split at h
  · rename_i hc
    exact hc.1
  · exact absurd rfl h

theorem admission_needs_exact_argument (f : Nat) (r : Req) (h : r.arg ≠ f) :
    admit f r = false := by
  unfold admit
  simp [h]

theorem admission_needs_grant (f : Nat) (r : Req) (h : r.grant = false) :
    admit f r = false := by
  unfold admit
  simp [h]

theorem denied_no_effect (f : Nat) (s : St) (r : Req) (h : admit f r = false) :
    step f s r = s := by
  unfold step
  split
  · rename_i hc
    rw [h] at hc
    exact Bool.noConfusion hc.1
  · rfl

theorem mismatch_releases_nothing (f : Nat) (r : Req) (h : r.returned ≠ f) :
    release f r = false := by
  unfold release
  simp [h]

theorem failed_settlement_releases_nothing (f : Nat) (r : Req) (h : r.settled = false) :
    release f r = false := by
  unfold release
  simp [h]

theorem no_release_no_publication (f : Nat) (r : Req) (h : release f r = false) :
    (step f init r).published = false := by
  unfold step
  split
  · show release f r = false
    exact h
  · rfl

-- A published trace contains a request that was admitted and fully released.
theorem published_has_release (f : Nat) (rs : List Req) :
    ∀ s, (run f s rs).published = true →
      s.published = true ∨ ∃ r ∈ rs, admit f r = true ∧ release f r = true := by
  induction rs with
  | nil => intro s h; exact Or.inl h
  | cons r rs ih =>
    intro s h
    cases ih (step f s r) h with
    | inr hx =>
      obtain ⟨x, hm, ha⟩ := hx
      exact Or.inr ⟨x, by simp [hm], ha⟩
    | inl hs =>
      unfold step at hs
      split at hs
      · rename_i hc
        have hor : (s.published || release f r) = true := hs
        cases hp : s.published with
        | true => exact Or.inl rfl
        | false =>
          rw [hp, Bool.false_or] at hor
          exact Or.inr ⟨r, by simp, hc.1, hor⟩
      · exact Or.inl hs

example : idOk 0 = false := by decide
example : idOk 1 = true := by decide
example : idOk 18446744073709551615 = true := by decide
example : idOk 18446744073709551616 = false := by decide

end GraphqlSessionSnapshot
