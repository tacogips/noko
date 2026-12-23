/-!
Exact refusal classification and one-use issue of a monitored prompt turn.
`cleanRefusal` mirrors `flowrun.clean_refusal`. `gate`, `issue` and `finish`
mirror `runhost.prompt_gate`, `prompt_issue_begin` and `prompt_issue_finish`.
The printed vectors are compared with the production procedures. Where the
facts of a gate come from (journal, owner, clock) stays native.
-/

namespace PromptTurns

inductive Stop where
  | absent | completed | truncated | refused | tool | unrecognized
  deriving DecidableEq

/-- Every evidence bit except Stop_Ok, bit 5 of nine. -/
def cleanEvidence : Nat := 479

structure Outcome where
  reasonRefused : Bool
  stop : Stop
  ran : Bool
  completed : Bool
  evidence : Nat
  /-- 0 unnecessary, 1 unobserved, 2 succeeded, 3 failed. -/
  cleanup : Nat
  cleanupFailed : Bool
  unknown : Bool

def cleanRefusal (o : Outcome) : Bool :=
  o.reasonRefused && o.stop == Stop.refused && o.ran && o.completed &&
  o.evidence == cleanEvidence && !o.cleanupFailed &&
  (o.cleanup == 0 || o.cleanup == 2) && !o.unknown

theorem cleanRefusal_iff (o : Outcome) :
    cleanRefusal o = true ↔
      o.reasonRefused = true ∧ o.stop = Stop.refused ∧ o.ran = true ∧ o.completed = true ∧
      o.evidence = 479 ∧ o.cleanupFailed = false ∧ (o.cleanup = 0 ∨ o.cleanup = 2) ∧
      o.unknown = false := by
  simp only [cleanRefusal, cleanEvidence, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq,
    Bool.not_eq_true', and_assoc]

theorem truncation_never_parks (o : Outcome) (h : o.stop = Stop.truncated) :
    cleanRefusal o = false := by
  have other : (o.stop == Stop.refused) = false := by rw [h]; rfl
  simp [cleanRefusal, other]

theorem unknown_never_parks (o : Outcome) (h : o.unknown = true) : cleanRefusal o = false := by
  simp [cleanRefusal, h]

theorem failed_cleanup_never_parks (o : Outcome) (h : o.cleanupFailed = true) :
    cleanRefusal o = false := by
  simp [cleanRefusal, h]

structure Gate where
  acknowledged : Bool
  owner : Bool
  granted : Bool
  clock : Bool
  input : Bool
  cancelled : Bool
  stopped : Bool
  start : Nat
  now : Nat
  deadline : Nat

def turnMs (g : Gate) : Option Nat :=
  if g.now < g.start ∨ g.deadline ≤ g.now - g.start then none
  else some (min (g.deadline - (g.now - g.start)) 300000)

def guards (g : Gate) : Bool :=
  g.acknowledged && g.owner && g.granted && g.clock && g.input && !g.cancelled && !g.stopped

def gate (g : Gate) : Option Nat :=
  if guards g = true then turnMs g else none

theorem gate_some_iff (g : Gate) (t : Nat) :
    gate g = some t ↔ guards g = true ∧ turnMs g = some t := by
  unfold gate
  split
  next h => exact ⟨fun x => ⟨h, x⟩, fun x => x.2⟩
  next h => exact ⟨fun x => (by cases x), fun x => absurd x.1 h⟩

theorem turn_bound (g : Gate) (t : Nat) (h : turnMs g = some t) : 0 < t ∧ t ≤ 300000 := by
  unfold turnMs at h
  split at h
  next => cases h
  next hc =>
    have ⟨h1, h2⟩ := not_or.mp hc
    have h3 := Option.some.inj h
    omega

theorem unacknowledged_denied (g : Gate) (h : g.acknowledged = false) : gate g = none := by
  simp [gate, guards, h]

theorem unowned_denied (g : Gate) (h : g.owner = false) : gate g = none := by
  simp [gate, guards, h]

theorem cancelled_denied (g : Gate) (h : g.cancelled = true) : gate g = none := by
  simp [gate, guards, h]

inductive Slot where
  | fresh | held | spent
  deriving DecidableEq

def issue (g : Gate) (s : Slot) : Slot × Bool :=
  if s = Slot.fresh ∧ (gate g).isSome = true then (Slot.held, true) else (s, false)

def finish : Slot → Slot
  | Slot.held => Slot.spent
  | s => s

theorem issue_iff (g : Gate) (s : Slot) :
    (issue g s).2 = true ↔ s = Slot.fresh ∧ (gate g).isSome = true := by
  unfold issue
  split
  next h => exact ⟨fun _ => h, fun _ => rfl⟩
  next h => exact ⟨fun x => Bool.noConfusion x, fun x => absurd x h⟩

theorem denial_cannot_issue (g : Gate) (s : Slot) (h : gate g = none) :
    (issue g s).2 = false := by
  simp [issue, h]

theorem consumption_excludes_reuse (g later : Gate) (s : Slot) (h : (issue g s).2 = true) :
    (issue later (finish (issue g s).1)).2 = false := by
  have ⟨hs, hg⟩ := (issue_iff g s).mp h
  have held : (issue g s).1 = Slot.held := by simp [issue, hs, hg]
  rw [held]
  simp [finish, issue]

theorem held_excludes_reuse (g : Gate) : (issue g Slot.held).2 = false := by
  simp [issue]

end PromptTurns
