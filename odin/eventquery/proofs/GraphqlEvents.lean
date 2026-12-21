-- Request trace of the sessionEvents field (docs/migration/noko-graphql-events.md).
--
-- A request carries the engine facts (principal, kind, field, coerced bounds)
-- and the local facts (confirmation and projection). `step` admits at most one
-- read per run. Engine preflight and local confirmation are assumptions that
-- the Odin and loopback gates test separately.

namespace GraphqlEvents

structure Req where
  principalOk : Bool
  isQuery : Bool
  fieldOk : Bool
  after : Int
  limit : Int
  confirmed : Bool
  projected : Bool

def boundsOk (after limit : Int) : Bool :=
  decide (0 ≤ after) && decide (after ≤ 4096) && decide (1 ≤ limit) && decide (limit ≤ 64)

def admit (r : Req) : Bool :=
  r.principalOk && r.isQuery && r.fieldOk && boundsOk r.after r.limit

structure St where
  reads : Nat
  published : Bool

def init : St := { reads := 0, published := false }

-- A denied request or a second dispatch leaves the state unchanged. An admitted
-- first request reads once and publishes only after confirmation and projection.
def step (s : St) (r : Req) : St :=
  if admit r = true ∧ s.reads < 1 then
    { reads := s.reads + 1, published := s.published || (r.confirmed && r.projected) }
  else s

def run (s : St) : List Req → St
  | [] => s
  | r :: rs => run (step s r) rs

def inv (s : St) : Prop := s.reads ≤ 1 ∧ (s.published = true → s.reads = 1)

theorem init_inv : inv init := by
  simp [inv, init]

theorem step_inv (s : St) (r : Req) (h : inv s) : inv (step s r) := by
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

-- Every trace keeps at most one read, and a publication implies that read.
theorem run_inv (rs : List Req) : ∀ s, inv s → inv (run s rs) := by
  induction rs with
  | nil => intro s h; exact h
  | cons r rs ih => intro s h; exact ih _ (step_inv s r h)

theorem trace_at_most_one_read (rs : List Req) : (run init rs).reads ≤ 1 :=
  (run_inv rs init init_inv).1

theorem trace_publish_implies_read (rs : List Req) (h : (run init rs).published = true) :
    (run init rs).reads = 1 :=
  (run_inv rs init init_inv).2 h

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

-- A failed confirmation or projection never publishes from the initial state.
theorem failed_confirmation_no_page (r : Req) (h : r.confirmed = false) :
    (step init r).published = false := by
  unfold step init
  split
  · simp [h]
  · rfl

theorem failed_projection_no_page (r : Req) (h : r.projected = false) :
    (step init r).published = false := by
  unfold step init
  split
  · simp [h]
  · rfl

-- Boundary vectors against the native decisions.
example : boundsOk 0 1 = true := by decide
example : boundsOk 4096 64 = true := by decide
example : boundsOk 4097 1 = false := by decide
example : boundsOk (-1) 1 = false := by decide
example : boundsOk 0 0 = false := by decide
example : boundsOk 0 65 = false := by decide

end GraphqlEvents
