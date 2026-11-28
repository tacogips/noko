import NokoSpec.Common.Rel

namespace NokoSpec.Runtime.WorkRuntime
open NokoSpec.Common

inductive TaskState where
  | draft | ready | scheduled | waiting | running | verifying | needsDecision
  | succeeded | failed | cancelled | superseded
  deriving Repr, DecidableEq, BEq

def TaskState.isTerminal : TaskState → Bool
  | .succeeded | .failed | .cancelled | .superseded => true
  | _ => false
inductive AttemptState where
  | prepared | running | terminal | reconciled
  deriving Repr, DecidableEq, BEq
inductive LaunchPhase where
  | reserved | authorized | nodeStarted | fenced | terminal
  deriving Repr, DecidableEq, BEq
inductive DecisionKind where
  | start | resume | rerun | recover | replan | wait | proposeWorkflowChange
  | accept | reject | cancel | stop | handover | answer | takeover
  deriving Repr, DecidableEq, BEq
inductive DecisionProducer where
  | system | deterministicDirector | agentDirector | human
  deriving Repr, DecidableEq, BEq
inductive HandoverStatus where
  | unsealed | sealed | consumed
  deriving Repr, DecidableEq, BEq
inductive LeaseState where
  | active | fenced | released
  deriving Repr, DecidableEq, BEq
inductive FindingSeverity where
  | low | medium | high | critical
  deriving Repr, DecidableEq, BEq
inductive FindingStatus where
  | open | resolved | dismissed
  deriving Repr, DecidableEq, BEq
inductive GateOutcome where
  | pending | accepted | rejected
  deriving Repr, DecidableEq, BEq
inductive CompletionVerdict where
  | satisfied | unmet
  deriving Repr, DecidableEq, BEq

structure TaskRec where
  state : TaskState
  fence : Nat
  deriving Repr, DecidableEq, BEq
structure AttemptRec where
  taskId : Nat
  state : AttemptState
  phase : LaunchPhase
  deriving Repr, DecidableEq, BEq
structure LeaseRec where
  fence : Nat
  state : LeaseState
  deriving Repr, DecidableEq, BEq
structure CancellationRec where
  acknowledged : Bool
  deriving Repr, DecidableEq, BEq
structure DecisionRec where
  taskId : Nat
  kind : DecisionKind
  producer : DecisionProducer
  payload : Nat
  createdAt : Nat
  result : TaskState
  deriving Repr, DecidableEq, BEq
structure HandoverRec where
  status : HandoverStatus
  questionsAnswered : Bool
  checkpointOk : Bool
  successor : Option Nat
  deriving Repr, DecidableEq, BEq
structure FindingRec where
  gateId : Nat
  severity : FindingSeverity
  status : FindingStatus
  deriving Repr, DecidableEq, BEq
structure GateRequirement where
  gateId : Nat
  required : Bool
  outcome : GateOutcome
  deriving Repr, DecidableEq, BEq
structure WorkState where
  tasks : Rel.Table Nat TaskRec := []
  attempts : Rel.Table Nat AttemptRec := []
  leases : Rel.Table Nat LeaseRec := []
  cancellations : Rel.Table Nat CancellationRec := []
  appliedDecisions : Rel.Table Nat DecisionRec := []
  handovers : Rel.Table Nat HandoverRec := []
  deriving Repr, DecidableEq, BEq
inductive WorkError where
  | missing | conflict | terminal | cancelled | invalid
  deriving Repr, DecidableEq, BEq
abbrev WorkTxn (R : Type) := Rel.Txn WorkState WorkError R

def AttemptRec.live (a : AttemptRec) : Bool := a.state == .prepared || a.state == .running

def noLive (s : WorkState) (taskId : Nat) : Bool :=
  !s.attempts.any (fun (_, a) => a.taskId == taskId && a.live)

def uniqueKeys {V : Type} (t : Rel.Table Nat V) : Bool :=
  t.map Prod.fst |>.Nodup

instance {V : Type} (t : Rel.Table Nat V) : Decidable (uniqueKeys t = true) := inferInstance

theorem upsert_uniqueKeys {V : Type} (key : Nat) (value : V) (table : Rel.Table Nat V)
    (h : uniqueKeys table = true) : uniqueKeys (Rel.Table.upsert key value table) = true := by
  have hu : Rel.Table.Unique table := by
    simpa [uniqueKeys, Rel.Table.Unique, AssocMap.Unique] using h
  have hi := Rel.Table.upsert_unique key value table hu
  simpa [uniqueKeys, Rel.Table.Unique, AssocMap.Unique] using hi

def singleLive (s : WorkState) : Bool :=
  s.attempts.all fun (id, a) => !a.live ||
    !(s.attempts.any fun (other, b) => other != id && b.taskId == a.taskId && b.live)

def ValidWorkState (s : WorkState) : Prop :=
  uniqueKeys s.tasks = true ∧ uniqueKeys s.attempts = true ∧
  uniqueKeys s.leases = true ∧ uniqueKeys s.cancellations = true ∧
  uniqueKeys s.appliedDecisions = true ∧ uniqueKeys s.handovers = true ∧ singleLive s = true
instance (s : WorkState) : Decidable (ValidWorkState s) := by
  unfold ValidWorkState
  infer_instance

theorem mem_erase_imp_mem {V : Type} (key k : Nat) (v : V) (m : Rel.Table Nat V)
    (h : (k,v) ∈ AssocMap.erase key m) : (k,v) ∈ m := by
  induction m with
  | nil => simp [AssocMap.erase] at h
  | cons x xs ih =>
    rcases x with ⟨x,y⟩
    by_cases eq : key = x
    · simp only [AssocMap.erase, eq, ite_true] at h
      subst x
      exact List.mem_cons_of_mem _ (ih h)
    · simp only [AssocMap.erase, eq, ite_false, List.mem_cons] at h ⊢
      rcases h with h | h
      · exact Or.inl h
      · exact Or.inr (ih h)

theorem upsert_preserves_singleLive (s : WorkState) (taskId attemptId : Nat)
    (hs : singleLive s = true) (hn : noLive s taskId = true) :
    singleLive { s with attempts := Rel.Table.upsert attemptId ⟨taskId, .prepared, .reserved⟩ s.attempts } = true := by
  simp [singleLive, noLive, Rel.Table.upsert, AssocMap.insert, List.all_eq_true,
    List.any_eq_false] at *
  constructor
  · right
    intro a b hab _ htask
    exact hn a b (mem_erase_imp_mem attemptId a b s.attempts hab) htask
  · intro a b hab
    by_cases heq : taskId = b.taskId
    · exact Or.inl (hn a b (mem_erase_imp_mem attemptId a b s.attempts hab) heq.symm)
    · rcases hs a b (mem_erase_imp_mem attemptId a b s.attempts hab) with hdead | hold
      · exact Or.inl hdead
      · right
        constructor
        · exact Or.inl (Or.inr heq)
        · intro a₂ b₂ hab₂ hne htask
          exact hold a₂ b₂ (mem_erase_imp_mem attemptId a₂ b₂ s.attempts hab₂) hne htask
def reserveAttempt (taskId attemptId : Nat) : WorkTxn Unit := fun s =>
  if noLive s taskId then
    if (Rel.Table.lookup taskId s.tasks).isNone then .error .missing else
    if (Rel.Table.lookup taskId s.tasks).any (fun task => task.state.isTerminal) then .error .terminal else
    if (Rel.Table.lookup attemptId s.attempts).isSome then .error .conflict else
    let a : AttemptRec := ⟨taskId, .prepared, .reserved⟩
    let next := { s with attempts := Rel.Table.upsert attemptId a s.attempts }
    .ok (next, ())
  else .error .conflict

def pendingCancellation (s : WorkState) (id : Nat) : Bool :=
  match Rel.Table.lookup id s.cancellations with
  | some c => !c.acknowledged
  | none => false

def authorizeLaunch (id : Nat) : WorkTxn Unit := fun s =>
  if pendingCancellation s id then .error .cancelled else
  match Rel.Table.lookup id s.attempts with
  | some a => if a.phase == .reserved then
      .ok ({ s with attempts := Rel.Table.upsert id { a with phase := .authorized } s.attempts }, ())
    else .error .invalid
  | none => .error .missing

def recoverPreLaunch (id : Nat) : WorkTxn Unit := fun s =>
  if pendingCancellation s id then .error .cancelled else
  match Rel.Table.lookup id s.attempts with
  | some a => if a.phase == .reserved then .ok (s, ()) else .error .invalid
  | none => .error .missing

def reconcileAttempt (id : Nat) : WorkTxn Unit := fun s =>
  if pendingCancellation s id then .error .cancelled else
  match Rel.Table.lookup id s.attempts with
  | some a => .ok ({ s with attempts := Rel.Table.upsert id { a with state := .reconciled } s.attempts }, ())
  | none => .error .missing

def requestCancellation (id : Nat) : WorkTxn Unit := fun s =>
  .ok ({ s with cancellations := Rel.Table.upsert id ⟨false⟩ s.cancellations }, ())

def heartbeat (task : TaskRec) (fence : Nat) : Bool := fence == task.fence

def fenceOrphan (taskId attemptId : Nat) : WorkTxn TaskRec := fun s =>
  match Rel.Table.lookup taskId s.tasks, Rel.Table.lookup attemptId s.attempts,
      Rel.Table.lookup attemptId s.leases with
  | some task, some attempt, some lease =>
    if attempt.taskId == taskId && attempt.live && lease.state == .active then
      let task' := { task with fence := max task.fence lease.fence + 1 }
      .ok ({ s with tasks := Rel.Table.upsert taskId task' s.tasks,
                    attempts := Rel.Table.upsert attemptId { attempt with state := .terminal, phase := .fenced } s.attempts,
                    leases := Rel.Table.upsert attemptId { lease with state := .fenced } s.leases }, task')
    else .error .invalid
  | _, _, _ => .error .missing

def sealHandover (taskId attemptId handoverId : Nat) : WorkTxn Unit := fun s =>
  match Rel.Table.lookup taskId s.tasks, Rel.Table.lookup attemptId s.attempts,
      Rel.Table.lookup handoverId s.handovers, Rel.Table.lookup attemptId s.leases with
  | some task, some attempt, some handover, some lease =>
    if attempt.taskId == taskId && handover.status == .unsealed && !task.state.isTerminal then
      let task' := { task with state := .waiting, fence := max task.fence lease.fence + 1 }
      .ok ({ s with tasks := Rel.Table.upsert taskId task' s.tasks,
                    attempts := Rel.Table.upsert attemptId { attempt with state := .reconciled } s.attempts,
                    leases := Rel.Table.erase attemptId s.leases,
                    handovers := Rel.Table.upsert handoverId { handover with status := .sealed } s.handovers }, ())
    else .error .invalid
  | _, _, _, _ => .error .missing

def DecisionRec.samePayload (a b : DecisionRec) : Bool :=
  a.taskId == b.taskId && a.kind == b.kind && a.producer == b.producer &&
  a.payload == b.payload && a.result == b.result

def applyDecision (id : Nat) (d : DecisionRec) : WorkTxn TaskState := fun s =>
  match Rel.Table.lookup d.taskId s.tasks with
  | none => .error .missing
  | some task =>
    if task.state.isTerminal then .error .terminal else
    match Rel.Table.lookup id s.appliedDecisions with
    | some old => if old.samePayload d then .ok (s, old.result) else .error .conflict
    | none => .ok ({ s with tasks := Rel.Table.upsert d.taskId { task with state := d.result } s.tasks,
                            appliedDecisions := Rel.Table.upsert id d s.appliedDecisions }, d.result)

def grantTakeover (id successor : Nat) : WorkTxn Unit := fun s =>
  match Rel.Table.lookup id s.handovers with
  | none => .error .missing
  | some h => if h.status == .sealed && h.questionsAnswered && h.checkpointOk && h.successor.isNone then
      .ok ({ s with handovers := Rel.Table.upsert id { h with status := .consumed, successor := some successor } s.handovers }, ())
    else .error .invalid

def FindingRec.blocking (f : FindingRec) : Bool :=
  f.status == .open && (f.severity == .high || f.severity == .critical)
def evaluateCompletion (gates : List GateRequirement) (findings : List FindingRec) : CompletionVerdict :=
  if gates.any (fun g => g.required && (g.outcome != .accepted ||
      findings.any (fun f => f.gateId == g.gateId && f.blocking))) then .unmet else .satisfied

theorem reserveAttempt_single_live (s s' : WorkState) (taskId attemptId : Nat)
    (valid : ValidWorkState s) (h : reserveAttempt taskId attemptId s = .ok (s', ())) :
    noLive s taskId = true ∧ ValidWorkState s' := by
  have hn : noLive s taskId = true := by
    unfold reserveAttempt at h
    split at h <;> simp_all
  unfold reserveAttempt at h
  repeat' first | split at h | simp_all
  subst s'
  rcases valid with ⟨ht, ha, hl, hc, hd, hh, hs⟩
  refine ⟨ht, ?_, hl, hc, hd, hh, ?_⟩
  · exact upsert_uniqueKeys attemptId (⟨taskId, .prepared, .reserved⟩ : AttemptRec) s.attempts ha
  · apply upsert_preserves_singleLive s taskId attemptId hs
    assumption

theorem workTxn_error_rollback (txn : WorkTxn R) (s : WorkState) (err : WorkError)
    (h : txn s = .error err) : Rel.run txn s = s := Rel.error_rollback txn s err h

theorem applyDecision_terminal_refused (s : WorkState) (id : Nat) (d : DecisionRec) (task : TaskRec)
    (ht : Rel.Table.lookup d.taskId s.tasks = some task) (h : task.state.isTerminal = true) :
    applyDecision id d s = .error .terminal := by simp [applyDecision, ht, h]

theorem applyDecision_idempotent_replay (s : WorkState) (id : Nat) (d old : DecisionRec) (task : TaskRec)
    (ht : Rel.Table.lookup d.taskId s.tasks = some task) (hn : task.state.isTerminal = false)
    (hd : Rel.Table.lookup id s.appliedDecisions = some old) :
    (old.samePayload d = true → applyDecision id d s = .ok (s, old.result)) ∧
    (old.samePayload d = false → applyDecision id d s = .error .conflict) := by
  simp [applyDecision, ht, hn, hd]

theorem fenceOrphan_strict_fence_increase (s s' : WorkState) (taskId attemptId : Nat)
    (task task' : TaskRec) (ht : Rel.Table.lookup taskId s.tasks = some task)
    (h : fenceOrphan taskId attemptId s = .ok (s', task')) :
    task'.fence > task.fence ∧ heartbeat task' task.fence = false := by
  unfold fenceOrphan at h
  rw [ht] at h
  split at h <;> simp_all
  split at h <;> simp_all [heartbeat]
  obtain ⟨_, rfl⟩ := h
  simp_all [Nat.lt_succ_of_le, Nat.le_max_left, Nat.ne_of_lt]

theorem takeover_single_winner (s s' : WorkState) (id successor next : Nat)
    (h : grantTakeover id successor s = .ok (s', ())) :
    grantTakeover id next s' = .error .invalid := by
  unfold grantTakeover at h
  split at h <;> simp_all
  split at h <;> simp_all
  subst s'
  simp [grantTakeover, Rel.Table.lookup, Rel.Table.upsert, AssocMap.lookup_insert_same]

theorem pendingCancellation_blocks_launch_and_reconcile (s : WorkState) (id : Nat)
    (h : pendingCancellation s id = true) :
    authorizeLaunch id s = .error .cancelled ∧ recoverPreLaunch id s = .error .cancelled ∧
      reconcileAttempt id s = .error .cancelled := by
  simp [authorizeLaunch, recoverPreLaunch, reconcileAttempt, h]

theorem evaluateCompletion_blocking_finding_unmet (gates : List GateRequirement) (findings : List FindingRec)
    (g : GateRequirement) (f : FindingRec) (hg : g ∈ gates) (hf : f ∈ findings)
    (hr : g.required = true) (hid : f.gateId = g.gateId) (hb : f.blocking = true) :
    evaluateCompletion gates findings = .unmet := by
  have hfind : findings.any (fun f => f.gateId == g.gateId && f.blocking) = true := by
    apply List.any_eq_true.mpr
    exact ⟨f, hf, by simp [hid, hb]⟩
  have hgate : gates.any (fun g => g.required && (g.outcome != .accepted ||
      findings.any (fun f => f.gateId == g.gateId && f.blocking))) = true := by
    apply List.any_eq_true.mpr
    exact ⟨g, hg, by simp [hr, hfind]⟩
  simp [evaluateCompletion, hgate]

#guard TaskState.succeeded.isTerminal
def fenceExample : WorkState := { tasks := [(1, ⟨.running, 3⟩)], attempts := [(2, ⟨1, .running, .nodeStarted⟩)], leases := [(2, ⟨3, .active⟩)] }
#guard (match fenceOrphan 1 2 fenceExample with
  | .ok (_, task) => !heartbeat task 3 && task.fence == 4 | _ => false)
#guard evaluateCompletion [⟨1, true, .accepted⟩] [⟨1, .high, .open⟩] == .unmet
def isError {α : Type} : Except WorkError α → Bool
  | .error _ => true
  | .ok _ => false

#guard (match reserveAttempt 1 2 { tasks := [(1, ⟨.ready, 0⟩)], attempts := [(1, ⟨1, .running, .nodeStarted⟩)] } with | .error .conflict => true | _ => false)
#guard (match authorizeLaunch 1 { attempts := [(1, ⟨1, .prepared, .reserved⟩)], cancellations := [(1, ⟨false⟩)] } with | .error .cancelled => true | _ => false)
#guard (match reconcileAttempt 1 { attempts := [(1, ⟨1, .running, .nodeStarted⟩)], cancellations := [(1, ⟨false⟩)] } with | .error .cancelled => true | _ => false)
#guard isError (grantTakeover 1 2 { handovers := [(1, ⟨.sealed, false, true, none⟩)] })
#guard isError (grantTakeover 1 2 { handovers := [(1, ⟨.sealed, true, false, none⟩)] })

def exampleDecision : DecisionRec := ⟨1, .start, .system, 7, 10, .running⟩
def exampleState : WorkState :=
  { tasks := [(1, ⟨.ready, 0⟩)], appliedDecisions := [(4, exampleDecision)] }
#guard (match applyDecision 4 { exampleDecision with createdAt := 99 } exampleState with
  | .ok (s, r) => s == exampleState && r == .running
  | .error _ => false)
#guard (match applyDecision 4 { exampleDecision with payload := 8 } exampleState with
  | .error .conflict => true | _ => false)
#guard (match applyDecision 4 exampleDecision { exampleState with tasks := [(1, ⟨.succeeded, 0⟩)] } with
  | .error .terminal => true | _ => false)
#guard (match recoverPreLaunch 1 { attempts := [(1, ⟨1, .prepared, .reserved⟩)], cancellations := [(1, ⟨false⟩)] } with | .error .cancelled => true | _ => false)
#guard isError (grantTakeover 1 3 { handovers := [(1, ⟨.consumed, true, true, some 2⟩)] })
#guard !isError (grantTakeover 1 2 { handovers := [(1, ⟨.sealed, true, true, none⟩)] })
def reservationExample : WorkState := { tasks := [(1, ⟨.ready, 0⟩)] }
#guard !isError (reserveAttempt 1 2 reservationExample)
#guard isError (reserveAttempt 9 2 reservationExample)
#guard isError (reserveAttempt 1 2 { tasks := [(1, ⟨.succeeded, 0⟩)] })
def sealingExample : WorkState := { tasks := [(1, ⟨.running, 2⟩)], attempts := [(2, ⟨1, .running, .nodeStarted⟩)], leases := [(2, ⟨4, .active⟩)], handovers := [(3, ⟨.unsealed, true, true, none⟩)] }
#guard (match sealHandover 1 2 3 sealingExample with
  | .ok (s, _) => (Rel.Table.lookup 1 s.tasks).map (fun t => t.state == .waiting && t.fence == 5) == some true &&
      (Rel.Table.lookup 2 s.attempts).map (fun a => a.state == .reconciled) == some true &&
      (Rel.Table.lookup 2 s.leases).isNone &&
      (Rel.Table.lookup 3 s.handovers).map (fun h => h.status == .sealed) == some true
  | _ => false)
#guard (match grantTakeover 1 2 { handovers := [(1, ⟨.sealed, true, true, none⟩)] } with
  | .ok (s, _) => isError (grantTakeover 1 3 s) | _ => false)
#guard isError (grantTakeover 1 2 { handovers := [(1, ⟨.unsealed, true, true, none⟩)] })
end NokoSpec.Runtime.WorkRuntime
