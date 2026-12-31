-- Pure accounting over decoded rows. Allocation, decoding, durable writes and
-- the truth of the supplied binding/measurement facts are outside this proof.

namespace TaskproofAccounting

def U : Nat := 18446744073709551615
def I : Nat := 9223372036854775807
def cap (n : Nat) : Nat := min U n

structure Count where
  value : Nat
  known : Bool
  deriving DecidableEq

def zero : Count := ⟨0, true⟩
def unknown : Count := ⟨0, false⟩
def plus (a b : Count) : Count := ⟨cap (a.value + b.value), a.known && b.known⟩
def raw (a b : Count) : Count := ⟨a.value + b.value, a.known && b.known⟩
def clipped (a : Count) : Count := ⟨cap a.value, a.known⟩

theorem cap_add (a b : Nat) : cap (a + cap b) = cap (a + b) := by
  unfold cap
  omega

theorem cap_sum (a b : Nat) : cap (cap a + cap b) = cap (a + b) := by
  rw [cap_add, Nat.add_comm (cap a) b, cap_add, Nat.add_comm b a]

theorem clip_raw (a b : Count) : plus (clipped a) (clipped b) = clipped (raw a b) := by
  simp only [plus, clipped, raw, cap_sum]

structure Cost where
  id : Nat
  tokens : Option Nat
  deriving DecidableEq

def measurement (c : Cost) : Count :=
  match c.tokens with
  | none => unknown
  | some n => ⟨n, true⟩

def later (id : Nat) (rows : List Cost) : Bool := rows.any (fun r => r.id == id)

-- The declarative rows are exactly the nonempty keys with no later occurrence.
def finalRows : List Cost → List Cost
  | [] => []
  | c :: cs => if c.id == 0 || later c.id cs then finalRows cs else c :: finalRows cs

def rawRows (rows : List Cost) : Count := rows.foldr (fun c total => raw (measurement c) total) zero
def soundKeys (rows : List Cost) : Bool := !(later 0 rows)
def rawMeter (rows : List Cost) : Count :=
  let total := rawRows (finalRows rows)
  ⟨total.value, soundKeys rows && total.known⟩

def meter : List Cost → Count
  | [] => zero
  | c :: cs =>
    let tail := meter cs
    if c.id == 0 then ⟨tail.value, false⟩
    else if later c.id cs then tail
    else plus (measurement c) tail

theorem sound_cons (c : Cost) (cs : List Cost) :
    soundKeys (c :: cs) = (!(c.id == 0) && soundKeys cs) := by
  cases h : (c.id == 0) <;> simp [soundKeys, later, h]

theorem meter_rows (rows : List Cost) : meter rows = clipped (rawMeter rows) := by
  induction rows with
  | nil => rfl
  | cons c cs ih =>
    by_cases empty : c.id = 0
    · simp [meter, empty, finalRows, rawMeter, sound_cons, ih, clipped]
    · have nonempty : (c.id == 0) = false := beq_eq_false_iff_ne.mpr empty
      by_cases covered : later c.id cs = true
      · simp [meter, nonempty, covered, finalRows, rawMeter, sound_cons, ih, clipped]
      · have uncovered : later c.id cs = false := by
          cases h : later c.id cs <;> simp_all
        simp [meter, nonempty, uncovered, finalRows, rawMeter, sound_cons, rawRows, ih,
          clipped, plus, raw, cap_add, Bool.and_left_comm, Bool.and_comm]

inductive OutcomeStatus where
  | completed | failed | cancelled | suspended | unavailable

def terminalOutcome : OutcomeStatus → Bool
  | .completed | .failed | .cancelled | .suspended => true
  | .unavailable => false

-- A malformed costs field is distinct from the three absent-cost encodings.
inductive CostSource where
  | absent | null | array (rows : List Cost) | malformed

structure Attempt where
  boundOutcome : Bool
  outcomeStatus : OutcomeStatus
  costs : CostSource
  settled : Bool
  executions : List Cost
  durationMs : Option Nat

def sourceRows (a : Attempt) : Option (List Cost) :=
  let fallback := if a.settled then some a.executions else none
  match (if a.boundOutcome && terminalOutcome a.outcomeStatus then a.costs else .absent) with
  | .absent | .null | .array [] => fallback
  | .array (c :: cs) => some (c :: cs)
  | .malformed => none

def measureAttempt (a : Attempt) : Count := ((sourceRows a).map meter).getD unknown
def rawAttempt (a : Attempt) : Count := ((sourceRows a).map rawMeter).getD unknown

def timeAttempt (a : Attempt) : Count :=
  match a.settled, a.durationMs with
  | true, some n => ⟨cap n, true⟩
  | _, _ => unknown

def tokens (attempts : List Attempt) : Count := attempts.foldr (fun a n => plus (measureAttempt a) n) zero
def tokenSpec (attempts : List Attempt) : Count := attempts.foldr (fun a n => raw (rawAttempt a) n) zero

theorem meter_exact (attempts : List Attempt) : tokens attempts = clipped (tokenSpec attempts) := by
  have attempt_eq (a : Attempt) : measureAttempt a = clipped (rawAttempt a) := by
    unfold measureAttempt rawAttempt
    cases sourceRows a <;> simp [meter_rows, clipped, unknown, cap, U]
  induction attempts with
  | nil => rfl
  | cons a xs ih =>
    change plus (measureAttempt a) (tokens xs) = clipped (raw (rawAttempt a) (tokenSpec xs))
    rw [attempt_eq, ih, clip_raw]

def wallUsage (attempts : List Attempt) : Count :=
  attempts.foldr (fun a n => plus (timeAttempt a) n) zero

def wallSpec (attempts : List Attempt) : Count :=
  attempts.foldr (fun a n =>
    let duration := if a.settled then a.durationMs else none
    raw ⟨duration.getD 0, duration.isSome⟩ n) zero

theorem wall_exact (attempts : List Attempt) : wallUsage attempts = clipped (wallSpec attempts) := by
  have attempt_eq (a : Attempt) :
      timeAttempt a = clipped ⟨(if a.settled then a.durationMs else none).getD 0,
        (if a.settled then a.durationMs else none).isSome⟩ := by
    cases h : a.settled <;> cases t : a.durationMs <;> simp [timeAttempt, h, t, clipped, unknown, cap, U]
  induction attempts with
  | nil => rfl
  | cons a xs ih =>
    change plus (timeAttempt a) (wallUsage xs) = clipped (raw _ (wallSpec xs))
    rw [attempt_eq, ih, clip_raw]

def tokenValue (c : Cost) : Nat := (measurement c).value
def rawValue (rows : List Cost) : Nat := rows.foldr (fun c n => tokenValue c + n) 0

theorem rawRows_value (rows : List Cost) : (rawRows rows).value = rawValue rows := by
  induction rows with
  | nil => rfl
  | cons c cs ih =>
    change tokenValue c + (rawRows cs).value = tokenValue c + rawValue cs
    rw [ih]

theorem perm_value {xs ys : List Cost} (p : xs.Perm ys) : rawValue xs = rawValue ys := by
  induction p with
  | nil => rfl
  | cons c _ ih => exact congrArg (fun n => tokenValue c + n) ih
  | swap a b cs => simp [rawValue, Nat.add_left_comm]
  | trans _ _ ih₁ ih₂ => exact ih₁.trans ih₂

-- A key matching witnesses retention independent of row order. The unmatched
-- rows are new keys. The relation is on final values, never on append alone.
inductive Retains : List Cost → List Cost → Prop where
  | nil : Retains [] []
  | cons {a b xs ys} : a.id = b.id → tokenValue a ≤ tokenValue b →
      Retains xs ys → Retains (a :: xs) (b :: ys)

theorem retains_value {xs ys : List Cost} (h : Retains xs ys) : rawValue xs ≤ rawValue ys := by
  induction h with
  | nil => exact Nat.le_refl 0
  | cons _ le _ ih => exact Nat.add_le_add le ih

theorem append_value (xs ys : List Cost) : rawValue (xs ++ ys) = rawValue xs + rawValue ys := by
  induction xs with
  | nil => simp [rawValue]
  | cons c cs ih =>
    change tokenValue c + rawValue (cs ++ ys) = (tokenValue c + rawValue cs) + rawValue ys
    rw [ih, Nat.add_assoc]

theorem meter_monotone (old next matched added : List Cost)
    (knownOld : (meter old).known = true) (knownNext : (meter next).known = true)
    (matching : Retains (finalRows old) matched)
    (partition : (finalRows next).Perm (matched ++ added)) :
    (meter old).value ≤ (meter next).value ∧ (meter old).known = (meter next).known := by
  refine ⟨?_, knownOld.trans knownNext.symm⟩
  have h := retains_value matching
  have p := perm_value partition
  rw [append_value] at p
  simp only [meter_rows, clipped, rawMeter, rawRows_value]
  unfold cap
  omega

inductive UsageOrder : List Attempt → List Attempt → Prop where
  | nil : UsageOrder [] []
  | cons {a b xs ys} : (measureAttempt a).value ≤ (measureAttempt b).value →
      UsageOrder xs ys → UsageOrder (a :: xs) (b :: ys)

theorem history_usage_monotone (old next : List Attempt) (ordered : UsageOrder old next) :
    (tokens old).value ≤ (tokens next).value := by
  induction ordered with
  | nil => exact Nat.le_refl _
  | @cons a b xs ys h _ ih =>
    change cap ((measureAttempt a).value + (tokens xs).value) ≤
      cap ((measureAttempt b).value + (tokens ys).value)
    unfold cap
    omega

theorem append_can_reduce :
    meter [⟨1, some 7⟩, ⟨1, some 2⟩] = ⟨2, true⟩ ∧
    meter [⟨1, some 7⟩] = ⟨7, true⟩ := by decide

inductive Proposal where
  | typedProposal | typedOther | boundRunnerStart | malformedOrUnbound
  deriving DecidableEq

def proposal : Proposal → Count
  | .typedProposal => ⟨1, true⟩
  | .typedOther | .boundRunnerStart => zero
  | .malformedOrUnbound => unknown

def rawProposals (rows : List Proposal) := rows.foldr (fun r total => raw (proposal r) total) zero

theorem proposal_partition (prior current : List Proposal) :
    clipped (rawProposals (prior ++ current)) =
      plus (clipped (rawProposals prior)) (clipped (rawProposals current)) := by
  have combine (a b c : Count) : raw (raw a b) c = raw a (raw b c) := by
    simp [raw, Nat.add_assoc, Bool.and_assoc]
  have spec (xs : List Proposal) :
      rawProposals (xs ++ current) = raw (rawProposals xs) (rawProposals current) := by
    induction xs with
    | nil =>
      change rawProposals current = raw zero (rawProposals current)
      cases rawProposals current <;> simp [raw, zero]
    | cons a xs ih =>
      change raw (proposal a) (rawProposals (xs ++ current)) = _
      rw [ih]
      exact (combine _ _ _).symm
  rw [spec, clip_raw]

def room (version fence : Int) : Prop :=
  0 ≤ version ∧ 0 ≤ fence ∧ version ≤ (I : Int) - 2 ∧ fence ≤ (I : Int) - 2

theorem headroom (version fence : Int) :
    room version fence ↔ 0 ≤ version ∧ 0 ≤ fence ∧ version + 2 ≤ (I : Int) ∧ fence + 2 ≤ (I : Int) := by
  unfold room
  omega

inductive Phase where | candidate | report | human
  deriving DecidableEq

def attemptCharge (phase : Phase) (retryable : Bool) (prior : Count) : Option Count :=
  if phase == .candidate then some prior
  else if retryable then some (plus prior ⟨1, true⟩) else none

theorem attempts_candidate (retryable : Bool) (prior : Count) :
    attemptCharge .candidate retryable prior = some prior := rfl

theorem attempts_retry (prior : Count) :
    attemptCharge .report true prior = some ⟨min U (prior.value + 1), prior.known⟩ := by
  simp [attemptCharge, plus, cap]

theorem attempts_success (prior : Count) :
    attemptCharge .report false prior = none := rfl

def tripped (enabled : Bool) (limit : Nat) (count : Count) : Bool :=
  enabled && decide (count.value ≥ limit)

theorem hard_limit_lower_bound (limit : Nat) (count : Count) :
    tripped true limit count = true ↔ limit ≤ count.value := by
  simp [tripped]

-- Numeric codes use Run_Refusal order. Stage validity is checked before limits.
structure Admission where
  runnable : Bool
  versionMatches : Bool
  validCounters : Bool
  busy : Bool
  reserved : Bool
  cancelled : Bool
  dependencies : Bool
  localPlacement : Bool
  candidate : Bool
  validity : Nat -- 0 valid, 1 unsupported, 2 unavailable
  exceeded : Bool
  missing : Bool
  rerun : Bool

def refusal (a : Admission) : Nat :=
  if !a.runnable then 1 else if !a.versionMatches then 2 else if !a.validCounters then 3
  else if a.busy then 4 else if a.reserved then 5 else if a.cancelled then 6
  else if !a.dependencies then 7 else if !a.localPlacement then 8
  else if !a.candidate then 15 else if a.validity == 1 then 9 else if a.validity != 0 then 15
  else if a.exceeded then 14 else if a.missing then 15 else if !a.rerun then 10 else 0

theorem exhausted_before_missing (a : Admission)
    (run : a.runnable = true) («matches» : a.versionMatches = true)
    (valid : a.validCounters = true) (busy : a.busy = false)
    (reservation : a.reserved = false) (cancel : a.cancelled = false)
    (deps : a.dependencies = true) (placement : a.localPlacement = true)
    (phase : a.candidate = true) (policy : a.validity = 0)
    (spent : a.exceeded = true) : refusal a = 14 := by
  simp [refusal, run, «matches», valid, busy, reservation, cancel, deps, placement, phase, policy, spent]

structure Counters where
  version : Int
  fence : Int
  deriving DecidableEq

def advance (a : Admission) (state : Nat × Counters) : Nat × Counters :=
  if refusal a != 0 then state else (1, ⟨state.2.version + 1, state.2.fence + 1⟩)

theorem refusal_preserves (a : Admission) (s : Nat × Counters) (h : refusal a ≠ 0) :
    advance a s = s := by simp [advance, h]

structure Judgment where
  gate : Nat
  stepId : Nat
  execution : Nat
  verdict : Nat -- 0 accept, 1 reject, 2 needs work, 3 other typed judgment
  finding : Nat -- zero unavailable for reject / needs work
  deriving DecidableEq

structure Rounds where
  visits : Nat
  rounds : Nat
  last : Nat
  incomplete : Bool
  deriving DecidableEq

def emptyRounds : Rounds := ⟨0, 0, 0, false⟩

def recordRound (s : Rounds) (j : Judgment) : Rounds :=
  let visits := cap (s.visits + 1)
  if j.verdict == 0 then ⟨visits, 0, 0, false⟩
  else if j.verdict == 1 || j.verdict == 2 then
    if j.finding == 0 then ⟨visits, 0, 0, true⟩
    else ⟨visits, if s.last == j.finding then cap (s.rounds + 1) else 1, j.finding, s.incomplete⟩
  else {s with visits := visits}

def projection (gate : Nat) (rows : List Judgment) : List Judgment :=
  rows.filter (fun j => j.gate == gate)

def ledgerFold (gate : Nat) (rows : List Judgment) (initial : Rounds := emptyRounds) : Rounds :=
  rows.foldl (fun s j => if j.gate == gate then recordRound s j else s) initial

theorem history_exact (gate : Nat) (rows : List Judgment) (initial : Rounds) :
    ledgerFold gate rows initial = (projection gate rows).foldl recordRound initial := by
  induction rows generalizing initial with
  | nil => rfl
  | cons j js ih =>
    by_cases h : j.gate = gate
    · simpa [ledgerFold, projection, h] using ih (recordRound initial j)
    · simpa [ledgerFold, projection, h] using ih initial

private theorem recordRound_visits (s : Rounds) (j : Judgment) :
    (recordRound s j).visits = cap (s.visits + 1) := by
  unfold recordRound
  split
  · rfl
  · split
    · split <;> rfl
    · rfl

private theorem fold_visits (rows : List Judgment) (initial : Rounds)
    (bounded : initial.visits ≤ U) :
    (rows.foldl recordRound initial).visits = cap (rows.length + initial.visits) := by
  induction rows generalizing initial with
  | nil => simp [cap, Nat.min_eq_right bounded]
  | cons j js ih =>
    change (js.foldl recordRound (recordRound initial j)).visits =
      cap ((j :: js).length + initial.visits)
    have stepBound : (recordRound initial j).visits ≤ U := by
      rw [recordRound_visits]
      exact Nat.min_le_left _ _
    rw [ih (recordRound initial j) stepBound, recordRound_visits, cap_add]
    exact congrArg cap (by
      simp only [List.length_cons]
      omega)

theorem ledger_visits (gate : Nat) (rows : List Judgment) :
    (ledgerFold gate rows).visits = cap (projection gate rows).length := by
  rw [history_exact]
  simpa [emptyRounds] using fold_visits (projection gate rows) emptyRounds (by decide)

theorem ledger_visits_positive (gate : Nat) (rows : List Judgment) :
    0 < (ledgerFold gate rows).visits ↔ projection gate rows ≠ [] := by
  rw [ledger_visits]
  cases projection gate rows with
  | nil => simp [cap]
  | cons j js =>
    have positive : 0 < cap (js.length + 1) := by
      have ceilingPositive : 0 < U := by decide
      unfold cap
      omega
    simp [positive]

theorem accepted_resets (s : Rounds) (j : Judgment) (accepted : j.verdict = 0) :
    recordRound s j = ⟨cap (s.visits + 1), 0, 0, false⟩ := by
  simp [recordRound, accepted]

theorem unavailable_resets (s : Rounds) (j : Judgment)
    (rejected : j.verdict = 1 ∨ j.verdict = 2) (unknownFinding : j.finding = 0) :
    recordRound s j = ⟨cap (s.visits + 1), 0, 0, true⟩ := by
  rcases rejected with rejected | rejected <;> simp [recordRound, rejected, unknownFinding]

theorem known_run_keeps_incompleteness (s : Rounds) (j : Judgment)
    (rejected : j.verdict = 1 ∨ j.verdict = 2) (finding : j.finding ≠ 0) :
    (recordRound s j).incomplete = s.incomplete ∧
    (recordRound s j).rounds = (if s.last = j.finding then cap (s.rounds + 1) else 1) := by
  rcases rejected with rejected | rejected <;> simp [recordRound, rejected, finding]

def convergenceRows (phase : Phase) (prior current : List Judgment) : List Judgment :=
  if phase == .candidate then prior else prior ++ current

def convergenceMissing (phase : Phase) (priorCount : Nat) (sound : Bool) (rows : List Judgment) : Bool :=
  !sound || (rows.isEmpty && !(phase == .candidate && priorCount == 0))

theorem only_first_candidate_empty (phase : Phase) (priorCount : Nat) (sound : Bool) :
    convergenceMissing phase priorCount sound [] = false ↔
      phase = .candidate ∧ priorCount = 0 ∧ sound = true := by
  cases phase <;> cases sound <;> simp [convergenceMissing]

def convergence (phase : Phase) (priorCount : Nat) (sound : Bool) (prior current : List Judgment)
    (gate : Nat) (visits rounds : Option Nat) : Bool × Bool × Bool :=
  let rows := convergenceRows phase prior current
  if convergenceMissing phase priorCount sound rows then (false, false, true)
  else
    let s := ledgerFold gate rows
    -- A zero round count meets a zero limit only after a gate visit.
    ((visits.map (fun n => decide (s.visits > n))).getD false,
     (rounds.map (fun n => decide (s.visits > 0) && (!s.incomplete || s.last != 0) &&
       decide (s.rounds ≥ n))).getD false,
     rounds.isSome && s.incomplete)

theorem convergence_unvisited (phase : Phase) (priorCount : Nat) (prior current : List Judgment)
    (gate : Nat) (visits rounds : Option Nat)
    (available : convergenceMissing phase priorCount true (convergenceRows phase prior current) = false)
    (empty : projection gate (convergenceRows phase prior current) = []) :
    convergence phase priorCount true prior current gate visits rounds = (false, false, false) := by
  have emptyLedger : ledgerFold gate (convergenceRows phase prior current) = emptyRounds := by
    simp [history_exact, empty]
  simp only [convergence, available, emptyLedger]
  cases visits <;> cases rounds <;> simp [emptyRounds]

theorem convergence_round_violation (phase : Phase) (priorCount : Nat) (sound : Bool)
    (prior current : List Judgment) (gate : Nat) (visits rounds : Option Nat)
    (available : convergenceMissing phase priorCount sound (convergenceRows phase prior current) = false) :
    let s := ledgerFold gate (convergenceRows phase prior current)
    (convergence phase priorCount sound prior current gate visits rounds).2.1 = true ↔
      ∃ limit, rounds = some limit ∧ 0 < s.visits ∧
        (s.incomplete = false ∨ s.last ≠ 0) ∧ limit ≤ s.rounds := by
  cases rounds <;>
    simp [convergence, available, Bool.and_eq_true, Bool.or_eq_true, bne_iff_ne, and_assoc]

theorem convergence_visit_violation (phase : Phase) (priorCount : Nat) (sound : Bool)
    (prior current : List Judgment) (gate : Nat) (visits rounds : Option Nat)
    (available : convergenceMissing phase priorCount sound (convergenceRows phase prior current) = false) :
    let s := ledgerFold gate (convergenceRows phase prior current)
    (convergence phase priorCount sound prior current gate visits rounds).1 = true ↔
      ∃ limit, visits = some limit ∧ limit < s.visits := by
  cases visits <;> simp [convergence, available]

theorem convergence_missing (phase : Phase) (priorCount : Nat) (sound : Bool)
    (prior current : List Judgment) (gate : Nat) (visits rounds : Option Nat) :
    let rows := convergenceRows phase prior current
    (convergence phase priorCount sound prior current gate visits rounds).2.2 =
      (convergenceMissing phase priorCount sound rows || (rounds.isSome && (ledgerFold gate rows).incomplete)) := by
  cases h : convergenceMissing phase priorCount sound (convergenceRows phase prior current) <;>
    simp [convergence, h]

def withBudget (budget : Option Nat) (count : Count) (history : Bool × Bool × Bool) :=
  ((budget.map (fun n => tripped true n count)).getD false, history)

theorem candidate_budget (budget : Nat) (count : Count) (sound : Bool) (prior current : List Judgment)
    (gate : Nat) (visits rounds : Option Nat) :
    (withBudget (some budget) count (convergence .candidate count.value sound prior current gate visits rounds)).2 =
    (withBudget none count (convergence .candidate count.value sound prior [] gate visits rounds)).2 := rfl

theorem report_human_append (prior current : List Judgment) :
    convergenceRows .report prior current = prior ++ current ∧
    convergenceRows .human prior current = prior ++ current := ⟨rfl, rfl⟩

structure Execution where
  id : Nat
  stepId : Nat
  completed : Bool
  hasOutput : Bool
  accepted : Bool
  deriving DecidableEq

structure Required where
  gate : Nat
  stepId : Nat
  deriving DecidableEq

def uniqueRoots : List Execution → Bool
  | [] => true
  | e :: es => e.id != 0 && e.stepId != 0 && !(es.any (fun x => x.id == e.id)) && uniqueRoots es

def bindings (rows : List Judgment) (roots : List Execution) : Bool :=
  rows.all (fun j => roots.any (fun e => e.id == j.execution && e.stepId == j.stepId))

def latestJudgment (rows : List Judgment) (g : Nat) : Option Judgment :=
  (rows.reverse).find? (fun j => j.gate == g)

def completedStep (g : Required) (fresh : Bool) (e : Execution) : Bool :=
  e.stepId == g.stepId && e.completed && (fresh || e.hasOutput)

def latestExecution (roots : List Execution) (g : Required) (fresh : Bool) : Option Execution :=
  (roots.reverse).find? (completedStep g fresh)

def matchedLatest (rows : List Judgment) (roots : List Execution) (g : Required) (fresh : Bool) : Bool :=
  match latestJudgment rows g.gate, latestExecution roots g fresh with
  | some j, some e => j.stepId == g.stepId && j.execution == e.id && e.hasOutput && e.accepted
  | _, _ => false

def clears (fresh fixed : Bool) (needed : List Required) (rows : List Judgment) (roots : List Execution) : Bool :=
  fixed && !needed.isEmpty && (!fresh || (uniqueRoots roots && bindings rows roots)) &&
    needed.all (fun g => matchedLatest rows roots g fresh)

theorem fresh_clearance (fixed : Bool) (needed : List Required) (rows : List Judgment) (roots : List Execution) :
    clears true fixed needed rows roots = true ↔
      fixed = true ∧ needed.isEmpty = false ∧ uniqueRoots roots = true ∧ bindings rows roots = true ∧
      ∀ g ∈ needed, ∃ j e,
        latestJudgment rows g.gate = some j ∧ latestExecution roots g true = some e ∧
        j.stepId = g.stepId ∧ j.execution = e.id ∧ e.hasOutput = true ∧ e.accepted = true := by
  have match_spec (g : Required) : matchedLatest rows roots g true = true ↔
      ∃ j e, latestJudgment rows g.gate = some j ∧ latestExecution roots g true = some e ∧
        j.stepId = g.stepId ∧ j.execution = e.id ∧ e.hasOutput = true ∧ e.accepted = true := by
    cases hj : latestJudgment rows g.gate <;> cases he : latestExecution roots g true <;>
      simp [matchedLatest, hj, he, and_assoc]
  simp [clears, Bool.and_eq_true, List.all_eq_true, match_spec, and_assoc]

theorem historical_clearance (fixed : Bool) (needed : List Required)
    (rows : List Judgment) (roots : List Execution) :
    clears false fixed needed rows roots =
      (fixed && !needed.isEmpty && needed.all (fun g => matchedLatest rows roots g false)) := by
  simp [clears]

inductive Write where | denied | rolledBack | committed
  deriving DecidableEq

structure Assessment where
  rows : List Judgment
  violations : List (Nat × Nat) -- (guard code, gate id, or zero for a scalar)
  missing : List Nat
  hard : Bool
  failAction : Bool
  completed : Bool
  clear : Bool
  humanRequired : Bool
  unguardedFailure : Bool

structure Snapshot where
  gateResults : List Judgment
  violations : List (Nat × Nat)
  missing : List Nat
  state : Nat -- 0 running, 1 succeeded, 2 needsDecision, 3 failed
  stop : Bool
  deriving DecidableEq

def canonical (xs : List Nat) : List Nat := (xs.mergeSort (· ≤ ·)).eraseDups
def guardOrder (a b : Nat × Nat) : Bool := decide (a.1 < b.1 ∨ (a.1 = b.1 ∧ a.2 ≤ b.2))
def canonicalGuards (xs : List (Nat × Nat)) : List (Nat × Nat) := (xs.mergeSort guardOrder).eraseDups

def stopOf (a : Assessment) : Bool := a.hard || (!a.violations.isEmpty && a.failAction)
def guardsClear (a : Assessment) : Bool := a.violations.isEmpty && a.missing.isEmpty

def stateOf (a : Assessment) : Nat :=
  if stopOf a then 3
  else if a.completed && guardsClear a && a.clear && !a.humanRequired then 1
  else if a.unguardedFailure && guardsClear a then 3
  else 2

def persist (prior : Snapshot) (a : Assessment) (write : Write) : Snapshot :=
  match write with
  | .denied | .rolledBack => prior
  | .committed => ⟨a.rows, canonicalGuards a.violations, canonical a.missing, stateOf a, stopOf a⟩

theorem projection_agrees (prior : Snapshot) (a : Assessment) (write : Write) :
    (write ≠ .committed → persist prior a write = prior) ∧
    (write = .committed →
      (persist prior a write).gateResults = a.rows ∧
      (persist prior a write).violations = canonicalGuards a.violations ∧
      (persist prior a write).missing = canonical a.missing ∧
      (persist prior a write).state = stateOf a ∧ (persist prior a write).stop = stopOf a) := by
  cases write <;> simp [persist]

def bit (b : Bool) : Nat := if b then 1 else 0

def decodeBit (n : Nat) : Option Bool :=
  match n with | 0 => some false | 1 => some true | _ => none

def decodePhase (n : Nat) : Option Phase :=
  match n with | 0 => some .candidate | 1 => some .report | 2 => some .human | _ => none

def decodeCount (known n : Nat) : Option Count := do
  let sound ← decodeBit known
  if n > U then none else some ⟨n, sound⟩

def optional (present n : Nat) : Option (Option Nat) :=
  if n > U then none else
  match present with | 0 => if n == 0 then some none else none | 1 => some (some n) | _ => none

def readRows (read : List Nat → Option (α × List Nat)) :
    Nat → List Nat → Option (List α × List Nat)
  | 0, xs => some ([], xs)
  | n + 1, xs => do
    let (row, tail) ← read xs
    let (rows, rest) ← readRows read n tail
    some (row :: rows, rest)

def readCost : List Nat → Option (Cost × List Nat)
  | id :: has :: cost :: rest => do
    let value ← optional has cost
    some (⟨id, value⟩, rest)
  | _ => none

def decodeOutcome (n : Nat) : Option OutcomeStatus :=
  match n with
  | 0 => some .completed
  | 1 => some .failed
  | 2 => some .cancelled
  | 3 => some .suspended
  | 4 => some .unavailable
  | _ => none

def readAttempt : List Nat → Option (Attempt × List Nat)
  | bound :: status :: source :: settled :: timed :: elapsed :: n :: tail => do
    let boundOutcome ← decodeBit bound
    let outcomeStatus ← decodeOutcome status
    let isSettled ← decodeBit settled
    let duration ← optional timed elapsed
    let (costs, rest) ← readRows readCost n tail
    let measureSource ←
      match source with
      | 0 => if n == 0 then some CostSource.absent else none
      | 1 => if n == 0 then some CostSource.null else none
      | 2 => some (CostSource.array costs)
      | 3 => if n == 0 then some CostSource.malformed else none
      | _ => none
    match rest with
    | m :: xs => do
      let (executions, leftover) ← readRows readCost m xs
      some (⟨boundOutcome, outcomeStatus, measureSource, isSettled, executions, duration⟩, leftover)
    | [] => none
  | _ => none

def counter (negative magnitude : Nat) : Option Int := do
  let sign ← decodeBit negative
  if sign then
    if magnitude == 0 || magnitude > I + 1 then none else some (-(magnitude : Int))
  else
    if magnitude > I then none else some (magnitude : Int)

def readJudgment : List Nat → Option (Judgment × List Nat)
  | g :: s :: e :: v :: f :: rest =>
    if g == 0 || s == 0 || e == 0 || v > 3 || (v == 0 && f != 0) then none
    else some (⟨g, s, e, v, f⟩, rest)
  | _ => none

def readExecution : List Nat → Option (Execution × List Nat)
  | e :: s :: completed :: output :: met :: tail => do
    let c ← decodeBit completed
    let o ← decodeBit output
    let m ← decodeBit met
    if m && !o then none else some (⟨e, s, c, o, m⟩, tail)
  | _ => none

def readRequired : List Nat → Option (Required × List Nat)
  | g :: s :: tail => if g == 0 || s == 0 then none else some (⟨g, s⟩, tail)
  | _ => none

def twoLists (read : List Nat → Option (α × List Nat)) (n : Nat) (xs : List Nat) :
    Option (List α × List α × List Nat) := do
  let (a, tail) ← readRows read n xs
  match tail with
  | m :: rest => do
    let (b, leftover) ← readRows read m rest
    some (a, b, leftover)
  | [] => none

def readGuard : List Nat → Option ((Nat × Nat) × List Nat)
  | code :: gate :: tail =>
    if code > 6 || ((code == 3 || code == 4) != (gate != 0)) then none
    else some ((code, gate), tail)
  | _ => none

def readMissing : List Nat → Option (Nat × List Nat)
  | c :: tail => if c ≤ 7 then some (c, tail) else none
  | _ => none

def countFields (n : Count) : List Nat := [bit n.known, n.value]
def judgmentFields (j : Judgment) : List Nat := [j.gate, j.stepId, j.execution, j.verdict, j.finding]

def readProposal (n : Nat) : Option Proposal :=
  match n with
  | 0 => some .typedProposal
  | 1 => some .typedOther
  | 2 => some .boundRunnerStart
  | 3 => some .malformedOrUnbound
  | _ => none

def stripProposals : Nat → List Nat → Option (List Proposal × List Nat) :=
  readRows (fun xs => match xs with
    | n :: tail => (readProposal n).map (fun row => (row, tail))
    | [] => none)

def observe : List Nat → Option (List Nat)
  -- 0: attempt count, then attempts (bound, outcome status 0 completed /
  -- 1 failed / 2 cancelled / 3 suspended / 4 unavailable, source 0 absent /
  -- 1 null / 2 array / 3 invalid, settled, timed, ms, cost count + triples,
  -- execution count + triples). Triple: id (0 empty), presence, value.
  -- Result: token known/value, wall known/value.
  | 0 :: n :: xs => do
    let (attempts, rest) ← readRows readAttempt n xs
    if !rest.isEmpty then none else
      some (countFields (tokens attempts) ++ countFields (wallUsage attempts))
  -- 1: version sign and magnitude, fence sign and magnitude, exceeded,
  -- missing. Result: refusal, version sign/magnitude, fence sign/magnitude.
  | [1, vs, v, fs, f, over, absent] => do
    let version ← counter vs v
    let fence ← counter fs f
    let exceeded ← decodeBit over
    let missing ← decodeBit absent
    let fits := decide (0 ≤ version ∧ 0 ≤ fence ∧ version ≤ (I : Int) - 2 ∧ fence ≤ (I : Int) - 2)
    let a : Admission := ⟨true, true, fits, false, false, false, true, true, true, 0, exceeded, missing, true⟩
    let result := (advance a (0, ⟨version, fence⟩)).2
    some [refusal a, bit (decide (result.version < 0)), result.version.natAbs,
      bit (decide (result.fence < 0)), result.fence.natAbs]
  -- 2: phase 0 candidate / 1 report / 2 human, retryable terminal failure,
  -- prior known/value, limit presence/value. Result: applied, known, value,
  -- exceeded, missing. Non-applied charge has canonical zero fields.
  | [2, phase, retry, known, prior, enabled, limit] => do
    let p ← decodePhase phase
    let r ← decodeBit retry
    let count ← decodeCount known prior
    let l ← optional enabled limit
    match attemptCharge p r count, l with
    | some charged, some bound =>
      some ([1] ++ countFields charged ++ [bit (tripped true bound charged), bit (!charged.known)])
    | _, _ => some [0, 0, 0, 0, 0]
  -- 3: phase, prior attempt count, history sound, gate, visit limit and
  -- rounds limit (presence/value each), then count-prefixed prior/current
  -- judgment lists. Judgment fields: gate, step, execution, verdict, finding.
  -- Result: visits, rounds, last identity (zero absent), incomplete,
  -- visit/round trips, missing, ordered judgment count + rows.
  | 3 :: phase :: count :: valid :: gate :: ve :: vl :: re :: rl :: n :: xs => do
    let p ← decodePhase phase
    let sound ← decodeBit valid
    let visits ← optional ve vl
    let rounds ← optional re rl
    let (prior, current, rest) ← twoLists readJudgment n xs
    if gate == 0 || count > U || !rest.isEmpty then none else
      let rows := convergenceRows p prior current
      let g := ledgerFold gate rows
      let (vt, rt, m) := convergence p count sound prior current gate visits rounds
      some ([g.visits, g.rounds, g.last, bit g.incomplete, bit vt, bit rt, bit m, rows.length] ++
        rows.flatMap judgmentFields)
  -- 4: fresh, fixed predicates, required count + (gate, step),
  -- judgment count + rows, execution count + (id, step, completed,
  -- output present, accepted). Result: clearance.
  | 4 :: mode :: fixed :: n :: xs => do
    let fresh ← decodeBit mode
    let clear ← decodeBit fixed
    let (required, tail) ← readRows readRequired n xs
    match tail with
    | m :: rest => do
      let (rows, executionTail) ← readRows readJudgment m rest
      match executionTail with
      | k :: after => do
        let (roots, leftover) ← readRows readExecution k after
        if !leftover.isEmpty then none else some [bit (clears fresh clear required rows roots)]
      | [] => none
    | [] => none
  -- 5: write 0 denied / 1 rollback / 2 commit, hard, fail action,
  -- completed, clear, human-required, unguarded failure, judgment count +
  -- rows, violation count + (code, gate), missing count + codes.
  -- Prior snapshot is running with empty evidence. Result: state, stop,
  -- judgment count + rows, canonical violation count + pairs, missing count + codes.
  | 5 :: disposition :: h :: a :: c :: ready :: human :: u :: n :: xs => do
    let write ← match disposition with
      | 0 => some Write.denied | 1 => some Write.rolledBack | 2 => some Write.committed | _ => none
    let hard ← decodeBit h
    let action ← decodeBit a
    let completed ← decodeBit c
    let clear ← decodeBit ready
    let humanRequired ← decodeBit human
    let failed ← decodeBit u
    let (rows, tail) ← readRows readJudgment n xs
    match tail with
    | m :: rest => do
      let (violations, after) ← readRows readGuard m rest
      match after with
      | k :: input => do
        let (missing, leftover) ← readRows readMissing k input
        if !leftover.isEmpty then none else
          let a : Assessment := ⟨rows, violations, missing, hard, action, completed, clear, humanRequired, failed⟩
          let saved := persist ⟨[], [], [], 0, false⟩ a write
          some ([saved.state, bit saved.stop, saved.gateResults.length] ++ saved.gateResults.flatMap judgmentFields ++
            [saved.violations.length] ++ saved.violations.flatMap (fun (code, gate) => [code, gate]) ++
            [saved.missing.length] ++ saved.missing)
      | [] => none
    | [] => none
  -- 6: prior count + proposal row codes, current count + row codes.
  -- Row codes 0 typed proposal / 1 typed other / 2 bound runner Start /
  -- 3 malformed or unbound. Result: known/value.
  | 6 :: n :: xs => do
    let (prior, tail) ← stripProposals n xs
    match tail with
    | m :: rest => do
      let (current, leftover) ← stripProposals m rest
      if !leftover.isEmpty then none else some (countFields (clipped (rawProposals (prior ++ current))))
    | [] => none
  | _ => none

end TaskproofAccounting

open TaskproofAccounting

-- Keep the literal vector format consumed by vectors.py. If deciding the
-- closed equality gets stuck on sort/dedup, normalize it with proof-producing cbv.
local macro_rules
  | `(tactic| decide) => `(tactic| first | decide +kernel | (cbv <;> rfl))

-- taskproof vectors
theorem vector_meter_repeat : observe [0, 1, 1, 0, 2, 1, 1, 0, 3, 1, 1, 7, 1, 1, 2, 2, 1, 4, 0] = some [1, 6, 1, 0] := by decide
theorem vector_meter_missing_last : observe [0, 1, 1, 0, 2, 1, 1, 0, 3, 1, 1, 7, 1, 0, 0, 2, 1, 4, 0] = some [0, 4, 1, 0] := by decide
theorem vector_meter_missing_replaced : observe [0, 1, 1, 0, 2, 1, 1, 0, 2, 1, 0, 0, 1, 1, 2, 0] = some [1, 2, 1, 0] := by decide
theorem vector_meter_empty_id : observe [0, 1, 1, 0, 2, 1, 1, 0, 2, 0, 1, 7, 1, 1, 2, 0] = some [0, 2, 1, 0] := by decide
theorem vector_meter_saturated_two_attempts : observe [0, 2, 1, 0, 2, 1, 1, 0, 1, 1, 1, 18446744073709551615, 0, 1, 0, 2, 1, 1, 0, 1, 1, 1, 1, 0] = some [1, 18446744073709551615, 1, 0] := by decide
theorem vector_meter_prior_cost_preferred : observe [0, 1, 1, 0, 2, 1, 1, 4, 1, 1, 1, 2, 1, 1, 1, 9] = some [1, 2, 1, 4] := by decide
theorem vector_meter_fallback_absent : observe [0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1, 1, 9] = some [1, 9, 1, 0] := by decide
theorem vector_meter_fallback_null : observe [0, 1, 1, 0, 1, 1, 1, 0, 0, 1, 1, 1, 9] = some [1, 9, 1, 0] := by decide
theorem vector_meter_fallback_empty : observe [0, 1, 1, 0, 2, 1, 1, 0, 0, 1, 1, 1, 9] = some [1, 9, 1, 0] := by decide
theorem vector_meter_unsettled_fallback : observe [0, 1, 1, 4, 2, 0, 1, 0, 0, 1, 1, 1, 9] = some [0, 0, 0, 0] := by decide
theorem vector_meter_invalid_cost_source : observe [0, 1, 1, 0, 3, 1, 1, 0, 0, 1, 1, 1, 9] = some [0, 0, 1, 0] := by decide
theorem vector_meter_suspended_missing_time : observe [0, 2, 1, 3, 2, 1, 0, 0, 1, 1, 1, 8, 0, 1, 0, 2, 1, 1, 9, 1, 1, 1, 4, 0] = some [1, 12, 0, 9] := by decide
theorem vector_meter_unbound_outcome : observe [0, 1, 0, 0, 2, 1, 1, 0, 1, 1, 1, 8, 1, 1, 1, 4] = some [1, 4, 1, 0] := by decide
theorem vector_headroom_fit : observe [1, 0, 9223372036854775805, 0, 9223372036854775805, 0, 0] = some [0, 0, 9223372036854775806, 0, 9223372036854775806] := by decide
theorem vector_headroom_version_one_short : observe [1, 0, 9223372036854775806, 0, 9223372036854775805, 0, 0] = some [3, 0, 9223372036854775806, 0, 9223372036854775805] := by decide
theorem vector_headroom_fence_one_short : observe [1, 0, 9223372036854775805, 0, 9223372036854775806, 0, 0] = some [3, 0, 9223372036854775805, 0, 9223372036854775806] := by decide
theorem vector_headroom_maximum : observe [1, 0, 9223372036854775807, 0, 9223372036854775807, 0, 0] = some [3, 0, 9223372036854775807, 0, 9223372036854775807] := by decide
theorem vector_headroom_negative : observe [1, 1, 1, 0, 0, 0, 0] = some [3, 1, 1, 0, 0] := by decide
theorem vector_admit_exhausted_missing : observe [1, 0, 4, 0, 2, 1, 1] = some [14, 0, 4, 0, 2] := by decide
theorem vector_admit_missing : observe [1, 0, 4, 0, 2, 0, 1] = some [15, 0, 4, 0, 2] := by decide
theorem vector_attempt_zero : observe [2, 0, 0, 1, 0, 1, 0] = some [1, 1, 0, 1, 0] := by decide
theorem vector_attempt_below : observe [2, 0, 0, 1, 2, 1, 3] = some [1, 1, 2, 0, 0] := by decide
theorem vector_attempt_unknown_exact : observe [2, 0, 0, 0, 3, 1, 3] = some [1, 0, 3, 1, 1] := by decide
theorem vector_attempt_unknown_below : observe [2, 0, 0, 0, 2, 1, 3] = some [1, 0, 2, 0, 1] := by decide
theorem vector_attempt_retry_saturates : observe [2, 1, 1, 1, 18446744073709551615, 1, 18446744073709551615] = some [1, 1, 18446744073709551615, 1, 0] := by decide
theorem vector_attempt_retry_exact : observe [2, 1, 1, 1, 2, 1, 3] = some [1, 1, 3, 1, 0] := by decide
theorem vector_attempt_successful_no_charge : observe [2, 1, 0, 1, 3, 1, 3] = some [0, 0, 0, 0, 0] := by decide
theorem vector_attempt_disabled : observe [2, 0, 0, 0, 2, 0, 0] = some [0, 0, 0, 0, 0] := by decide
theorem vector_history_candidate_empty : observe [3, 0, 0, 1, 1, 0, 0, 1, 2, 0, 1, 1, 1, 1, 1, 1] = some [0, 0, 0, 0, 0, 0, 0, 0] := by decide
theorem vector_history_candidate_missing : observe [3, 0, 1, 1, 1, 0, 0, 1, 2, 0, 0] = some [0, 0, 0, 0, 0, 0, 1, 0] := by decide
theorem vector_history_report_empty : observe [3, 1, 0, 1, 1, 0, 0, 1, 2, 0, 0] = some [0, 0, 0, 0, 0, 0, 1, 0] := by decide
theorem vector_history_separate_gates : observe [3, 0, 1, 1, 1, 1, 1, 1, 2, 3, 1, 1, 1, 1, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0] = some [2, 2, 1, 0, 1, 1, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1] := by decide
theorem vector_history_new_identity : observe [3, 1, 1, 1, 1, 1, 2, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2] = some [2, 1, 2, 0, 0, 0, 0, 2, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2] := by decide
theorem vector_history_accept_reset : observe [3, 1, 1, 1, 1, 1, 3, 1, 2, 1, 1, 1, 1, 1, 1, 2, 1, 1, 1, 0, 0, 1, 1, 1, 1, 1] = some [3, 1, 1, 0, 0, 0, 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 1, 1, 1, 1] := by decide
theorem vector_history_unknown_then_proven : observe [3, 1, 1, 1, 1, 1, 3, 1, 2, 1, 1, 1, 1, 1, 0, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1] = some [3, 2, 1, 1, 0, 1, 1, 3, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1] := by decide
theorem vector_history_unknown_then_accept : observe [3, 2, 1, 1, 1, 1, 2, 1, 0, 1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 0, 0] = some [2, 0, 0, 0, 0, 1, 0, 2, 1, 1, 1, 1, 0, 1, 1, 1, 0, 0] := by decide
theorem vector_history_accept_last : observe [3, 1, 1, 1, 1, 1, 2, 1, 2, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0] = some [2, 0, 0, 0, 0, 0, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0] := by decide
theorem vector_history_reject_last : observe [3, 1, 1, 1, 1, 1, 2, 1, 2, 0, 3, 1, 1, 1, 0, 0, 2, 1, 1, 0, 0, 1, 1, 1, 1, 1] = some [2, 1, 1, 0, 0, 0, 0, 3, 1, 1, 1, 0, 0, 2, 1, 1, 0, 0, 1, 1, 1, 1, 1] := by decide
theorem vector_history_corrupt : observe [3, 2, 1, 0, 1, 1, 1, 1, 2, 1, 1, 1, 1, 0, 0, 0] = some [1, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 0] := by decide
theorem vector_clear_latest : observe [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 1, 1, 1, 1, 1] = some [1] := by decide
theorem vector_clear_stale : observe [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 2, 1, 1, 1, 1] = some [0] := by decide
theorem vector_clear_duplicate : observe [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1] = some [0] := by decide
theorem vector_clear_step_mismatch : observe [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 1, 2, 1, 1, 1] = some [0] := by decide
theorem vector_clear_fresh_missing_output : observe [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0] = some [0] := by decide
theorem vector_clear_historical_output : observe [4, 0, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0] = some [1] := by decide
theorem vector_projection_commit : observe [5, 2, 1, 0, 1, 1, 0, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 3, 3, 1, 0, 0, 3, 1, 3, 6, 1, 6] = some [3, 1, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 2, 0, 0, 3, 1, 2, 1, 6] := by decide
theorem vector_projection_rollback : observe [5, 1, 1, 0, 1, 1, 0, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 3, 3, 1, 0, 0, 3, 1, 3, 6, 1, 6] = some [0, 0, 0, 0, 0] := by decide
theorem vector_projection_denied : observe [5, 0, 1, 0, 1, 1, 0, 0, 3, 1, 1, 1, 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 3, 3, 1, 0, 0, 3, 1, 3, 6, 1, 6] = some [0, 0, 0, 0, 0] := by decide
theorem vector_proposals_bound_partition : observe [6, 2, 0, 2, 2, 1, 0] = some [1, 2] := by decide
theorem vector_proposals_unbound_lower_bound : observe [6, 2, 0, 3, 2, 0, 2] = some [0, 2] := by decide
theorem vector_history_first_candidate_round_zero : observe [3, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0] = some [0, 0, 0, 0, 0, 0, 0, 0] := by decide
theorem vector_history_other_gate_accepted_round_zero : observe [3, 0, 1, 1, 1, 0, 0, 1, 0, 1, 2, 1, 1, 0, 0, 0] = some [0, 0, 0, 0, 0, 0, 0, 1, 2, 1, 1, 0, 0] := by decide
theorem vector_history_accepted_round_zero : observe [3, 0, 1, 1, 1, 0, 0, 1, 0, 1, 1, 1, 1, 0, 0, 0] = some [1, 0, 0, 0, 0, 1, 0, 1, 1, 1, 1, 0, 0] := by decide
theorem vector_history_unknown_round_zero : observe [3, 0, 1, 1, 1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 0, 0] = some [1, 0, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1, 0] := by decide
theorem vector_history_other_gate_unknown_round_zero : observe [3, 0, 1, 1, 1, 0, 0, 1, 0, 1, 2, 1, 1, 1, 0, 0] = some [0, 0, 0, 0, 0, 0, 0, 1, 2, 1, 1, 1, 0] := by decide
theorem vector_history_unknown_then_exact_rounds : observe [3, 1, 1, 1, 1, 0, 0, 1, 2, 1, 1, 1, 1, 1, 0, 2, 1, 1, 1, 1, 1, 1, 1, 1, 2, 1] = some [3, 2, 1, 1, 0, 1, 1, 3, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 1] := by decide
theorem vector_history_accept_clears_incomplete : observe [3, 2, 1, 1, 1, 0, 0, 1, 1, 2, 1, 1, 1, 1, 0, 1, 1, 1, 2, 1, 1, 1, 1, 1, 0, 0] = some [3, 0, 0, 0, 0, 0, 0, 3, 1, 1, 1, 1, 0, 1, 1, 1, 2, 1, 1, 1, 1, 0, 0] := by decide
theorem vector_history_empty_rerun_round_zero : observe [3, 0, 1, 1, 1, 0, 0, 1, 0, 0, 0] = some [0, 0, 0, 0, 0, 0, 1, 0] := by decide
theorem vector_history_empty_report_round_zero : observe [3, 1, 0, 1, 1, 0, 0, 1, 0, 0, 0] = some [0, 0, 0, 0, 0, 0, 1, 0] := by decide
theorem vector_history_empty_human_round_zero : observe [3, 2, 0, 1, 1, 0, 0, 1, 0, 0, 0] = some [0, 0, 0, 0, 0, 0, 1, 0] := by decide
