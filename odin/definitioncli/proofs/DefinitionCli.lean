/- Version selection and append of the historical definition commands. It covers
the pure decision in `select.odin` only, not storage, compilation or
authorization. -/
namespace DefinitionCli

structure Row where
  owner : Nat
  sequence : Nat
  listed : Bool
  deriving DecidableEq

inductive Scope where
  | listed
  | owned
  deriving DecidableEq

def admits (owner sequence : Nat) (scope : Scope) (r : Row) : Bool :=
  r.sequence == sequence && r.owner == owner && (scope == Scope.owned || r.listed)

def find (rows : List Row) (owner sequence : Nat) (scope : Scope) : Option Row :=
  rows.reverse.find? (admits owner sequence scope)

/-- The redo suffix of one owner leaves the history. -/
def retire (owner cursor : Nat) (r : Row) : Row :=
  if r.owner = owner ∧ cursor < r.sequence then { r with listed := false } else r

def push (rows : List Row) (owner cursor sequence : Nat) : Option (List Row) :=
  if cursor < sequence ∧ (∀ r ∈ rows, r.owner = owner → r.sequence < sequence) then
    some (rows.map (retire owner cursor) ++ [⟨owner, sequence, true⟩])
  else none

def step (rows : List Row) (owner cursor sequence : Nat) : List Row :=
  (push rows owner cursor sequence).getD rows

theorem found_is_the_requested_member (rows : List Row) (owner sequence : Nat) (scope : Scope) (r : Row)
    (h : find rows owner sequence scope = some r) :
    r ∈ rows ∧ r.owner = owner ∧ r.sequence = sequence ∧ (scope = Scope.listed → r.listed = true) := by
  unfold find at h
  have hm := List.mem_of_find?_eq_some h
  have hp := List.find?_some h
  simp only [admits, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hp
  refine ⟨List.mem_reverse.mp hm, hp.1.2, hp.1.1, ?_⟩
  intro hs
  cases hp.2 with
  | inl howned =>
    rw [hs] at howned
    cases howned
  | inr hlisted => exact hlisted

theorem append_keeps_every_key (rows t : List Row) (owner cursor sequence : Nat)
    (h : push rows owner cursor sequence = some t) (r : Row) (hr : r ∈ rows) :
    ∃ x ∈ t, x.owner = r.owner ∧ x.sequence = r.sequence := by
  unfold push at h
  split at h
  · cases h
    refine ⟨retire owner cursor r, List.mem_append_left _ (List.mem_map.mpr ⟨r, hr, rfl⟩), ?_⟩
    unfold retire
    split <;> exact ⟨rfl, rfl⟩
  · cases h

theorem append_keeps_other_owners (rows t : List Row) (owner cursor sequence : Nat)
    (h : push rows owner cursor sequence = some t) (r : Row) (hr : r ∈ rows) (other : r.owner ≠ owner) :
    r ∈ t := by
  unfold push at h
  split at h
  · cases h
    refine List.mem_append_left _ (List.mem_map.mpr ⟨r, hr, ?_⟩)
    unfold retire
    split
    · rename_i both
      exact absurd both.1 other
    · rfl
  · cases h

theorem rejection_is_identity (rows : List Row) (owner cursor sequence : Nat)
    (h : push rows owner cursor sequence = none) : step rows owner cursor sequence = rows := by
  simp only [step, h, Option.getD_none]

theorem stale_sequence_is_refused (rows : List Row) (owner cursor sequence : Nat)
    (h : sequence ≤ cursor) : push rows owner cursor sequence = none := by
  unfold push
  split
  · rename_i admitted
    exact absurd admitted.1 (Nat.not_lt.mpr h)
  · rfl

-- Boundary vectors.
#guard (find [⟨0, 1, true⟩] 1 1 Scope.owned).isNone
#guard (find [⟨0, 1, false⟩] 0 1 Scope.listed).isNone
#guard (find [⟨0, 1, false⟩] 0 1 Scope.owned).isSome
#guard (push [⟨0, 1, true⟩, ⟨0, 2, true⟩, ⟨1, 2, true⟩] 0 1 3).map (fun t => t.map (·.listed)) =
  some [true, false, true, true]
#guard (push [⟨0, 2, true⟩] 0 2 2).isNone

end DefinitionCli
