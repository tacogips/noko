/-
Publication law of committed blocking findings
(docs/migration/noko-loop-gate-finding-projection.md), stated over the rules of
odin/loopbaseline/findings.odin. It proves the list decision only. File
validation and memory safety stay native obligations.
-/
namespace NokoLoopFindings

/-- One ordered gate. `key` is the closed ticket of its review. -/
structure Gate where
  rejected : Bool
  key : Nat
deriving DecidableEq

structure Row where
  severity : Nat
  identity : Nat
deriving DecidableEq

structure FindingSet where
  key : Nat
  rows : List Row

structure Filter where
  acceptOnly : Bool
  severity : Option Nat

def keeps (f : Filter) (row : Row) : Bool :=
  match f.severity with
  | none => true
  | some wanted => row.severity == wanted

/-! The production walk. -/

def bound : List Gate → List FindingSet → Bool
  | [], [] => true
  | [], _ :: _ => false
  | ⟨false, _⟩ :: gates, sets => bound gates sets
  | ⟨true, _⟩ :: _, [] => false
  | ⟨true, key⟩ :: gates, s :: sets => s.key == key && !s.rows.isEmpty && bound gates sets

def chosen (f : Filter) (sets : List FindingSet) : List Row :=
  if f.acceptOnly then [] else sets.flatMap (fun s => s.rows.filter (keeps f))

def publish (gates : List Gate) (sets : List FindingSet) (f : Filter) (confirmed : Bool) : Option (List Row) :=
  if bound gates sets && confirmed then some (chosen f sets) else none

/-! The independent list specification. -/

def rejectedKeys (gates : List Gate) : List Nat :=
  (gates.filter (fun g => g.rejected)).map (fun g => g.key)

def Admissible (gates : List Gate) (sets : List FindingSet) : Prop :=
  sets.map (fun s => s.key) = rejectedKeys gates ∧ ∀ s ∈ sets, s.rows ≠ []

def everyRow (sets : List FindingSet) : List Row :=
  (sets.map (fun s => s.rows)).flatten

theorem bound_iff (gates : List Gate) :
    ∀ sets, bound gates sets = true ↔ Admissible gates sets := by
  induction gates with
  | nil =>
    intro sets
    cases sets with
    | nil => simp [bound, Admissible, rejectedKeys]
    | cons s rest => simp [bound, Admissible, rejectedKeys]
  | cons gate gates ih =>
    intro sets
    obtain ⟨rejected, key⟩ := gate
    cases rejected with
    | false =>
      have same : rejectedKeys (⟨false, key⟩ :: gates) = rejectedKeys gates := rfl
      have step : bound (⟨false, key⟩ :: gates) sets = bound gates sets := by
        cases sets <;> rfl
      rw [step, ih sets]
      unfold Admissible
      rw [same]
    | true =>
      have same : rejectedKeys (⟨true, key⟩ :: gates) = key :: rejectedKeys gates := rfl
      cases sets with
      | nil =>
        unfold Admissible
        rw [same]
        simp [bound]
      | cons s rest =>
        have step : bound (⟨true, key⟩ :: gates) (s :: rest)
            = (s.key == key && !s.rows.isEmpty && bound gates rest) := rfl
        have filled : (!s.rows.isEmpty) = true ↔ s.rows ≠ [] := by
          cases s.rows <;> simp
        rw [step, Bool.and_eq_true, Bool.and_eq_true, beq_iff_eq, filled, ih rest]
        unfold Admissible
        rw [same, List.map_cons, List.cons.injEq, List.forall_mem_cons]
        constructor
        · rintro ⟨⟨hk, hr⟩, hmap, hall⟩
          exact ⟨⟨hk, hmap⟩, hr, hall⟩
        · rintro ⟨⟨hk, hmap⟩, hr, hall⟩
          exact ⟨⟨hk, hr⟩, hmap, hall⟩

theorem filtered_each_is_filtered_all (p : Row → Bool) (sets : List FindingSet) :
    sets.flatMap (fun s => s.rows.filter p) = (everyRow sets).filter p := by
  induction sets with
  | nil => rfl
  | cons s rest ih =>
    unfold everyRow at ih ⊢
    rw [List.flatMap_cons, List.map_cons, List.flatten_cons, List.filter_append, ih]

/-- Success is exactly the stable filter of the concatenation, with multiplicity. -/
theorem publish_iff (gates : List Gate) (sets : List FindingSet) (f : Filter) (confirmed : Bool) (out : List Row) :
    publish gates sets f confirmed = some out ↔
      Admissible gates sets ∧ confirmed = true ∧
        out = (if f.acceptOnly then [] else (everyRow sets).filter (keeps f)) := by
  have value : chosen f sets = (if f.acceptOnly then [] else (everyRow sets).filter (keeps f)) := by
    unfold chosen
    rw [filtered_each_is_filtered_all]
  unfold publish
  rw [value]
  split
  case isTrue h =>
    rw [Bool.and_eq_true, bound_iff] at h
    constructor
    · intro same
      exact ⟨h.1, h.2, (Option.some.inj same).symm⟩
    · rintro ⟨_, _, same⟩
      rw [same]
  case isFalse h =>
    rw [Bool.and_eq_true, bound_iff] at h
    constructor
    · intro impossible
      exact nomatch impossible
    · rintro ⟨admissible, held, _⟩
      exact absurd ⟨admissible, held⟩ h

/-- No filter publishes an inadmissible run. -/
theorem inadmissible_never_publishes (gates : List Gate) (sets : List FindingSet) (f : Filter) (confirmed : Bool)
    (bad : ¬ Admissible gates sets) : publish gates sets f confirmed = none := by
  cases result : publish gates sets f confirmed with
  | none => rfl
  | some out => exact absurd ((publish_iff gates sets f confirmed out).mp result).1 bad

theorem lost_fence_never_publishes (gates : List Gate) (sets : List FindingSet) (f : Filter) :
    publish gates sets f false = none := by
  cases result : publish gates sets f false with
  | none => rfl
  | some out => exact Bool.noConfusion ((publish_iff gates sets f false out).mp result).2.1

end NokoLoopFindings
