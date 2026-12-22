-- Request trace of the read-only session view fields
-- (docs/migration/noko-graphql-session-views.md).
--
-- A request carries the engine facts (grant, field, principal, tuple, kind and
-- arguments) and the local facts (typed confirmation, projection and live
-- settlement). `step` admits at most one read per run. Engine preflight and
-- the typed snapshot reader are assumptions that the Odin and loopback gates
-- test separately.

namespace GraphqlSessionViews

-- Grant 1 family, 2 result, 3 progress. Each grant owns exactly one field.
def fieldOf : Nat → Nat
  | 1 => 11
  | 2 => 12
  | 3 => 13
  | _ => 0

def idOk (n : Nat) : Bool :=
  decide (1 ≤ n) && decide (n ≤ 18446744073709551615)

structure Req where
  grant : Nat
  field : Nat
  id : Nat
  principalOk : Bool
  tupleOk : Bool
  isQuery : Bool
  argsEmpty : Bool
  confirmed : Bool
  projected : Bool
  settled : Bool

def admit (r : Req) : Bool :=
  decide (1 ≤ r.grant) && decide (r.grant ≤ 3) && idOk r.id && r.principalOk &&
    r.tupleOk && r.isQuery && r.argsEmpty && decide (r.field = fieldOf r.grant)

structure St where
  reads : Nat
  viewed : Bool
  refused : Bool

def init : St := { reads := 0, viewed := false, refused := false }

-- A denied request or a second dispatch leaves the state unchanged. An admitted
-- first request reads once. A view needs a confirmed code, a complete
-- projection and a successful settlement. A refusal publishes only a code.
def step (s : St) (r : Req) : St :=
  if admit r = true ∧ s.reads < 1 then
    { reads := s.reads + 1,
      viewed := s.viewed || (r.confirmed && r.projected && r.settled),
      refused := s.refused || (!r.confirmed && r.projected && r.settled) }
  else s

def run (s : St) : List Req → St
  | [] => s
  | r :: rs => run (step s r) rs

def inv (s : St) : Prop :=
  s.reads ≤ 1 ∧ (s.viewed = true → s.reads = 1) ∧ (s.refused = true → s.reads = 1)

theorem init_inv : inv init := by
  simp [inv, init]

theorem step_inv (s : St) (r : Req) (h : inv s) : inv (step s r) := by
  obtain ⟨h1, h2, h3⟩ := h
  unfold step
  split
  · rename_i hc
    have hlt : s.reads < 1 := hc.2
    refine ⟨?_, ?_, ?_⟩
    · show s.reads + 1 ≤ 1
      omega
    · intro _
      show s.reads + 1 = 1
      omega
    · intro _
      show s.reads + 1 = 1
      omega
  · exact ⟨h1, h2, h3⟩

-- Every trace keeps at most one read, and a view or refusal implies that read.
theorem run_inv (rs : List Req) : ∀ s, inv s → inv (run s rs) := by
  induction rs with
  | nil => intro s h; exact h
  | cons r rs ih => intro s h; exact ih _ (step_inv s r h)

theorem trace_at_most_one_read (rs : List Req) : (run init rs).reads ≤ 1 :=
  (run_inv rs init init_inv).1

theorem trace_view_implies_read (rs : List Req) (h : (run init rs).viewed = true) :
    (run init rs).reads = 1 :=
  (run_inv rs init init_inv).2.1 h

theorem trace_refusal_implies_read (rs : List Req) (h : (run init rs).refused = true) :
    (run init rs).reads = 1 :=
  (run_inv rs init init_inv).2.2 h

-- Denial or a second dispatch changes nothing.
theorem denied_no_effect (s : St) (r : Req) (h : admit r = false) : step s r = s := by
  unfold step
  split
  · rename_i hc
    rw [h] at hc
    exact Bool.noConfusion hc.1
  · rfl

theorem second_dispatch_no_effect (s : St) (r : Req) (h : 1 ≤ s.reads) : step s r = s := by
  unfold step
  split
  · rename_i hc
    exact absurd hc.2 (by omega)
  · rfl

-- Exact grant agreement. A field that is not the granted one is denied, and
-- so is a request without a grant, so it changes nothing.
theorem foreign_field_denied (r : Req) (h : r.field ≠ fieldOf r.grant) : admit r = false := by
  unfold admit
  simp [h]

theorem foreign_field_no_effect (s : St) (r : Req) (h : r.field ≠ fieldOf r.grant) :
    step s r = s :=
  denied_no_effect s r (foreign_field_denied r h)

theorem foreign_principal_no_effect (s : St) (r : Req) (h : r.principalOk = false) :
    step s r = s := by
  apply denied_no_effect
  unfold admit
  simp [h]

-- A failed settlement, an unconfirmed code or a failed projection never
-- publishes a view from the initial state.
theorem failed_settlement_no_view (r : Req) (h : r.settled = false) :
    (step init r).viewed = false := by
  unfold step init
  split
  · simp [h]
  · rfl

theorem refusal_no_view (r : Req) (h : r.confirmed = false) :
    (step init r).viewed = false := by
  unfold step init
  split
  · simp [h]
  · rfl

theorem failed_projection_no_view (r : Req) (h : r.projected = false) :
    (step init r).viewed = false := by
  unfold step init
  split
  · simp [h]
  · rfl

-- Boundary vectors against the native decisions, including the zero and
-- maximum run IDs.
example : idOk 0 = false := by decide
example : idOk 1 = true := by decide
example : idOk 18446744073709551615 = true := by decide
example : idOk 18446744073709551616 = false := by decide
example : fieldOf 1 = 11 := by decide
example : fieldOf 2 = 12 := by decide
example : fieldOf 3 = 13 := by decide
example : fieldOf 0 = 0 := by decide
example : fieldOf 4 = 0 := by decide

end GraphqlSessionViews
