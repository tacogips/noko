-- Retry safety of local event reconciliation for odin/eventstore.
-- Design: docs/migration/noko-event-reconciliation.md.
--
-- Scope: the active head of one source, always the event at position
-- cursor + 1. A state holds the committed cursor, the receipt count, the phase,
-- the revision and the durable effect history of the head: the number of
-- attempts, whether any generation was ever armed or published, the state of the
-- current attempt (0 unarmed, 1 armed, 2 linked), whether an owner is open, the
-- number of final links ever made, the final leaf (present, altered), a
-- staging leftover, the quarantine seal, the number of retry grants and the
-- effect measure recorded at the last grant.
--
-- Every flag and phase is a natural number so that each case below is linear
-- arithmetic. Phases: 0 pending, 1 issued, 2 uncertain. Flags are 0 or 1 and the
-- invariant says so. The confirmed phase is not a state of the head. A
-- confirmation resets the head to the fresh next event, which is exactly the
-- confirmed-prefix projection of Delivery.lean.
--
-- Actions: issue, stage, arm, link, publish, lose (owner loss and the next
-- writer closing the owner, or a failed or interrupted attempt), delete and
-- alter of the final leaf, retry, quarantine and ack. The reconcile requests
-- carry the request-level facts as 0/1 numbers: known (evidence is not
-- unknown), so (sole-writer custody) and ok (authorized, current revision,
-- right sink, not cancelled). Repeated calls are the same actions again.
--
-- Theorems, over histories reachable from the initial head:
--   * a retry grant implies zero prior effects: no link, no arm, no publication,
--     no open owner, no staged leftover, no final leaf, and it leaves no live
--     publication right,
--   * at most one final link per event, also across retries,
--   * reconcile requests never change cursor or receipts, a quarantined head
--     never moves the cursor and never issues or acks again,
--   * the cursor and receipts project onto the confirmed-prefix model of
--     Delivery.lean: they stay put or take one ack step from cursor to
--     cursor + 1, never past the signed 64-bit maximum,
--   * repeated retry, quarantine and ack calls are the identity,
--   * armed history and a deleted final after a link are never retried,
--   * a successful retry then ack is reachable, as are the signed boundary
--     cases.
-- Native checks own locking, evidence collection and commit assumptions. The
-- link to production is the replay in odin/eventstore/policy/reconcile_replay.
-- Every theorem is fully proved and nothing is added to the trusted base.

namespace EventReconcile

/-- The largest signed 64-bit cursor value. -/
def MAX : Nat := 9223372036854775807

theorem max_is_i64_max : MAX + 1 = 9223372036854775808 := by decide

structure St where
  cursor : Nat
  receipts : Nat
  rev : Nat
  ph : Nat
  att : Nat
  anyArm : Nat
  anyPub : Nat
  arm : Nat
  opn : Nat
  links : Nat
  fin : Nat
  alt : Nat
  stage : Nat
  quar : Nat
  grants : Nat
  gfx : Nat

def init : St :=
  { cursor := 0, receipts := 0, rev := 1, ph := 0, att := 0, anyArm := 0, anyPub := 0,
    arm := 0, opn := 0, links := 0, fin := 0, alt := 0, stage := 0, quar := 0,
    grants := 0, gfx := 0 }

inductive Act where
  | issue
  | stage
  | arm
  | link
  | publish
  | lose
  | delete
  | alter
  | retry (known so ok : Nat)
  | quarantine (known so ok : Nat)
  | ack (ok : Nat)

def step (s : St) : Act → St
  | .issue =>
      if s.ph = 0 ∧ s.quar = 0 then
        { s with ph := 1, att := s.att + 1, opn := 1, arm := 0, stage := 0, rev := s.rev + 1 }
      else s
  | .stage =>
      if s.ph = 1 ∧ s.opn = 1 ∧ s.stage = 0 ∧ s.arm = 0 then { s with stage := 1 } else s
  | .arm =>
      if s.ph = 1 ∧ s.opn = 1 ∧ s.stage = 1 ∧ s.arm = 0 then { s with arm := 1, anyArm := 1 } else s
  | .link =>
      if s.ph = 1 ∧ s.opn = 1 ∧ s.arm = 1 then
        { s with arm := 2, links := 1, fin := 1, stage := 0 }
      else s
  | .publish =>
      if s.ph = 1 ∧ s.opn = 1 ∧ s.arm = 2 then
        { s with opn := 0, anyPub := 1, rev := s.rev + 1 }
      else s
  | .lose =>
      if s.ph = 1 ∧ s.opn = 1 then { s with ph := 2, opn := 0, rev := s.rev + 1 } else s
  | .delete => if s.fin = 1 then { s with fin := 0, alt := 0 } else s
  | .alter => if s.fin = 1 then { s with alt := 1 } else s
  | .retry k so ok =>
      if s.ph = 2 ∧ s.quar = 0 ∧ k = 1 ∧ ok = 1 ∧ s.fin = 0 ∧ so = 1 ∧ 0 < s.att ∧
          s.anyArm = 0 ∧ s.anyPub = 0 ∧ s.opn = 0 ∧ s.stage = 0 then
        { s with ph := 0, rev := s.rev + 1, grants := s.grants + 1,
                 gfx := s.links + s.anyArm + s.anyPub }
      else s
  | .quarantine k so ok =>
      if s.ph = 2 ∧ s.quar = 0 ∧ k = 1 ∧ ok = 1 ∧
          ((s.fin = 1 ∧ s.alt = 1) ∨
           (s.fin = 0 ∧ ¬ (so = 1 ∧ 0 < s.att ∧ s.anyArm = 0 ∧ s.anyPub = 0 ∧
                           s.opn = 0 ∧ s.stage = 0))) then
        { s with quar := 1, rev := s.rev + 1 }
      else s
  | .ack ok =>
      if ok = 1 ∧ (s.ph = 1 ∨ s.ph = 2) ∧ s.fin = 1 ∧ s.alt = 0 ∧ s.quar = 0 ∧ s.cursor < MAX then
        { s with cursor := s.cursor + 1, receipts := s.receipts + 1, rev := s.rev + 1,
                 ph := 0, att := 0, anyArm := 0, anyPub := 0, arm := 0, opn := 0,
                 links := 0, fin := 0, alt := 0, stage := 0, quar := 0, grants := 0, gfx := 0 }
      else s

def Inv (s : St) : Prop :=
  s.receipts = s.cursor ∧ s.cursor ≤ MAX ∧
  s.links ≤ 1 ∧ s.arm ≤ 2 ∧ (s.arm = 2 ↔ s.links = 1) ∧
  (s.anyArm = 0 → s.arm = 0) ∧ s.anyArm ≤ 1 ∧
  (s.anyPub = 1 → s.links = 1) ∧ s.anyPub ≤ 1 ∧
  (s.fin = 1 → s.links = 1) ∧ s.fin ≤ 1 ∧ (s.alt = 1 → s.fin = 1) ∧ s.alt ≤ 1 ∧
  s.stage ≤ 1 ∧ s.opn ≤ 1 ∧ s.quar ≤ 1 ∧ s.ph ≤ 2 ∧
  (s.ph = 0 → s.anyArm = 0 ∧ s.anyPub = 0 ∧ s.opn = 0 ∧ s.stage = 0) ∧
  (s.quar = 1 → s.ph = 2) ∧ (s.opn = 1 → s.ph = 1) ∧ s.gfx = 0

theorem init_inv : Inv init := by
  unfold Inv init
  decide

set_option maxHeartbeats 800000 in
theorem step_inv (s : St) (a : Act) (h : Inv s) : Inv (step s a) := by
  unfold Inv at h
  obtain ⟨i1, i2, i3, i4, i5, i6, i7, i8, i9, i10, i11, i12, i13, i14, i15, i16, i17, i18,
    i19, i20, i21⟩ := h
  cases a <;> simp only [step] <;> split
  all_goals unfold Inv
  -- A refused request returns the same state. Every conjunct of an accepted
  -- request either is untouched, closed by the matching hypothesis, or is a
  -- short linear fact over the guard.
  all_goals first
    | exact ⟨i1, i2, i3, i4, i5, i6, i7, i8, i9, i10, i11, i12, i13, i14, i15, i16, i17, i18,
        i19, i20, i21⟩
    | (refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
       <;> (try dsimp only) <;> first | assumption | omega)

inductive Reach : St → Prop
  | start : Reach init
  | next {s : St} (a : Act) : Reach s → Reach (step s a)

/-- Every reachable head satisfies the invariant. -/
theorem reach_inv {s : St} (h : Reach s) : Inv s := by
  induction h with
  | start => exact init_inv
  | next a _ ih => exact step_inv _ a ih

/-- One receipt per confirmed position, so receipts equal the cursor. -/
theorem receipts_match_cursor {s : St} (h : Reach s) : s.receipts = s.cursor := by
  have := reach_inv h
  unfold Inv at this
  omega

/-- The cursor never passes the signed 64-bit maximum. -/
theorem cursor_bounded {s : St} (h : Reach s) : s.cursor ≤ MAX := by
  have := reach_inv h
  unfold Inv at this
  omega

/-- At most one final link per event, also across retries. -/
theorem at_most_one_link {s : St} (h : Reach s) : s.links ≤ 1 := by
  have := reach_inv h
  unfold Inv at this
  omega

/-- A link needs an armed live attempt. -/
theorem link_needs_armed_live_owner (s : St)
    (h : (step s .link).links ≠ s.links) : s.arm = 1 ∧ s.opn = 1 ∧ s.ph = 1 := by
  simp only [step] at h
  split at h
  · rename_i hc
    omega
  · exact (h rfl).elim

/-- A second link of the same event is refused. -/
theorem second_link_refused (s : St) (hinv : Inv s) (hl : s.links = 1) : step s .link = s := by
  unfold Inv at hinv
  simp only [step]
  split
  · exfalso
    omega
  · rfl

/-- A retry grant implies zero prior effects, including the link count. -/
theorem retry_grant_zero_effects (s : St) (hinv : Inv s) (k so ok : Nat) (hu : s.ph = 2) :
    (step s (.retry k so ok)).ph = 0 →
    s.links = 0 ∧ s.anyArm = 0 ∧ s.anyPub = 0 ∧ s.opn = 0 ∧ s.stage = 0 ∧ s.fin = 0 ∧
      0 < s.att := by
  unfold Inv at hinv
  simp only [step]
  split
  · intro _
    omega
  · intro hp
    omega

/-- The grant records zero effects and leaves no live publication right. -/
theorem retry_grant_leaves_no_right (s : St) (hinv : Inv s) (k so ok : Nat) (hu : s.ph = 2) :
    (step s (.retry k so ok)).ph = 0 →
    (step s (.retry k so ok)).arm = 0 ∧ (step s (.retry k so ok)).opn = 0 ∧
      (step s (.retry k so ok)).links = 0 ∧ (step s (.retry k so ok)).fin = 0 ∧
      (step s (.retry k so ok)).stage = 0 ∧ (step s (.retry k so ok)).gfx = 0 := by
  unfold Inv at hinv
  simp only [step]
  split
  · intro _
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega
  · intro hp
    omega

/-- Armed history is never retried. -/
theorem armed_never_retried (s : St) (ha : s.anyArm = 1) (k so ok : Nat) :
    step s (.retry k so ok) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

/-- A deleted final after a link is never retried. -/
theorem linked_never_retried (s : St) (hinv : Inv s) (hl : s.links = 1) (k so ok : Nat) :
    step s (.retry k so ok) = s := by
  unfold Inv at hinv
  simp only [step]
  split
  · exfalso
    omega
  · rfl

/-- An exact final leaf is never retried, only acked. -/
theorem present_final_never_retried (s : St) (hf : s.fin = 1) (k so ok : Nat) :
    step s (.retry k so ok) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

/-- A quarantined head does not retry, issue or ack. -/
theorem quarantined_refuses_retry (s : St) (hq : s.quar = 1) (k so ok : Nat) :
    step s (.retry k so ok) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

theorem quarantined_refuses_issue (s : St) (hq : s.quar = 1) : step s .issue = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

theorem quarantined_refuses_ack (s : St) (hq : s.quar = 1) (ok : Nat) : step s (.ack ok) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

/-- A quarantined head never moves the cursor under any action. -/
theorem quarantined_cursor_fixed (s : St) (_hinv : Inv s) (hq : s.quar = 1) (a : Act) :
    (step s a).cursor = s.cursor := by
  unfold Inv at _hinv
  cases a <;> simp only [step] <;> split
  all_goals (try dsimp only)
  all_goals omega

/-- Retry and quarantine requests never change cursor or receipts. -/
theorem retry_keeps_cursor_and_receipts (s : St) (k so ok : Nat) :
    (step s (.retry k so ok)).cursor = s.cursor ∧
      (step s (.retry k so ok)).receipts = s.receipts := by
  simp only [step]
  split
  all_goals (try dsimp only)
  all_goals omega

theorem quarantine_keeps_cursor_and_receipts (s : St) (k so ok : Nat) :
    (step s (.quarantine k so ok)).cursor = s.cursor ∧
      (step s (.quarantine k so ok)).receipts = s.receipts := by
  simp only [step]
  split
  all_goals (try dsimp only)
  all_goals omega

/-- The cursor moves only through one ack with exact evidence. -/
theorem cursor_moves_only_by_ack (s : St) (a : Act) (h : (step s a).cursor ≠ s.cursor) :
    ∃ ok, a = Act.ack ok ∧ ok = 1 ∧ s.fin = 1 ∧ s.alt = 0 ∧ s.quar = 0 ∧ s.cursor < MAX := by
  cases a <;> simp only [step] at h <;> split at h <;> first | exact (h rfl).elim | skip
  exact ⟨_, rfl, by omega⟩

/-- Projection onto the confirmed-prefix model of Delivery.lean: the head either
leaves cursor and receipts alone or takes the one ack step from the expected
predecessor, below the signed maximum. -/
theorem projects_onto_confirmed_prefix (s : St) (a : Act) :
    ((step s a).cursor = s.cursor ∧ (step s a).receipts = s.receipts) ∨
    ((step s a).cursor = s.cursor + 1 ∧ (step s a).receipts = s.receipts + 1 ∧
      s.cursor < MAX) := by
  cases a <;> simp only [step] <;> split
  all_goals (try dsimp only)
  all_goals omega

/-- At the maximum cursor an ack cannot wrap or move. -/
theorem ack_at_max_is_identity (s : St) (hm : s.cursor = MAX) (ok : Nat) :
    step s (.ack ok) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

theorem ph0_noop (t : St) (h : t.ph = 0) (k so ok : Nat) :
    step t (.retry k so ok) = t ∧ step t (.quarantine k so ok) = t ∧ step t (.ack ok) = t := by
  refine ⟨?_, ?_, ?_⟩
  · simp only [step]
    split
    · exfalso
      omega
    · rfl
  · simp only [step]
    split
    · exfalso
      omega
    · rfl
  · simp only [step]
    split
    · exfalso
      omega
    · rfl

theorem quar1_noop (t : St) (h : t.quar = 1) (k so ok : Nat) :
    step t (.retry k so ok) = t ∧ step t (.quarantine k so ok) = t := by
  refine ⟨?_, ?_⟩
  · simp only [step]
    split
    · exfalso
      omega
    · rfl
  · simp only [step]
    split
    · exfalso
      omega
    · rfl

theorem retry_result (s : St) (k so ok : Nat) :
    (step s (.retry k so ok)).ph = 0 ∨ step s (.retry k so ok) = s := by
  simp only [step]
  split
  · left
    rfl
  · right
    rfl

theorem quarantine_result (s : St) (k so ok : Nat) :
    (step s (.quarantine k so ok)).quar = 1 ∨ step s (.quarantine k so ok) = s := by
  simp only [step]
  split
  · left
    rfl
  · right
    rfl

theorem ack_result (s : St) (ok : Nat) :
    (step s (.ack ok)).ph = 0 ∨ step s (.ack ok) = s := by
  simp only [step]
  split
  · left
    rfl
  · right
    rfl

/-- A repeated retry call is the identity. -/
theorem retry_repeat (s : St) (k so ok : Nat) :
    step (step s (.retry k so ok)) (.retry k so ok) = step s (.retry k so ok) := by
  rcases retry_result s k so ok with h | h
  · exact (ph0_noop _ h k so ok).1
  · rw [h]
    exact h

/-- A repeated quarantine call is the identity. -/
theorem quarantine_repeat (s : St) (k so ok : Nat) :
    step (step s (.quarantine k so ok)) (.quarantine k so ok) = step s (.quarantine k so ok) := by
  rcases quarantine_result s k so ok with h | h
  · exact (quar1_noop _ h k so ok).2
  · rw [h]
    exact h

/-- A repeated ack call is the identity. -/
theorem ack_repeat (s : St) (ok : Nat) :
    step (step s (.ack ok)) (.ack ok) = step s (.ack ok) := by
  rcases ack_result s ok with h | h
  · exact (ph0_noop _ h 0 0 ok).2.2
  · rw [h]
    exact h

-- Reachable witnesses.

def run : St → List Act → St
  | s, [] => s
  | s, a :: r => run (step s a) r

theorem reach_run (l : List Act) : ∀ s : St, Reach s → Reach (run s l) := by
  induction l with
  | nil => intro s h; exact h
  | cons a r ih => intro s h; exact ih _ (Reach.next a h)

/-- Failed attempt, retry grant, fresh attempt, link, publication, ack. -/
def retryThenAck : List Act :=
  [.issue, .lose, .retry 1 1 1, .issue, .stage, .arm, .link, .publish, .ack 1]

theorem retry_then_ack_reachable : Reach (run init retryThenAck) :=
  reach_run retryThenAck init Reach.start

theorem retry_then_ack_result :
    (run init retryThenAck).cursor = 1 ∧ (run init retryThenAck).receipts = 1 := by
  decide

theorem retry_grant_reachable :
    (run init [.issue, .lose, .retry 1 1 1]).ph = 0 ∧
    (run init [.issue, .lose, .retry 1 1 1]).grants = 1 ∧
    (run init [.issue, .lose, .retry 1 1 1]).links = 0 ∧
    (run init [.issue, .lose, .retry 1 1 1]).att = 1 := by
  decide

/-- The second attempt of that history links exactly once. -/
theorem second_attempt_links_once :
    (run init [.issue, .lose, .retry 1 1 1, .issue, .stage, .arm, .link]).links = 1 ∧
    (run init [.issue, .lose, .retry 1 1 1, .issue, .stage, .arm, .link, .link]).links = 1 := by
  decide

/-- An armed crash with a missing final stays uncertain after a retry request. -/
theorem armed_loss_stays_uncertain :
    (run init [.issue, .stage, .arm, .lose, .retry 1 1 1]).ph = 2 ∧
    (run init [.issue, .stage, .arm, .lose, .retry 1 1 1]).grants = 0 := by
  decide

/-- A final deleted after a link is not retried but can be sealed. -/
theorem deleted_final_stays_unresolved :
    (run init [.issue, .stage, .arm, .link, .lose, .delete, .retry 1 1 1]).ph = 2 ∧
    (run init [.issue, .stage, .arm, .link, .lose, .delete, .retry 1 1 1]).links = 1 ∧
    (run init [.issue, .stage, .arm, .link, .lose, .delete, .quarantine 1 1 1]).quar = 1 := by
  decide

/-- An altered final cannot be acked and can be sealed. -/
theorem altered_final_is_sealed_not_acked :
    (run init [.issue, .stage, .arm, .link, .lose, .alter, .ack 1]).cursor = 0 ∧
    (run init [.issue, .stage, .arm, .link, .lose, .alter, .quarantine 1 1 1]).quar = 1 ∧
    (run init [.issue, .stage, .arm, .link, .lose, .alter, .quarantine 1 1 1, .ack 1]).cursor = 0 := by
  decide

/-- Unknown evidence, no custody and a wrong revision leave the head uncertain. -/
theorem unknown_leaves_uncertain :
    (run init [.issue, .lose, .retry 0 1 1]).ph = 2 ∧
    (run init [.issue, .lose, .retry 1 0 1]).ph = 2 ∧
    (run init [.issue, .lose, .retry 1 1 0]).ph = 2 := by
  decide

-- Signed boundary cases.

def nearMax : St :=
  { cursor := MAX - 1, receipts := MAX - 1, rev := 9, ph := 1, att := 1, anyArm := 1,
    anyPub := 1, arm := 2, opn := 0, links := 1, fin := 1, alt := 0, stage := 0, quar := 0,
    grants := 0, gfx := 0 }

theorem nearMax_inv : Inv nearMax := by
  unfold Inv nearMax MAX
  decide

/-- The last position acks to exactly the maximum and stops there. -/
theorem last_position_acks_to_max :
    (step nearMax (.ack 1)).cursor = MAX ∧ (step nearMax (.ack 1)).receipts = MAX := by
  decide

theorem nothing_after_max :
    step (step nearMax (.ack 1)) (.ack 1) = step nearMax (.ack 1) := by
  exact ack_repeat nearMax 1

theorem zero_boundary : (step init (.ack 1)).cursor = 0 := by
  decide

end EventReconcile
