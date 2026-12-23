-- Appearance publication contract for `odin/localconfig` and
-- `odin/configgraph` (docs/migration/noko-configuration-graphql.md).
--
-- The stored image is arbitrary and is replaced only by an admitted commit.
-- Proved here with core Lean only: reads and refusals are the identity,
-- replacement needs the write grant and the exact name and revision tuple, the
-- successor is exact and bounded, both leaves are preserved and a second
-- request at the old head is never admitted. Atomic publication under the
-- exclusive lock is an assumption. Native tests cover parsing, the filesystem
-- and the transport.

namespace Appearance

inductive Grant where
  | read
  | write
  deriving DecidableEq

structure Image where
  rev : Nat
  runStore : Nat
  artifactRoot : Nat
  color : Option Nat
  deriving DecidableEq

structure Request where
  mutation : Bool
  name : Nat
  expected : Nat
  color : Nat

-- `M` is the revision bound (u64 max in production) and `bound` the granted name.
def admit (M bound : Nat) (g : Grant) (r : Request) (d : Image) : Bool :=
  decide (g = Grant.write) && r.mutation && decide (r.name = bound) &&
    decide (r.expected = d.rev) && decide (d.rev < M)

def step (M bound : Nat) (g : Grant) (r : Request) (d : Image) : Image :=
  if admit M bound g r d = true then { d with rev := d.rev + 1, color := some r.color } else d

theorem admit_spec (M bound : Nat) (g : Grant) (r : Request) (d : Image)
    (h : admit M bound g r d = true) :
    g = Grant.write ∧ r.mutation = true ∧ r.name = bound ∧ r.expected = d.rev ∧ d.rev < M := by
  simp only [admit, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩ := h
  exact ⟨h1, h2, h3, h4, h5⟩

theorem refused_identity (M bound : Nat) (g : Grant) (r : Request) (d : Image)
    (h : admit M bound g r d = false) : step M bound g r d = d := by
  simp [step, h]

theorem read_identity (M bound : Nat) (r : Request) (d : Image) :
    step M bound Grant.read r d = d := by
  have h : admit M bound Grant.read r d = false := by
    simp [admit]
  exact refused_identity M bound Grant.read r d h

theorem replacement_needs_grant_and_tuple (M bound : Nat) (g : Grant) (r : Request) (d : Image)
    (h : step M bound g r d ≠ d) :
    g = Grant.write ∧ r.mutation = true ∧ r.name = bound ∧ r.expected = d.rev ∧ d.rev < M := by
  cases ha : admit M bound g r d with
  | false => exact absurd (refused_identity M bound g r d ha) h
  | true => exact admit_spec M bound g r d ha

theorem bounded_successor (M bound : Nat) (g : Grant) (r : Request) (d : Image)
    (h : admit M bound g r d = true) :
    (step M bound g r d).rev = d.rev + 1 ∧ (step M bound g r d).rev ≤ M ∧
      (step M bound g r d).color = some r.color := by
  have hlt : d.rev < M := (admit_spec M bound g r d h).2.2.2.2
  have e : step M bound g r d = { d with rev := d.rev + 1, color := some r.color } := by
    simp [step, h]
  rw [e]
  refine ⟨rfl, ?_, rfl⟩
  show d.rev + 1 ≤ M
  omega

theorem leaves_preserved (M bound : Nat) (g : Grant) (r : Request) (d : Image) :
    (step M bound g r d).runStore = d.runStore ∧
      (step M bound g r d).artifactRoot = d.artifactRoot := by
  cases ha : admit M bound g r d with
  | false =>
    rw [refused_identity M bound g r d ha]
    exact ⟨rfl, rfl⟩
  | true => simp [step, ha]

theorem no_second_success (M bound : Nat) (g g' : Grant) (r r' : Request) (d : Image)
    (h : admit M bound g r d = true) (same : r'.expected = r.expected) :
    admit M bound g' r' (step M bound g r d) = false := by
  have hs := (admit_spec M bound g r d h).2.2.2.1
  have hr := (bounded_successor M bound g r d h).1
  have hne : r'.expected ≠ (step M bound g r d).rev := by
    rw [hr, same, hs]
    omega
  simp [admit, hne]

end Appearance
