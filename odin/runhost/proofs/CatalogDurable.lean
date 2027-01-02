-- Decision relation for durable catalog selection
-- (docs/migration/noko-catalog-durable.md, "Proof and handoff").
--
-- Scope:
--   1. `Step` models head update, tombstone delete, the atomic commit of
--      the selected head, release of the catalog resources, admission and
--      execution rights.
--   2. `Enabled` is the issue decision. It needs the committed tuple, a
--      successful release, valid admission and live execution rights.
--   3. Reachable states keep the committed tuple through later head changes
--      and deletion. Issue needs the original committed tuple and nothing
--      else, so no later head can redirect it.
--   4. Changing any one retained coordinate blocks issue.
--   5. Directed witnesses keep the statements nonvacuous.
--
-- Digests and coordinates are plain naturals. Hashing, locks, SQLite and
-- memory safety are covered by native tests. This file has no axioms,
-- admits or placeholders.

namespace CatalogDurable

structure Coord where
  authority : Nat
  id : Nat
  seq : Nat
  rev : Nat
  inst : Nat
deriving DecidableEq

structure State where
  head : Coord
  heads : List Coord
  live : Bool
  pinned : Option Coord
  released : Bool
  admitted : Bool
  rights : Bool

def Enabled (s : State) (r : Coord) : Prop :=
  s.pinned = some r ∧ s.released = true ∧ s.admitted = true ∧ s.rights = true

inductive Step : State → State → Prop
  | update (s : State) (h : Coord) : Step s { s with head := h, heads := h :: s.heads }
  | delete (s : State) : Step s { s with live := false }
  | commit (s : State) : s.pinned = none → s.live = true → Step s { s with pinned := some s.head }
  | release (s : State) : s.pinned ≠ none → Step s { s with released := true }
  | allow (s : State) : Step s { s with admitted := true }
  | grant (s : State) : Step s { s with rights := true }

inductive Reach (a : State) : State → Prop
  | refl : Reach a a
  | tail (b c : State) : Reach a b → Step b c → Reach a c

def Init (s : State) : Prop :=
  s.heads = [s.head] ∧ s.pinned = none ∧ s.released = false

def Inv (s : State) : Prop :=
  s.head ∈ s.heads ∧ (∀ c, s.pinned = some c → c ∈ s.heads) ∧
  (s.released = true → s.pinned ≠ none)

theorem enabled_pinned {s : State} {r : Coord} (h : Enabled s r) : s.pinned = some r := by
  unfold Enabled at h
  exact h.1

theorem enabled_released {s : State} {r : Coord} (h : Enabled s r) : s.released = true := by
  unfold Enabled at h
  exact h.2.1

theorem enabled_admitted {s : State} {r : Coord} (h : Enabled s r) : s.admitted = true := by
  unfold Enabled at h
  exact h.2.2.1

theorem enabled_rights {s : State} {r : Coord} (h : Enabled s r) : s.rights = true := by
  unfold Enabled at h
  exact h.2.2.2

/-- Only the committed tuple can be issued. -/
theorem enabled_unique {s : State} {r r' : Coord} (h : Enabled s r) (h' : Enabled s r') : r = r' := by
  have e : some r = some r' := (enabled_pinned h).symm.trans (enabled_pinned h')
  exact Option.some.inj e

theorem enabled_blocks_other {s : State} {r r' : Coord} (h : Enabled s r) (hne : r' ≠ r) : ¬ Enabled s r' := by
  intro h'
  exact hne (enabled_unique h' h)

theorem authority_alone_blocks {s : State} {r : Coord} (h : Enabled s r) (x : Nat) (hne : x ≠ r.authority) :
    ¬ Enabled s { r with authority := x } := by
  apply enabled_blocks_other h
  intro e
  exact hne (congrArg Coord.authority e)

theorem id_alone_blocks {s : State} {r : Coord} (h : Enabled s r) (x : Nat) (hne : x ≠ r.id) :
    ¬ Enabled s { r with id := x } := by
  apply enabled_blocks_other h
  intro e
  exact hne (congrArg Coord.id e)

theorem seq_alone_blocks {s : State} {r : Coord} (h : Enabled s r) (x : Nat) (hne : x ≠ r.seq) :
    ¬ Enabled s { r with seq := x } := by
  apply enabled_blocks_other h
  intro e
  exact hne (congrArg Coord.seq e)

theorem rev_alone_blocks {s : State} {r : Coord} (h : Enabled s r) (x : Nat) (hne : x ≠ r.rev) :
    ¬ Enabled s { r with rev := x } := by
  apply enabled_blocks_other h
  intro e
  exact hne (congrArg Coord.rev e)

theorem inst_alone_blocks {s : State} {r : Coord} (h : Enabled s r) (x : Nat) (hne : x ≠ r.inst) :
    ¬ Enabled s { r with inst := x } := by
  apply enabled_blocks_other h
  intro e
  exact hne (congrArg Coord.inst e)

theorem released_off_blocks {s : State} {r : Coord} (h : s.released = false) : ¬ Enabled s r := by
  intro e
  have := enabled_released e
  rw [h] at this
  cases this

theorem admitted_off_blocks {s : State} {r : Coord} (h : s.admitted = false) : ¬ Enabled s r := by
  intro e
  have := enabled_admitted e
  rw [h] at this
  cases this

theorem rights_off_blocks {s : State} {r : Coord} (h : s.rights = false) : ¬ Enabled s r := by
  intro e
  have := enabled_rights e
  rw [h] at this
  cases this

theorem unpinned_blocks {s : State} {r : Coord} (h : s.pinned = none) : ¬ Enabled s r := by
  intro e
  have := enabled_pinned e
  rw [h] at this
  cases this

/-- A committed tuple survives every step. -/
theorem step_keeps_pin {s t : State} {c : Coord} (h : Step s t) (hp : s.pinned = some c) : t.pinned = some c := by
  cases h with
  | update => exact hp
  | delete => exact hp
  | commit hn _ => rw [hp] at hn; cases hn
  | release _ => exact hp
  | allow => exact hp
  | grant => exact hp

theorem reach_keeps_pin {a b : State} {c : Coord} (h : Reach a b) (hp : a.pinned = some c) : b.pinned = some c := by
  induction h with
  | refl => exact hp
  | tail b d _ hs ih => exact step_keeps_pin hs ih

/-- Every issue fact is monotone, so head changes and deletion never revoke or redirect it. -/
theorem step_keeps_enabled {s t : State} {r : Coord} (h : Step s t) (he : Enabled s r) : Enabled t r := by
  have hp := enabled_pinned he
  have hr := enabled_released he
  have ha := enabled_admitted he
  have hg := enabled_rights he
  unfold Enabled
  cases h with
  | update => exact ⟨hp, hr, ha, hg⟩
  | delete => exact ⟨hp, hr, ha, hg⟩
  | commit hn _ => rw [hp] at hn; cases hn
  | release _ => exact ⟨hp, rfl, ha, hg⟩
  | allow => exact ⟨hp, hr, rfl, hg⟩
  | grant => exact ⟨hp, hr, ha, rfl⟩

theorem reach_keeps_enabled {a b : State} {r : Coord} (h : Reach a b) (he : Enabled a r) : Enabled b r := by
  induction h with
  | refl => exact he
  | tail b d _ hs ih => exact step_keeps_enabled hs ih

theorem step_keeps_inv {s t : State} (h : Step s t) (hi : Inv s) : Inv t := by
  obtain ⟨h1, h2, h3⟩ := hi
  unfold Inv
  cases h with
  | update h' =>
    refine ⟨by simp, ?_, h3⟩
    intro c hc
    have hm := h2 c hc
    simp [hm]
  | delete => exact ⟨h1, h2, h3⟩
  | commit _ _ =>
    refine ⟨h1, ?_, ?_⟩
    · intro c hc
      have e : s.head = c := Option.some.inj hc
      rw [← e]
      exact h1
    · intro _ hn
      simp at hn
  | release hn => exact ⟨h1, h2, fun _ => hn⟩
  | allow => exact ⟨h1, h2, h3⟩
  | grant => exact ⟨h1, h2, h3⟩

theorem reach_keeps_inv {a b : State} (h : Reach a b) (hi : Inv a) : Inv b := by
  induction h with
  | refl => exact hi
  | tail b d _ hs ih => exact step_keeps_inv hs ih

theorem init_inv {s : State} (h : Init s) : Inv s := by
  obtain ⟨h1, h2, h3⟩ := h
  unfold Inv
  refine ⟨?_, ?_, ?_⟩
  · rw [h1]; simp
  · intro c hc
    rw [h2] at hc
    cases hc
  · intro hr
    rw [h3] at hr
    cases hr

/-- From a fresh start, issue implies a committed tuple that was once a head, plus
    a successful release. The committed tuple is the only one that can issue. -/
theorem reachable_enabled_origin {a b : State} {r : Coord} (hi : Init a) (h : Reach a b) (he : Enabled b r) :
    r ∈ b.heads ∧ b.pinned ≠ none ∧ b.released = true := by
  have inv := reach_keeps_inv h (init_inv hi)
  have hp := enabled_pinned he
  refine ⟨inv.2.1 r hp, ?_, enabled_released he⟩
  intro hn
  rw [hn] at hp
  cases hp

/-- Witnesses. -/
def c1 : Coord := { authority := 1, id := 1, seq := 1, rev := 1, inst := 1 }
def c2 : Coord := { authority := 1, id := 1, seq := 2, rev := 2, inst := 2 }

def s0 : State := { head := c1, heads := [c1], live := true, pinned := none, released := false, admitted := false, rights := false }
def s1 : State := { s0 with pinned := some c1 }
def s2 : State := { s1 with released := true, admitted := true, rights := true }
def s3 : State := { s2 with head := c2, heads := c2 :: s2.heads, live := false }

theorem witness_issue_enabled : Enabled s3 c1 := by
  unfold Enabled
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem witness_v2_head_cannot_issue : ¬ Enabled s3 c2 := by
  simp [Enabled, s3, s2, s1, s0, c1, c2]

theorem witness_unreleased_refused : ¬ Enabled s1 c1 := by
  simp [Enabled, s1, s0]

theorem witness_start_refused : ¬ Enabled s0 c1 := by
  simp [Enabled, s0]

/-- One reachable step from the committed state, so the induction is not vacuous. -/
theorem witness_commit_step : Step s0 s1 := by
  exact Step.commit s0 rfl rfl

end CatalogDurable
