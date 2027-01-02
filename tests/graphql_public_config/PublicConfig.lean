/-! The separately granted writes of the public GraphQL mount.

`step` is one write decision of an attempt, as `graphql_authority_allows`
followed by `graphql_write` in odin/localweb. Scopes are 0 read, 1 operate and
2 admin. Fields are numbered. The facts are supplied by native code, whose
truth the native tests establish. -/
namespace PublicConfig

structure Write where
  held : Nat
  need : Nat
  granted : Nat
  asked : Nat
  writeGrant : Bool
  resource : Bool
  sized : Bool
  same : Bool
  live : Bool

structure Attempt where
  log : List Write

def Authorized (w : Write) : Prop :=
  w.granted = w.asked ∧ w.need ≤ w.held ∧ 1 ≤ w.need ∧ w.writeGrant = true ∧
    w.resource = true ∧ w.sized = true ∧ w.same = true ∧ w.live = true

instance (w : Write) : Decidable (Authorized w) := by
  unfold Authorized
  infer_instance

def step (a : Attempt) (w : Write) : Attempt :=
  if a.log.isEmpty = true ∧ Authorized w then { log := [w] } else a

/-- At most one write, and every recorded write was authorized. -/
def Good (a : Attempt) : Prop :=
  a.log.length ≤ 1 ∧ ∀ w ∈ a.log, Authorized w

theorem refusal_preserves (a : Attempt) (w : Write)
    (h : ¬(a.log.isEmpty = true ∧ Authorized w)) : step a w = a := by
  unfold step
  split
  · contradiction
  · rfl

theorem crossed_grant_refused (a : Attempt) (w : Write) (h : w.granted ≠ w.asked) :
    step a w = a :=
  refusal_preserves a w (fun hc => h hc.2.1)

theorem step_good (a : Attempt) (w : Write) (h : Good a) : Good (step a w) := by
  unfold step
  split
  next hc =>
    refine ⟨Nat.le_refl 1, ?_⟩
    intro x hx
    have hx' : x = w := List.mem_singleton.mp hx
    rw [hx']
    exact hc.2
  next => exact h

theorem run_good (ws : List Write) : ∀ a, Good a → Good (ws.foldl step a) := by
  induction ws with
  | nil => intro a h; exact h
  | cons w rest ih => intro a h; exact ih (step a w) (step_good a w h)

theorem fresh_run_good (ws : List Write) : Good (ws.foldl step ⟨[]⟩) :=
  run_good ws ⟨[]⟩ ⟨Nat.zero_le 1, fun _ h => by cases h⟩

end PublicConfig
