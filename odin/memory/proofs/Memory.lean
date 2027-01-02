-- Proofs for the publication invariant of `odin/memory`.
--   1. Invariant. Every live row resolves to a published blob.
--   2. An accepted append keeps the invariant, adds exactly one row to the
--      named stream, leaves every other stream count alone and keeps every
--      old row. A tombstone append also keeps the invariant.
--   3. A stale expected version leaves the state unchanged.
--   4. A duplicate delivery leaves the state and the receipts unchanged.
--   5. Staging keeps the committed state, commit selects the staged append
--      and preserves the invariant, reopen discards pending work and keeps
--      the committed state.
--   6. Version decisions: empty gives one, the cap refuses.
-- Out of scope are SHA-256 correctness, SQLite durability and Odin
-- compilation. They are native obligations tested against real files.
-- No holes and no new axioms.

namespace MemoryHistory

structure Row where
  s : Nat
  v : Nat
  live : Bool
  b : Nat

structure St where
  rows : List Row
  blobs : List Nat

/-- Rows of one stream, which is also its head version. -/
def cnt (s : Nat) : List Row → Nat
  | [] => 0
  | r :: rs => (if r.s = s then 1 else 0) + cnt s rs

theorem cnt_append (s : Nat) (xs ys : List Row) :
    cnt s (xs ++ ys) = cnt s xs + cnt s ys := by
  induction xs with
  | nil => simp [cnt]
  | cons r rs ih =>
    simp only [List.cons_append, cnt, ih]
    all_goals omega

theorem cnt_snoc_self (rows : List Row) (x : Row) :
    cnt x.s (rows ++ [x]) = cnt x.s rows + 1 := by
  rw [cnt_append]
  simp [cnt]

theorem cnt_snoc_other (rows : List Row) (x : Row) (s : Nat) (h : x.s ≠ s) :
    cnt s (rows ++ [x]) = cnt s rows := by
  rw [cnt_append]
  simp [cnt, h]

/-- The invariant of the committed state. -/
def Inv (st : St) : Prop :=
  ∀ r, r ∈ st.rows → r.live = true → r.b ∈ st.blobs

/-- Publication of a live row inserts the blob and appends the row together. -/
def publishLive (st : St) (s b : Nat) : St :=
  { rows := st.rows ++ [⟨s, cnt s st.rows + 1, true, b⟩], blobs := b :: st.blobs }

/-- A tombstone has no blob. -/
def publishDead (st : St) (s : Nat) : St :=
  { rows := st.rows ++ [⟨s, cnt s st.rows + 1, false, 0⟩], blobs := st.blobs }

theorem inv_live (st : St) (s b : Nat) (h : Inv st) : Inv (publishLive st s b) := by
  intro r hr hl
  show r.b ∈ b :: st.blobs
  rcases List.mem_append.mp hr with hr | hr
  · have hb : r.b ∈ st.blobs := h r hr hl
    simp [hb]
  · have e : r = ⟨s, cnt s st.rows + 1, true, b⟩ := List.mem_singleton.mp hr
    subst e
    simp

theorem inv_dead (st : St) (s : Nat) (h : Inv st) : Inv (publishDead st s) := by
  intro r hr hl
  show r.b ∈ st.blobs
  rcases List.mem_append.mp hr with hr | hr
  · exact h r hr hl
  · have e : r = ⟨s, cnt s st.rows + 1, false, 0⟩ := List.mem_singleton.mp hr
    subst e
    simp at hl

theorem live_increments_self (st : St) (s b : Nat) :
    cnt s (publishLive st s b).rows = cnt s st.rows + 1 :=
  cnt_snoc_self st.rows ⟨s, cnt s st.rows + 1, true, b⟩

theorem live_keeps_other (st : St) (s b s' : Nat) (h : s ≠ s') :
    cnt s' (publishLive st s b).rows = cnt s' st.rows :=
  cnt_snoc_other st.rows ⟨s, cnt s st.rows + 1, true, b⟩ s' h

theorem dead_increments_self (st : St) (s : Nat) :
    cnt s (publishDead st s).rows = cnt s st.rows + 1 :=
  cnt_snoc_self st.rows ⟨s, cnt s st.rows + 1, false, 0⟩

theorem dead_keeps_other (st : St) (s s' : Nat) (h : s ≠ s') :
    cnt s' (publishDead st s).rows = cnt s' st.rows :=
  cnt_snoc_other st.rows ⟨s, cnt s st.rows + 1, false, 0⟩ s' h

/-- The appended row carries exactly the next version. -/
theorem live_version (st : St) (s b : Nat) :
    (publishLive st s b).rows = st.rows ++ [⟨s, cnt s st.rows + 1, true, b⟩] := rfl

theorem live_keeps_old (st : St) (s b : Nat) (r : Row) (h : r ∈ st.rows) :
    r ∈ (publishLive st s b).rows :=
  List.mem_append.mpr (Or.inl h)

theorem dead_keeps_old (st : St) (s : Nat) (r : Row) (h : r ∈ st.rows) :
    r ∈ (publishDead st s).rows :=
  List.mem_append.mpr (Or.inl h)

theorem live_keeps_blobs (st : St) (s b x : Nat) (h : x ∈ st.blobs) :
    x ∈ (publishLive st s b).blobs := by
  show x ∈ b :: st.blobs
  simp [h]

/-- Versions never reset. A tombstone only raises the head. -/
theorem head_monotone_dead (st : St) (s : Nat) :
    cnt s st.rows < cnt s (publishDead st s).rows := by
  rw [dead_increments_self]
  omega

/-! ## Freshness -/

def stepLive (st : St) (s b expected : Nat) : St :=
  if expected = cnt s st.rows then publishLive st s b else st

theorem step_stale (st : St) (s b expected : Nat) (h : expected ≠ cnt s st.rows) :
    stepLive st s b expected = st := by
  simp [stepLive, h]

theorem step_inv (st : St) (s b expected : Nat) (h : Inv st) :
    Inv (stepLive st s b expected) := by
  unfold stepLive
  split
  · exact inv_live st s b h
  · exact h

/-! ## Delivery receipts -/

def deliver (st : St) (seen : List Nat) (d s b expected : Nat) : St × List Nat :=
  if d ∈ seen then (st, seen) else (stepLive st s b expected, d :: seen)

theorem deliver_replay (st : St) (seen : List Nat) (d s b expected : Nat) (h : d ∈ seen) :
    deliver st seen d s b expected = (st, seen) := by
  simp [deliver, h]

/-! ## Pending publication and reopen -/

structure W where
  st : St
  pend : Option (Nat × Nat)

def stage (w : W) (s b : Nat) : W := { w with pend := some (s, b) }

def commit (w : W) : W :=
  match w.pend with
  | none => w
  | some p => { st := publishLive w.st p.1 p.2, pend := none }

def reopen (w : W) : W := { w with pend := none }

theorem stage_keeps_state (w : W) (s b : Nat) : (stage w s b).st = w.st := rfl

theorem reopen_keeps_state (w : W) : (reopen w).st = w.st := rfl

theorem reopen_discards_pending (w : W) : (reopen w).pend = none := rfl

theorem commit_inv (w : W) (h : Inv w.st) : Inv (commit w).st := by
  unfold commit
  split
  · exact h
  · exact inv_live _ _ _ h

/-! ## Version decisions -/

def nextVer (cap cur : Nat) : Option Nat :=
  if cur < cap then some (cur + 1) else none

theorem next_empty (cap : Nat) (h : 0 < cap) : nextVer cap 0 = some 1 := by
  simp [nextVer, h]

theorem next_exact (cap cur : Nat) (h : cur < cap) : nextVer cap cur = some (cur + 1) := by
  simp [nextVer, h]

theorem next_max (cap : Nat) : nextVer cap cap = none := by
  simp [nextVer]

theorem next_overflow (cap cur : Nat) (h : cap ≤ cur) : nextVer cap cur = none := by
  have h' : ¬ cur < cap := by omega
  simp [nextVer, h']

end MemoryHistory
