-- Obligations of the public session mutations
-- (docs/migration/noko-graphql-session-mutations.md, "Checked decision").
--
-- Scope: the guarded transitions behind odin/sessionmutations and
-- odin/controlsession. D dispatches, A admissions, C confirmed settlements,
-- T finished heads used instead of a dispatch and S accepted replies. Every
-- reachable state keeps 0 ≤ C ≤ A ≤ D ≤ 1, D + T ≤ 1 and S ≤ C + T, and an
-- accepted reply has a valid request, an exact bound revision and either an
-- agreeing confirmed write or a completed head. Retirement is permanent. The
-- links to production are the native tests and the Quint replay. No `sorry`,
-- no admits and no added axioms.

namespace SessionMutations

structure St where
  reserved : Nat
  dispatches : Nat
  admissions : Nat
  settlements : Nat
  observations : Nat
  replies : Nat
  retired : Bool
  valid : Bool
  bound : Bool
  agreed : Bool
  completed : Bool

def start : St :=
  { reserved := 0, dispatches := 0, admissions := 0, settlements := 0, observations := 0, replies := 0,
    retired := false, valid := false, bound := false, agreed := false, completed := false }

-- A refusal and invalid evidence are the `refuse` step. A replayed request
-- finds its attempt spent and can only refuse.
inductive Step : St → St → Prop where
  | refuse (s : St) : Step s s
  | retire (s : St) : Step s { s with retired := true }
  | reserve (s : St) (v : Bool) (live : s.retired = false) (free : s.reserved = 0) (ok : v = true) :
      Step s { s with reserved := 1, valid := v }
  | dispatch (s : St) (exactRev : Bool) (live : s.retired = false) (held : s.reserved = 1)
      (first : s.dispatches = 0) (unused : s.observations = 0) (ok : exactRev = true) :
      Step s { s with dispatches := 1, bound := exactRev }
  | admit (s : St) (live : s.retired = false) (sent : s.dispatches = 1) (first : s.admissions = 0) :
      Step s { s with admissions := 1 }
  | settle (s : St) (readback : Bool) (admitted : s.admissions = 1) (first : s.settlements = 0)
      (ok : readback = true) :
      Step s { s with settlements := 1, agreed := readback }
  | observe (s : St) (exactRev fin : Bool) (live : s.retired = false) (held : s.reserved = 1)
      (first : s.dispatches = 0) (unused : s.observations = 0) (okRev : exactRev = true) (okFin : fin = true) :
      Step s { s with observations := 1, bound := exactRev, completed := fin }
  | reply (s : St) (live : s.retired = false) (one : s.settlements + s.observations = 1) (first : s.replies = 0) :
      Step s { s with replies := 1 }

def Good (s : St) : Prop :=
  s.settlements ≤ s.admissions ∧
  s.admissions ≤ s.dispatches ∧
  s.dispatches + s.observations ≤ s.reserved ∧
  s.reserved ≤ 1 ∧
  s.replies ≤ s.settlements + s.observations ∧
  s.replies ≤ 1 ∧
  (s.reserved = 1 → s.valid = true) ∧
  (s.dispatches = 1 → s.bound = true) ∧
  (s.settlements = 1 → s.agreed = true) ∧
  (s.observations = 1 → s.bound = true ∧ s.completed = true)

theorem start_good : Good start := by
  unfold Good start
  decide

theorem step_good (s s' : St) (h : Good s) (st : Step s s') : Good s' := by
  unfold Good at h ⊢
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := h
  cases st with
  | refuse => exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩
  | retire => exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩
  | reserve _ _ _ ok =>
    refine ⟨h1, h2, ?_, ?_, h5, h6, ?_, h8, h9, h10⟩
    · show s.dispatches + s.observations ≤ 1
      omega
    · exact Nat.le_refl 1
    · intro _
      exact ok
  | dispatch e _ _ _ _ ok =>
    refine ⟨h1, ?_, ?_, h4, h5, h6, h7, ?_, h9, ?_⟩
    · show s.admissions ≤ 1
      omega
    · show 1 + s.observations ≤ s.reserved
      omega
    · intro _
      exact ok
    · show s.observations = 1 → e = true ∧ s.completed = true
      intro seen
      exact absurd seen (by omega)
  | admit _ _ _ =>
    refine ⟨?_, ?_, h3, h4, h5, h6, h7, h8, h9, h10⟩
    · show s.settlements ≤ 1
      omega
    · show 1 ≤ s.dispatches
      omega
  | settle _ _ _ ok =>
    refine ⟨?_, h2, h3, h4, ?_, h6, h7, h8, ?_, h10⟩
    · show 1 ≤ s.admissions
      omega
    · show s.replies ≤ 1 + s.observations
      omega
    · intro _
      exact ok
  | observe _ _ _ _ _ _ okRev okFin =>
    refine ⟨h1, h2, ?_, h4, ?_, h6, h7, ?_, h9, ?_⟩
    · show s.dispatches + 1 ≤ s.reserved
      omega
    · show s.replies ≤ s.settlements + 1
      omega
    · intro _
      exact okRev
    · intro _
      exact ⟨okRev, okFin⟩
  | reply _ _ _ =>
    refine ⟨h1, h2, h3, h4, ?_, ?_, h7, h8, h9, h10⟩
    · show 1 ≤ s.settlements + s.observations
      omega
    · exact Nat.le_refl 1

inductive Reach : St → Prop where
  | init : Reach start
  | next (s s' : St) (before : Reach s) (st : Step s s') : Reach s'

theorem reach_good (s : St) (h : Reach s) : Good s := by
  induction h with
  | init => exact start_good
  | next a b _ st ih => exact step_good a b ih st

theorem accepted_needs (s : St) (h : Reach s) (accepted : s.replies = 1) :
    s.valid = true ∧ s.bound = true ∧
      ((s.settlements = 1 ∧ s.admissions = 1 ∧ s.dispatches = 1 ∧ s.agreed = true ∧ s.observations = 0) ∨
        (s.observations = 1 ∧ s.completed = true ∧ s.dispatches = 0 ∧ s.settlements = 0)) := by
  have good := reach_good s h
  unfold Good at good
  obtain ⟨h1, h2, h3, h4, h5, _, h7, h8, h9, h10⟩ := good
  have path : s.settlements = 1 ∨ s.observations = 1 := by omega
  cases path with
  | inl settled =>
    refine ⟨h7 (by omega), h8 (by omega), Or.inl ⟨settled, ?_, ?_, h9 settled, ?_⟩⟩
    · omega
    · omega
    · omega
  | inr seen =>
    refine ⟨h7 (by omega), (h10 seen).1, Or.inr ⟨seen, (h10 seen).2, ?_, ?_⟩⟩
    · omega
    · omega

-- A retired generation stays retired and never accepts again.
theorem retired_suppresses (s s' : St) (st : Step s s') (gone : s.retired = true) :
    s'.retired = true ∧ s'.replies = s.replies := by
  cases st with
  | refuse => exact ⟨gone, rfl⟩
  | retire => exact ⟨rfl, rfl⟩
  | reserve => exact ⟨gone, rfl⟩
  | dispatch => exact ⟨gone, rfl⟩
  | admit => exact ⟨gone, rfl⟩
  | settle => exact ⟨gone, rfl⟩
  | observe => exact ⟨gone, rfl⟩
  | reply live =>
    rw [live] at gone
    cases gone

-- A lost delivery never restores the attempt.
theorem attempt_never_returns (s s' : St) (st : Step s s') (spent : s.reserved = 1) : s'.reserved = 1 := by
  cases st with
  | refuse => exact spent
  | retire => exact spent
  | reserve => rfl
  | dispatch => exact spent
  | admit => exact spent
  | settle => exact spent
  | observe => exact spent
  | reply => exact spent

end SessionMutations
