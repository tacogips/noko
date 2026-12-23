/- Abstract fenced publication of the public definition contract. It covers the
pure transition over two independent workflows, not storage or transport. -/
namespace DefinitionPublication

structure Flow where
  version : Nat
  revision : Nat

structure Store where
  primary : Flow
  secondary : Flow

def maxRevision : Nat := 2147483647

/-- A publication selects `target` at the next revision. `target = none` stores
new content at the fresh head. -/
def publish (f : Flow) (authorized : Bool) (version revision : Nat) (target : Option Nat) :
    Option Flow :=
  if authorized = true ∧ version = f.version ∧ revision = f.revision ∧ f.revision < maxRevision then
    some ⟨target.getD (f.revision + 1), f.revision + 1⟩
  else none

def stepPrimary (s : Store) (authorized : Bool) (version revision : Nat) (target : Option Nat) : Store :=
  match publish s.primary authorized version revision target with
  | some moved => ⟨moved, s.secondary⟩
  | none => s

theorem fresh_fences (f t : Flow) (a : Bool) (v r : Nat) (x : Option Nat)
    (h : publish f a v r x = some t) :
    a = true ∧ v = f.version ∧ r = f.revision ∧ t.revision = f.revision + 1 ∧
      t.revision ≤ maxRevision := by
  simp only [publish] at h
  split at h
  · rename_i ok
    obtain ⟨auth, hv, hr, hb⟩ := ok
    cases h
    refine ⟨auth, hv, hr, rfl, ?_⟩
    show f.revision + 1 ≤ maxRevision
    omega
  · cases h

theorem other_workflow_preserved (s : Store) (a : Bool) (v r : Nat) (x : Option Nat) :
    (stepPrimary s a v r x).secondary = s.secondary := by
  simp only [stepPrimary]
  split
  · rfl
  · rfl

theorem rejection_preserves (s : Store) (a : Bool) (v r : Nat) (x : Option Nat)
    (h : publish s.primary a v r x = none) : stepPrimary s a v r x = s := by
  simp [stepPrimary, h]

theorem unauthorized_rejected (f : Flow) (v r : Nat) (x : Option Nat) :
    publish f false v r x = none := by
  simp [publish]

theorem returning_version_keeps_old_revision_dead (f t u : Flow) (a b : Bool)
    (v r v' r' v'' : Nat) (x y z : Option Nat)
    (h : publish f a v r x = some t) (k : publish t b v' r' y = some u) :
    publish u a v'' r z = none := by
  have earlier := fresh_fences f t a v r x h
  have later := fresh_fences t u b v' r' y k
  have stale : r ≠ u.revision := by omega
  simp [publish, stale]

-- Boundary vectors.
#guard (publish ⟨1, 1⟩ true 1 1 none).map (fun f => (f.version, f.revision)) = some (2, 2)
#guard (publish ⟨2, 2⟩ true 2 2 (some 1)).map (fun f => (f.version, f.revision)) = some (1, 3)
#guard (publish ⟨1, 3⟩ true 1 1 none).isNone
#guard (publish ⟨1, 1⟩ false 1 1 none).isNone
#guard (publish ⟨1, maxRevision⟩ true 1 maxRevision none).isNone

end DefinitionPublication
