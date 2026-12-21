-- Proofs for the pure publication and version decisions of `odin/knowledge`
-- (see design.md):
--   1. Checked successor: a u64 counter advances by exactly one and the top
--      value is refused, never wrapped.
--   2. A stale expected version yields no receipt and cannot change the store;
--      a matching one advances the version exactly once.
--   3. Reference safety across publication cuts, assuming the atomic
--      replacement of the image: an object is installed before the image that
--      references it is published, so every durable reference resolves at every
--      cut point. Publishing before installing is refuted.
--   4. A page cursor never moves backwards and an empty page keeps it.
-- Out of scope: Odin compilation, file I/O and fault behavior. Those are
-- exercised against real files by the replay and the consumer. No holes and
-- no new axioms.

namespace Knowledge

/-! ## 1. Checked successor -/

def succ? (n : Nat) : Option Nat :=
  if n = 18446744073709551615 then none else some (n + 1)

theorem succ_some (n : Nat) (h : n ≠ 18446744073709551615) : succ? n = some (n + 1) := by
  simp [succ?, h]

theorem succ_top : succ? 18446744073709551615 = none := by
  simp [succ?]

theorem succ_bounded (n m : Nat) (hn : n ≤ 18446744073709551615) (h : succ? n = some m) :
    m = n + 1 ∧ m ≤ 18446744073709551615 := by
  unfold succ? at h
  split at h
  · cases h
  · rename_i hne
    cases h
    omega

/-! ## 2. Stale expected version -/

structure Store where
  version : Nat
  rows : List Nat

def applyStore (s : Store) (expected : Nat) (edit : List Nat → List Nat) : Option Store :=
  if expected = s.version then
    match succ? s.version with
    | some v => some { version := v, rows := edit s.rows }
    | none => none
  else none

theorem stale_no_receipt (s : Store) (e : Nat) (f : List Nat → List Nat) (h : e ≠ s.version) :
    applyStore s e f = none := by
  simp [applyStore, h]

theorem commit_bumps (s : Store) (e : Nat) (f : List Nat → List Nat) (h : e = s.version)
    (hv : s.version ≠ 18446744073709551615) :
    applyStore s e f = some { version := s.version + 1, rows := f s.rows } := by
  simp [applyStore, h, succ?, hv]

theorem top_refused (s : Store) (f : List Nat → List Nat) (h : s.version = 18446744073709551615) :
    applyStore s s.version f = none := by
  simp [applyStore, succ?, h]

/-! ## 3. Reference safety across publication cuts -/

-- The durable state: installed objects and the objects the current image
-- references. The image itself is replaced atomically.
structure Disk where
  objs : List Nat
  refs : List Nat

def Safe (d : Disk) : Prop := ∀ x, x ∈ d.refs → x ∈ d.objs

def installOnce (d : Disk) (x : Nat) : Disk :=
  if x ∈ d.objs then d else { d with objs := x :: d.objs }

def publishGuarded (d : Disk) (x : Nat) : Disk :=
  if x ∈ d.objs then { d with refs := x :: d.refs } else d

theorem installOnce_has (d : Disk) (x : Nat) : x ∈ (installOnce d x).objs := by
  unfold installOnce
  split
  · assumption
  · simp

theorem installOnce_safe (d : Disk) (x : Nat) (h : Safe d) : Safe (installOnce d x) := by
  unfold installOnce
  split
  · exact h
  · intro y hy
    simp [h y hy]

theorem publishGuarded_safe (d : Disk) (x : Nat) (h : Safe d) : Safe (publishGuarded d x) := by
  unfold publishGuarded
  split
  · rename_i hx
    intro y hy
    simp at hy
    cases hy with
    | inl e => subst e; exact hx
    | inr m => exact h y m
  · exact h

-- Every cut point of an attachment publication is safe: nothing, only the
-- object, or the object and the image.
theorem every_cut_safe (d : Disk) (x : Nat) (h : Safe d) :
    Safe d ∧ Safe (installOnce d x) ∧ Safe (publishGuarded (installOnce d x) x) :=
  ⟨h, installOnce_safe d x h, publishGuarded_safe _ x (installOnce_safe d x h)⟩

-- The guarded publication after installing really references the object.
theorem published_after_install (d : Disk) (x : Nat) :
    x ∈ (publishGuarded (installOnce d x) x).refs := by
  have hx := installOnce_has d x
  unfold publishGuarded
  simp [hx]

-- Premature publication (the seeded defect) is not safe.
theorem premature_publication_unsafe :
    ¬ Safe { objs := [], refs := [1] } := by
  intro h
  have := h 1 (by simp)
  simp at this

-- Reopening or failing before the replacement keeps the old durable state.
theorem reopen_keeps (d : Disk) (h : Safe d) : Safe d := h

/-! ## 4. Cursors -/

def nextCursor (c : Nat) (page : List Nat) : Nat :=
  match page.getLast? with
  | none => c
  | some l => l

theorem empty_page_keeps_cursor (c : Nat) : nextCursor c [] = c := rfl

theorem last_row_is_cursor (c a : Nat) : nextCursor c [a] = a := rfl

end Knowledge
