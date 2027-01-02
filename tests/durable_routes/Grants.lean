/-
  Durable protocol grants: selection, exact grant equality and single-use rights.

  The model is stated independently of the Odin code. `chosen` is the rule of
  modelswitch.desired_at: the last row anchored strictly before the Dispatch
  revision, otherwise the sealed default. A start needs the sealed grant of the
  chosen slot to equal the freshly validated grant, a remaining budget and one
  volatile right. The right and the budget are consumed once, and a restart
  clears every right. Digest equality, file stability, clock and process
  evidence are assumptions tested natively. Nothing here is admitted or axiomatic.
-/
namespace DurableGrants

structure Row where
  anchor : Nat
  target : Nat
  deriving DecidableEq, Repr

-- A grant tuple: profile ID, model, executable digest, workdir and private root.
structure Grant where
  id : Nat
  model : Nat
  digest : Nat
  work : Nat
  root : Nat
  deriving DecidableEq, Repr

def chosenAux (acc : Nat) : List Row → Nat → Nat
  | [], _ => acc
  | r :: rs, d => chosenAux (if r.anchor < d then r.target else acc) rs d

def chosen (default : Nat) (rows : List Row) (d : Nat) : Nat := chosenAux default rows d

structure State where
  default : Nat
  rows : List Row
  sealed : List Grant
  fresh : List Grant
  budget : Nat
  rights : Nat

abbrev Starts (s : State) (d : Nat) (g : Grant) : Prop :=
  s.sealed[chosen s.default s.rows d]? = some g ∧
  s.fresh[chosen s.default s.rows d]? = some g ∧
  0 < s.budget ∧ 0 < s.rights

def consume (s : State) : State := { s with budget := s.budget - 1, rights := s.rights - 1 }

def restart (s : State) : State := { s with rights := 0 }

def admit (s : State) (n : Nat) : State := { s with rights := n }

-- Equal anchors are excluded: a row anchored at the Dispatch revision never applies.
theorem equal_anchor_excluded (default target d : Nat) :
    chosen default [⟨d, target⟩] d = default := by
  simp [chosen, chosenAux]

theorem earlier_anchor_applies (default target a d : Nat) (h : a < d) :
    chosen default [⟨a, target⟩] d = target := by
  simp [chosen, chosenAux, h]

theorem no_rows_choose_default (default d : Nat) : chosen default [] d = default := by
  simp [chosen, chosenAux]

-- A successful start names the chosen slot and the sealed and fresh grants are equal.
theorem start_exact_identity (s : State) (d : Nat) (g : Grant) (h : Starts s d g) :
    s.sealed[chosen s.default s.rows d]? = some g ∧ s.fresh[chosen s.default s.rows d]? = some g :=
  ⟨h.1, h.2.1⟩

-- Complete grant equality: every field of the fresh grant equals the sealed one.
theorem start_complete_equality (s : State) (d : Nat) (g f : Grant) (h : Starts s d g)
    (hf : s.sealed[chosen s.default s.rows d]? = some f) : f = g := by
  have := h.1
  rw [hf] at this
  exact Option.some.inj this

-- A drifted field in the chosen slot (model, digest, workdir, root or id) blocks the start.
theorem drift_blocks (s : State) (d : Nat) (g f : Grant) (hs : s.sealed[chosen s.default s.rows d]? = some g)
    (hf : s.fresh[chosen s.default s.rows d]? = some f) (hne : f ≠ g) : ¬ Starts s d g ∧ ¬ Starts s d f := by
  constructor
  · intro h
    have := h.2.1
    rw [hf] at this
    exact hne (Option.some.inj this)
  · intro h
    have := h.1
    rw [hs] at this
    exact hne (Option.some.inj this).symm

-- The right and the budget are consumed exactly once.
theorem start_consumes_once (s : State) (d : Nat) (g : Grant) (h : Starts s d g) :
    (consume s).rights + 1 = s.rights ∧ (consume s).budget + 1 = s.budget := by
  obtain ⟨_, _, hb, hr⟩ := h
  refine ⟨?_, ?_⟩
  · show s.rights - 1 + 1 = s.rights
    omega
  · show s.budget - 1 + 1 = s.budget
    omega

-- Exhausted budget or an absent right never starts.
theorem exhausted_never_starts (s : State) (d : Nat) (g : Grant) (h : s.budget = 0) : ¬ Starts s d g := by
  intro hs
  have := hs.2.2.1
  omega

theorem no_right_never_starts (s : State) (d : Nat) (g : Grant) (h : s.rights = 0) : ¬ Starts s d g := by
  intro hs
  have := hs.2.2.2
  omega

-- A restart clears every volatile right: no start follows without a fresh admission.
theorem restart_blocks_start (s : State) (d : Nat) (g : Grant) : ¬ Starts (restart s) d g := by
  intro h
  have := h.2.2.2
  simp [restart] at this

theorem restart_then_admit_can_start (s : State) (d : Nat) (g : Grant) (h : Starts s d g) :
    Starts (admit (restart s) 1) d g := by
  obtain ⟨h1, h2, h3, _⟩ := h
  exact ⟨h1, h2, h3, by simp [admit]⟩

-- Positive witnesses.
example : chosen 0 [⟨1, 2⟩] 5 = 2 := by decide
example : chosen 0 [⟨5, 2⟩] 5 = 0 := by decide
example : chosen 7 [⟨1, 2⟩, ⟨3, 4⟩] 3 = 2 := by decide
example : chosen 7 [⟨1, 2⟩, ⟨3, 4⟩] 4 = 4 := by decide

end DurableGrants
