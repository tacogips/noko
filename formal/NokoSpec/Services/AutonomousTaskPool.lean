namespace NokoSpec.Services.AutonomousTaskPool

/-! ## D29: Hardened Autonomous `monja` Pull-Queue, SHA-Bound Review Gate, Two-Phase Merge Queue & Tip-Aware Discovery -/

/-- Kanban lifecycle states covering proposed discovery tasks, review gate, and post-merge verification. -/
inductive PoolTaskStatus where
  | proposed
  | todo
  | inProgress
  | pendingReview
  | approvedForMerge
  | verifyingIntegration
  | done
  | blocked
  | cancelled
  deriving DecidableEq, Repr

/-- Provenance of a task (planned vs. filed by a Discovery Drone). -/
inductive TaskOrigin where
  | planned
  | discovery (cycle droneId : Nat)
  deriving DecidableEq, Repr

/-- Fenced lease binding a claimed work item to a specific Drone attempt epoch and deadline. -/
structure TaskLease where
  droneId : Nat
  attemptEpoch : Nat
  leasedUntil : Nat
  deriving DecidableEq, Repr

/-- Hierarchical path-prefix conflict zone (each segment encoded as a canonical Nat ID). -/
abbrev ZonePath := List Nat

def isPrefixOf : ZonePath → ZonePath → Bool
  | [], _ => true
  | _ :: _, [] => false
  | x :: xs, y :: ys => x == y && isPrefixOf xs ys

def zonePathsOverlap (a b : ZonePath) : Bool :=
  isPrefixOf a b || isPrefixOf b a

/-- Two conflict-zone lists are disjoint iff neither is empty (empty = whole-repo lock)
    and no path in `a` is a prefix of (or prefixed by) any path in `b`. -/
def zonesDisjoint (a b : List ZonePath) : Bool :=
  !a.isEmpty && !b.isEmpty && a.all (fun za => b.all (fun zb => !zonePathsOverlap za zb))

/-- Work item record in `noko-tasks` (`monja`) scheduled by the deterministic Rust control plane. -/
structure PoolTask where
  taskId : Nat
  topicId : Nat
  repoId : Nat
  category : Nat
  priority : Nat
  origin : TaskOrigin
  status : PoolTaskStatus
  dependsOn : List Nat
  conflictZones : List ZonePath
  approved : Bool
  attemptEpoch : Nat
  attemptsUsed : Nat
  maxAttempts : Nat
  mergeFailures : Nat
  maxMergeFailures : Nat
  rebaseRetries : Nat
  authorDroneId : Option Nat
  headSha : Option Nat
  reviewedSha : Option Nat
  lease : Option TaskLease
  deriving DecidableEq, Repr

/-- Declarative execution profile (`economy` = single sequential loop; `throughput` = ramped multi-Drone pool). -/
inductive PoolProfile where
  | economy
  | throughput
  deriving DecidableEq, Repr

/-- Host `.economy` ceiling always wins over a workflow/request `.throughput` request. -/
def resolveProfile (hostProfile reqProfile : PoolProfile) : PoolProfile :=
  match hostProfile with
  | .economy => .economy
  | .throughput => reqProfile

/-- Monotonic host ceiling resolution for declarative `autonomousPool` config. -/
def resolveEffectiveMaxSlots (hostMaxSlots requestedMaxSlots : Nat) (hostProfile reqProfile : PoolProfile) : Nat :=
  match resolveProfile hostProfile reqProfile with
  | .economy => Nat.min 1 (Nat.min hostMaxSlots requestedMaxSlots)
  | .throughput => Nat.min hostMaxSlots requestedMaxSlots

theorem host_economy_always_caps_slots_at_one (hostMax reqMax : Nat) (reqProfile : PoolProfile) :
    resolveEffectiveMaxSlots hostMax reqMax .economy reqProfile ≤ 1 := by
  simp only [resolveEffectiveMaxSlots, resolveProfile]
  exact Nat.min_le_left _ _

theorem resolved_max_slots_never_exceeds_host_ceiling
    (hostMax reqMax : Nat) (hostProfile reqProfile : PoolProfile) :
    resolveEffectiveMaxSlots hostMax reqMax hostProfile reqProfile ≤ hostMax := by
  cases hostProfile with
  | economy =>
      simp only [resolveEffectiveMaxSlots, resolveProfile]
      exact Nat.le_trans (Nat.min_le_right _ _) (Nat.min_le_left _ _)
  | throughput =>
      cases reqProfile with
      | economy =>
          simp only [resolveEffectiveMaxSlots, resolveProfile]
          exact Nat.le_trans (Nat.min_le_right _ _) (Nat.min_le_left _ _)
      | throughput =>
          simp only [resolveEffectiveMaxSlots, resolveProfile]
          exact Nat.min_le_left _ _

/-- 429-aware concurrency ramp step, ALWAYS clamped to `≤ effectiveMax`. -/
def stepPoolRamp (currentSlots effectiveMax rampStep : Nat) (rateLimit429Spiking : Bool) : Nat :=
  let next :=
    if rateLimit429Spiking then
      if currentSlots > 1 then currentSlots / 2 else currentSlots
    else
      currentSlots + rampStep
  Nat.min effectiveMax next

theorem step_pool_ramp_respects_ceiling
    (currentSlots effectiveMax rampStep : Nat) (spiking : Bool) :
    stepPoolRamp currentSlots effectiveMax rampStep spiking ≤ effectiveMax := by
  simp only [stepPoolRamp]
  exact Nat.min_le_left _ _

theorem rate_limit_429_never_increases_slots
    (currentSlots effectiveMax rampStep : Nat) :
    stepPoolRamp currentSlots effectiveMax rampStep true ≤ currentSlots := by
  simp only [stepPoolRamp, ↓reduceIte]
  apply Nat.le_trans (Nat.min_le_right _ _)
  split
  · exact Nat.div_le_self _ _
  · exact Nat.le_refl _

/-- Per-Drone scope, proactive rotation (`tasksSubmitted < retireAfterTasks`), and budget policy. -/
structure DroneScopePolicy where
  droneId : Nat
  topicId : Nat
  primaryCategories : List Nat
  fallbackCategories : List Nat
  tasksSubmitted : Nat
  retireAfterTasks : Nat
  tasksCompleted : Nat
  maxTasks : Nat
  tokenBudgetExhausted : Bool
  deriving DecidableEq, Repr

/-- A task holds its conflict zones across ALL active/in-pipeline states until `.done`/`.blocked`/`.cancelled`/bounce. -/
def holdsConflictZones : PoolTaskStatus → Bool
  | .inProgress => true
  | .pendingReview => true
  | .approvedForMerge => true
  | .verifyingIntegration => true
  | _ => false

def activeInProgressCount (tasks : List PoolTask) (topicId : Nat) : Nat :=
  (tasks.filter (fun t => t.topicId == topicId && t.status == .inProgress)).length

def allDepsDone (tasks : List PoolTask) (deps : List Nat) : Bool :=
  deps.all (fun depId =>
    tasks.any (fun t => t.taskId == depId && t.status == .done))

def zonesDisjointFromActive (tasks : List PoolTask) (repoId : Nat) (zones : List ZonePath) : Bool :=
  tasks.all (fun t =>
    if t.repoId == repoId && holdsConflictZones t.status then
      zonesDisjoint zones t.conflictZones
    else
      true)

theorem empty_conflict_zones_lock_whole_repo
    (active : PoolTask) (rest : List PoolTask) (repoId : Nat) :
    active.repoId = repoId →
    holdsConflictZones active.status = true →
    zonesDisjointFromActive (active :: rest) repoId [] = false := by
  intro hRepo hHold
  simp [zonesDisjointFromActive, zonesDisjoint, hRepo, hHold]

theorem prefix_overlap_blocks_concurrent_claim
    (active : PoolTask) (rest : List PoolTask) (repoId seg : Nat) :
    active.repoId = repoId →
    holdsConflictZones active.status = true →
    active.conflictZones = [[seg, 1]] →
    zonesDisjointFromActive (active :: rest) repoId [[seg]] = false := by
  intro hRepo hHold hZ
  simp [zonesDisjointFromActive, zonesDisjoint, zonePathsOverlap, isPrefixOf, hRepo, hHold, hZ]

/-- Core eligibility predicate enforcing slot cap, non-red integration branch, rotation, zones, deps, and approval. -/
def isTaskClaimable
    (tasks : List PoolTask) (policy : DroneScopePolicy)
    (currentSlots : Nat) (integrationRed : Bool) (t : PoolTask) : Bool :=
  !integrationRed
    && decide (activeInProgressCount tasks policy.topicId < currentSlots)
    && t.status == .todo
    && t.topicId == policy.topicId
    && t.approved
    && decide (t.attemptsUsed < t.maxAttempts)
    && allDepsDone tasks t.dependsOn
    && zonesDisjointFromActive tasks t.repoId t.conflictZones
    && decide (policy.tasksCompleted < policy.maxTasks)
    && decide (policy.retireAfterTasks ≥ 1)
    && decide (policy.tasksSubmitted < policy.retireAfterTasks)
    && !policy.tokenBudgetExhausted

def isPrimaryClaimable (tasks : List PoolTask) (policy : DroneScopePolicy)
    (currentSlots : Nat) (integrationRed : Bool) (t : PoolTask) : Bool :=
  isTaskClaimable tasks policy currentSlots integrationRed t
    && policy.primaryCategories.contains t.category

def isFallbackClaimable (tasks : List PoolTask) (policy : DroneScopePolicy)
    (currentSlots : Nat) (integrationRed : Bool) (t : PoolTask) : Bool :=
  isTaskClaimable tasks policy currentSlots integrationRed t
    && policy.fallbackCategories.contains t.category

def selectHighestPriority (pred : PoolTask → Bool) : List PoolTask → Option PoolTask
  | [] => none
  | t :: rest =>
      match pred t, selectHighestPriority pred rest with
      | true, some best => if t.priority ≥ best.priority then some t else some best
      | true, none => some t
      | false, opt => opt

theorem selectHighestPriority_satisfies_pred
    (pred : PoolTask → Bool) (tasks : List PoolTask) (t : PoolTask) :
    selectHighestPriority pred tasks = some t → pred t = true := by
  induction tasks with
  | nil =>
      intro h
      simp [selectHighestPriority] at h
  | cons hd tl ih =>
      intro h
      unfold selectHighestPriority at h
      cases hPred : pred hd with
      | false =>
          simp [hPred] at h
          exact ih h
      | true =>
          cases hRest : selectHighestPriority pred tl with
          | none =>
              simp [hPred, hRest] at h
              subst h
              exact hPred
          | some best =>
              simp [hPred, hRest] at h
              split at h
              · cases h
                exact hPred
              · cases h
                exact ih hRest

def replaceTask (tasks : List PoolTask) (updated : PoolTask) : List PoolTask :=
  tasks.map (fun t => if t.taskId == updated.taskId then updated else t)

inductive ClaimTier where
  | primary
  | fallback
  deriving DecidableEq, Repr

/-- Atomically claims the highest-priority eligible task respecting slot cap and red-branch block. -/
def claimNextTask
    (tasks : List PoolTask) (policy : DroneScopePolicy)
    (currentSlots : Nat) (integrationRed : Bool) (now leaseTtl : Nat) :
    Option (ClaimTier × PoolTask × List PoolTask) :=
  match selectHighestPriority (isPrimaryClaimable tasks policy currentSlots integrationRed) tasks with
  | some t =>
      let nextEpoch := t.attemptEpoch + 1
      let claimed :=
        { t with
          status := .inProgress
          attemptEpoch := nextEpoch
          attemptsUsed := t.attemptsUsed + 1
          lease := some { droneId := policy.droneId, attemptEpoch := nextEpoch, leasedUntil := now + leaseTtl } }
      some (.primary, claimed, replaceTask tasks claimed)
  | none =>
      match selectHighestPriority (isFallbackClaimable tasks policy currentSlots integrationRed) tasks with
      | some t =>
          let nextEpoch := t.attemptEpoch + 1
          let claimed :=
            { t with
              status := .inProgress
              attemptEpoch := nextEpoch
              attemptsUsed := t.attemptsUsed + 1
              lease := some { droneId := policy.droneId, attemptEpoch := nextEpoch, leasedUntil := now + leaseTtl } }
          some (.fallback, claimed, replaceTask tasks claimed)
      | none => none

theorem claim_respects_slot_cap_red_branch_rotation_and_zones
    (tasks tasks' : List PoolTask) (policy : DroneScopePolicy)
    (currentSlots : Nat) (integrationRed : Bool) (now leaseTtl : Nat)
    (tier : ClaimTier) (claimed : PoolTask) :
    claimNextTask tasks policy currentSlots integrationRed now leaseTtl = some (tier, claimed, tasks') →
    integrationRed = false ∧
    activeInProgressCount tasks policy.topicId < currentSlots ∧
    claimed.status = .inProgress ∧
    claimed.approved = true ∧
    claimed.attemptsUsed ≤ claimed.maxAttempts ∧
    policy.tasksSubmitted < policy.retireAfterTasks ∧
    zonesDisjointFromActive tasks claimed.repoId claimed.conflictZones = true := by
  intro h
  unfold claimNextTask at h
  cases hPrim : selectHighestPriority (isPrimaryClaimable tasks policy currentSlots integrationRed) tasks with
  | some t =>
      simp [hPrim] at h
      rcases h with ⟨_, hEq, _⟩
      subst hEq
      have hPred := selectHighestPriority_satisfies_pred _ _ _ hPrim
      simp only [isPrimaryClaimable, isTaskClaimable, Bool.and_eq_true, beq_iff_eq,
        decide_eq_true_eq, Bool.not_eq_true'] at hPred
      rcases hPred with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hRed, hSlot⟩, _⟩, _⟩, hApp⟩, hAtt⟩, _⟩, hZones⟩, _⟩, _⟩, hRot⟩, _⟩, _⟩
      exact ⟨hRed, hSlot, rfl, hApp, hAtt, hRot, hZones⟩
  | none =>
      simp [hPrim] at h
      cases hFall : selectHighestPriority (isFallbackClaimable tasks policy currentSlots integrationRed) tasks with
      | none => simp [hFall] at h
      | some t =>
          simp [hFall] at h
          rcases h with ⟨_, hEq, _⟩
          subst hEq
          have hPred := selectHighestPriority_satisfies_pred _ _ _ hFall
          simp only [isFallbackClaimable, isTaskClaimable, Bool.and_eq_true, beq_iff_eq,
            decide_eq_true_eq, Bool.not_eq_true'] at hPred
          rcases hPred with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hRed, hSlot⟩, _⟩, _⟩, hApp⟩, hAtt⟩, _⟩, hZones⟩, _⟩, _⟩, hRot⟩, _⟩, _⟩
          exact ⟨hRed, hSlot, rfl, hApp, hAtt, hRot, hZones⟩

/-! ### Lease Lifecycle, Immutable `headSha` Submission & Independent Read-Only Reviewer -/

def renewLease (t : PoolTask) (droneId epoch now leaseTtl : Nat) : Option PoolTask :=
  match t.status, t.lease with
  | .inProgress, some l =>
      if l.droneId == droneId && l.attemptEpoch == epoch && t.attemptEpoch == epoch then
        some { t with lease := some { l with leasedUntil := now + leaseTtl } }
      else
        none
  | _, _ => none

def expireLease (t : PoolTask) (now : Nat) (outboxDrained : Bool) : Option PoolTask :=
  if !outboxDrained then
    none
  else
    match t.status, t.lease with
    | .inProgress, some l =>
        if l.leasedUntil ≤ now then
          if t.attemptsUsed < t.maxAttempts then
            some { t with status := .todo, lease := none }
          else
            some { t with status := .blocked, lease := none }
        else
          none
    | _, _ => none

/-- Submit immutable `headSha` to `.pendingReview`, revoking worker write lease. -/
def submitForReview (t : PoolTask) (droneId epoch headSha : Nat) : Option PoolTask :=
  match t.status, t.lease with
  | .inProgress, some l =>
      if l.droneId == droneId && l.attemptEpoch == epoch && t.attemptEpoch == epoch then
        some { t with
          status := .pendingReview
          authorDroneId := some droneId
          headSha := some headSha
          reviewedSha := none
          lease := none }
      else
        none
  | _, _ => none

theorem stale_epoch_cannot_submit_for_review
    (t : PoolTask) (droneId epoch headSha : Nat) :
    epoch ≠ t.attemptEpoch →
    submitForReview t droneId epoch headSha = none := by
  intro hNe
  unfold submitForReview
  cases hSt : t.status <;> cases hL : t.lease <;> simp [Ne.symm hNe]

structure ReviewerIdentity where
  reviewerId : Nat
  writesWorkspace : Bool
  deriving DecidableEq, Repr

/-- Independent read-only Reviewer Drone inspects immutable `headSha` (`reviewerId ≠ authorDroneId`)
    and binds `reviewedSha` on `.approvedForMerge`. -/
def completeReadOnlyReview
    (t : PoolTask) (epoch : Nat) (reviewer : ReviewerIdentity)
    (diffWithinZones reviewPassed : Bool) : Option PoolTask :=
  if reviewer.writesWorkspace then
    none
  else if t.authorDroneId == some reviewer.reviewerId then
    none
  else if t.status == .pendingReview && t.attemptEpoch == epoch then
    match t.headSha with
    | some sha =>
        if reviewPassed && diffWithinZones then
          some { t with status := .approvedForMerge, reviewedSha := some sha }
        else if t.attemptsUsed < t.maxAttempts then
          some { t with status := .todo, headSha := none, reviewedSha := none, lease := none }
        else
          some { t with status := .blocked, headSha := none, reviewedSha := none, lease := none }
    | none => none
  else
    none

theorem reviewer_must_be_independent_and_read_only
    (t : PoolTask) (epoch : Nat) (reviewer : ReviewerIdentity)
    (diffWithinZones reviewPassed : Bool) :
    (reviewer.writesWorkspace = true ∨ t.authorDroneId = some reviewer.reviewerId) →
    completeReadOnlyReview t epoch reviewer diffWithinZones reviewPassed = none := by
  intro hBad
  rcases hBad with hW | hSelf
  · simp [completeReadOnlyReview, hW]
  · cases hW : reviewer.writesWorkspace <;> simp [completeReadOnlyReview, hW, hSelf]

/-! ### Two-Phase Optimistic Merge Queue (`prepareMerge` -> `commitMerge` -> `VerifyingIntegration`) & `abortMerge` -/

structure MergeIntent where
  taskId : Nat
  attemptEpoch : Nat
  baseSha : Nat
  candidateSha : Nat
  patchMatchesReviewed : Bool
  deriving DecidableEq, Repr

structure IntegrationState where
  tipSha : Nat
  lastGreenSha : Nat
  red : Bool
  activeMerge : Option (Nat × Nat)
  deriving DecidableEq, Repr

def startMergeCommit (integ : IntegrationState) (t : PoolTask) : Option IntegrationState :=
  if integ.red then
    none
  else
    match integ.activeMerge with
    | some _ => none
    | none =>
        if t.status == .approvedForMerge then
          some { integ with activeMerge := some (t.taskId, t.attemptEpoch) }
        else
          none

/-- Crash/cancel recovery releasing `activeMerge` so locks never leak. -/
def abortMergeCommit (integ : IntegrationState) : IntegrationState :=
  { integ with activeMerge := none }

inductive CommitMergeOutcome where
  | verifying (newTipSha : Nat)
  | staleBase
  | needsReReview
  deriving DecidableEq, Repr

/-- Phase 2 atomic commit under short lock: commits ONLY when `tipSha == baseSha` and
    `candidateSha` matches `reviewedSha` (or equal patch-id on conflict-free rebase).
    `StaleBase` preserves `.approvedForMerge` and `mergeFailures`, charging `rebaseRetries`. -/
def commitMerge (integ : IntegrationState) (t : PoolTask) (intent : MergeIntent) :
    Option (CommitMergeOutcome × IntegrationState × PoolTask) :=
  if integ.red then
    none
  else if integ.activeMerge == some (t.taskId, t.attemptEpoch)
      && intent.taskId == t.taskId
      && intent.attemptEpoch == t.attemptEpoch
      && t.status == .approvedForMerge then
    if integ.tipSha != intent.baseSha then
      some (.staleBase,
        { integ with activeMerge := none },
        { t with rebaseRetries := t.rebaseRetries + 1 })
    else if t.reviewedSha == some intent.candidateSha || intent.patchMatchesReviewed then
      some (.verifying intent.candidateSha,
        { integ with tipSha := intent.candidateSha, activeMerge := none },
        { t with status := .verifyingIntegration })
    else
      some (.needsReReview,
        { integ with activeMerge := none },
        { t with status := .pendingReview, reviewedSha := none })
  else
    none

theorem commit_merge_requires_exact_tip_and_reviewed_content
    (integ integ' : IntegrationState) (t t' : PoolTask) (intent : MergeIntent) (newTip : Nat) :
    commitMerge integ t intent = some (.verifying newTip, integ', t') →
    integ.red = false ∧
    integ.tipSha = intent.baseSha ∧
    (t.reviewedSha = some intent.candidateSha ∨ intent.patchMatchesReviewed = true) ∧
    newTip = intent.candidateSha ∧
    integ'.tipSha = intent.candidateSha ∧
    t'.status = .verifyingIntegration := by
  intro h
  unfold commitMerge at h
  split at h
  · cases h
  · rename_i hNotRed
    have hRedFalse : integ.red = false := by
      cases hR : integ.red <;> simp [hR] at hNotRed ⊢
    split at h
    · split at h
      · cases h
      · rename_i _ hNotNe
        have hTipEq : integ.tipSha = intent.baseSha := by
          simp at hNotNe
          exact hNotNe
        split at h
        · rename_i hRev
          cases h
          simp only [Bool.or_eq_true, beq_iff_eq] at hRev
          exact ⟨hRedFalse, hTipEq, hRev, rfl, rfl, rfl⟩
        · cases h
    · cases h

theorem stale_base_preserves_approved_and_merge_failures
    (integ integ' : IntegrationState) (t t' : PoolTask) (intent : MergeIntent) :
    commitMerge integ t intent = some (.staleBase, integ', t') →
    t'.status = .approvedForMerge ∧
    t'.mergeFailures = t.mergeFailures ∧
    t'.rebaseRetries = t.rebaseRetries + 1 ∧
    integ'.activeMerge = none := by
  intro h
  unfold commitMerge at h
  split at h
  · cases h
  · split at h
    · rename_i _ hGuard
      simp only [Bool.and_eq_true, beq_iff_eq] at hGuard
      split at h
      · cases h
        exact ⟨hGuard.2, rfl, rfl, rfl⟩
      · split at h <;> cases h
    · cases h

/-- Post-merge full-workspace verification: pass promotes `lastGreenSha` & marks `.done`;
    failure marks integration branch Red and increments `mergeFailures` (blocking when exhausted). -/
def finishPostMergeRegression
    (integ : IntegrationState) (t : PoolTask) (passed : Bool) :
    Option (IntegrationState × PoolTask) :=
  if t.status == .verifyingIntegration then
    if passed then
      some ({ integ with lastGreenSha := integ.tipSha }, { t with status := .done, lease := none })
    else
      let nextFailures := t.mergeFailures + 1
      let nextStatus :=
        if nextFailures < t.maxMergeFailures && t.attemptsUsed < t.maxAttempts then
          PoolTaskStatus.todo
        else
          PoolTaskStatus.blocked
      some ({ integ with red := true },
        { t with status := nextStatus, lease := none, mergeFailures := nextFailures })
  else
    none

theorem regression_failure_marks_branch_red_and_blocks_on_exhaustion
    (integ integ' : IntegrationState) (t t' : PoolTask) :
    t.mergeFailures + 1 ≥ t.maxMergeFailures →
    finishPostMergeRegression integ t false = some (integ', t') →
    integ'.red = true ∧ t'.status = .blocked := by
  intro hEx h
  have hNotLt : ¬ (t.mergeFailures + 1 < t.maxMergeFailures) := Nat.not_lt.mpr hEx
  unfold finishPostMergeRegression at h
  split at h
  · simp [hNotLt] at h
    rcases h with ⟨hI, hT⟩
    subst hI
    subst hT
    exact ⟨rfl, rfl⟩
  · cases h

/-! ### Typed, Approval-Gated, Tip-Aware Continuous Discovery Loop -/

def fileDiscoveredTask
    (taskId topicId repoId category priority cycle droneId maxAttempts maxMergeFailures : Nat) :
    PoolTask :=
  { taskId := taskId
    topicId := topicId
    repoId := repoId
    category := category
    priority := priority
    origin := .discovery cycle droneId
    status := .proposed
    dependsOn := []
    conflictZones := []
    approved := false
    attemptEpoch := 0
    attemptsUsed := 0
    maxAttempts := maxAttempts
    mergeFailures := 0
    maxMergeFailures := maxMergeFailures
    rebaseRetries := 0
    authorDroneId := none
    headSha := none
    reviewedSha := none
    lease := none }

/-- Explicit operator approval promoting `.proposed -> .todo` and assigning control-plane `conflictZones`. -/
def approveProposed (t : PoolTask) (assignedZones : List ZonePath) : Option PoolTask :=
  if t.status == .proposed then
    some { t with status := .todo, approved := true, conflictZones := assignedZones }
  else
    none

theorem discovered_task_starts_proposed_and_unapproved
    (taskId topicId repoId category priority cycle droneId maxAttempts maxMergeFailures : Nat) :
    let t := fileDiscoveredTask taskId topicId repoId category priority cycle droneId maxAttempts maxMergeFailures
    t.origin = .discovery cycle droneId ∧
    t.status = .proposed ∧
    t.approved = false := by
  simp [fileDiscoveredTask]

inductive DiscoveryTrigger where
  | onDrain
  | periodic
  | both
  deriving DecidableEq, Repr

structure DiscoveryBudget where
  trigger : DiscoveryTrigger
  periodicDue : Bool
  lastScannedTip : Option Nat
  cyclesUsed : Nat
  maxCycles : Nat
  cooldownElapsed : Bool
  tokenBudgetExhausted : Bool
  deriving DecidableEq, Repr

/-- Drained iff zero `.proposed`, `.todo`, `.inProgress`, `.pendingReview`, `.approvedForMerge`,
    and `.verifyingIntegration` tasks remain (prevents unapproved proposals from re-firing discovery). -/
def isQueueDrained (tasks : List PoolTask) : Bool :=
  tasks.all (fun t =>
    t.status != .proposed && t.status != .todo && t.status != .inProgress
      && t.status != .pendingReview && t.status != .approvedForMerge
      && t.status != .verifyingIntegration)

def hasPendingDiscoveryProposals (tasks : List PoolTask) : Bool :=
  tasks.any (fun t => t.status == .proposed)

def shouldTriggerDiscovery (tasks : List PoolTask) (integ : IntegrationState) (b : DiscoveryBudget) : Bool :=
  !integ.red
    && !hasPendingDiscoveryProposals tasks
    && (b.lastScannedTip != some integ.tipSha)
    && (match b.trigger with
        | .onDrain => isQueueDrained tasks
        | .periodic => b.periodicDue
        | .both => isQueueDrained tasks || b.periodicDue)
    && b.cooldownElapsed
    && decide (b.cyclesUsed < b.maxCycles)
    && !b.tokenBudgetExhausted

def runDiscoveryCycle (tasks : List PoolTask) (integ : IntegrationState) (b : DiscoveryBudget) :
    Option DiscoveryBudget :=
  if shouldTriggerDiscovery tasks integ b then
    some { b with
      cyclesUsed := b.cyclesUsed + 1
      lastScannedTip := some integ.tipSha
      cooldownElapsed := false
      periodicDue := false }
  else
    none

theorem discovery_skips_unchanged_tip_and_pending_proposals
    (tasks : List PoolTask) (integ : IntegrationState) (b : DiscoveryBudget) :
    (b.lastScannedTip = some integ.tipSha ∨ hasPendingDiscoveryProposals tasks = true) →
    shouldTriggerDiscovery tasks integ b = false := by
  intro hSkip
  rcases hSkip with hTip | hProp
  · simp [shouldTriggerDiscovery, hTip]
  · simp [shouldTriggerDiscovery, hProp]

theorem discovery_cycle_consumes_budget_and_records_tip
    (tasks : List PoolTask) (integ : IntegrationState) (b b' : DiscoveryBudget) :
    runDiscoveryCycle tasks integ b = some b' →
    b'.cyclesUsed = b.cyclesUsed + 1 ∧
    b'.cyclesUsed ≤ b.maxCycles ∧
    b'.lastScannedTip = some integ.tipSha := by
  intro h
  unfold runDiscoveryCycle at h
  split at h
  · rename_i hTrig
    cases h
    simp only [shouldTriggerDiscovery, Bool.and_eq_true, decide_eq_true_eq] at hTrig
    exact ⟨rfl, hTrig.1.2, rfl⟩
  · cases h

end NokoSpec.Services.AutonomousTaskPool
