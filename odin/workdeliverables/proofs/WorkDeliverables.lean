-- Proofs for the pure association decision of `odin/workdeliverables`.
--   1. A row is inserted only when the confirmed parent is accepted, the
--      fences carried by the caller equal the current attempt and head, and
--      the staged bytes equal the signed delivery bytes.
--   2. A refused insertion changes nothing.
--   3. Insertion only appends, so old rows stay a prefix in commit order.
--   4. Starting from an empty list, every reachable state keeps the invariant
--      that each stored row was inserted under an accepted parent with the
--      signed bytes of that moment. Board moves never rewrite rows.
--   5. A changed attempt or head disables verification of an old row.
-- Premises: validated history, SHA-256 and byte equality are inputs, modeled
-- as equality of natural numbers. Out of scope: SQLite, hashing and native IO.
-- Those are exercised by the consumer, the replay and the process tests.
-- No holes, no new axioms.

namespace WorkDeliverables

structure Parent where
  attempt : Nat
  head : Nat
  accepted : Bool
  deriving DecidableEq

structure Row where
  parent : Parent
  bytes : Nat
  signed : Nat

structure S where
  cur : Parent
  signed : Nat
  rows : List Row

def allowed (s : S) (p : Parent) (b : Nat) : Prop :=
  s.cur.accepted = true ∧ p = s.cur ∧ b = s.signed

instance (s : S) (p : Parent) (b : Nat) : Decidable (allowed s p b) := by
  unfold allowed
  exact inferInstance

def insert (s : S) (p : Parent) (b : Nat) : S × Bool :=
  if allowed s p b then ({ s with rows := s.rows ++ [⟨p, b, s.signed⟩] }, true) else (s, false)

theorem insert_requires (s : S) (p : Parent) (b : Nat) (h : (insert s p b).2 = true) :
    s.cur.accepted = true ∧ p.attempt = s.cur.attempt ∧ p.head = s.cur.head ∧ b = s.signed := by
  unfold insert at h
  split at h
  · rename_i hok
    obtain ⟨ha, hp, hb⟩ := hok
    subst hp
    exact ⟨ha, rfl, rfl, hb⟩
  · simp at h

theorem insert_refused_unchanged (s : S) (p : Parent) (b : Nat) (h : (insert s p b).2 = false) :
    (insert s p b).1 = s := by
  unfold insert at h ⊢
  split at h
  · simp at h
  · rename_i hn
    simp [hn]

theorem insert_prefix (s : S) (p : Parent) (b : Nat) : s.rows <+: (insert s p b).1.rows := by
  unfold insert
  split
  · exact List.prefix_append _ _
  · exact List.prefix_refl _

-- A board move replaces the confirmed parent and the signed bytes only.
def move (s : S) (c : Parent) (sg : Nat) : S :=
  { s with cur := c, signed := sg }

theorem move_keeps_rows (s : S) (c : Parent) (sg : Nat) : (move s c sg).rows = s.rows := rfl

inductive Step : S → S → Prop where
  | ins (s : S) (p : Parent) (b : Nat) : Step s (insert s p b).1
  | mv (s : S) (c : Parent) (sg : Nat) : Step s (move s c sg)

inductive Reach : S → Prop where
  | init (c : Parent) (sg : Nat) : Reach ⟨c, sg, []⟩
  | step {s t : S} : Reach s → Step s t → Reach t

def Inv (s : S) : Prop :=
  ∀ r ∈ s.rows, r.parent.accepted = true ∧ r.bytes = r.signed

theorem reach_inv {s : S} (h : Reach s) : Inv s := by
  induction h with
  | init c sg =>
    unfold Inv
    intro r hr
    simp at hr
  | step _ hs ih =>
    cases hs with
    | ins p b =>
      unfold Inv at ih ⊢
      unfold insert
      split
      · rename_i hok
        intro r hr
        simp at hr
        rcases hr with hr | hr
        · exact ih r hr
        · subst hr
          obtain ⟨ha, hp, hb⟩ := hok
          subst hp
          exact ⟨ha, hb⟩
      · exact ih
    | mv c sg =>
      unfold Inv at ih ⊢
      intro r hr
      exact ih r hr

def verifies (s : S) (r : Row) : Bool :=
  s.cur.accepted && decide (r.parent = s.cur) && decide (r.bytes = s.signed)

theorem attempt_change_disables (s : S) (r : Row) (h : r.parent.attempt ≠ s.cur.attempt) :
    verifies s r = false := by
  unfold verifies
  have hne : r.parent ≠ s.cur := fun e => h (by rw [e])
  simp [hne]

theorem head_change_disables (s : S) (r : Row) (h : r.parent.head ≠ s.cur.head) :
    verifies s r = false := by
  unfold verifies
  have hne : r.parent ≠ s.cur := fun e => h (by rw [e])
  simp [hne]

theorem unconfirmed_disables (s : S) (r : Row) (h : s.cur.accepted = false) :
    verifies s r = false := by
  unfold verifies
  simp [h]

end WorkDeliverables
