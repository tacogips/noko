-- Version two reconciliation obligations for `odin/runstate/reconcile.odin`.
--
-- The model follows one operation identity (one Key, so one attempt) through
-- the accepted journal steps of a version two run. `others` counts the other
-- open dispatches of the same run. A freeze caused by anything else (stop,
-- cancel, timeout, stall or a failed sibling) is the single `stop` command.
-- Only accepted steps are constructors of `Step`. A refused command has no
-- constructor, so `Rejected` holds and the machine keeps its state.
--
-- Proved by induction over accepted steps from the initial state:
--   * after Dispatch for this identity no later accepted step, including every
--     takeover, loss, stop and reconcile suffix, grants another launch right
--   * a confirmed failure consumes the pending membership exactly once
--   * a refused command, wrong evidence or several pending dispatches
--     preserve membership and state
--   * an unknown effect (lost, uncertain or reconciled) can never succeed
--
-- Out of scope: Odin compilation, SHA-256 collision resistance, storage and
-- physical launch. Those are native obligations covered by the Odin tests.
-- No admits, no unproven postulates and no extra axioms.

namespace Reconcile

set_option linter.unusedVariables false
set_option linter.unusedSimpArgs false

inductive P where
  | idle | reserved | dispatched | lost | ok | failed | fenced | unlaunched
  | uncertain | reconciled
  deriving DecidableEq

structure S where
  p : P
  launches : Nat
  settles : Nat
  others : Nat
  frozen : Bool

def S0 : S := ⟨P.idle, 0, 0, 0, false⟩

inductive Cmd where
  | reserve | dispatch | loss | succeed | fail | takeover | stop
  | otherDispatch | otherSettle
  | reconcile (evidence : Bool)
  deriving DecidableEq

/-- Accepted steps only. Every constructor needs a running (unfrozen) run. -/
inductive Step : S → Cmd → S → Prop where
  | reserve {s : S} (hf : s.frozen = false) (hp : s.p = P.idle) :
      Step s Cmd.reserve { s with p := P.reserved }
  | dispatch {s : S} (hf : s.frozen = false) (hp : s.p = P.reserved) :
      Step s Cmd.dispatch { s with p := P.dispatched, launches := s.launches + 1 }
  | loss {s : S} (hf : s.frozen = false) (hp : s.p = P.dispatched) :
      Step s Cmd.loss { s with p := P.lost }
  | succeed {s : S} (hf : s.frozen = false) (hp : s.p = P.dispatched) :
      Step s Cmd.succeed { s with p := P.ok, settles := s.settles + 1 }
  | fail {s : S} (hf : s.frozen = false) (hp : s.p = P.dispatched) :
      Step s Cmd.fail { s with p := P.failed, settles := s.settles + 1, frozen := true }
  | reconcile {s : S} (hf : s.frozen = false) (hp : s.p = P.dispatched ∨ s.p = P.lost)
      (ho : s.others = 0) :
      Step s (Cmd.reconcile true)
        { s with p := P.reconciled, settles := s.settles + 1, frozen := true }
  | fence {s : S} (hf : s.frozen = false) (hp : s.p = P.reserved) :
      Step s Cmd.takeover { s with p := P.fenced }
  | stopReserved {s : S} (hf : s.frozen = false) (hp : s.p = P.reserved) :
      Step s Cmd.stop { s with p := P.unlaunched, frozen := true }
  | stopOpen {s : S} (hf : s.frozen = false) (hp : s.p = P.dispatched ∨ s.p = P.lost) :
      Step s Cmd.stop { s with p := P.uncertain, frozen := true }
  | stopKeep {s : S} (hf : s.frozen = false) (h1 : s.p ≠ P.reserved)
      (h2 : s.p ≠ P.dispatched) (h3 : s.p ≠ P.lost) :
      Step s Cmd.stop { s with frozen := true }
  | otherDispatch {s : S} (hf : s.frozen = false) :
      Step s Cmd.otherDispatch { s with others := s.others + 1 }
  | otherSettle {s : S} (hf : s.frozen = false) (ho : 0 < s.others) :
      Step s Cmd.otherSettle { s with others := s.others - 1 }

inductive Steps (s : S) : S → Prop where
  | refl : Steps s s
  | tail {t u : S} {c : Cmd} : Steps s t → Step t c u → Steps s u

inductive Reach : S → Prop where
  | init : Reach S0
  | step {s t : S} {c : Cmd} : Reach s → Step s c t → Reach t

/-- Pending membership of this identity: open and not frozen. -/
def Pending (s : S) : Prop := s.frozen = false ∧ (s.p = P.dispatched ∨ s.p = P.lost)

/-- The effect outcome is unknown. -/
def Unknown (s : S) : Prop := s.p = P.lost ∨ s.p = P.uncertain ∨ s.p = P.reconciled

/-- Launch and settlement counters follow the phase exactly. -/
def Shape (s : S) : Prop :=
  match s.p with
  | P.idle => s.launches = 0 ∧ s.settles = 0
  | P.reserved => s.launches = 0 ∧ s.settles = 0
  | P.fenced => s.launches = 0 ∧ s.settles = 0
  | P.unlaunched => s.launches = 0 ∧ s.settles = 0
  | P.dispatched => s.launches = 1 ∧ s.settles = 0
  | P.lost => s.launches = 1 ∧ s.settles = 0
  | P.uncertain => s.launches = 1 ∧ s.settles = 0
  | P.ok => s.launches = 1 ∧ s.settles = 1
  | P.failed => s.launches = 1 ∧ s.settles = 1
  | P.reconciled => s.launches = 1 ∧ s.settles = 1

theorem shape_init : Shape S0 := by simp [Shape, S0]

theorem shape_launch_le {s : S} (h : Shape s) : s.launches ≤ 1 := by
  unfold Shape at h
  split at h <;> omega

theorem shape_settle_le {s : S} (h : Shape s) : s.settles ≤ 1 := by
  unfold Shape at h
  split at h <;> omega

theorem step_shape {s u : S} {c : Cmd} (h : Shape s) (st : Step s c u) : Shape u := by
  cases st with
  | reserve hf hp => simp_all [Shape]
  | dispatch hf hp => simp_all [Shape]
  | loss hf hp => simp_all [Shape]
  | succeed hf hp => simp_all [Shape]
  | fail hf hp => simp_all [Shape]
  | reconcile hf hp ho => rcases hp with hp | hp <;> simp_all [Shape]
  | fence hf hp => simp_all [Shape]
  | stopReserved hf hp => simp_all [Shape]
  | stopOpen hf hp => rcases hp with hp | hp <;> simp_all [Shape]
  | stopKeep hf h1 h2 h3 => first | exact h | simpa [Shape] using h
  | otherDispatch hf => first | exact h | simpa [Shape] using h
  | otherSettle hf ho => first | exact h | simpa [Shape] using h

theorem reach_shape {s : S} (h : Reach s) : Shape s := by
  induction h with
  | init => exact shape_init
  | step _ st ih => exact step_shape ih st

theorem steps_shape {s t : S} (h : Shape s) (hs : Steps s t) : Shape t := by
  induction hs with
  | refl => exact h
  | tail _ st ih => exact step_shape ih st

theorem step_launches_mono {s u : S} {c : Cmd} (st : Step s c u) : s.launches ≤ u.launches := by
  cases st <;> simp

theorem steps_launches_mono {s t : S} (hs : Steps s t) : s.launches ≤ t.launches := by
  induction hs with
  | refl => exact Nat.le_refl _
  | tail _ st ih => exact Nat.le_trans ih (step_launches_mono st)

/-- Only the Dispatch command can raise the launch count. Takeover, loss,
stop, success, failure and reconcile never grant a right. -/
theorem step_launches_same {s u : S} {c : Cmd} (st : Step s c u) (hc : c ≠ Cmd.dispatch) :
    u.launches = s.launches := by
  cases st <;> simp_all

/-- Dispatch is only accepted for a reserved identity, which has no launch yet. -/
theorem dispatch_needs_no_launch {s u : S} (h : Shape s) (st : Step s Cmd.dispatch u) :
    s.launches = 0 := by
  cases st with
  | dispatch hf hp => simp_all [Shape]

/-- After a Dispatch was accepted for this identity no dispatch is accepted. -/
theorem no_second_dispatch {s : S} (h : Shape s) (hl : s.launches = 1) :
    ∀ u, ¬ Step s Cmd.dispatch u := by
  intro u st
  have := dispatch_needs_no_launch h st
  omega

/-- No suffix of accepted steps after Dispatch, takeover or recovery included,
grants another launch right for this identity. -/
theorem no_relaunch {s t : S} (hr : Reach s) (hl : s.launches = 1) (hs : Steps s t) :
    t.launches = 1 := by
  have h1 := shape_launch_le (steps_shape (reach_shape hr) hs)
  have h2 := steps_launches_mono hs
  omega

/-- Every reachable identity was granted at most one right and settled once. -/
theorem reach_counts {s : S} (hr : Reach s) : s.launches ≤ 1 ∧ s.settles ≤ 1 :=
  ⟨shape_launch_le (reach_shape hr), shape_settle_le (reach_shape hr)⟩

/-- A lost or uncertain entry was launched. Recovery can reach it only after Dispatch. -/
theorem unknown_was_launched {s : S} (hr : Reach s) (hu : Unknown s) : s.launches = 1 := by
  have h := reach_shape hr
  unfold Shape at h
  unfold Unknown at hu
  rcases hu with hu | hu | hu <;> simp_all

theorem step_not_frozen {s u : S} {c : Cmd} (h : s.frozen = true) (st : Step s c u) : False := by
  cases st <;> simp_all

/-- A frozen run is absorbing under every suffix. -/
theorem steps_frozen {t u : S} (hf : t.frozen = true) (hs : Steps t u) : u = t := by
  induction hs with
  | refl => rfl
  | tail _ st ih =>
    exact (step_not_frozen (by rw [ih]; exact hf) st).elim

/-- Confirmed failure settles the identity once and leaves no pending member. -/
theorem reconcile_consumes {s t : S} (h : Shape s) (st : Step s (Cmd.reconcile true) t) :
    s.settles = 0 ∧ t.settles = 1 ∧ ¬ Pending t := by
  cases st with
  | reconcile hf hp ho => rcases hp with hp | hp <;> simp_all [Shape, Pending]

theorem reconcile_pending {s t : S} (st : Step s (Cmd.reconcile true) t) : Pending s := by
  cases st with
  | reconcile hf hp ho => exact And.intro hf hp

theorem reconcile_only_sole {s t : S} (st : Step s (Cmd.reconcile true) t) : s.others = 0 := by
  cases st with
  | reconcile hf hp ho => exact ho

/-- Consumption is final. Every later suffix keeps the one settlement. -/
theorem reconcile_once {s t : S} (h : Shape s) (st : Step s (Cmd.reconcile true) t) :
    ∀ u, Steps t u → u.settles = 1 ∧ ¬ Pending u := by
  intro u hs
  have hc := reconcile_consumes h st
  have hf : t.frozen = true := by
    cases st with
    | reconcile hf hp ho => rfl
  have := steps_frozen hf hs
  subst this
  exact ⟨hc.2.1, hc.2.2⟩

/-- A refused command has no accepted step. -/
def Rejected (s : S) (c : Cmd) : Prop := ∀ t, ¬ Step s c t

/-- The total machine. An accepted step moves and a refused command stays. -/
inductive Move (s : S) (c : Cmd) : S → Prop where
  | accept {t : S} : Step s c t → Move s c t
  | reject : Rejected s c → Move s c s

theorem rejected_preserves {s t : S} {c : Cmd} (hr : Rejected s c) (m : Move s c t) :
    t = s ∧ (Pending t ↔ Pending s) := by
  cases m with
  | accept st => exact absurd st (hr _)
  | reject _ => exact ⟨rfl, Iff.rfl⟩

theorem bad_evidence_rejected (s : S) : Rejected s (Cmd.reconcile false) := by
  intro t st
  cases st

theorem multiple_pending_rejected {s : S} (h : 0 < s.others) :
    Rejected s (Cmd.reconcile true) := by
  intro t st
  cases st with
  | reconcile hf hp ho => omega

theorem not_pending_rejected {s : S} (h1 : s.p ≠ P.dispatched) (h2 : s.p ≠ P.lost) :
    Rejected s (Cmd.reconcile true) := by
  intro t st
  cases st with
  | reconcile hf hp ho =>
    rcases hp with hp | hp
    · exact h1 hp
    · exact h2 hp

theorem frozen_rejected {s : S} (h : s.frozen = true) (c : Cmd) : Rejected s c :=
  fun _ st => step_not_frozen h st

/-- The second reconcile of one identity is refused. -/
theorem reconcile_twice_rejected {s t : S} (st : Step s (Cmd.reconcile true) t) :
    Rejected t (Cmd.reconcile true) := by
  apply frozen_rejected
  cases st with
  | reconcile hf hp ho => rfl

theorem unknown_step {s u : S} {c : Cmd} (h : Unknown s) (st : Step s c u) : Unknown u := by
  cases st <;> simp_all [Unknown]

theorem unknown_steps {s t : S} (h : Unknown s) (hs : Steps s t) : Unknown t := by
  induction hs with
  | refl => exact h
  | tail _ st ih => exact unknown_step ih st

/-- An unknown effect never reaches success under any suffix. -/
theorem unknown_never_succeeds {s t : S} (h : Unknown s) (hs : Steps s t) : t.p ≠ P.ok := by
  have hu := unknown_steps h hs
  unfold Unknown at hu
  rcases hu with hu | hu | hu <;> simp [hu]

/-- Success and ordinary failure settle only from a live dispatched identity. -/
theorem succeed_needs_dispatched {s u : S} (st : Step s Cmd.succeed u) : s.p = P.dispatched := by
  cases st with
  | succeed hf hp => exact hp

theorem lost_cannot_succeed {s : S} (h : s.p = P.lost) : Rejected s Cmd.succeed := by
  intro t st
  have := succeed_needs_dispatched st
  rw [h] at this
  cases this

theorem lost_cannot_fail {s : S} (h : s.p = P.lost) : Rejected s Cmd.fail := by
  intro t st
  cases st with
  | fail hf hp => rw [h] at hp; cases hp

theorem lost_cannot_dispatch_again {s : S} (h : s.p = P.lost) : Rejected s Cmd.dispatch := by
  intro t st
  cases st with
  | dispatch hf hp => rw [h] at hp; cases hp

theorem lost_cannot_lose_again {s : S} (h : s.p = P.lost) : Rejected s Cmd.loss := by
  intro t st
  cases st with
  | loss hf hp => rw [h] at hp; cases hp

/-- A dispatched identity is never fenced and renewed by takeover. -/
theorem takeover_keeps_open_dispatch {s : S} (h : s.p = P.dispatched ∨ s.p = P.lost) :
    Rejected s Cmd.takeover := by
  intro t st
  cases st with
  | fence hf hp => rcases h with h | h <;> rw [h] at hp <;> cases hp

end Reconcile
