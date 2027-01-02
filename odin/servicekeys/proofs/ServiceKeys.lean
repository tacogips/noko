/-!
Expiry and revocation monotonicity of managed grants
(docs/migration/noko-service-key-lifetime.md).

The model keeps the two monotonic facts of `odin/servicekeys`: the clock floor
`F' = max F sample` and revocation `R' = R ∨ revoke`. A grant is immutable.
The proof covers decision logic only. It does not cover the store, the clock,
entropy, cryptography or the transport.
-/

namespace ServiceKeys

structure State where
  floor : Nat
  revoked : Bool

structure Step where
  sample : Nat
  revoke : Bool

def step (s : State) (i : Step) : State :=
  { floor := max s.floor i.sample, revoked := s.revoked || i.revoke }

def run (s : State) : List Step → State
  | [] => s
  | i :: rest => run (step s i) rest

structure Grant where
  instanceId : Nat
  generation : Nat
  issued : Nat
  expires : Nat
  scopes : List Nat

structure Mount where
  instanceId : Nat
  generation : Nat
  ceiling : List Nat

/-- Every required right is held by the grant and allowed by the launch ceiling. -/
def covers (g : Grant) (m : Mount) (required : List Nat) : Bool :=
  required.all (fun r => decide (r ∈ g.scopes) && decide (r ∈ m.ceiling))

def admits (s : State) (g : Grant) (m : Mount) (required : List Nat) : Bool :=
  !s.revoked && decide (g.issued ≤ s.floor) && decide (s.floor < g.expires) &&
    decide (g.instanceId = m.instanceId) && decide (g.generation = m.generation) &&
    !required.isEmpty && covers g m required

/-- Expired at the floor, or revoked. -/
def dead (s : State) (g : Grant) : Prop :=
  g.expires ≤ s.floor ∨ s.revoked = true

theorem admits_sound (s : State) (g : Grant) (m : Mount) (required : List Nat)
    (h : admits s g m required = true) :
    s.revoked = false ∧ g.issued ≤ s.floor ∧ s.floor < g.expires ∧
      g.instanceId = m.instanceId ∧ g.generation = m.generation ∧ required ≠ [] ∧
      ∀ r, r ∈ required → r ∈ g.scopes ∧ r ∈ m.ceiling := by
  unfold admits covers at h
  simp only [Bool.and_eq_true, Bool.not_eq_true', decide_eq_true_eq, List.all_eq_true] at h
  obtain ⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩ := h
  refine ⟨h1, h2, h3, h4, h5, ?_, h7⟩
  intro e
  rw [e] at h6
  exact absurd h6 (by decide)

theorem step_keeps_dead (s : State) (g : Grant) (i : Step) (h : dead s g) :
    dead (step s i) g := by
  cases h with
  | inl he => exact Or.inl (Nat.le_trans he (Nat.le_max_left _ _))
  | inr hr => exact Or.inr (by simp [step, hr])

theorem run_keeps_dead (g : Grant) :
    ∀ (steps : List Step) (s : State), dead s g → dead (run s steps) g
  | [], _, h => h
  | i :: rest, s, h => run_keeps_dead g rest (step s i) (step_keeps_dead s g i h)

theorem dead_never_admits (s : State) (g : Grant) (m : Mount) (required : List Nat)
    (h : dead s g) : admits s g m required = false := by
  cases hb : admits s g m required with
  | false => rfl
  | true =>
    have sound := admits_sound s g m required hb
    cases h with
    | inl he => exact absurd sound.2.2.1 (Nat.not_lt.mpr he)
    | inr hr =>
      have open_ := sound.1
      rw [hr] at open_
      exact absurd open_ (by decide)

/-- Once expired or revoked, no continuation can admit this grant again. -/
theorem no_later_admission (s : State) (g : Grant) (m : Mount) (required : List Nat)
    (h : dead s g) (steps : List Step) : admits (run s steps) g m required = false :=
  dead_never_admits _ _ _ _ (run_keeps_dead g steps s h)

theorem floor_never_falls : ∀ (steps : List Step) (s : State), s.floor ≤ (run s steps).floor
  | [], _ => Nat.le_refl _
  | i :: rest, s => Nat.le_trans (Nat.le_max_left _ _) (floor_never_falls rest (step s i))

/-! Positive and negative witnesses. -/

def sampleGrant : Grant := ⟨1, 2, 10, 20, [1, 2]⟩
def sampleMount : Mount := ⟨1, 2, [1]⟩

theorem witness_admits : admits ⟨10, false⟩ sampleGrant sampleMount [1] = true := by decide
theorem witness_expiry_instant : admits ⟨20, false⟩ sampleGrant sampleMount [1] = false := by decide
theorem witness_narrowed : admits ⟨10, false⟩ sampleGrant sampleMount [2] = false := by decide

#print axioms no_later_admission
#print axioms admits_sound

end ServiceKeys
