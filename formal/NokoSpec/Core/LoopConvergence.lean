import NokoSpec.Core.LoopPolicy

/-!
Runtime loop semantics of the sequential runner, following Riela `1ef4e014`
(design-workflow-runner.md sections 6 and 8.4, D-P11-RIELA-LOOP-ACCEPT).

The model covers the convergence tracker, the gate visit projection, publication
guard routing, completion-review routing, the terminal corridor, the
terminal-step reserve and the step and loop budgets.
-/

namespace NokoSpec.Core.LoopConvergence

open NokoSpec.Core.LoopPolicy

inductive GateDecision where
  | accepted | rejected | needsWork | skipped
  deriving DecidableEq, Repr

inductive ConvergenceViolation where
  | none | gateVisitsExceeded | repeatedFindingsStall
  deriving DecidableEq, Repr

/-! ## Convergence tracker -/

structure TrackerState where
  visits : Nat
  blockingVisitCount : Nat
  repeatedRounds : Nat
  lastRejectedFingerprints : Option (List String)
  stalled : Bool
  deriving Repr

def fresh : TrackerState := ⟨0, 0, 0, Option.none, false⟩

def sameSet (a b : List String) : Bool :=
  a.all (fun x => b.contains x) && b.all (fun x => a.contains x)

def isRejection : GateDecision → Bool
  | .rejected | .needsWork => true
  | .accepted | .skipped => false

/-- Counter update. Every non-accepted visit, a skip included, is blocking and
acceptance resets the blocking count. Only rejections keep a fingerprint set. -/
def observe (st : TrackerState) (decision : GateDecision) (fingerprints : List String) :
    TrackerState :=
  { visits := st.visits + 1
    blockingVisitCount := if decision = .accepted then 0 else st.blockingVisitCount + 1
    repeatedRounds :=
      if isRejection decision then
        match st.lastRejectedFingerprints with
        | some previous => if sameSet previous fingerprints then st.repeatedRounds + 1 else 1
        | Option.none => 1
      else 0
    lastRejectedFingerprints := if isRejection decision then some fingerprints else Option.none
    stalled := st.stalled }

/-- The visit cap trips only when exceeded and takes precedence over repetition. -/
def violationOf (maxVisits maxRepeated : Nat) (decision : GateDecision) (next : TrackerState) :
    ConvergenceViolation :=
  if decision ≠ .accepted ∧ maxVisits < next.blockingVisitCount then .gateVisitsExceeded
  else if maxRepeated ≤ next.repeatedRounds then .repeatedFindingsStall
  else .none

def recordGateVisit (maxVisits maxRepeated : Nat) (st : TrackerState)
    (decision : GateDecision) (fingerprints : List String) :
    TrackerState × ConvergenceViolation :=
  let next := observe st decision fingerprints
  if st.stalled then (next, .none)
  else
    let violation := violationOf maxVisits maxRepeated decision next
    ({ next with stalled := violation != .none }, violation)

def runVisits (maxVisits maxRepeated : Nat) :
    TrackerState → List (GateDecision × List String) → List ConvergenceViolation
  | _, [] => []
  | st, visit :: rest =>
    let result := recordGateVisit maxVisits maxRepeated st visit.1 visit.2
    result.2 :: runVisits maxVisits maxRepeated result.1 rest

theorem acceptance_resets (mv mr : Nat) (st : TrackerState) (fps : List String) :
    (recordGateVisit mv mr st .accepted fps).1.blockingVisitCount = 0 ∧
    (recordGateVisit mv mr st .accepted fps).1.repeatedRounds = 0 ∧
    (recordGateVisit mv mr st .accepted fps).1.lastRejectedFingerprints = Option.none := by
  unfold recordGateVisit
  split <;> simp [observe, isRejection]

theorem non_accepted_visit_counts (mv mr : Nat) (st : TrackerState) (d : GateDecision)
    (fps : List String) (h : d ≠ .accepted) :
    (recordGateVisit mv mr st d fps).1.blockingVisitCount = st.blockingVisitCount + 1 := by
  unfold recordGateVisit
  split <;> simp [observe, h]

theorem visit_cap_is_exceed_only (mv mr : Nat) (st : TrackerState) (d : GateDecision)
    (fps : List String) (hv : (observe st d fps).blockingVisitCount ≤ mv)
    (hr : (observe st d fps).repeatedRounds < mr) :
    (recordGateVisit mv mr st d fps).2 = .none := by
  unfold recordGateVisit
  split
  · rfl
  · simp [violationOf, Nat.not_lt.mpr hv, Nat.not_le.mpr hr]

theorem exceeded_cap_detected (mv mr : Nat) (st : TrackerState) (d : GateDecision)
    (fps : List String) (hs : st.stalled = false) (hd : d ≠ .accepted)
    (h : mv < st.blockingVisitCount + 1) :
    (recordGateVisit mv mr st d fps).2 = .gateVisitsExceeded := by
  have hc : mv < (observe st d fps).blockingVisitCount := by simp [observe, hd, h]
  simp [recordGateVisit, hs, violationOf, hd, hc]

theorem repeated_rejected_fingerprints_detect_stall (mv mr : Nat) (st : TrackerState)
    (fps previous : List String) (hs : st.stalled = false)
    (hp : st.lastRejectedFingerprints = some previous) (hq : sameSet previous fps = true)
    (hv : st.blockingVisitCount + 1 ≤ mv) (hr : mr ≤ st.repeatedRounds + 1) :
    (recordGateVisit mv mr st .rejected fps).2 = .repeatedFindingsStall := by
  have hn : ¬ mv < st.blockingVisitCount + 1 := Nat.not_lt.mpr hv
  simp [recordGateVisit, hs, violationOf, observe, isRejection, hp, hq, hn, hr]

theorem stalled_gate_reports_once (mv mr : Nat) (st : TrackerState) (d : GateDecision)
    (fps : List String) (h : st.stalled = true) :
    (recordGateVisit mv mr st d fps).2 = .none ∧
    (recordGateVisit mv mr st d fps).1.stalled = true := by
  simp [recordGateVisit, h, observe]

/-- Termination under the guard: a run of non-accepted visits that exceeds the cap
always produces a violation. -/
theorem blocking_run_trips (mv mr : Nat) (visits : List (GateDecision × List String)) :
    ∀ st : TrackerState, st.stalled = false →
      (∀ visit ∈ visits, visit.1 ≠ .accepted) → 0 < visits.length →
      mv < st.blockingVisitCount + visits.length →
      ∃ violation ∈ runVisits mv mr st visits, violation ≠ .none := by
  induction visits with
  | nil => intro _ _ _ h _; simp at h
  | cons visit rest ih =>
    intro st hs hall _ hlen
    have hd : visit.1 ≠ .accepted := hall visit (by simp)
    by_cases hv : (recordGateVisit mv mr st visit.1 visit.2).2 = .none
    · have hnext : (recordGateVisit mv mr st visit.1 visit.2).1.stalled = false := by
        have : violationOf mv mr visit.1 (observe st visit.1 visit.2) = .none := by
          simpa [recordGateVisit, hs] using hv
        simp [recordGateVisit, hs, this]
      have hcount := non_accepted_visit_counts mv mr st visit.1 visit.2 hd
      have hcap : st.blockingVisitCount + 1 ≤ mv := by
        apply Nat.le_of_not_lt
        intro h
        have := exceeded_cap_detected mv mr st visit.1 visit.2 hs hd h
        rw [this] at hv
        cases hv
      simp only [List.length_cons] at hlen
      have hrest : 0 < rest.length := by omega
      obtain ⟨violation, hmem, hne⟩ :=
        ih _ hnext (fun v h => hall v (List.mem_cons_of_mem _ h)) hrest (by omega)
      exact ⟨violation, by simp [runVisits, hmem], hne⟩
    · exact ⟨_, by simp [runVisits], hv⟩

theorem cap_plus_one_blocking_visits_trip (mv mr : Nat)
    (visits : List (GateDecision × List String))
    (hall : ∀ visit ∈ visits, visit.1 ≠ .accepted) (hlen : visits.length = mv + 1) :
    ∃ violation ∈ runVisits mv mr fresh visits, violation ≠ .none :=
  blocking_run_trips mv mr visits fresh rfl hall (by omega) (by simp [fresh]; omega)

/-- Convergence alone does not bound a gate that alternates with acceptance; the
step budget below is what bounds such a run. -/
theorem alternation_never_trips (mv mr : Nat) (hv : 1 ≤ mv) (hr : 2 ≤ mr)
    (fps : List String) (rounds : Nat) :
    ∀ violation ∈ runVisits mv mr fresh
      (List.replicate rounds [(GateDecision.needsWork, fps), (GateDecision.accepted, [])]).flatten,
      violation = .none := by
  have h1 : ¬ mv < 1 := Nat.not_lt.mpr hv
  have h2 : ¬ mr ≤ 1 := by omega
  have h3 : ¬ mr ≤ 0 := by omega
  have step : ∀ (n visits : Nat), ∀ violation ∈ runVisits mv mr ⟨visits, 0, 0, Option.none, false⟩
      (List.replicate n [(GateDecision.needsWork, fps), (GateDecision.accepted, [])]).flatten,
      violation = .none := by
    intro n
    induction n with
    | zero => intro _ violation h; simp [runVisits] at h
    | succ n ih =>
      intro visits violation h
      have first : recordGateVisit mv mr ⟨visits, 0, 0, Option.none, false⟩ .needsWork fps
          = (⟨visits + 1, 1, 1, some fps, false⟩, .none) := by
        simp [recordGateVisit, observe, isRejection, violationOf, h1, h2]
      have second : recordGateVisit mv mr ⟨visits + 1, 1, 1, some fps, false⟩ .accepted []
          = (⟨visits + 2, 0, 0, Option.none, false⟩, .none) := by
        simp [recordGateVisit, observe, isRejection, violationOf, h3]
      simp only [List.replicate_succ, List.flatten_cons, List.cons_append, List.nil_append,
        runVisits, first, second, List.mem_cons] at h
      rcases h with h | h | h
      · exact h
      · exact h
      · exact ih _ violation h
  exact step rounds 0

/-! ## Gate visit projection -/

def decisionOfText (text : Option String) : GateDecision :=
  match text with
  | some "accepted" => .accepted
  | some "rejected" => .rejected
  | some "skipped" => .skipped
  | _ => .needsWork

/-- A visit exists for an output carrying a `loopGate` object (`payload`), or for a
gate step that was skipped or failed as advisory. -/
def visitDecision (payload : Option (Option String)) (isGateStep skippedStatus advisoryFailed : Bool) :
    Option GateDecision :=
  match payload with
  | some text => some (decisionOfText text)
  | Option.none =>
    if isGateStep && (skippedStatus || advisoryFailed) then some .skipped else Option.none

structure AcceptRequirement where
  expected : Option GateDecision
  maxHigh : Option Nat
  maxMedium : Option Nat
  deriving Repr

def over (limit : Option Nat) (count : Nat) : Bool :=
  match limit with
  | some maximum => maximum < count
  | Option.none => false

/-- Synthetic finding suffixes added by a required gate's acceptance policy. -/
def policyViolations (requirement : AcceptRequirement) (decision : GateDecision)
    (high medium : Nat) : List String :=
  (match requirement.expected with
    | some expected => if decision ≠ expected then ["decision"] else []
    | Option.none => []) ++
  (if over requirement.maxHigh high then ["max-high-findings"] else []) ++
  (if over requirement.maxMedium medium then ["max-medium-findings"] else [])

/-- `required` is absent unless a required authored gate matches the visit. -/
def normalizeDecision (required : Option AcceptRequirement) (decision : GateDecision)
    (high medium : Nat) : GateDecision × List String :=
  match required with
  | Option.none => (decision, [])
  | some requirement =>
    let violations := policyViolations requirement decision high medium
    if violations.isEmpty then (decision, [])
    else (if decision = .accepted then .rejected else decision, violations)

theorem unknown_gate_decision_needs_work : decisionOfText Option.none = .needsWork := by rfl

theorem ordinary_step_without_gate_payload_has_no_visit (skipped advisory : Bool) :
    visitDecision Option.none false skipped advisory = Option.none := by
  simp [visitDecision]

theorem policy_violation_is_never_accepted (requirement : AcceptRequirement) (d : GateDecision)
    (high medium : Nat) (h : policyViolations requirement d high medium ≠ []) :
    (normalizeDecision (some requirement) d high medium).1 ≠ .accepted := by
  have he : (policyViolations requirement d high medium).isEmpty = false := by simpa using h
  simp only [normalizeDecision, he, Bool.false_eq_true, ite_false]
  split
  · intro hc; cases hc
  · assumption

/-! ## Publication guard -/

inductive GuardRoute where
  | unchanged
  | terminal (entry : String)
  | fail
  | abandon
  deriving DecidableEq, Repr

/-- `corridor` is the violation corridor, consulted only by the default guard. -/
def publicationGuard (policy : EffectiveConvergencePolicy) (onStallFail isGateStep : Bool)
    (violation : ConvergenceViolation) (corridor : List String) : GuardRoute :=
  if !isGateStep || violation == .none then .unchanged
  else match policy with
    | .defaultPolicy _ _ =>
      match corridor with
      | entry :: _ => .terminal entry
      | [] => .abandon
    | .declared _ _ => if onStallFail then .fail else .unchanged
    | .authoredInactive | .disabled => .unchanged

/-- After an advisory failure only declared convergence is enforced. -/
def advisoryGuardFails (policy : EffectiveConvergencePolicy) (onStallFail isGateStep : Bool)
    (violation : ConvergenceViolation) : Bool :=
  match policy with
  | .declared _ _ => isGateStep && violation != .none && onStallFail
  | _ => false

structure Publication where
  next : Option String
  deliver : Bool
  fanout : Bool
  failed : Bool
  deriving DecidableEq, Repr

def applyGuard (publication : Publication) : GuardRoute → Publication
  | .unchanged => publication
  | .terminal entry => { publication with next := some entry, deliver := true, fanout := false }
  | .fail =>
    { publication with
      deliver := if publication.fanout then false else publication.deliver
      fanout := false
      failed := true }
  | .abandon => { next := Option.none, deliver := false, fanout := false, failed := true }

/-- A gate violation stops a declared failing loop. -/
theorem declared_violation_stops_loop (mv mr : Nat) (violation : ConvergenceViolation)
    (h : violation ≠ .none) (corridor : List String) (publication : Publication) :
    publicationGuard (.declared mv mr) true true violation corridor = .fail ∧
    (applyGuard publication
      (publicationGuard (.declared mv mr) true true violation corridor)).failed = true := by
  have hb : (violation == .none) = false := by simpa using h
  simp [publicationGuard, hb, applyGuard]

/-- Under the default guard a violation never keeps the selected route. -/
theorem default_violation_leaves_revision (mv mr : Nat) (onStallFail : Bool)
    (violation : ConvergenceViolation) (h : violation ≠ .none) (corridor : List String)
    (publication : Publication) :
    (∃ entry rest, corridor = entry :: rest ∧
      (applyGuard publication (publicationGuard (.defaultPolicy mv mr) onStallFail true violation
        corridor)).next = some entry) ∨
    (corridor = [] ∧
      (applyGuard publication (publicationGuard (.defaultPolicy mv mr) onStallFail true violation
        corridor)) = ⟨Option.none, false, false, true⟩) := by
  have hb : (violation == .none) = false := by simpa using h
  cases corridor with
  | nil => exact Or.inr ⟨rfl, by simp [publicationGuard, hb, applyGuard]⟩
  | cons entry rest =>
    exact Or.inl ⟨entry, rest, rfl, by simp [publicationGuard, hb, applyGuard]⟩

theorem non_gate_or_clean_publication_unchanged (policy : EffectiveConvergencePolicy)
    (fails : Bool) (violation : ConvergenceViolation) (corridor : List String) :
    publicationGuard policy fails false violation corridor = .unchanged ∧
    publicationGuard policy fails true .none corridor = .unchanged := by
  simp [publicationGuard]

/-! ## Completion-review routing -/

inductive ReviewDecision where
  | needsWork | needsReplan | accepted | other
  deriving DecidableEq, Repr

structure RoutingFlags where
  always : Option Bool
  needsWork : Option Bool
  needsReplan : Option Bool
  deriving DecidableEq, Repr

structure Correction where
  needsReplan : Bool
  needsWork : Bool
  deriving DecidableEq, Repr

def requiredFlags (decision : ReviewDecision) (goal : Option Bool) : Correction :=
  match decision with
  | .needsReplan => ⟨true, false⟩
  | .needsWork => ⟨false, true⟩
  | _ => ⟨false, goal == some false⟩

def reconciliationApplies (decision : ReviewDecision) (goalPresent : Bool) : Bool :=
  goalPresent || decision != .other

/-- `some` replaces the whole `when` map; `none` keeps the authored flags. -/
def reconcileRouting (decision : ReviewDecision) (goalPresent : Bool) (goal : Option Bool)
    (flags : RoutingFlags) : Option Correction :=
  if !reconciliationApplies decision goalPresent then Option.none
  else
    let required := requiredFlags decision (if goalPresent then goal else Option.none)
    let overrides := flags.always == some true && (required.needsReplan || required.needsWork)
    let contradicts := flags.needsReplan != some required.needsReplan ||
      flags.needsWork != some required.needsWork
    if overrides || contradicts then some required else Option.none

def reconciledFlags (flags : RoutingFlags) : Option Correction → RoutingFlags
  | some c => ⟨Option.none, some c.needsWork, some c.needsReplan⟩
  | Option.none => flags

/-- `always` can never bypass a required revision or replan. -/
theorem always_cannot_bypass_revision (decision : ReviewDecision) (goalPresent : Bool)
    (goal : Option Bool) (flags : RoutingFlags)
    (ha : reconciliationApplies decision goalPresent = true)
    (hr : ((requiredFlags decision (if goalPresent then goal else Option.none)).needsReplan ||
      (requiredFlags decision (if goalPresent then goal else Option.none)).needsWork) = true) :
    (reconciledFlags flags (reconcileRouting decision goalPresent goal flags)).always ≠
      some true := by
  unfold reconcileRouting
  generalize (if goalPresent then goal else Option.none) = masked at hr ⊢
  simp only [ha, Bool.not_true, Bool.false_eq_true, ite_false, hr, Bool.and_true]
  split
  · simp [reconciledFlags]
  · rename_i h
    simp only [reconciledFlags]
    intro hc
    simp [hc] at h

/-! ## Terminal corridor -/

/-- One authored transition. `target` is absent for a workflow, resume or fanout
dispatch; `unconditional` means no condition and an unconditional label. -/
structure Edge where
  source : String
  target : Option String
  unconditional : Bool
  deriving DecidableEq, Repr

def outgoing (edges : List Edge) (step : String) : List Edge :=
  edges.filter (fun e => e.source == step)

def incoming (edges : List Edge) (step : String) : List Edge :=
  edges.filter (fun e => e.target == some step)

/-- The step that extends the corridor backwards from `current`. -/
def predecessor (edges : List Edge) (gates chain : List String) (current : String) :
    Option String :=
  match incoming edges current with
  | [edge] =>
    match outgoing edges edge.source with
    | [only] =>
      if only.unconditional && !gates.contains edge.source && !chain.contains edge.source then
        some edge.source
      else Option.none
    | _ => Option.none
  | _ => Option.none

-- oracle-recursion: STRUCT; bound: fuel; proof: structural
def grow (edges : List Edge) (gates : List String) : Nat → List String → List String
  | 0, chain => chain
  | _, [] => []
  | fuel + 1, current :: rest =>
    match predecessor edges gates (current :: rest) current with
    | some previous => grow edges gates fuel (previous :: current :: rest)
    | Option.none => current :: rest

def endingAt (edges : List Edge) (gates : List String) (sink : String) : List String :=
  grow edges gates edges.length [sink]

def targetsFrom (edges : List Edge) (origin : String) (selected : Option (List Edge))
    (step : String) : List Edge :=
  if step == origin then selected.getD (outgoing edges step) else outgoing edges step

-- oracle-recursion: STRUCT; bound: fuel; proof: structural
def explore (edges : List Edge) (steps : List String) (origin : String)
    (selected : Option (List Edge)) : Nat → List String → List String → List String
  | 0, _, visited => visited
  | _, [], visited => visited
  | fuel + 1, step :: pending, visited =>
    if visited.contains step || !steps.contains step then
      explore edges steps origin selected fuel pending visited
    else
      explore edges steps origin selected fuel
        ((targetsFrom edges origin selected step).filterMap Edge.target ++ pending)
        (step :: visited)

def reachable (edges : List Edge) (steps : List String) (origin : String)
    (selected : Option (List Edge)) : List String :=
  explore edges steps origin selected (edges.length + (selected.getD []).length + 1) [origin] []

def hasDispatchBoundary (edges : List Edge) (steps : List String) (origin : String)
    (selected : Option (List Edge)) : Bool :=
  (reachable edges steps origin selected).any (fun step =>
    (targetsFrom edges origin selected step).any (fun e => e.target.isNone))

def reachableSinks (edges : List Edge) (steps : List String) (origin : String)
    (selected : Option (List Edge)) : List String :=
  (reachable edges steps origin selected).filter (fun step => (outgoing edges step).isEmpty)

def agreedCorridor : List (List String) → Option (List String)
  | [] => Option.none
  | first :: rest => if rest.all (fun other => other == first) then some first else Option.none

/-- The single corridor shared by every sink reachable from `origin`. -/
def selectCorridor (edges : List Edge) (steps gates : List String) (origin : String)
    (selected : Option (List Edge)) : Option (List String) :=
  if !steps.contains origin || hasDispatchBoundary edges steps origin selected then Option.none
  else agreedCorridor
    ((reachableSinks edges steps origin selected).map (endingAt edges gates))

def violationCorridor (edges : List Edge) (steps gates : List String) (origin : String)
    (selected : List Edge) : Option (List String) :=
  if hasDispatchBoundary edges steps origin (some selected) then Option.none
  else (selectCorridor edges steps gates origin (some selected)).or
    (selectCorridor edges steps gates origin Option.none)

/-- A corridor is a forced path: each step before the last is a non-gate whose only
transition is unconditional and leads to the next step. -/
def ForcedPath (edges : List Edge) (gates : List String) (sink : String) : List String → Prop
  | [] => False
  | [last] => last = sink
  | step :: next :: rest =>
    step ∉ gates ∧
    (∃ only, outgoing edges step = [only] ∧ only.target = some next ∧
      only.unconditional = true) ∧
    ForcedPath edges gates sink (next :: rest)

theorem predecessor_is_forced (edges : List Edge) (gates chain : List String)
    (current previous : String)
    (h : predecessor edges gates chain current = some previous) :
    previous ∉ gates ∧
    ∃ only, outgoing edges previous = [only] ∧ only.target = some current ∧
      only.unconditional = true := by
  unfold predecessor at h
  split at h
  · rename_i edge hin
    split at h
    · rename_i only hout
      split at h
      · rename_i hcond
        cases h
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hcond
        have hmem : edge ∈ incoming edges current := by rw [hin]; simp
        simp only [incoming, List.mem_filter, beq_iff_eq] at hmem
        have hsrc : edge ∈ outgoing edges edge.source := by
          simp [outgoing, List.mem_filter, hmem.1]
        rw [hout, List.mem_singleton] at hsrc
        refine ⟨by simpa using hcond.1.2, only, hout, ?_, hcond.1.1⟩
        rw [← hsrc]; exact hmem.2
      · cases h
    · cases h
  · cases h

theorem grow_forced (edges : List Edge) (gates : List String) (sink : String) (fuel : Nat) :
    ∀ chain, ForcedPath edges gates sink chain →
      ForcedPath edges gates sink (grow edges gates fuel chain) := by
  induction fuel with
  | zero => intro chain h; simpa [grow] using h
  | succ fuel ih =>
    intro chain h
    cases chain with
    | nil => exact h.elim
    | cons current rest =>
      simp only [grow]
      split
      · rename_i previous hp
        have ⟨hg, hedge⟩ := predecessor_is_forced _ _ _ _ _ hp
        exact ih _ ⟨hg, hedge, h⟩
      · exact h

theorem corridor_is_forced_path (edges : List Edge) (gates : List String) (sink : String) :
    ForcedPath edges gates sink (endingAt edges gates sink) :=
  grow_forced edges gates sink _ [sink] rfl

/-- A selected corridor ends at a transition-less sink and cannot re-enter a gate
or branch before it, so the redirected path terminates. -/
theorem selected_corridor_terminates (edges : List Edge) (steps gates : List String)
    (origin : String) (selected : Option (List Edge)) (corridor : List String)
    (h : selectCorridor edges steps gates origin selected = some corridor) :
    ∃ sink, outgoing edges sink = [] ∧ ForcedPath edges gates sink corridor := by
  unfold selectCorridor at h
  split at h
  · cases h
  · generalize hs : reachableSinks edges steps origin selected = sinks at h
    cases sinks with
    | nil => simp [agreedCorridor] at h
    | cons sink rest =>
      simp only [List.map_cons, agreedCorridor] at h
      split at h
      · cases h
        have hmem : sink ∈ reachableSinks edges steps origin selected := by rw [hs]; simp
        simp only [reachableSinks, List.mem_filter, List.isEmpty_iff] at hmem
        exact ⟨sink, hmem.2, corridor_is_forced_path edges gates sink⟩
      · cases h

/-! ## Terminal-step reserve -/

def terminalReserve (corridorLen : Nat) : Nat := max 3 corridorLen

/-- Default-guard reserve decision for the corridor reachable from the current step. -/
def shouldRedirectToReserve (maximum visited corridorLen : Nat) (acyclicBound : Option Nat)
    (currentInCorridor : Bool) : Bool :=
  !currentInCorridor && decide (visited ≤ maximum) &&
  decide (terminalReserve corridorLen ≤ maximum) &&
  decide (corridorLen ≤ maximum - visited) &&
  decide (maximum - visited ≤ terminalReserve corridorLen) &&
  !(match acyclicBound with
    | some bound => decide (bound ≤ maximum - visited)
    | Option.none => false)

/-- A redirect only happens when the whole corridor still fits in the step budget. -/
theorem reserve_redirect_fits_budget (maximum visited corridorLen : Nat)
    (bound : Option Nat) (inCorridor : Bool)
    (h : shouldRedirectToReserve maximum visited corridorLen bound inCorridor = true) :
    inCorridor = false ∧ visited + corridorLen ≤ maximum ∧
    maximum - visited ≤ terminalReserve corridorLen := by
  simp only [shouldRedirectToReserve, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  obtain ⟨⟨⟨⟨⟨hc, hv⟩, _⟩, hlen⟩, hres⟩, _⟩ := h
  exact ⟨hc, by omega, hres⟩

theorem terminal_reserve_at_least_three_and_corridor (corridorLen : Nat) :
    3 ≤ terminalReserve corridorLen ∧ corridorLen ≤ terminalReserve corridorLen :=
  ⟨Nat.le_max_left .., Nat.le_max_right ..⟩

/-! ## Step budget and loop budget -/

/-- Charge one new attempt, or refuse once the step budget is spent. -/
def chargeAttempt (maximum charged : Nat) : Option Nat :=
  if charged < maximum then some (charged + 1) else Option.none

/-- Number of new attempts admitted out of `requested`, starting at `charged`. -/
def admittedAttempts (maximum : Nat) : Nat → Nat → Nat
  | 0, _ => 0
  | requested + 1, charged =>
    match chargeAttempt maximum charged with
    | some next => admittedAttempts maximum requested next + 1
    | Option.none => 0

/-- Budget bound: however the loop routes, new attempts never exceed what remains. -/
theorem admitted_attempts_bounded (maximum requested : Nat) :
    ∀ charged, admittedAttempts maximum requested charged ≤ maximum - charged := by
  induction requested with
  | zero => intro _; simp [admittedAttempts]
  | succ n ih =>
    intro charged
    by_cases h : charged < maximum
    · have := ih (charged + 1)
      simp [admittedAttempts, chargeAttempt, h]
      omega
    · simp [admittedAttempts, chargeAttempt, h]

structure BudgetOutcome where
  violation : BudgetViolation
  fails : Bool
  deriving DecidableEq, Repr

/-- Loop budget check before a step: the attempt bound first, then tokens and wall
clock once a step has run. The attempt bound fails whatever `onExceeded` says. -/
def enforceBudget (cfg : BudgetConfig) (usage : BudgetUsage) (onExceededFail : Bool)
    (visited : Nat) : BudgetOutcome :=
  if exceeds cfg.maxSessionAttempts (some usage.attemptNumber) then ⟨.attemptsExceeded, true⟩
  else if visited = 0 then ⟨.none, false⟩
  else if exceeds cfg.maxTotalTokens usage.totalTokens then ⟨.tokensExceeded, onExceededFail⟩
  else if exceeds cfg.maxWallClockMs usage.wallClockMs then ⟨.wallClockExceeded, onExceededFail⟩
  else ⟨.none, false⟩

theorem attempt_bound_always_fails (cfg : BudgetConfig) (usage : BudgetUsage) (fails : Bool)
    (visited : Nat) (h : exceeds cfg.maxSessionAttempts (some usage.attemptNumber) = true) :
    enforceBudget cfg usage fails visited = ⟨.attemptsExceeded, true⟩ := by
  simp [enforceBudget, h]

/-- With `onExceeded: fail`, no step is admitted after a bound is seen exceeded. -/
theorem failing_budget_blocks_next_step (cfg : BudgetConfig) (usage : BudgetUsage)
    (visited : Nat) (hv : visited ≠ 0)
    (h : exceeds cfg.maxTotalTokens usage.totalTokens = true ∨
      exceeds cfg.maxWallClockMs usage.wallClockMs = true) :
    (enforceBudget cfg usage true visited).fails = true := by
  cases ha : exceeds cfg.maxSessionAttempts (some usage.attemptNumber) <;>
  cases ht : exceeds cfg.maxTotalTokens usage.totalTokens <;>
  cases hw : exceeds cfg.maxWallClockMs usage.wallClockMs <;>
  simp_all [enforceBudget]

theorem within_budget_never_fails (cfg : BudgetConfig) (usage : BudgetUsage) (fails : Bool)
    (visited : Nat) (ha : exceeds cfg.maxSessionAttempts (some usage.attemptNumber) = false)
    (ht : exceeds cfg.maxTotalTokens usage.totalTokens = false)
    (hw : exceeds cfg.maxWallClockMs usage.wallClockMs = false) :
    enforceBudget cfg usage fails visited = ⟨.none, false⟩ := by
  simp [enforceBudget, ha, ht, hw]

end NokoSpec.Core.LoopConvergence
