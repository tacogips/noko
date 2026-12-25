/-!
Admission of one family for deletion. `guarded` stands for every protection of
`odin/gcsweep/family.odin`; `facts` for every other compared field. The byte
arithmetic is proved in `odin/gcsweep/proofs/GcSweep.lean`.
-/
namespace GcDelete

inductive Mode where
  | preview
  | apply
  deriving DecidableEq

structure Session where
  id : Nat
  facts : Nat
  guarded : Bool
  deriving DecidableEq

/-- `admit_family`: apply mode, unchanged facts and no protected member. -/
def admit (m : Mode) (planned fresh : List Session) : Bool :=
  decide (m = .apply) && decide (planned = fresh) && fresh.all (fun s => !s.guarded)

/-- The members one transaction removes. -/
def deleted (m : Mode) (planned fresh : List Session) : List Session :=
  if admit m planned fresh then fresh else []

theorem family_protected (m : Mode) (planned fresh : List Session) (s : Session)
    (member : s ∈ fresh) (guard : s.guarded = true) : admit m planned fresh = false := by
  have unclear : fresh.all (fun x => !x.guarded) = false := by
    apply Bool.eq_false_iff.mpr
    intro clear
    have := List.all_eq_true.mp clear s member
    simp [guard] at this
  simp [admit, unclear]

theorem member_deleted_sound (m : Mode) (planned fresh : List Session) (s : Session)
    (gone : s ∈ deleted m planned fresh) :
    s ∈ fresh ∧ admit m planned fresh = true ∧ ∀ x ∈ fresh, x.guarded = false := by
  unfold deleted at gone
  split at gone
  · rename_i admitted
    refine ⟨gone, admitted, ?_⟩
    intro x member
    cases guard : x.guarded
    · rfl
    · have refused := family_protected m planned fresh x member guard
      rw [refused] at admitted
      cases admitted
  · cases gone

theorem preview_deletes_nothing (planned fresh : List Session) :
    deleted .preview planned fresh = [] := by
  simp [deleted, admit]

theorem changed_refused (m : Mode) (planned fresh : List Session) (differs : planned ≠ fresh) :
    admit m planned fresh = false := by
  simp [admit, differs]

theorem whole_family (m : Mode) (planned fresh : List Session) :
    deleted m planned fresh = fresh ∨ deleted m planned fresh = [] := by
  unfold deleted
  split
  · exact Or.inl rfl
  · exact Or.inr rfl

end GcDelete
