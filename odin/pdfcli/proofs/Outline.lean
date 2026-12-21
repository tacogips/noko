-- Contract obligations for the row mapping and admission of `noko pdf outline`
-- (impl-plans/noko-outline/design.md, Public contract and Admission and ownership).
--
-- Scope: mathematical models over natural numbers, booleans and finite
-- enumerations. They show that rows admitted for publication keep the library
-- order, keep levels in 0 through 15 and carry a page only in 1 through
-- pageCount (otherwise null), that a library status other than Ok publishes
-- nothing, that the library is asked only after an accepted snapshot, load and
-- page count, and that the refusing statuses map to the documented exit codes.
-- Nothing here speaks for Odin compilation, memory safety, UTF-8 validity,
-- JSON escaping, the 20000 row and 16 MiB budgets beyond the row count, the
-- parser, PDFKit, or the file system. The link to production is the replay of
-- outline.qnt against `pdfcli.execute` and the package tests. This file is
-- distinct from Pdfcli.lean, whose approved text is not touched. No `sorry`,
-- no admits, no added axioms.

namespace PdfOutline

abbrev MAXLEVEL : Nat := 15
abbrev MAXDOC : Nat := 100000
abbrev MAXROWS : Nat := 20000

/-! ## Rows -/

/-- One library row. `title` is the byte length of the title (zero is refused). -/
structure Row where
  title : Nat
  depth : Nat
  hasPage : Bool
  page : Nat

/-- The row the command would print: level and page, with `none` printed as null. -/
def mapRow (r : Row) : Nat × Option Nat :=
  (r.depth, if r.hasPage then some r.page else none)

/-- A row the library may hand back: nonempty title, level 0 to 15, and a page pair
that is either (true, 1 to pageCount) or (false, 0). -/
def RowOk (pages : Nat) (r : Row) : Prop :=
  1 ≤ r.title ∧ r.depth ≤ MAXLEVEL ∧
  (r.hasPage = true → 1 ≤ r.page ∧ r.page ≤ pages) ∧
  (r.hasPage = false → r.page = 0)

instance (pages : Nat) (r : Row) : Decidable (RowOk pages r) := by
  unfold RowOk; infer_instance

/-- Admission of a whole result. Order is the list order. -/
def Admit (pages : Nat) (rows : List Row) : Prop :=
  rows.length ≤ MAXROWS ∧ ∀ r, r ∈ rows → RowOk pages r

instance (pages : Nat) (rows : List Row) : Decidable (Admit pages rows) := by
  unfold Admit; infer_instance

inductive Status where
  | ok | invalid | noMemory | entryLimit | byteLimit | workLimit | overflow
  deriving DecidableEq

/-- What stdout may carry: only an Ok result whose rows are all admitted. -/
def publish (st : Status) (pages : Nat) (rows : List Row) : Option (List (Nat × Option Nat)) :=
  match st with
  | Status.ok => if Admit pages rows then some (rows.map mapRow) else none
  | _ => none

/-- A status other than Ok never publishes, whatever rows came with it. -/
theorem publish_error (st : Status) (h : st ≠ Status.ok) (pages : Nat) (rows : List Row) :
    publish st pages rows = none := by
  cases st <;> first | exact absurd rfl h | rfl

theorem publish_sound {st : Status} {pages : Nat} {rows : List Row} {out : List (Nat × Option Nat)}
    (h : publish st pages rows = some out) :
    st = Status.ok ∧ Admit pages rows ∧ out = rows.map mapRow := by
  cases st with
  | ok =>
    by_cases hadm : Admit pages rows
    · simp [publish, hadm] at h
      exact ⟨rfl, hadm, h.symm⟩
    · simp [publish, hadm] at h
  | invalid => simp [publish] at h
  | noMemory => simp [publish] at h
  | entryLimit => simp [publish] at h
  | byteLimit => simp [publish] at h
  | workLimit => simp [publish] at h
  | overflow => simp [publish] at h

/-- Order and count are the library's: one printed row per library row, in order. -/
theorem publish_order {st : Status} {pages : Nat} {rows : List Row} {out : List (Nat × Option Nat)}
    (h : publish st pages rows = some out) : out = rows.map mapRow ∧ out.length = rows.length := by
  obtain ⟨_, _, hout⟩ := publish_sound h
  refine ⟨hout, ?_⟩
  rw [hout]
  exact List.length_map _

theorem publish_row_cap {st : Status} {pages : Nat} {rows : List Row} {out : List (Nat × Option Nat)}
    (h : publish st pages rows = some out) : out.length ≤ MAXROWS := by
  obtain ⟨_, hadm, _⟩ := publish_sound h
  obtain ⟨_, hlen⟩ := publish_order h
  rw [hlen]
  exact hadm.1

/-- Every printed level is 0 through 15. -/
theorem publish_levels {st : Status} {pages : Nat} {rows : List Row} {out : List (Nat × Option Nat)}
    (h : publish st pages rows = some out) : ∀ x, x ∈ out → x.1 ≤ MAXLEVEL := by
  obtain ⟨_, hadm, hout⟩ := publish_sound h
  intro x hx
  rw [hout] at hx
  obtain ⟨r, hr, hrx⟩ := List.mem_map.mp hx
  have hdepth : r.depth ≤ MAXLEVEL := (hadm.2 r hr).2.1
  rw [← hrx]
  exact hdepth

/-- A printed page is one-based and inside the document; everything else prints null. -/
theorem publish_pages {st : Status} {pages : Nat} {rows : List Row} {out : List (Nat × Option Nat)}
    (h : publish st pages rows = some out) :
    ∀ x, x ∈ out → ∀ p, x.2 = some p → 1 ≤ p ∧ p ≤ pages := by
  obtain ⟨_, hadm, hout⟩ := publish_sound h
  intro x hx p hp
  rw [hout] at hx
  obtain ⟨r, hr, hrx⟩ := List.mem_map.mp hx
  have hrow := hadm.2 r hr
  have hx2 : (mapRow r).2 = some p := by rw [hrx]; exact hp
  by_cases hh : r.hasPage = true
  · simp [mapRow, hh] at hx2
    have hb := hrow.2.2.1 hh
    rw [← hx2]
    exact hb
  · simp [mapRow, hh] at hx2

/-- A row prints null exactly when the library said the destination did not resolve. -/
theorem mapRow_null (r : Row) : (mapRow r).2 = none ↔ r.hasPage = false := by
  cases h : r.hasPage <;> simp [mapRow, h]

/-! ## Admission before the library call -/

inductive Load where
  | ok | invalid | encrypted | noMemory
  deriving DecidableEq

/-- How far a run goes: 0 snapshot refused, 1 load refused, 2 page count refused,
3 the library is asked. `snap` is "snapshot Ok", `pagesOk` is "1 ≤ pages ≤ 100000". -/
def stage (snap : Bool) (load : Load) (pagesOk : Bool) : Nat :=
  if snap = false then 0
  else match load with
    | Load.ok => if pagesOk = true then 3 else 2
    | _ => 1

theorem stage_outline_needs_all (snap : Bool) (load : Load) (pagesOk : Bool)
    (h : stage snap load pagesOk = 3) : snap = true ∧ load = Load.ok ∧ pagesOk = true := by
  cases snap <;> cases load <;> cases pagesOk <;> revert h <;> decide

/-- An encrypted document, even an unlocked one, never reaches the library. -/
theorem stage_encrypted_stops (snap : Bool) (pagesOk : Bool) :
    stage snap Load.encrypted pagesOk ≤ 1 := by
  cases snap <;> cases pagesOk <;> decide

theorem pagesOk_iff (n : Nat) : decide (1 ≤ n ∧ n ≤ MAXDOC) = true ↔ (1 ≤ n ∧ n ≤ MAXDOC) :=
  decide_eq_true_iff

/-! ## Exit codes of the library statuses -/

def exitOf : Status → Nat
  | Status.ok => 0
  | Status.invalid => 1
  | Status.overflow => 1
  | Status.noMemory => 1
  | Status.entryLimit => 5
  | Status.byteLimit => 5
  | Status.workLimit => 5

theorem exit_refusals (st : Status) (h : st ≠ Status.ok) : exitOf st = 1 ∨ exitOf st = 5 := by
  cases st <;> first | exact absurd rfl h | decide

end PdfOutline
