import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.RunnerCore

def effectiveBudget (cliMaxSteps : Option Nat) (stepCount maxLoop : Nat) : Nat :=
  cliMaxSteps.getD (max 1 (stepCount + maxLoop))

def stepRun (budget executed : Nat) : Nat :=
  if executed < budget then executed + 1 else executed

def runSteps (budget : Nat) : Nat → Nat → Nat
  | 0, executed => executed
  | n + 1, executed => runSteps budget n (stepRun budget executed)

theorem step_count_bounded_by_budget (budget steps : Nat) :
    runSteps budget steps 0 ≤ budget := by
  have preserve (n e : Nat) (h : e ≤ budget) : runSteps budget n e ≤ budget := by
    induction n generalizing e with
    | zero => exact h
    | succ n ih =>
      apply ih
      simp only [stepRun]
      split <;> omega
  exact preserve steps 0 (Nat.zero_le _)

theorem computed_default_budget_ge_one (stepCount maxLoop : Nat) :
    1 ≤ effectiveBudget none stepCount maxLoop := by
  exact Nat.le_max_left 1 (stepCount + maxLoop)

inductive RaceOutcome where
  | parentCancel | supervisorDeadline | normalComplete | watchdogRecovery | pending
  deriving DecidableEq, Repr

def resolveOutcomeRace (parentCancelled supervisorExpired normalCompleted watchdogClaimed : Bool) : RaceOutcome :=
  if parentCancelled then .parentCancel
  else if supervisorExpired then .supervisorDeadline
  else if normalCompleted then .normalComplete
  else if watchdogClaimed then .watchdogRecovery else .pending

theorem race_parent_cancel_always_wins (se nc wc : Bool) :
    resolveOutcomeRace true se nc wc = .parentCancel := by rfl

theorem race_supervisor_beats_normal_and_watchdog (nc wc : Bool) :
    resolveOutcomeRace false true nc wc = .supervisorDeadline := by rfl

theorem race_normal_beats_watchdog (wc : Bool) :
    resolveOutcomeRace false false true wc = .normalComplete := by rfl

theorem race_watchdog_only_when_no_higher_priority (pc se nc wc : Bool)
    (h : resolveOutcomeRace pc se nc wc = .watchdogRecovery) :
    pc = false ∧ se = false ∧ nc = false ∧ wc = true := by
  cases pc <;> cases se <;> cases nc <;> cases wc <;> simp_all [resolveOutcomeRace]

structure StepExecState where
  hasPendingRoute : Bool
  hasAcceptedOutput : Bool
  adapterDispatches : Nat
  deriving DecidableEq, Repr

def replayOrDispatch (st : StepExecState) : StepExecState :=
  if st.hasPendingRoute && st.hasAcceptedOutput then st
  else { st with adapterDispatches := st.adapterDispatches + 1 }

theorem staged_replay_zero_dispatch_and_idempotent (st : StepExecState)
    (hp : st.hasPendingRoute = true) (ha : st.hasAcceptedOutput = true) :
    (replayOrDispatch st).adapterDispatches = st.adapterDispatches ∧
      replayOrDispatch (replayOrDispatch st) = replayOrDispatch st := by
  simp [replayOrDispatch, hp, ha]

/-- The fixed-size stub represents the bounded spill reference. -/
def spillReduction (candidate : Nat) : Nat := candidate - 256

/-- Prefer the smallest eligible item covering the excess, otherwise the largest. -/
def preferCandidate (excess : Nat) (current : Option Nat) (candidate : Nat) : Option Nat :=
  if candidate < 4096 then current else
  match current with
  | none => some candidate
  | some previous =>
    if excess ≤ spillReduction candidate then
      if excess ≤ spillReduction previous then some (min candidate previous) else some candidate
    else if excess ≤ spillReduction previous then some previous else some (max candidate previous)

theorem preferCandidate_origin (excess candidate : Nat) (current : Option Nat) (selected : Nat)
    (h : preferCandidate excess current candidate = some selected) :
    current = some selected ∨ (selected = candidate ∧ 4096 ≤ candidate) := by
  cases current with
  | none =>
    simp only [preferCandidate] at h
    split at h <;> simp_all <;> omega
  | some previous =>
    simp only [preferCandidate] at h
    split at h
    · simp_all
    · split at h
      · split at h
        · simp only [Option.some.injEq] at h
          rcases Nat.le_total candidate previous with hn | hn
          · simp_all [Nat.min_eq_left]
          · simp_all [Nat.min_eq_right]
        · simp_all
      · split at h
        · simp_all
        · simp only [Option.some.injEq] at h
          rcases Nat.le_total candidate previous with hn | hn
          · simp_all [Nat.max_eq_right]
          · simp_all [Nat.max_eq_left]

def spillStep (budget totalBytes : Nat) (candidates : List Nat) : Option Nat :=
  candidates.foldl (preferCandidate (totalBytes - budget)) none

theorem fold_prefer_origin (excess : Nat) (candidates : List Nat) (current : Option Nat)
    (selected : Nat) (h : candidates.foldl (preferCandidate excess) current = some selected) :
    current = some selected ∨ (selected ∈ candidates ∧ 4096 ≤ selected) := by
  induction candidates generalizing current with
  | nil => simp_all
  | cons c cs ih =>
    simp only [List.foldl_cons] at h
    rcases ih _ h with origin | ⟨mem, eligible⟩
    · rcases preferCandidate_origin excess c current selected origin with old | ⟨eq, eligible⟩
      · exact Or.inl old
      · exact Or.inr ⟨by simp [eq], by simpa [eq] using eligible⟩
    · exact Or.inr ⟨by simp [mem], eligible⟩

theorem spillStep_origin (budget totalBytes : Nat) (candidates : List Nat) (selected : Nat)
    (h : spillStep budget totalBytes candidates = some selected) :
    selected ∈ candidates ∧ 4096 ≤ selected := by
  have result := fold_prefer_origin (totalBytes - budget) candidates none selected h
  simpa using result

theorem preferCandidate_none (excess candidate : Nat) (current : Option Nat)
    (h : preferCandidate excess current candidate = none) :
    current = none ∧ candidate < 4096 := by
  cases current with
  | none =>
    simp only [preferCandidate] at h
    split at h <;> simp_all
  | some previous =>
    simp only [preferCandidate] at h
    repeat' split at h
    all_goals simp_all

theorem fold_prefer_none (excess : Nat) (candidates : List Nat) (current : Option Nat)
    (h : candidates.foldl (preferCandidate excess) current = none) :
    current = none ∧ ∀ c ∈ candidates, c < 4096 := by
  induction candidates generalizing current with
  | nil => simp_all
  | cons c cs ih =>
    simp only [List.foldl_cons] at h
    have rest := ih _ h
    have first := preferCandidate_none excess c current rest.1
    exact ⟨first.1, by simpa using And.intro first.2 rest.2⟩

theorem spillStep_none (budget totalBytes : Nat) (candidates : List Nat)
    (h : spillStep budget totalBytes candidates = none) :
    ∀ c ∈ candidates, c < 4096 :=
  (fold_prefer_none (totalBytes - budget) candidates none h).2

def reducibleBytes (candidate : Nat) : Nat :=
  if 4096 ≤ candidate then spillReduction candidate else 0

def totalReducibleBytes : List Nat → Nat
  | [] => 0
  | c :: cs => reducibleBytes c + totalReducibleBytes cs

theorem totalReducibleBytes_zero (candidates : List Nat)
    (h : ∀ c ∈ candidates, c < 4096) : totalReducibleBytes candidates = 0 := by
  induction candidates with
  | nil => rfl
  | cons c cs ih =>
    have hc : c < 4096 := h c (by simp)
    have ht : ∀ x ∈ cs, x < 4096 := by
      intro x hx
      exact h x (by simp [hx])
    simp [totalReducibleBytes, reducibleBytes, Nat.not_le_of_gt hc, ih ht]

theorem totalReducibleBytes_erase (candidates : List Nat) (c : Nat) (h : c ∈ candidates) :
    totalReducibleBytes (candidates.erase c) + reducibleBytes c = totalReducibleBytes candidates := by
  induction candidates with
  | nil => simp at h
  | cons x xs ih =>
    by_cases eq : x = c
    · subst x
      simp [totalReducibleBytes, Nat.add_comm]
    · have mem : c ∈ xs := by simpa [eq, Ne.symm eq] using h
      simp [eq, totalReducibleBytes]
      have hp := ih mem
      omega

def compactFuel (budget : Nat) : Nat → Nat → List Nat → Nat × Nat
  | 0, totalBytes, _ => (totalBytes, 0)
  | fuel + 1, totalBytes, candidates =>
    if totalBytes ≤ budget then (totalBytes, 0)
    else match spillStep budget totalBytes candidates with
      | none => (totalBytes, 0)
      | some c =>
        let result := compactFuel budget fuel (totalBytes - spillReduction c) (candidates.erase c)
        (result.1, result.2 + 1)

def compactPrompt (budget totalBytes : Nat) (candidates : List Nat) : Nat × Nat :=
  compactFuel budget candidates.length totalBytes candidates

theorem compactFuel_bounds (budget fuel totalBytes : Nat) (candidates : List Nat) :
    (compactFuel budget fuel totalBytes candidates).1 ≤ totalBytes ∧
    (compactFuel budget fuel totalBytes candidates).2 ≤ fuel := by
  induction fuel generalizing totalBytes candidates with
  | zero => simp [compactFuel]
  | succ fuel ih =>
    simp only [compactFuel]
    split
    · simp
    · split
      · simp
      · rename_i c hc
        have h := ih (totalBytes - spillReduction c) (candidates.erase c)
        simp only at h ⊢
        omega

theorem compactFuel_budget (budget fuel totalBytes : Nat) (candidates : List Nat)
    (lengthBound : candidates.length ≤ fuel)
    (sufficient : totalBytes - budget ≤ totalReducibleBytes candidates) :
    (compactFuel budget fuel totalBytes candidates).1 ≤ budget := by
  induction fuel generalizing totalBytes candidates with
  | zero =>
    have empty : candidates = [] := by simpa using lengthBound
    subst candidates
    simp [totalReducibleBytes] at sufficient
    simp [compactFuel]
    omega
  | succ fuel ih =>
    simp only [compactFuel]
    split
    · assumption
    · rename_i exceeds
      split
      · rename_i noCandidate
        have hzero := totalReducibleBytes_zero candidates (spillStep_none budget totalBytes candidates noCandidate)
        omega
      · rename_i c selected
        have origin := spillStep_origin budget totalBytes candidates c selected
        have conservation := totalReducibleBytes_erase candidates c origin.1
        have reduction : reducibleBytes c = spillReduction c := by simp [reducibleBytes, origin.2]
        have shorter := List.length_erase_of_mem origin.1
        have nextLength : (candidates.erase c).length ≤ fuel := by omega
        have nextSufficient : totalBytes - spillReduction c - budget ≤ totalReducibleBytes (candidates.erase c) := by omega
        exact ih _ _ nextLength nextSufficient

theorem prompt_compaction_termination_and_nonincrease (budget totalBytes : Nat)
    (candidates : List Nat) :
    (compactPrompt budget totalBytes candidates).1 ≤ totalBytes ∧
    (compactPrompt budget totalBytes candidates).2 ≤ candidates.length :=
  compactFuel_bounds budget candidates.length totalBytes candidates

/-- Eligible reductions count each candidate occurrence and exclude non-spillable items. -/
theorem prompt_compaction_terminates_and_bounds (budget totalBytes : Nat)
    (candidates : List Nat) :
    (compactPrompt budget totalBytes candidates).2 ≤ candidates.length ∧
    (compactPrompt budget totalBytes candidates).1 ≤ totalBytes ∧
    (totalBytes - budget ≤ totalReducibleBytes candidates →
      (compactPrompt budget totalBytes candidates).1 ≤ budget) := by
  have bounds := compactFuel_bounds budget candidates.length totalBytes candidates
  exact ⟨bounds.2, bounds.1, fun sufficient =>
    compactFuel_budget budget candidates.length totalBytes candidates (Nat.le_refl _) sufficient⟩

end NokoSpec.Core.RunnerCore
