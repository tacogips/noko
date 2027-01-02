-- Receipt and cursor safety for odin/eventstore.
--
-- Scope: one source of the event ledger. A state holds the committed cursor,
-- the receipt count, the set of confirmed positions and at most one unsettled
-- position. Three actions are enough. A receive may add the one unsettled
-- position. An ack carries two verdicts, token correctness and verified sink
-- evidence, and may confirm. Every other operation (deliver, replay,
-- cancellation, uncertain marking, overlap, conflict, gap) leaves cursor,
-- receipts and confirmed positions untouched, which is the `other` action.
-- Theorems, all over histories reachable from the empty ledger:
--   * the confirmed positions are exactly 1 up to the cursor, so the cursor
--     equals its contiguous confirmed prefix,
--   * the receipt count equals the cursor, one receipt per confirmed position,
--   * the cursor never decreases, never wraps and never passes the signed
--     64-bit maximum,
--   * the cursor moves only through one ack that carries a matching token,
--     verified evidence and the one unsettled next position,
--   * a repeated ack is the identity,
--   * wrong authority, a wrong position and the maximum cursor cannot advance.
-- This assumes atomic commits and truthful evidence checks. The native tests
-- in odin/eventstore own those assumptions. The link to production is the
-- policy replay in odin/eventstore/policy/replay. Every theorem is fully
-- proved and the file adds nothing to the trusted base.

namespace EventDelivery

/-- The largest signed 64-bit cursor value. -/
def MAX : Nat := 9223372036854775807

structure St where
  cursor : Nat
  receipts : Nat
  conf : Nat → Bool
  pending : Option Nat

def init : St :=
  { cursor := 0, receipts := 0, conf := fun _ => false, pending := none }

inductive Act where
  | receive (p : Nat)
  | ack (p : Nat) (tokenOk evidenceOk : Bool)
  | other

def step (s : St) : Act → St
  | .receive p =>
      if s.pending = none ∧ p = s.cursor + 1 ∧ s.cursor < MAX then
        { s with pending := some p }
      else s
  | .ack p t e =>
      if t = true ∧ e = true ∧ s.pending = some p ∧ p = s.cursor + 1 ∧ s.cursor < MAX then
        { cursor := p, receipts := s.receipts + 1,
          conf := fun q => s.conf q || decide (q = p), pending := none }
      else s
  | .other => s

def Inv (s : St) : Prop :=
  s.receipts = s.cursor ∧ s.cursor ≤ MAX ∧
  (∀ q, s.conf q = true ↔ (1 ≤ q ∧ q ≤ s.cursor)) ∧
  (∀ p, s.pending = some p → p = s.cursor + 1)

theorem init_inv : Inv init := by
  refine ⟨rfl, ?_, ?_, ?_⟩
  · show 0 ≤ MAX
    exact Nat.zero_le _
  · intro q
    constructor
    · intro h
      first
        | (simp [init] at h)
        | exact absurd h (by decide)
    · intro h
      have h2 : q ≤ 0 := h.2
      have h1 : 1 ≤ q := h.1
      omega
  · intro p h
    simp [init] at h

theorem step_inv (s : St) (a : Act) (h : Inv s) : Inv (step s a) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  cases a with
  | other => exact ⟨h1, h2, h3, h4⟩
  | receive p =>
    simp only [step]
    split
    · rename_i hc
      obtain ⟨_, hp, _⟩ := hc
      refine ⟨h1, h2, h3, ?_⟩
      intro q hq
      have hq' : p = q := Option.some.inj hq
      show q = s.cursor + 1
      omega
    · exact ⟨h1, h2, h3, h4⟩
  | ack p t e =>
    simp only [step]
    split
    · rename_i hc
      obtain ⟨_, _, _, hp, hlt⟩ := hc
      refine ⟨?_, ?_, ?_, ?_⟩
      · show s.receipts + 1 = p
        omega
      · show p ≤ MAX
        omega
      · intro q
        show ((s.conf q || decide (q = p)) = true) ↔ (1 ≤ q ∧ q ≤ p)
        simp only [Bool.or_eq_true, decide_eq_true_eq]
        constructor
        · rintro (hq | hq)
          · have := (h3 q).mp hq
            omega
          · omega
        · intro hq
          by_cases hqp : q = p
          · exact Or.inr hqp
          · exact Or.inl ((h3 q).mpr (by omega))
      · intro q hq
        simp at hq
    · exact ⟨h1, h2, h3, h4⟩

inductive Reach : St → Prop
  | start : Reach init
  | next {s : St} (a : Act) : Reach s → Reach (step s a)

/-- Every reachable ledger state satisfies the invariant. -/
theorem reach_inv {s : St} (h : Reach s) : Inv s := by
  induction h with
  | start => exact init_inv
  | next a _ ih => exact step_inv _ a ih

/-- The cursor equals its contiguous confirmed prefix. -/
theorem cursor_is_contiguous_prefix {s : St} (h : Reach s) :
    ∀ q, s.conf q = true ↔ (1 ≤ q ∧ q ≤ s.cursor) :=
  (reach_inv h).2.2.1

/-- One receipt per confirmed position. -/
theorem receipts_match_cursor {s : St} (h : Reach s) : s.receipts = s.cursor :=
  (reach_inv h).1

/-- The cursor never passes the signed 64-bit maximum. -/
theorem cursor_bounded {s : St} (h : Reach s) : s.cursor ≤ MAX :=
  (reach_inv h).2.1

theorem cursor_mono (s : St) (a : Act) : s.cursor ≤ (step s a).cursor := by
  cases a with
  | other => exact Nat.le_refl _
  | receive p =>
    simp only [step]
    split <;> exact Nat.le_refl _
  | ack p t e =>
    simp only [step]
    split
    · rename_i hc
      obtain ⟨_, _, _, hp, _⟩ := hc
      show s.cursor ≤ p
      omega
    · exact Nat.le_refl _

/-- The cursor moves only through one ack with a matching token, verified
evidence and the one unsettled next position. -/
theorem advances_only_by_matching_ack (s : St) (a : Act)
    (hne : (step s a).cursor ≠ s.cursor) :
    ∃ p, a = Act.ack p true true ∧ s.pending = some p ∧ p = s.cursor + 1 := by
  cases a with
  | other => exact (hne rfl).elim
  | receive p =>
    simp only [step] at hne
    split at hne <;> exact (hne rfl).elim
  | ack p t e =>
    simp only [step] at hne
    split at hne
    · rename_i hc
      obtain ⟨ht, he, hpend, hp, _⟩ := hc
      subst ht
      subst he
      exact ⟨p, rfl, hpend, hp⟩
    · exact (hne rfl).elim

/-- The cursor of a state at the maximum cannot wrap or move. -/
theorem no_wrap (s : St) (a : Act) (h : Inv s) (hm : s.cursor = MAX) :
    (step s a).cursor = MAX := by
  have h1 := (step_inv s a h).2.1
  have h2 := cursor_mono s a
  omega

/-- Wrong authority cannot change anything. -/
theorem wrong_authority_is_identity (s : St) (p : Nat) (t e : Bool)
    (h : ¬ (t = true ∧ e = true)) : step s (.ack p t e) = s := by
  have hn : ¬ (t = true ∧ e = true ∧ s.pending = some p ∧ p = s.cursor + 1 ∧ s.cursor < MAX) :=
    fun hc => h ⟨hc.1, hc.2.1⟩
  simp only [step, hn, ↓reduceIte]

/-- A wrong position cannot change anything. -/
theorem wrong_position_is_identity (s : St) (p : Nat) (t e : Bool)
    (h : p ≠ s.cursor + 1) : step s (.ack p t e) = s := by
  have hn : ¬ (t = true ∧ e = true ∧ s.pending = some p ∧ p = s.cursor + 1 ∧ s.cursor < MAX) :=
    fun hc => h hc.2.2.2.1
  simp only [step, hn, ↓reduceIte]

/-- With nothing unsettled an ack cannot change anything. -/
theorem ack_when_not_pending (s : St) (p : Nat) (t e : Bool)
    (h : s.pending = none) : step s (.ack p t e) = s := by
  have hn : ¬ (t = true ∧ e = true ∧ s.pending = some p ∧ p = s.cursor + 1 ∧ s.cursor < MAX) := by
    intro hc
    obtain ⟨_, _, hp, _⟩ := hc
    rw [h] at hp
    simp at hp
  simp only [step, hn, ↓reduceIte]

/-- A repeated ack is the identity. -/
theorem ack_idempotent (s : St) (p : Nat) (t e : Bool) :
    step (step s (.ack p t e)) (.ack p t e) = step s (.ack p t e) := by
  by_cases hc : (t = true ∧ e = true ∧ s.pending = some p ∧ p = s.cursor + 1 ∧ s.cursor < MAX)
  · have h1 : step s (.ack p t e) =
        { cursor := p, receipts := s.receipts + 1,
          conf := fun q => s.conf q || decide (q = p), pending := none } := by
      simp only [step, hc, and_self, ↓reduceIte]
    rw [h1]
    exact ack_when_not_pending _ p t e rfl
  · have h1 : step s (.ack p t e) = s := by
      simp only [step, hc, ↓reduceIte]
    simp only [h1]

/-- At the maximum cursor a receive changes nothing. -/
theorem receive_at_max_is_identity (s : St) (p : Nat) (h : s.cursor = MAX) :
    step s (.receive p) = s := by
  have hn : ¬ (s.pending = none ∧ p = s.cursor + 1 ∧ s.cursor < MAX) := by
    intro hc
    obtain ⟨_, _, h3⟩ := hc
    omega
  simp only [step, hn, ↓reduceIte]

/-- Zero: the first receive takes position one and an ack confirms it. -/
theorem zero_then_one :
    (step (step init (.receive 1)) (.ack 1 true true)).cursor = 1 := by
  have h : (0 : Nat) < MAX := by
    first
      | decide
      | (unfold MAX; omega)
  first
    | decide
    | simp [step, init, h]

end EventDelivery
