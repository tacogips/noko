-- Ordering and budget proofs for the bounded run family in `odin/runstate/family.odin`
-- (`docs/migration/noko-child-reservation.md`, acceptance section).
--
-- Scope. The model is the logical order of committed family records under atomic
-- append. A transition is a relation `Step`. A prefix is a `Reach` derivation that
-- appends one accepted or rejected step at a time, so induction on `Reach` is a
-- prefix induction over every accepted and rejected step. Proved here
--   1. every committed Start has a strictly earlier matching reservation,
--   2. each family starts at most once and publishes at most once, and the stamps
--      never move once set,
--   3. delivery needs a settled child that started after its reservation,
--   4. a committed stop is final. No later record of any kind is committed and no
--      success record is newer than the stop,
--   5. the debit guard keeps the charged count within the root limit, and an
--      exhausted guard commits a stop instead of new work.
-- Out of scope. Odin compilation, durability, clocks, hashing and the member
-- scheduler. Native tests, the Quint model and the external replay own those.
-- No admits, no new axioms.

namespace RunFamily

set_option linter.unusedSimpArgs false

/-- Record kinds. `job` is ordinary parent work outside the call, `child` is child
work, `settle` is the child's last record and `publish` is parent delivery. -/
inductive Kind where
  | job | reserve | start | child | settle | publish | stop

structure Act where
  kind : Kind
  key : Nat

/-- Stamps are family revisions. Zero means not yet committed. -/
structure S where
  limit : Nat
  rev : Nat
  charged : Nat
  key : Nat
  reservedAt : Nat
  startedAt : Nat
  settledAt : Nat
  publishedAt : Nat
  starts : Nat
  pubs : Nat
  startKey : Nat
  stopAt : Nat
  lastWork : Nat

def initial (limit : Nat) : S :=
  { limit := limit, rev := 1, charged := 0, key := 0, reservedAt := 0, startedAt := 0,
    settledAt := 0, publishedAt := 0, starts := 0, pubs := 0, startKey := 0,
    stopAt := 0, lastWork := 0 }

/-- A committed stop takes the next revision and nothing else. -/
def freeze (s : S) : S :=
  { s with rev := s.rev + 1, stopAt := s.rev + 1 }

/-- The guard of each record kind, without the debit check. -/
def Applies (s : S) (a : Act) : Prop :=
  match a.kind with
  | .job => s.reservedAt = 0 ∨ s.publishedAt ≠ 0
  | .reserve => s.reservedAt = 0 ∧ a.key ≠ 0
  | .start => s.reservedAt ≠ 0 ∧ s.startedAt = 0 ∧ a.key = s.key
  | .child => s.startedAt ≠ 0 ∧ s.settledAt = 0
  | .settle => s.startedAt ≠ 0 ∧ s.settledAt = 0
  | .publish => s.settledAt ≠ 0 ∧ s.publishedAt = 0 ∧ a.key = s.key
  | .stop => True

/-- One decision. A frozen family or a stale claimant changes nothing. Debits are
job, start and child work. An exhausted guard commits the stop. -/
inductive Step : S → Act → S → Prop where
  | frozen {s : S} {a : Act} : s.stopAt ≠ 0 → Step s a s
  | stale {s : S} {a : Act} : s.stopAt = 0 → ¬ Applies s a → Step s a s
  | stop {s : S} {k : Nat} : s.stopAt = 0 → Step s ⟨.stop, k⟩ (freeze s)
  | job {s : S} {k : Nat} : s.stopAt = 0 → (s.reservedAt = 0 ∨ s.publishedAt ≠ 0) →
      s.charged < s.limit →
      Step s ⟨.job, k⟩
        { s with rev := s.rev + 1, charged := s.charged + 1, lastWork := s.rev + 1 }
  | jobFull {s : S} {k : Nat} : s.stopAt = 0 → (s.reservedAt = 0 ∨ s.publishedAt ≠ 0) →
      s.limit ≤ s.charged → Step s ⟨.job, k⟩ (freeze s)
  | reserve {s : S} {k : Nat} : s.stopAt = 0 → s.reservedAt = 0 → k ≠ 0 →
      Step s ⟨.reserve, k⟩
        { s with rev := s.rev + 1, key := k, reservedAt := s.rev + 1, lastWork := s.rev + 1 }
  | start {s : S} {k : Nat} : s.stopAt = 0 → s.reservedAt ≠ 0 → s.startedAt = 0 →
      k = s.key → s.charged < s.limit →
      Step s ⟨.start, k⟩
        { s with rev := s.rev + 1, charged := s.charged + 1, startedAt := s.rev + 1,
                 starts := s.starts + 1, startKey := k, lastWork := s.rev + 1 }
  | startFull {s : S} {k : Nat} : s.stopAt = 0 → s.reservedAt ≠ 0 → s.startedAt = 0 →
      k = s.key → s.limit ≤ s.charged → Step s ⟨.start, k⟩ (freeze s)
  | child {s : S} {k : Nat} : s.stopAt = 0 → s.startedAt ≠ 0 → s.settledAt = 0 →
      s.charged < s.limit →
      Step s ⟨.child, k⟩
        { s with rev := s.rev + 1, charged := s.charged + 1, lastWork := s.rev + 1 }
  | childFull {s : S} {k : Nat} : s.stopAt = 0 → s.startedAt ≠ 0 → s.settledAt = 0 →
      s.limit ≤ s.charged → Step s ⟨.child, k⟩ (freeze s)
  | settle {s : S} {k : Nat} : s.stopAt = 0 → s.startedAt ≠ 0 → s.settledAt = 0 →
      Step s ⟨.settle, k⟩
        { s with rev := s.rev + 1, settledAt := s.rev + 1, lastWork := s.rev + 1 }
  | publish {s : S} {k : Nat} : s.stopAt = 0 → s.settledAt ≠ 0 → s.publishedAt = 0 →
      k = s.key →
      Step s ⟨.publish, k⟩
        { s with rev := s.rev + 1, publishedAt := s.rev + 1, pubs := s.pubs + 1,
                 lastWork := s.rev + 1 }

/-- Every prefix from the initial state, one decision at a time. -/
inductive Reach (l : Nat) : S → Prop where
  | init : Reach l (initial l)
  | step {s t : S} {a : Act} : Reach l s → Step s a t → Reach l t

/-- Any number of further decisions from a given state. -/
inductive Steps : S → S → Prop where
  | refl {s : S} : Steps s s
  | cons {s u t : S} {a : Act} : Step s a u → Steps u t → Steps s t

/-! ## Invariant -/

structure Inv (s : S) : Prop where
  bound : s.charged ≤ s.limit
  revRes : s.reservedAt ≤ s.rev
  revStart : s.startedAt ≤ s.rev
  revSettle : s.settledAt ≤ s.rev
  revPub : s.publishedAt ≤ s.rev
  revWork : s.lastWork ≤ s.rev
  keyed : s.reservedAt ≠ 0 → s.key ≠ 0
  startRes : s.startedAt ≠ 0 → s.reservedAt ≠ 0
  startAfter : s.startedAt ≠ 0 → s.reservedAt < s.startedAt
  startMatch : s.startedAt ≠ 0 → s.startKey = s.key
  settleStart : s.settledAt ≠ 0 → s.startedAt ≠ 0
  settleAfter : s.settledAt ≠ 0 → s.startedAt < s.settledAt
  pubSettle : s.publishedAt ≠ 0 → s.settledAt ≠ 0
  pubAfter : s.publishedAt ≠ 0 → s.settledAt < s.publishedAt
  startsSet : s.startedAt ≠ 0 → s.starts = 1
  startsUnset : s.startedAt = 0 → s.starts = 0
  pubsSet : s.publishedAt ≠ 0 → s.pubs = 1
  pubsUnset : s.publishedAt = 0 → s.pubs = 0
  stopRev : s.stopAt ≠ 0 → s.stopAt = s.rev
  stopLast : s.stopAt ≠ 0 → s.lastWork < s.stopAt
  stopLe : s.stopAt ≤ s.rev

theorem initial_inv (l : Nat) : Inv (initial l) := by
  refine { bound := ?_, revRes := ?_, revStart := ?_, revSettle := ?_, revPub := ?_,
           revWork := ?_, keyed := ?_, startRes := ?_, startAfter := ?_, startMatch := ?_,
           settleStart := ?_, settleAfter := ?_, pubSettle := ?_, pubAfter := ?_,
           startsSet := ?_, startsUnset := ?_, pubsSet := ?_, pubsUnset := ?_,
           stopRev := ?_, stopLast := ?_, stopLe := ?_ }
  all_goals
    dsimp only [initial]
  all_goals
    intros
    omega

theorem step_inv {s t : S} {a : Act} (h : Step s a t) (hi : Inv s) : Inv t := by
  cases hi
  cases h
  all_goals
    refine { bound := ?_, revRes := ?_, revStart := ?_, revSettle := ?_, revPub := ?_,
             revWork := ?_, keyed := ?_, startRes := ?_, startAfter := ?_, startMatch := ?_,
             settleStart := ?_, settleAfter := ?_, pubSettle := ?_, pubAfter := ?_,
             startsSet := ?_, startsUnset := ?_, pubsSet := ?_, pubsUnset := ?_,
             stopRev := ?_, stopLast := ?_, stopLe := ?_ }
  all_goals
    try dsimp only [freeze]
  all_goals
    intros
    omega

theorem reach_inv {l : Nat} {s : S} (h : Reach l s) : Inv s := by
  induction h with
  | init => exact initial_inv l
  | step _ hs ih => exact step_inv hs ih

theorem step_limit {s t : S} {a : Act} (h : Step s a t) : t.limit = s.limit := by
  cases h <;> rfl

theorem reach_limit {l : Nat} {s : S} (h : Reach l s) : s.limit = l := by
  induction h with
  | init => rfl
  | step _ hs ih => rw [step_limit hs]; exact ih

/-! ## Order and uniqueness -/

/-- Every committed Start has a strictly earlier reservation with the same key. -/
theorem start_after_reservation {l : Nat} {s : S} (h : Reach l s) (hs : s.startedAt ≠ 0) :
    s.reservedAt ≠ 0 ∧ s.reservedAt < s.startedAt ∧ s.startKey = s.key ∧ s.key ≠ 0 := by
  have hi := reach_inv h
  have h1 := hi.startRes hs
  exact ⟨h1, hi.startAfter hs, hi.startMatch hs, hi.keyed h1⟩

/-- A child that settled started first, and a delivery follows a settled child. -/
theorem delivery_after_settle {l : Nat} {s : S} (h : Reach l s) (hp : s.publishedAt ≠ 0) :
    s.settledAt ≠ 0 ∧ s.settledAt < s.publishedAt ∧ s.startedAt ≠ 0 ∧
    s.startedAt < s.settledAt ∧ s.reservedAt < s.startedAt := by
  have hi := reach_inv h
  have h1 := hi.pubSettle hp
  have h2 := hi.settleStart h1
  exact ⟨h1, hi.pubAfter hp, h2, hi.settleAfter h1, hi.startAfter h2⟩

theorem start_at_most_once {l : Nat} {s : S} (h : Reach l s) : s.starts ≤ 1 := by
  have hi := reach_inv h
  by_cases hz : s.startedAt = 0
  · have := hi.startsUnset hz
    omega
  · have := hi.startsSet hz
    omega

theorem publish_at_most_once {l : Nat} {s : S} (h : Reach l s) : s.pubs ≤ 1 := by
  have hi := reach_inv h
  by_cases hz : s.publishedAt = 0
  · have := hi.pubsUnset hz
    omega
  · have := hi.pubsSet hz
    omega

/-- A set stamp never moves, so a key cannot start or publish a second time. -/
theorem start_stamp_stable {s t : S} {a : Act} (h : Step s a t) (hs : s.startedAt ≠ 0) :
    t.startedAt = s.startedAt ∧ t.starts = s.starts := by
  cases h <;> first | exact ⟨rfl, rfl⟩ | omega

theorem publish_stamp_stable {s t : S} {a : Act} (h : Step s a t) (hs : s.publishedAt ≠ 0) :
    t.publishedAt = s.publishedAt ∧ t.pubs = s.pubs := by
  cases h <;> first | exact ⟨rfl, rfl⟩ | omega

/-! ## Stop -/

/-- A committed stop admits no later record of any kind. -/
theorem stop_freezes {s t : S} {a : Act} (h : Step s a t) (hs : s.stopAt ≠ 0) : t = s := by
  cases h <;> first | rfl | omega

theorem steps_frozen {s t : S} (h : Steps s t) (hs : s.stopAt ≠ 0) : t = s := by
  induction h with
  | refl => rfl
  | cons hstep _ ih =>
    have hu := stop_freezes hstep hs
    subst hu
    exact ih hs

/-- A committed publish after a stop is impossible. -/
theorem stop_blocks_delivery {s t : S} {k : Nat} (h : Step s ⟨.publish, k⟩ t)
    (hs : s.stopAt ≠ 0) : t.publishedAt = s.publishedAt ∧ t.pubs = s.pubs := by
  have := stop_freezes h hs
  subst this
  exact ⟨rfl, rfl⟩

/-- At a stop, no success record is newer than the stop and the stop is the last
record. -/
theorem stop_is_final {l : Nat} {s : S} (h : Reach l s) (hs : s.stopAt ≠ 0) :
    s.lastWork < s.stopAt ∧ s.stopAt = s.rev := by
  have hi := reach_inv h
  exact ⟨hi.stopLast hs, hi.stopRev hs⟩

/-! ## Debit guard -/

/-- The charged count never exceeds the root limit. -/
theorem debit_bound {l : Nat} {s : S} (h : Reach l s) : s.charged ≤ l := by
  have h1 := (reach_inv h).bound
  have h2 := reach_limit h
  omega

/-- An exhausted guard commits a stop and never a new charge. -/
theorem exhausted_commits_stop {s t : S} {k : Nat} (h : Step s ⟨.job, k⟩ t)
    (hs : s.stopAt = 0) (hok : s.reservedAt = 0 ∨ s.publishedAt ≠ 0)
    (hfull : s.limit ≤ s.charged) : t.charged = s.charged ∧ t.stopAt ≠ 0 := by
  have happ : Applies s ⟨.job, k⟩ := hok
  cases h <;> first | omega | contradiction | exact ⟨rfl, by simp [freeze]⟩

end RunFamily
