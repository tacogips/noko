-- Atomic per-source history of one-shot occurrences for odin/occurrence and
-- odin/eventstore.
--
-- Scope: one routine source. A state holds the accepted rows, newest first,
-- the committed cursor and the next token. A row has the selected UTC second,
-- its ledger position and its token. Three actions are enough. A tick carries
-- a selected second and a position and may add one row. An ack moves the
-- cursor over one settled row. Every other operation (preview, no match,
-- stale, skip, full, conflict, delivery, replay, a crash before or after a
-- commit) leaves the history untouched, which is the `other` action.
-- Theorems, all over histories reachable from the empty ledger:
--   * accepted seconds strictly increase along the history,
--   * each second has at most one row, so one position and one token,
--   * positions are contiguous from one and never pass the signed 64-bit
--     maximum,
--   * an exact retry of an accepted second is the identity, even after an ack,
--   * an older or equal unseen second after any ack or clock rollback changes
--     nothing, and the cursor is never used as a time,
--   * an ack leaves the history unchanged,
--   * position zero and a full history refuse.
-- This assumes atomic commits. Calendar conversion and SQLite atomicity are
-- native obligations of odin/occurrence and odin/eventstore. The link to
-- production is the decision replay in odin/occurrence/replay. Every theorem
-- is fully proved and the file adds nothing to the trusted base.

namespace OccurrenceLedger

/-- The largest signed 64-bit position. -/
def MAX : Nat := 9223372036854775807

structure Row where
  sec : Nat
  pos : Nat
  tok : Nat

/-- Rows are kept newest first. -/
structure St where
  rows : List Row
  cursor : Nat
  next : Nat

def init : St := { rows := [], cursor := 0, next := 1 }

inductive Act where
  | tick (sec pos : Nat)
  | ack
  | other

/-- Whether a row for this second already exists. -/
def has : List Row → Nat → Bool
  | [], _ => false
  | r :: t, s => (r.sec == s) || has t s

/-- Rows with this second. -/
def count : List Row → Nat → Nat
  | [], _ => 0
  | r :: t, s => (if r.sec = s then 1 else 0) + count t s

/-- The newest accepted second is strictly below the candidate. -/
def later (rows : List Row) (sec : Nat) : Bool :=
  match rows with
  | [] => true
  | r :: _ => decide (r.sec < sec)

def step (s : St) : Act → St
  | .tick sec pos =>
      if has s.rows sec = true then s
      else if s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true then
        { rows := { sec := sec, pos := pos, tok := s.next } :: s.rows, cursor := s.cursor, next := s.next + 1 }
      else s
  | .ack => if s.cursor < s.rows.length then { s with cursor := s.cursor + 1 } else s
  | .other => s

/-- The tick equation by definitional unfolding. -/
theorem step_tick (s : St) (sec pos : Nat) :
    step s (.tick sec pos) =
      if has s.rows sec = true then s
      else if s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true then
        { rows := { sec := sec, pos := pos, tok := s.next } :: s.rows, cursor := s.cursor, next := s.next + 1 }
      else s := rfl

/-- The ack equation by definitional unfolding. -/
theorem step_ack (s : St) :
    step s .ack = if s.cursor < s.rows.length then { s with cursor := s.cursor + 1 } else s := rfl

/-- Every row is strictly below the bound. -/
inductive Below (x : Nat) : List Row → Prop where
  | nil : Below x []
  | cons (r : Row) (t : List Row) : r.sec < x → Below x t → Below x (r :: t)

/-- Seconds strictly decrease from the newest row to the oldest. -/
inductive Dec : List Row → Prop where
  | nil : Dec []
  | cons (r : Row) (t : List Row) : Below r.sec t → Dec t → Dec (r :: t)

/-- Each row sits at the position equal to its depth. -/
inductive PosOk : List Row → Prop where
  | nil : PosOk []
  | cons (r : Row) (t : List Row) : r.pos = (r :: t).length → PosOk t → PosOk (r :: t)

/-- Tokens strictly decrease and stay below the bound. -/
inductive Tok : List Row → Nat → Prop where
  | nil (n : Nat) : Tok [] n
  | cons (r : Row) (t : List Row) (n : Nat) : r.tok < n → Tok t r.tok → Tok (r :: t) n

structure Inv (s : St) : Prop where
  dec : Dec s.rows
  pos : PosOk s.rows
  tok : Tok s.rows s.next
  cur : s.cursor ≤ s.rows.length
  len : s.rows.length ≤ MAX
  single : s.rows.length ≤ s.cursor + 1

theorem inv_init : Inv init :=
  { dec := Dec.nil, pos := PosOk.nil, tok := Tok.nil 1,
    cur := Nat.le_refl 0, len := Nat.zero_le _, single := Nat.zero_le _ }

theorem below_mono : ∀ (l : List Row) (x y : Nat), Below x l → x ≤ y → Below y l
  | [], _, _, _, _ => Below.nil
  | _ :: t, x, y, h, hxy => by
    cases h with
    | cons _ _ h1 h2 => exact Below.cons _ t (Nat.lt_of_lt_of_le h1 hxy) (below_mono t x y h2 hxy)

/-- A candidate above the newest second is above every accepted second. -/
theorem later_below (rows : List Row) (sec : Nat) (hd : Dec rows) (hl : later rows sec = true) :
    Below sec rows := by
  cases hd with
  | nil => exact Below.nil
  | cons r t hb _ =>
    have h1 : r.sec < sec := by
      have h2 : decide (r.sec < sec) = true := hl
      exact of_decide_eq_true h2
    exact Below.cons r t h1 (below_mono t r.sec sec hb (Nat.le_of_lt h1))

theorem inv_step (s : St) (a : Act) (h : Inv s) : Inv (step s a) := by
  cases a with
  | other => exact h
  | ack =>
    by_cases h1 : s.cursor < s.rows.length
    · have e : step s .ack = { s with cursor := s.cursor + 1 } := by
        rw [step_ack]; simp only [eq_true h1, ↓reduceIte]
      rw [e]
      exact
        { dec := h.dec, pos := h.pos, tok := h.tok,
          cur := by show s.cursor + 1 ≤ s.rows.length; omega,
          len := h.len,
          single := by show s.rows.length ≤ s.cursor + 1 + 1; have := h.single; omega }
    · have e : step s .ack = s := by
        rw [step_ack]; simp only [eq_false h1, ↓reduceIte]
      rw [e]
      exact h
  | tick sec pos =>
    by_cases h1 : has s.rows sec = true
    · have e : step s (.tick sec pos) = s := by
        rw [step_tick]; simp only [eq_true h1, ↓reduceIte]
      rw [e]
      exact h
    · by_cases h2 : (s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true)
      · have hc := h2
        obtain ⟨hcur, hpos, hmax, hlater⟩ := hc
        have e : step s (.tick sec pos) =
            { rows := { sec := sec, pos := pos, tok := s.next } :: s.rows, cursor := s.cursor, next := s.next + 1 } := by
          rw [step_tick]; simp only [eq_false h1, eq_true h2, ↓reduceIte]
        rw [e]
        exact
          { dec := Dec.cons _ _ (later_below s.rows sec h.dec hlater) h.dec,
            pos := PosOk.cons _ _ (by show pos = s.rows.length + 1; omega) h.pos,
            tok := Tok.cons _ _ _ (Nat.lt_succ_self _) h.tok,
            cur := by show s.cursor ≤ s.rows.length + 1; omega,
            len := by show s.rows.length + 1 ≤ MAX; omega,
            single := by show s.rows.length + 1 ≤ s.cursor + 1; omega }
      · have e : step s (.tick sec pos) = s := by
          rw [step_tick]; simp only [eq_false h1, eq_false h2, ↓reduceIte]
        rw [e]
        exact h

inductive Reach : St → Prop where
  | start : Reach init
  | move (s : St) (a : Act) : Reach s → Reach (step s a)

theorem reach_inv {s : St} (h : Reach s) : Inv s := by
  induction h with
  | start => exact inv_init
  | move s a _ ih => exact inv_step s a ih

theorem below_count {x : Nat} {l : List Row} (h : Below x l) : count l x = 0 := by
  induction h with
  | nil => rfl
  | cons r t hr _ ih =>
    have hne : r.sec ≠ x := Nat.ne_of_lt hr
    simp [count, hne, ih]

theorem dec_count_le_one {l : List Row} (h : Dec l) (s : Nat) : count l s ≤ 1 := by
  induction h with
  | nil => simp [count]
  | cons r t hb _ ih =>
    by_cases hs : r.sec = s
    · subst hs
      have h0 := below_count hb
      simp [count, h0]
    · simpa [count, hs] using ih

/-- Accepted seconds strictly increase. -/
theorem seconds_strictly_increase {s : St} (h : Reach s) : Dec s.rows :=
  (reach_inv h).dec

/-- Each second has at most one row, hence one position and one token. -/
theorem one_row_per_second {s : St} (h : Reach s) (sec : Nat) : count s.rows sec ≤ 1 :=
  dec_count_le_one (reach_inv h).dec sec

/-- Positions are contiguous from one and fit the signed 64-bit range. -/
theorem positions_bounded {s : St} (h : Reach s) : PosOk s.rows ∧ s.rows.length ≤ MAX :=
  ⟨(reach_inv h).pos, (reach_inv h).len⟩

/-- Tokens never repeat. -/
theorem tokens_distinct {s : St} (h : Reach s) : Tok s.rows s.next :=
  (reach_inv h).tok

/-- The committed cursor never passes the history, and at most one row is unsettled. -/
theorem cursor_bounded {s : St} (h : Reach s) : s.cursor ≤ s.rows.length ∧ s.rows.length ≤ s.cursor + 1 :=
  ⟨(reach_inv h).cur, (reach_inv h).single⟩

/-- An exact retry of an accepted second leaves history and cursor unchanged. -/
theorem retry_identity (s : St) (sec pos : Nat) (h : has s.rows sec = true) :
    step s (.tick sec pos) = s := by
  rw [step_tick]; simp only [eq_true h, ↓reduceIte]

/-- Every acceptance adds exactly one row above all older seconds. -/
theorem accept_adds_one (s : St) (sec pos : Nat) (h : Inv s) (hne : step s (.tick sec pos) ≠ s) :
    (step s (.tick sec pos)).rows.length = s.rows.length + 1 ∧ Below sec s.rows := by
  by_cases h1 : has s.rows sec = true
  · exact absurd (retry_identity s sec pos h1) hne
  · by_cases h2 : (s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true)
    · have hc := h2
      obtain ⟨_, _, _, hlater⟩ := hc
      have e : step s (.tick sec pos) =
          { rows := { sec := sec, pos := pos, tok := s.next } :: s.rows, cursor := s.cursor, next := s.next + 1 } := by
        rw [step_tick]; simp only [eq_false h1, eq_true h2, ↓reduceIte]
      rw [e]
      exact ⟨rfl, later_below s.rows sec h.dec hlater⟩
    · have e : step s (.tick sec pos) = s := by
        rw [step_tick]; simp only [eq_false h1, eq_false h2, ↓reduceIte]
      exact absurd e hne

/-- A candidate that is not above the newest accepted second changes nothing.
This covers an older unseen tick after an ack and a clock rollback. The cursor
is not an input of the time rule. -/
theorem rollback_refused (s : St) (sec pos : Nat) (hl : later s.rows sec = false) :
    step s (.tick sec pos) = s := by
  by_cases h1 : has s.rows sec = true
  · exact retry_identity s sec pos h1
  · have h2 : ¬ (s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true) := by
      intro hc
      obtain ⟨_, _, _, h4⟩ := hc
      rw [hl] at h4
      exact absurd h4 (by decide)
    rw [step_tick]; simp only [eq_false h1, eq_false h2, ↓reduceIte]

/-- The newest second of a nonempty history blocks every second at or below it. -/
theorem older_second_is_not_later (r : Row) (t : List Row) (sec : Nat) (hle : sec ≤ r.sec) :
    later (r :: t) sec = false := by
  show decide (r.sec < sec) = false
  exact decide_eq_false (by omega)

/-- An ack leaves the history unchanged. -/
theorem ack_keeps_history (s : St) : (step s .ack).rows = s.rows := by
  by_cases h1 : s.cursor < s.rows.length
  · have e : step s .ack = { s with cursor := s.cursor + 1 } := by
      rw [step_ack]; simp only [eq_true h1, ↓reduceIte]
    rw [e]
  · have e : step s .ack = s := by
      rw [step_ack]; simp only [eq_false h1, ↓reduceIte]
    exact congrArg St.rows e

/-- Position zero never inserts. -/
theorem zero_position_refused (s : St) (sec : Nat) : step s (.tick sec 0) = s := by
  by_cases h1 : has s.rows sec = true
  · exact retry_identity s sec 0 h1
  · have h2 : ¬ (s.cursor = s.rows.length ∧ 0 = s.rows.length + 1 ∧ 0 ≤ MAX ∧ later s.rows sec = true) := by
      intro hc
      obtain ⟨_, hp, _, _⟩ := hc
      omega
    rw [step_tick]; simp only [eq_false h1, eq_false h2, ↓reduceIte]

/-- A history at the maximum position never wraps. -/
theorem no_wrap (s : St) (sec pos : Nat) (hlen : s.rows.length = MAX) : step s (.tick sec pos) = s := by
  by_cases h1 : has s.rows sec = true
  · exact retry_identity s sec pos h1
  · have h2 : ¬ (s.cursor = s.rows.length ∧ pos = s.rows.length + 1 ∧ pos ≤ MAX ∧ later s.rows sec = true) := by
      intro hc
      obtain ⟨_, hp, hm, _⟩ := hc
      omega
    rw [step_tick]; simp only [eq_false h1, eq_false h2, ↓reduceIte]

/-- Zero: the first tick takes position one, a retry and an older tick change nothing. -/
theorem first_tick_then_retry_and_rollback :
    (step init (.tick 5 1)).rows.length = 1 ∧
    (step (step init (.tick 5 1)) (.tick 5 2)).rows.length = 1 ∧
    (step (step init (.tick 5 1)) (.tick 4 2)).rows.length = 1 := by
  refine ⟨?_, ?_, ?_⟩
  · first
      | decide
      | simp [step, init, has, later, MAX]
  · first
      | decide
      | simp [step, init, has, later, MAX]
  · first
      | decide
      | simp [step, init, has, later, MAX]

end OccurrenceLedger
