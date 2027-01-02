-- Formal contract for the commit decision of odin/gcsweep.
--
-- Proved here with core Lean only:
--   * committed identities stay duplicate free;
--   * every new commit names an entry that was selected, idle, eligible and
--     unchanged, in apply mode and with verified authority;
--   * preview and unverified authority commit nothing;
--   * stale and busy entries are refused;
--   * checked subtraction of removed bytes conserves the total.
-- Native identity, exclusion and IO remain separate obligations.

namespace GcSweep

structure Entry where
  id : Nat
  selected : Bool
  busy : Bool
  planned : Nat
  fresh : Nat
  eligible : Bool

def admits (live verified : Bool) (seen : List Nat) (e : Entry) : Bool :=
  live && verified && e.selected && !seen.contains e.id && !e.busy && (e.planned == e.fresh) && e.eligible

def sweep (live verified : Bool) : List Entry → List Nat → List Nat
  | [], seen => seen
  | e :: es, seen =>
    if admits live verified seen e then sweep live verified es (e.id :: seen)
    else sweep live verified es seen

theorem admits_iff (a v : Bool) (seen : List Nat) (e : Entry) :
    admits a v seen e = true ↔
      a = true ∧ v = true ∧ e.selected = true ∧ e.id ∉ seen ∧ e.busy = false ∧
        e.planned = e.fresh ∧ e.eligible = true := by
  simp [admits, and_assoc]

theorem sweep_nodup (a v : Bool) (es : List Entry) (seen : List Nat) (h : seen.Nodup) :
    (sweep a v es seen).Nodup := by
  induction es generalizing seen with
  | nil => exact h
  | cons e es ih =>
    unfold sweep
    split
    · rename_i k
      exact ih _ (List.nodup_cons.mpr ⟨((admits_iff a v seen e).mp k).2.2.2.1, h⟩)
    · exact ih _ h

def Justified (a v : Bool) (es : List Entry) (x : Nat) : Prop :=
  ∃ e, e ∈ es ∧ e.id = x ∧ a = true ∧ v = true ∧ e.selected = true ∧ e.busy = false ∧
    e.planned = e.fresh ∧ e.eligible = true

theorem justified_later (a v : Bool) (e : Entry) (es : List Entry) (x : Nat)
    (h : Justified a v es x) : Justified a v (e :: es) x := by
  obtain ⟨f, member, rest⟩ := h
  exact ⟨f, List.mem_cons_of_mem _ member, rest⟩

theorem sweep_sound (a v : Bool) (es : List Entry) (seen : List Nat) (x : Nat)
    (h : x ∈ sweep a v es seen) : x ∈ seen ∨ Justified a v es x := by
  induction es generalizing seen with
  | nil => exact Or.inl h
  | cons e es ih =>
    unfold sweep at h
    split at h
    · rename_i k
      have g := (admits_iff a v seen e).mp k
      cases ih _ h with
      | inl m =>
        cases List.mem_cons.mp m with
        | inl same =>
          exact Or.inr ⟨e, List.mem_cons.mpr (Or.inl rfl), same.symm, g.1, g.2.1, g.2.2.1,
            g.2.2.2.2.1, g.2.2.2.2.2.1, g.2.2.2.2.2.2⟩
        | inr old => exact Or.inl old
      | inr later => exact Or.inr (justified_later a v e es x later)
    · cases ih _ h with
      | inl old => exact Or.inl old
      | inr later => exact Or.inr (justified_later a v e es x later)

theorem preview_commits_nothing (v : Bool) (es : List Entry) (seen : List Nat) :
    sweep false v es seen = seen := by
  induction es generalizing seen with
  | nil => rfl
  | cons e es ih =>
    have k : admits false v seen e = false := by simp [admits]
    unfold sweep
    split
    · rename_i admitted
      rw [k] at admitted
      contradiction
    · exact ih seen

theorem unverified_commits_nothing (a : Bool) (es : List Entry) (seen : List Nat) :
    sweep a false es seen = seen := by
  induction es generalizing seen with
  | nil => rfl
  | cons e es ih =>
    have k : admits a false seen e = false := by simp [admits]
    unfold sweep
    split
    · rename_i admitted
      rw [k] at admitted
      contradiction
    · exact ih seen

theorem stale_refused (a v : Bool) (seen : List Nat) (e : Entry) (h : e.planned ≠ e.fresh) :
    admits a v seen e = false := by
  cases k : admits a v seen e with
  | false => rfl
  | true => exact absurd ((admits_iff a v seen e).mp k).2.2.2.2.2.1 h

theorem busy_refused (a v : Bool) (seen : List Nat) (e : Entry) (h : e.busy = true) :
    admits a v seen e = false := by
  cases k : admits a v seen e with
  | false => rfl
  | true =>
    have idle := ((admits_iff a v seen e).mp k).2.2.2.2.1
    rw [h] at idle
    contradiction

def subtract : Nat → List Nat → Option Nat
  | remaining, [] => some remaining
  | remaining, x :: xs => if x ≤ remaining then subtract (remaining - x) xs else none

def total : List Nat → Nat
  | [] => 0
  | x :: xs => x + total xs

theorem subtract_conserves (removed : List Nat) (initial rest : Nat)
    (h : subtract initial removed = some rest) : rest + total removed = initial := by
  induction removed generalizing initial with
  | nil =>
    unfold subtract at h
    injection h with h
    unfold total
    omega
  | cons x xs ih =>
    unfold subtract at h
    split at h
    · have step := ih _ h
      unfold total
      omega
    · contradiction

example : sweep true true [⟨1, true, false, 7, 7, true⟩, ⟨1, true, false, 7, 7, true⟩] [] = [1] := by decide
example : sweep true true [⟨1, true, false, 7, 8, true⟩] [] = [] := by decide
example : sweep false true [⟨1, true, false, 7, 7, true⟩] [] = [] := by decide
example : subtract 10 [4, 6] = some 0 := by decide
example : subtract 3 [4] = none := by decide

end GcSweep
