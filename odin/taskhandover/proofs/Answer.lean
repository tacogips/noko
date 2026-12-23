-- Decision model of the answerTask operation
-- (docs/migration/noko-graphql-answer-task.md). It covers admission,
-- consumption and settlement. It says nothing about Odin memory, storage or IO.
namespace AnswerTask

structure Facts where
  found : Bool
  current : Bool
  terminal : Bool
  presence : Bool
  needsAnswer : Bool
  generationSame : Bool
  runSame : Bool
  questionSame : Bool
  revisionSame : Bool

def viewOk (v : Facts) : Bool :=
  v.found && v.questionSame && v.generationSame && v.runSame && v.current && !v.terminal && !v.presence && v.needsAnswer && v.revisionSame

structure Journal where
  pending : Bool
  answers : Nat
  recorded : Option Bool
deriving DecidableEq

def admits (v : Facts) (pinSame ownerFree : Bool) : Bool :=
  viewOk v && pinSame && ownerFree

-- The packet needs an answer exactly while the journal Park is pending.
def deliver (j : Journal) (v : Facts) (pinSame ownerFree value : Bool) : Journal :=
  if admits { v with needsAnswer := j.pending } pinSame ownerFree = true then
    { pending := false, answers := j.answers + 1, recorded := some value }
  else j

def bounded (j : Journal) : Prop :=
  j.answers + (if j.pending then 1 else 0) ≤ 1

theorem admission_implies_every_fence (v : Facts) (pinSame ownerFree : Bool)
    (h : admits v pinSame ownerFree = true) :
    v.found = true ∧ v.questionSame = true ∧ v.generationSame = true ∧ v.runSame = true ∧ v.current = true ∧
      (!v.terminal) = true ∧ (!v.presence) = true ∧ v.needsAnswer = true ∧ v.revisionSame = true ∧
      pinSame = true ∧ ownerFree = true := by
  unfold admits viewOk at h
  simp only [Bool.and_eq_true] at h
  obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hf, hq⟩, hg⟩, hr⟩, hc⟩, ht⟩, hp⟩, hn⟩, hv⟩, hpin⟩, ho⟩ := h
  exact ⟨hf, hq, hg, hr, hc, ht, hp, hn, hv, hpin, ho⟩

theorem consumption_disables_both_retries (j : Journal) (v : Facts) (pinSame ownerFree value : Bool)
    (h : j.pending = false) : deliver j v pinSame ownerFree value = j := by
  simp [deliver, admits, viewOk, h]

theorem at_most_one_answer (j : Journal) (v : Facts) (pinSame ownerFree value : Bool)
    (h : bounded j) : bounded (deliver j v pinSame ownerFree value) := by
  unfold deliver
  split
  next ha =>
    have hp : j.pending = true := by
      cases hj : j.pending
      · simp [admits, viewOk, hj] at ha
      · rfl
    unfold bounded at h
    simp [hp] at h
    show j.answers + 1 + 0 ≤ 1
    omega
  next => exact h

inductive Delivery where
  | confirmed
  | refused
  | unavailable
  | failed
deriving DecidableEq

structure Evidence where
  headEqual : Bool
  parkFound : Bool
  answers : Nat
  valueEqual : Bool
  packetSettled : Bool

def complete (e : Evidence) : Bool :=
  e.headEqual && e.parkFound && (e.answers == 1) && e.valueEqual && e.packetSettled

def succeeds (d : Delivery) (admissions : Nat) (e : Evidence) : Bool :=
  (d == Delivery.confirmed) && (admissions == 1) && complete e

theorem success_requires_matching_confirmed_evidence (d : Delivery) (admissions : Nat) (e : Evidence)
    (h : succeeds d admissions e = true) :
    d = Delivery.confirmed ∧ admissions = 1 ∧ e.answers = 1 ∧ e.valueEqual = true ∧ e.packetSettled = true := by
  unfold succeeds complete at h
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  obtain ⟨⟨hd, ha⟩, ⟨⟨⟨_, hn⟩, hv⟩, hs⟩⟩ := h
  exact ⟨hd, ha, hn, hv, hs⟩

def live : Facts :=
  { found := true, current := true, terminal := false, presence := false, needsAnswer := true,
    generationSame := true, runSame := true, questionSame := true, revisionSame := true }

def parked : Journal := { pending := true, answers := 0, recorded := none }

example : deliver parked live true true true = { pending := false, answers := 1, recorded := some true } := by decide
example : deliver parked live true true false = { pending := false, answers := 1, recorded := some false } := by decide
example : deliver parked { live with revisionSame := false } true true true = parked := by decide

end AnswerTask
