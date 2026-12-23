/-!
The pure consolidation rule of `odin/catalog/consolidate_decision.odin`.
Inputs are validated facts. The proof covers this rule only. Storage,
admission, transport and durability are tested separately.
-/
namespace Consolidation

/-- Largest signed 64-bit sequence. -/
def maxSeq : Nat := 9223372036854775807

structure Source where
  workflow : Nat
  present : Bool
  userOwned : Bool
  claimed : Bool
  live : Bool
  expectedAuthority : Nat
  expected : Nat
  headSequence : Nat

structure Check where
  authority : Nat
  granted : Bool
  replacement : Nat
  replacementExists : Bool
  ordinal : Nat
  history : Nat
  identities : Nat
  sources : List Source

inductive Refusal where
  | none | denied | badCount | duplicate | overlap | reserved | full | missing | conflict
  deriving DecidableEq

def distinct : List Nat → Bool
  | [] => true
  | x :: rest => !(decide (x ∈ rest)) && distinct rest

def sourceRefusal (authority : Nat) (s : Source) : Refusal :=
  if s.present = false then .missing
  else if s.userOwned = false ∨ s.claimed = true then .reserved
  else if s.live = false then .missing
  else if ¬(s.expectedAuthority = authority ∧ s.headSequence = s.expected) then .conflict
  else if 0 < s.headSequence ∧ s.headSequence < maxSeq then .none
  else .full

def firstRefusal (authority : Nat) : List Source → Refusal
  | [] => .none
  | s :: rest =>
    if sourceRefusal authority s = .none then firstRefusal authority rest
    else sourceRefusal authority s

def firstFailed : List (Bool × Refusal) → Refusal → Refusal
  | [], rest => rest
  | (ok, r) :: more, rest => if ok then firstFailed more rest else r

def Capacity (c : Check) : Prop :=
  1 ≤ c.ordinal ∧ c.ordinal ≤ 4096 ∧ c.identities < 4096 ∧
    c.history + (c.sources.length + 1) ≤ 65536

instance (c : Check) : Decidable (Capacity c) := by
  unfold Capacity
  exact inferInstance

/-- The request level comparisons in production order. -/
def guards (c : Check) : List (Bool × Refusal) :=
  [ (c.granted, .denied),
    (decide (2 ≤ c.sources.length ∧ c.sources.length ≤ 7), .badCount),
    (distinct (c.sources.map Source.workflow), .duplicate),
    (decide (c.replacement ∉ c.sources.map Source.workflow), .overlap),
    (!c.replacementExists, .reserved),
    (decide (Capacity c), .full) ]

def refusal (c : Check) : Refusal :=
  firstFailed (guards c) (firstRefusal c.authority c.sources)

/-- Bounded count, distinct sources, a disjoint fresh ID, the grant, capacity and
every source eligible at its exact authority and sequence. -/
def Accepts (c : Check) : Prop :=
  c.granted = true ∧
  (2 ≤ c.sources.length ∧ c.sources.length ≤ 7) ∧
  distinct (c.sources.map Source.workflow) = true ∧
  c.replacement ∉ c.sources.map Source.workflow ∧
  c.replacementExists = false ∧
  Capacity c ∧
  ∀ s ∈ c.sources, sourceRefusal c.authority s = .none

theorem firstFailed_none (rest : Refusal) :
    ∀ gs : List (Bool × Refusal), (∀ g ∈ gs, g.2 ≠ .none) →
      (firstFailed gs rest = .none ↔ (∀ g ∈ gs, g.1 = true) ∧ rest = .none)
  | [], _ => by simp [firstFailed]
  | (ok, r) :: more, h => by
    rw [List.forall_mem_cons] at h
    have ih := firstFailed_none rest more h.2
    have named : r ≠ .none := h.1
    cases ok
    · simp [firstFailed, named]
    · simp [firstFailed, ih]

theorem firstRefusal_none (authority : Nat) :
    ∀ l : List Source,
      firstRefusal authority l = .none ↔ ∀ s ∈ l, sourceRefusal authority s = .none
  | [] => by simp [firstRefusal]
  | s :: rest => by
    have ih := firstRefusal_none authority rest
    rw [List.forall_mem_cons]
    cases hs : sourceRefusal authority s <;> simp [firstRefusal, hs, ih]

theorem accepted_iff (c : Check) : refusal c = .none ↔ Accepts c := by
  have named : ∀ g ∈ guards c, g.2 ≠ .none := by simp [guards]
  unfold refusal Accepts
  rw [firstFailed_none _ _ named, firstRefusal_none]
  simp [guards, and_assoc]

theorem source_bound (authority : Nat) (s : Source)
    (h : sourceRefusal authority s = .none) :
    0 < s.headSequence ∧ s.headSequence < maxSeq := by
  unfold sourceRefusal at h
  repeat' split at h
  all_goals simp_all

def successors (c : Check) : List Nat :=
  if refusal c = .none then c.sources.map (fun s => s.headSequence + 1) else []

/-- An accepted successor never wraps past the signed range. -/
theorem successor_bounded (c : Check) (h : refusal c = .none) :
    ∀ n ∈ successors c, 0 < n ∧ n ≤ maxSeq := by
  intro n hn
  have accepted := (accepted_iff c).mp h
  simp [successors, h] at hn
  obtain ⟨s, hs, rfl⟩ := hn
  have bound := source_bound _ _ (accepted.2.2.2.2.2.2 s hs)
  omega

def publish (c : Check) (rows : List Nat) : List Nat :=
  if refusal c = .none then rows ++ successors c else rows

theorem refusal_preserves (c : Check) (rows : List Nat) (h : refusal c ≠ .none) :
    publish c rows = rows := by
  simp [publish, h]

def head (workflow sequence : Nat) : Source :=
  { workflow, present := true, userOwned := true, claimed := false, live := true,
    expectedAuthority := 1, expected := sequence, headSequence := sequence }

def sample : Check :=
  { authority := 1, granted := true, replacement := 9, replacementExists := false,
    ordinal := 3, history := 2, identities := 2, sources := [head 1 1, head 2 1] }

theorem witness_accepts : refusal sample = .none := by decide

theorem witness_capacity_boundary :
    refusal { sample with history := 65533, ordinal := 4096, identities := 4095 } = .none ∧
    refusal { sample with history := 65534 } = .full := by decide

theorem witness_sequence_boundary :
    refusal { sample with sources := [head 1 1, head 2 (maxSeq - 1)] } = .none ∧
    refusal { sample with sources := [head 1 1, head 2 maxSeq] } = .full := by decide

theorem witness_refusals :
    refusal { sample with granted := false } = .denied ∧
    refusal { sample with sources := [head 1 1] } = .badCount ∧
    refusal { sample with sources := [head 1 1, head 1 1] } = .duplicate ∧
    refusal { sample with replacement := 2 } = .overlap ∧
    refusal { sample with replacementExists := true } = .reserved ∧
    refusal { sample with authority := 2 } = .conflict := by decide

end Consolidation
