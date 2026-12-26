-- The step after each answer of a resumable upload: `upload_next` of
-- odin/connectors/googledocs/upload.odin (docs/migration/noko-gdocs-write.md,
-- section 7).
--
-- Scope: `upload_next` only. The theorems say that an upload is reported done
-- only after a complete answer to the part that ends at the last byte, that a
-- continued upload never goes back nor starts after a byte that was not sent,
-- and that at most 256 parts are sent. Numbers are `Nat`: the Odin code only
-- compares them and adds 1 to counters of at most 256. `main` prints the table
-- that tests/google_docs/vectors prints from the Odin code; the gate compares
-- the two byte for byte. Nothing here speaks for headers, sockets or memory
-- safety. Every theorem is proved here, without a gap or an added assumption.

namespace GoogleUpload

structure Upload where
  offset : Nat
  total : Nat
  stalls : Nat
  parts : Nat

inductive Step where
  | invalid | again | done | unknown
  deriving DecidableEq

def maxStalls : Nat := 3
def maxParts : Nat := 256

def advance (u : Upload) (acked : Nat) : Upload :=
  { u with offset := acked, parts := u.parts + 1, stalls := if acked = u.offset then u.stalls + 1 else 0 }

def next (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat) : Upload × Step :=
  if complete = true then (u, if endAt = u.total then .done else .unknown)
  else if acked < u.offset ∨ endAt < acked then (u, .invalid)
  else if acked = u.total then (u, .unknown)
  else if maxStalls < (advance u acked).stalls ∨ maxParts ≤ (advance u acked).parts then (u, .invalid)
  else (advance u acked, .again)

theorem done_is_whole (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat) :
    (next u endAt complete acked).2 = Step.done ↔ complete = true ∧ endAt = u.total := by
  unfold next
  by_cases hc : complete = true
  · rw [ite_eq_left hc]
    by_cases he : endAt = u.total
    · rw [ite_eq_left he]
      exact ⟨fun _ => ⟨hc, he⟩, fun _ => rfl⟩
    · rw [ite_eq_right he]
      exact ⟨fun h => (by cases h), fun h => absurd h.2 he⟩
  · rw [ite_eq_right hc]
    have no : ¬ (complete = true ∧ endAt = u.total) := fun h => hc h.1
    by_cases h1 : acked < u.offset ∨ endAt < acked
    · rw [ite_eq_left h1]
      exact ⟨fun h => (by cases h), fun h => absurd h no⟩
    · rw [ite_eq_right h1]
      by_cases h2 : acked = u.total
      · rw [ite_eq_left h2]
        exact ⟨fun h => (by cases h), fun h => absurd h no⟩
      · rw [ite_eq_right h2]
        by_cases h3 : maxStalls < (advance u acked).stalls ∨ maxParts ≤ (advance u acked).parts
        · rw [ite_eq_left h3]
          exact ⟨fun h => (by cases h), fun h => absurd h no⟩
        · rw [ite_eq_right h3]
          exact ⟨fun h => (by cases h), fun h => absurd h no⟩

/-- What is known when the upload continues. -/
theorem again_shape (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat)
    (h : (next u endAt complete acked).2 = Step.again) :
    u.offset ≤ acked ∧ acked ≤ endAt ∧ acked ≠ u.total ∧ (next u endAt complete acked).1 = advance u acked ∧
      (advance u acked).stalls ≤ maxStalls ∧ (advance u acked).parts < maxParts := by
  unfold next at h ⊢
  by_cases hc : complete = true
  · rw [ite_eq_left hc] at h
    by_cases he : endAt = u.total
    · rw [ite_eq_left he] at h
      cases h
    · rw [ite_eq_right he] at h
      cases h
  · rw [ite_eq_right hc] at h ⊢
    by_cases h1 : acked < u.offset ∨ endAt < acked
    · rw [ite_eq_left h1] at h
      cases h
    · rw [ite_eq_right h1] at h ⊢
      by_cases h2 : acked = u.total
      · rw [ite_eq_left h2] at h
        cases h
      · rw [ite_eq_right h2] at h ⊢
        by_cases h3 : maxStalls < (advance u acked).stalls ∨ maxParts ≤ (advance u acked).parts
        · rw [ite_eq_left h3] at h
          cases h
        · rw [ite_eq_right h3]
          have ⟨low, high⟩ := not_or.mp h1
          have ⟨stalls, parts⟩ := not_or.mp h3
          exact ⟨by omega, by omega, h2, rfl, by omega, by omega⟩

theorem again_in_order (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat)
    (h : (next u endAt complete acked).2 = Step.again) (bound : endAt ≤ u.total) :
    u.offset ≤ (next u endAt complete acked).1.offset ∧ (next u endAt complete acked).1.offset ≤ endAt ∧
      (next u endAt complete acked).1.offset < u.total ∧ (next u endAt complete acked).1.total = u.total := by
  have ⟨low, high, notAll, shape, _, _⟩ := again_shape u endAt complete acked h
  rw [shape]
  refine ⟨low, high, ?_, rfl⟩
  show acked < u.total
  omega

theorem again_counts (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat)
    (h : (next u endAt complete acked).2 = Step.again) :
    (next u endAt complete acked).1.parts = u.parts + 1 ∧ (next u endAt complete acked).1.parts < 256 ∧
      (next u endAt complete acked).1.stalls ≤ 3 := by
  have ⟨_, _, _, shape, stalls, parts⟩ := again_shape u endAt complete acked h
  rw [shape]
  exact ⟨rfl, parts, stalls⟩

/-- The upload after a list of answers that all continue it; `none` otherwise. -/
def follow : Upload → List (Nat × Bool × Nat) → Option Upload
  | u, [] => some u
  | u, (endAt, complete, acked) :: rest =>
    if (next u endAt complete acked).2 = Step.again then follow (next u endAt complete acked).1 rest else none

theorem follow_counts (steps : List (Nat × Bool × Nat)) :
    ∀ u v : Upload, follow u steps = some v →
      v.parts = u.parts + steps.length ∧ (steps ≠ [] → v.parts < 256) := by
  induction steps with
  | nil =>
    intro u v h
    simp [follow] at h
    subst h
    simp
  | cons s rest ih =>
    intro u v h
    obtain ⟨endAt, complete, acked⟩ := s
    unfold follow at h
    by_cases hs : (next u endAt complete acked).2 = Step.again
    · rw [ite_eq_left hs] at h
      have count := again_counts u endAt complete acked hs
      have tail := ih (next u endAt complete acked).1 v h
      constructor
      · rw [tail.1, count.1, List.length_cons]
        omega
      · intro _
        by_cases hr : rest = []
        · subst hr
          have one := tail.1
          have small := count.2.1
          rw [List.length_nil] at one
          omega
        · exact tail.2 hr
    · rw [ite_eq_right hs] at h
      cases h

/-- With the part that ends the upload, at most 256 parts are sent. -/
theorem parts_bounded (u v : Upload) (steps : List (Nat × Bool × Nat)) (start : u.parts = 0)
    (h : follow u steps = some v) : steps.length < 256 := by
  have ⟨count, small⟩ := follow_counts steps u v h
  by_cases hr : steps = []
  · subst hr
    simp
  · have := small hr
    omega

/-- `sent` is the highest end of a part so far: no part starts after it. -/
theorem no_gap (u : Upload) (endAt : Nat) (complete : Bool) (acked sent : Nat) (_within : u.offset ≤ sent)
    (h : (next u endAt complete acked).2 = Step.again) :
    (next u endAt complete acked).1.offset ≤ max sent endAt := by
  have ⟨_, high, _, shape, _, _⟩ := again_shape u endAt complete acked h
  rw [shape]
  show acked ≤ max sent endAt
  omega

def stepName : Step → String
  | .invalid => "invalid"
  | .again => "again"
  | .done => "done"
  | .unknown => "unknown"

end GoogleUpload

open GoogleUpload in
def main : IO Unit := do
  for (offset, endAt) in [(0, 5), (0, 10), (4, 5), (4, 10), (9, 10)] do
    for stalls in [0, 2, 3] do
      for parts in [0, 254, 255] do
        for answer in ([none, some 0, some 3, some 4, some 5, some 9, some 10, some 11] : List (Option Nat)) do
          let result := next { offset := offset, total := 10, stalls := stalls, parts := parts } endAt answer.isNone (answer.getD 0)
          let shown := match answer with
            | none => "c"
            | some n => toString n
          IO.println s!"{offset} {endAt} {stalls} {parts} {shown} -> {stepName result.2} {result.1.offset} {result.1.stalls} {result.1.parts}"
