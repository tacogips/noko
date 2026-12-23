-- Decisions of odin/envlive/envlive.odin `apply`
-- (docs/migration/noko-environment-live-control.md, "One transition").
--
-- Binding and names are abstract values compared by equality. Production
-- compares their bytes. This covers decisions only, not storage or transport.

namespace EnvLive

inductive Verb where
  | status
  | reload
deriving DecidableEq

structure Slot where
  binding : Nat
  seen : UInt64
  seenNames : Nat
  published : Nat
  generation : UInt64
deriving DecidableEq

structure Obs where
  authority : Bool
  live : Bool
  valid : Bool
  binding : Nat
  revision : UInt64
  names : Nat

def admits (ceiling : UInt64) (room : Bool) (verb : Verb) (prior : Option Slot) (o : Obs) : Bool :=
  o.authority && o.live && o.valid &&
  match prior with
  | none => room
  | some s =>
    decide (o.binding = s.binding ∧ s.seen ≤ o.revision ∧
      (o.revision = s.seen → o.names = s.seenNames) ∧
      (verb = Verb.reload → s.generation < ceiling))

def publish (verb : Verb) (prior : Option Slot) (o : Obs) : Slot :=
  match prior, verb with
  | none, Verb.status => ⟨o.binding, o.revision, o.names, o.names, 0⟩
  | none, Verb.reload => ⟨o.binding, o.revision, o.names, o.names, 1⟩
  | some s, Verb.status => ⟨o.binding, o.revision, o.names, s.published, s.generation⟩
  | some s, Verb.reload => ⟨o.binding, o.revision, o.names, o.names, s.generation + 1⟩

def commit (ceiling : UInt64) (room : Bool) (verb : Verb) (slots : String → Option Slot)
    (key : String) (o : Obs) : String → Option Slot :=
  if admits ceiling room verb (slots key) o then
    fun other => if other = key then some (publish verb (slots key) o) else slots other
  else slots

theorem admits_some (c : UInt64) (r : Bool) (v : Verb) (s : Slot) (o : Obs) :
    admits c r v (some s) o = true ↔
      o.authority = true ∧ o.live = true ∧ o.valid = true ∧ o.binding = s.binding ∧
      s.seen ≤ o.revision ∧ (o.revision = s.seen → o.names = s.seenNames) ∧
      (v = Verb.reload → s.generation < c) := by
  simp only [admits, Bool.and_eq_true, decide_eq_true_eq, and_assoc]

theorem refused_preserves (c : UInt64) (r : Bool) (v : Verb) (slots : String → Option Slot)
    (key : String) (o : Obs) (refused : admits c r v (slots key) o = false) :
    commit c r v slots key o = slots := by
  simp [commit, refused]

theorem other_key_preserved (c : UInt64) (r : Bool) (v : Verb) (slots : String → Option Slot)
    (key other : String) (o : Obs) (distinct : other ≠ key) :
    commit c r v slots key o other = slots other := by
  unfold commit
  split
  · simp only [distinct, ite_false]
  · rfl

theorem admitted_publishes (c : UInt64) (r : Bool) (v : Verb) (slots : String → Option Slot)
    (key : String) (o : Obs) (admitted : admits c r v (slots key) o = true) :
    commit c r v slots key o key = some (publish v (slots key) o) := by
  simp [commit, admitted]

theorem first_status_zero (o : Obs) : (publish Verb.status none o).generation = 0 := rfl

theorem first_reload_one (o : Obs) : (publish Verb.reload none o).generation = 1 := rfl

theorem status_stable (s : Slot) (o : Obs) :
    (publish Verb.status (some s) o).published = s.published ∧
      (publish Verb.status (some s) o).generation = s.generation :=
  ⟨rfl, rfl⟩

theorem reload_exact (c : UInt64) (r : Bool) (s : Slot) (o : Obs)
    (admitted : admits c r Verb.reload (some s) o = true) :
    (publish Verb.reload (some s) o).generation.toNat = s.generation.toNat + 1 := by
  have facts := (admits_some c r Verb.reload s o).mp admitted
  have below : s.generation.toNat < c.toNat :=
    UInt64.lt_iff_toNat_lt.mp (facts.2.2.2.2.2.2 rfl)
  have top : c.toNat < 2 ^ 64 := c.toNat_lt
  have one : (1 : UInt64).toNat = 1 := rfl
  show (s.generation + 1).toNat = s.generation.toNat + 1
  rw [UInt64.toNat_add, one]
  exact Nat.mod_eq_of_lt (by omega)

theorem stale_refused (c : UInt64) (r : Bool) (v : Verb) (s : Slot) (o : Obs)
    (older : o.revision < s.seen) : admits c r v (some s) o = false := by
  apply Bool.eq_false_iff.mpr
  intro admitted
  have facts := (admits_some c r v s o).mp admitted
  have kept := UInt64.le_iff_toNat_le.mp facts.2.2.2.2.1
  have lower := UInt64.lt_iff_toNat_lt.mp older
  omega

theorem rebinding_refused (c : UInt64) (r : Bool) (v : Verb) (s : Slot) (o : Obs)
    (changed : o.binding ≠ s.binding) : admits c r v (some s) o = false := by
  apply Bool.eq_false_iff.mpr
  intro admitted
  exact changed ((admits_some c r v s o).mp admitted).2.2.2.1

theorem exhausted_refused (c : UInt64) (r : Bool) (s : Slot) (o : Obs)
    (full : ¬ s.generation < c) : admits c r Verb.reload (some s) o = false := by
  apply Bool.eq_false_iff.mpr
  intro admitted
  exact full (((admits_some c r Verb.reload s o).mp admitted).2.2.2.2.2.2 rfl)

def top : UInt64 := 18446744073709551615

def slotAt (generation : UInt64) : Slot := ⟨1, 1, 1, 1, generation⟩

def current : Obs := ⟨true, true, true, 1, 1, 1⟩

#guard admits top true Verb.reload (some (slotAt 0)) current == true
#guard admits top true Verb.reload (some (slotAt 18446744073709551614)) current == true
#guard admits top true Verb.reload (some (slotAt top)) current == false
#guard admits top true Verb.status (some (slotAt top)) current == true
#guard (publish Verb.reload (some (slotAt 18446744073709551614)) current).generation == top
#guard admits top false Verb.status none current == false

end EnvLive
