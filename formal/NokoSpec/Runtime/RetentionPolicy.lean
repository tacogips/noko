import Std

namespace NokoSpec.Runtime.RetentionPolicy

inductive SessionStatus where
  | created | running | suspended | completed | failed | cancelled
  deriving DecidableEq, Repr
inductive ProtectionFlag where
  | keptWorkflow | unresolvedLineage | rootOutsideScope | nonterminal
  | unknownOrFutureTime | activeLease | activeWorkTask | pendingHandover | pinned
  deriving DecidableEq, Repr
structure SessionFamily where
  rootId : String
  memberIds : List String
  memberStatuses : List SessionStatus
  updatedAt : Option Nat
  bytes : Nat
  hasActiveLease : Bool
  hasActiveTask : Bool
  hasPendingHandover : Bool
  isPinned : Bool
  inKeptWorkflow : Bool
  lineageValid : Bool
  rootInScope : Bool
  deriving DecidableEq, Repr
structure RetentionPolicy where
  maxAge : Option Nat
  maxBytes : Option Nat
  familyLimit : Nat
  deriving Repr
structure RetentionPlan where
  selected : List SessionFamily
  beforeBytes : Nat
  projectedRemainingBytes : Nat
  deriving Repr

def terminal : SessionStatus → Bool
  | .completed | .failed | .cancelled => true
  | _ => false

def classifyFamilyProtection (f : SessionFamily) (now : Nat) : Option ProtectionFlag :=
  if f.inKeptWorkflow then some .keptWorkflow
  else if !f.lineageValid then some .unresolvedLineage
  else if !f.rootInScope then some .rootOutsideScope
  else if f.memberIds.isEmpty || f.memberIds.length != f.memberStatuses.length || !f.memberStatuses.all terminal then some .nonterminal
  else if f.updatedAt.isNone || f.updatedAt.any (· > now) then some .unknownOrFutureTime
  else if f.hasActiveLease then some .activeLease
  else if f.hasActiveTask then some .activeWorkTask
  else if f.hasPendingHandover then some .pendingHandover
  else if f.isPinned then some .pinned
  else none

def sumBytes (fs : List SessionFamily) : Nat := (fs.map SessionFamily.bytes).sum

def ageEligible (p : RetentionPolicy) (now : Nat) (f : SessionFamily) : Bool :=
  match p.maxAge, f.updatedAt with
  | some age, some t => t + age ≤ now
  | _, _ => false

def capEligible (p : RetentionPolicy) (remaining : Nat) : Bool :=
  p.maxBytes.any (remaining > ·)

-- The recursion carries the actual remaining bytes; input is supplied oldest first.
def choose (p : RetentionPolicy) (now : Nat) : Nat → Nat → List SessionFamily → List SessionFamily
  | _, _, [] => []
  | 0, _, _ => []
  | limit + 1, remaining, f :: fs =>
    if classifyFamilyProtection f now == none && (ageEligible p now f || capEligible p remaining) then
      f :: choose p now limit (remaining - f.bytes) fs
    else choose p now (limit + 1) remaining fs

def planTerminalRetention (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily) : RetentionPlan :=
  let ordered := fs.mergeSort (fun a b => a.updatedAt.getD 0 < b.updatedAt.getD 0 || (a.updatedAt.getD 0 == b.updatedAt.getD 0 && a.rootId ≤ b.rootId))
  let before := sumBytes ordered
  let selected := choose p now p.familyLimit before ordered
  ⟨selected, before, before - sumBytes selected⟩

inductive AdmissionOutcome where
  | allowed | changedDuringAdmission
  deriving DecidableEq, Repr

def checkFamilyAdmission (planned current : SessionFamily) (now : Nat) : AdmissionOutcome :=
  if planned == current && classifyFamilyProtection current now == none then .allowed
  else .changedDuringAdmission

structure Tombstone where
  sessionId : String
  artifactRoot : String
  memoryRoot : String
  cleanupPending : Bool
  deriving DecidableEq, Repr
structure MessageTombstone where
  sessionId : String
  deriving DecidableEq, Repr
structure TombstoneResumePlan where
  resumed : List Tombstone
  skippedMismatch : List Tombstone
  deriving Repr

def planTombstoneResume (artifact memory : String) (limit : Nat) (ts : List Tombstone) : TombstoneResumePlan :=
  ⟨(ts.filter (fun t => t.cleanupPending && t.artifactRoot == artifact && t.memoryRoot == memory)).take limit,
   ts.filter (fun t => t.cleanupPending && (t.artifactRoot != artifact || t.memoryRoot != memory))⟩
def canAcquireSessionLock (id : String) (allowRetired lockAvailable : Bool) (ts : List Tombstone) : Bool :=
  lockAvailable && (allowRetired || !(ts.any (fun t => t.sessionId == id)))
inductive SessionWriteRow where
  | runtimeSnapshot (workflowExecutionId : String)
  | cliSession (sessionId : String)
  | workflowMessage (workflowExecutionId : String)
  | messagePayloadIndex (workflowExecutionId : String)
  | runtimeExecution (workflowExecutionId rootSessionId : String)
  | runtimePayload (rootSessionId : String)
  | runtimePayloadRef (rootSessionId : String)
  | nestedInvocation (parentSessionId childSessionId : String)
  deriving DecidableEq, Repr
def rowSessionRefs : SessionWriteRow → List String
  | .runtimeSnapshot id | .cliSession id | .workflowMessage id | .messagePayloadIndex id
  | .runtimePayload id | .runtimePayloadRef id => [id]
  | .runtimeExecution a b | .nestedInvocation a b => [a, b]
def canWriteSessionRow (row : SessionWriteRow) (ts : List Tombstone) : Bool :=
  (rowSessionRefs row).all (fun id => !(ts.any (fun t => t.sessionId == id)))
def canWriteMessageRow (id : String) (ts : List MessageTombstone) : Bool :=
  !(ts.any (fun t => t.sessionId == id))

inductive LogEntryKind where
  | regular | symlink | directory | other
  deriving DecidableEq, Repr
structure LogEntry where
  name : String
  kind : LogEntryKind
  hidden : Bool
  device : Nat
  inode : Nat
  size : Nat
  modifiedAt : Nat
  deriving DecidableEq, Repr
def logGraceInterval : Nat := 86400
def logEligible (now : Nat) (e : LogEntry) : Bool :=
  e.kind == .regular && !e.hidden && e.modifiedAt + logGraceInterval ≤ now
def chooseLogs (p : RetentionPolicy) (now : Nat) : Nat → Nat → List LogEntry → List LogEntry
  | _, _, [] => []
  | 0, _, _ => []
  | limit + 1, remaining, e :: es =>
    if logEligible now e && (p.maxAge.any (fun age => e.modifiedAt + age ≤ now) || capEligible p remaining) then
      e :: chooseLogs p now limit (remaining - e.size) es
    else chooseLogs p now (limit + 1) remaining es

def planLogRetention (p : RetentionPolicy) (now : Nat) (entries : List LogEntry) : List LogEntry :=
  let managed := entries.filter (fun x => x.kind == .regular && !x.hidden)
  let ordered := managed.mergeSort (fun a b => a.modifiedAt < b.modifiedAt || (a.modifiedAt == b.modifiedAt && a.name ≤ b.name))
  chooseLogs p now p.familyLimit ((managed.map LogEntry.size).sum) ordered
def shouldUnlinkLog (selected : LogEntry) (current : Option LogEntry) : Bool :=
  match current with
  | none => false
  | some e => e.kind == .regular && e.device == selected.device && e.inode == selected.inode &&
      e.size == selected.size && e.modifiedAt == selected.modifiedAt

inductive DescendantTree where
  | file (mtime : Nat)
  | dir (children : List DescendantTree)
  | unreadable
  deriving Repr
def descendantsOlderThanCutoff (cutoff : Nat) : DescendantTree → Bool
  | .file t => t < cutoff
  | .unreadable => false
  | .dir children => children.all (descendantsOlderThanCutoff cutoff)

def containsUnreadable : DescendantTree → Bool
  | .file _ => false
  | .unreadable => true
  | .dir children => children.any containsUnreadable

theorem choose_mem {p : RetentionPolicy} {now limit remaining : Nat} {fs : List SessionFamily}
    {f : SessionFamily} (h : f ∈ choose p now limit remaining fs) : f ∈ fs := by
  induction fs generalizing limit remaining with
  | nil => simp [choose] at h
  | cons x xs ih =>
    cases limit with
    | zero => simp [choose] at h
    | succ n =>
      simp only [choose] at h
      split at h
      · simp only [List.mem_cons] at h ⊢
        rcases h with rfl | h
        · exact Or.inl rfl
        · exact Or.inr (ih h)
      · exact List.mem_cons_of_mem _ (ih h)

theorem choose_length_le (p : RetentionPolicy) (now limit remaining : Nat) (fs : List SessionFamily) :
    (choose p now limit remaining fs).length ≤ limit := by
  induction fs generalizing limit remaining with
  | nil => simp [choose]
  | cons x xs ih =>
    cases limit with
    | zero => simp [choose]
    | succ n =>
      simp only [choose]
      split
      · simp only [List.length_cons]
        exact Nat.succ_le_succ (ih _ _)
      · exact ih _ _

theorem choose_sum_le (p : RetentionPolicy) (now limit remaining : Nat) (fs : List SessionFamily) :
    sumBytes (choose p now limit remaining fs) ≤ sumBytes fs := by
  induction fs generalizing limit remaining with
  | nil => simp [choose, sumBytes]
  | cons x xs ih =>
    cases limit with
    | zero => simp [choose, sumBytes]
    | succ n =>
      simp only [choose]
      split
      · simp only [sumBytes, List.map_cons, List.sum_cons]
        have h := ih n (remaining - x.bytes)
        simp only [sumBytes] at h
        omega
      · have h := ih (n+1) remaining
        simp only [sumBytes, List.map_cons, List.sum_cons] at *
        omega

theorem selected_length_le_familyLimit (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily) :
    (planTerminalRetention p now fs).selected.length ≤ p.familyLimit := by
  exact choose_length_le _ _ _ _ _

theorem remainingBytes_conservation (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily) :
    (planTerminalRetention p now fs).beforeBytes =
      (planTerminalRetention p now fs).projectedRemainingBytes + sumBytes (planTerminalRetention p now fs).selected := by
  simp only [planTerminalRetention]
  have h := choose_sum_le p now p.familyLimit (sumBytes (fs.mergeSort (fun a b => a.updatedAt.getD 0 < b.updatedAt.getD 0 || (a.updatedAt.getD 0 == b.updatedAt.getD 0 && a.rootId ≤ b.rootId)))) (fs.mergeSort (fun a b => a.updatedAt.getD 0 < b.updatedAt.getD 0 || (a.updatedAt.getD 0 == b.updatedAt.getD 0 && a.rootId ≤ b.rootId)))
  omega

theorem choose_unprotected {p : RetentionPolicy} {now limit remaining : Nat} {fs : List SessionFamily}
    {f : SessionFamily} (h : f ∈ choose p now limit remaining fs) : classifyFamilyProtection f now = none := by
  induction fs generalizing limit remaining with
  | nil => simp [choose] at h
  | cons x xs ih =>
    cases limit with
    | zero => simp [choose] at h
    | succ n =>
      simp only [choose] at h
      split at h
      · rename_i cond
        simp only [Bool.and_eq_true, beq_iff_eq] at cond
        simp only [List.mem_cons] at h
        rcases h with rfl | h
        · exact cond.1
        · exact ih h
      · exact ih h

theorem protected_family_never_selected (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily)
    (f : SessionFamily) (h : classifyFamilyProtection f now ≠ none) :
    f ∉ (planTerminalRetention p now fs).selected := by
  intro hs
  exact h (choose_unprotected hs)

theorem admission_rejects_drift_or_new_protection (a b : SessionFamily) (now : Nat)
    (h : a ≠ b ∨ classifyFamilyProtection b now ≠ none) :
    checkFamilyAdmission a b now = .changedDuringAdmission := by
  simp only [checkFamilyAdmission]
  split
  · rename_i cond
    simp only [Bool.and_eq_true, beq_iff_eq] at cond
    exact False.elim (h.elim (fun x => x cond.1) (fun x => x cond.2))
  · rfl

theorem tombstone_resume_skips_mismatched_roots (a m : String) (n : Nat) (ts : List Tombstone)
    (t : Tombstone) (h : t ∈ (planTombstoneResume a m n ts).resumed) :
    t.cleanupPending = true ∧ t.artifactRoot = a ∧ t.memoryRoot = m := by
  simp only [planTombstoneResume] at h
  have hf := List.mem_of_mem_take h
  simp only [List.mem_filter, Bool.and_eq_true, beq_iff_eq] at hf
  exact ⟨hf.2.1.1, hf.2.1.2, hf.2.2⟩

theorem retired_session_fenced_from_normal_lock_and_writes (ts : List Tombstone) (t : Tombstone)
    (h : t ∈ ts) (row : SessionWriteRow) (hr : t.sessionId ∈ rowSessionRefs row) (available : Bool) :
    canAcquireSessionLock t.sessionId false available ts = false ∧ canWriteSessionRow row ts = false := by
  have ht : ts.any (fun x => x.sessionId == t.sessionId) = true := by
    simp only [List.any_eq_true, beq_iff_eq]
    exact ⟨t, h, rfl⟩
  constructor
  · simp [canAcquireSessionLock, ht]
  · simp only [canWriteSessionRow, List.all_eq_false]
    exact ⟨t.sessionId, hr, by simp [ht]⟩

theorem live_row_allowed (row : SessionWriteRow) (ts : List Tombstone)
    (h : ∀ id ∈ rowSessionRefs row, ∀ t ∈ ts, t.sessionId ≠ id) : canWriteSessionRow row ts = true := by
  simp only [canWriteSessionRow, List.all_eq_true]
  intro id hi
  simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
  exact h id hi

theorem retired_nested_parent_blocked (ts : List Tombstone) (t : Tombstone) (h : t ∈ ts) (child : String) :
    canWriteSessionRow (.nestedInvocation t.sessionId child) ts = false := by
  exact (retired_session_fenced_from_normal_lock_and_writes ts t h _ (by simp [rowSessionRefs]) false).2

theorem retired_nested_child_blocked (ts : List Tombstone) (t : Tombstone) (h : t ∈ ts) (parent : String) :
    canWriteSessionRow (.nestedInvocation parent t.sessionId) ts = false := by
  exact (retired_session_fenced_from_normal_lock_and_writes ts t h _ (by simp [rowSessionRefs]) false).2

theorem chooseLogs_eligible {p : RetentionPolicy} {now limit remaining : Nat} {entries : List LogEntry}
    {e : LogEntry} (h : e ∈ chooseLogs p now limit remaining entries) : logEligible now e = true := by
  induction entries generalizing limit remaining with
  | nil => simp [chooseLogs] at h
  | cons x xs ih =>
    cases limit with
    | zero => simp [chooseLogs] at h
    | succ n =>
      simp only [chooseLogs] at h
      split at h
      · rename_i cond
        simp only [Bool.and_eq_true] at cond
        simp only [List.mem_cons] at h
        rcases h with rfl | h
        · exact cond.1
        · exact ih h
      · exact ih h

theorem log_protected_never_selected (p : RetentionPolicy) (now : Nat) (entries : List LogEntry) (e : LogEntry)
    (h : e ∈ planLogRetention p now entries) : logEligible now e = true := by
  exact chooseLogs_eligible h

theorem log_unlink_rejects_mutated_stat (s c : LogEntry)
    (h : c.kind ≠ .regular ∨ c.device ≠ s.device ∨ c.inode ≠ s.inode ∨ c.size ≠ s.size ∨ c.modifiedAt ≠ s.modifiedAt) :
    shouldUnlinkLog s (some c) = false := by
  simp only [shouldUnlinkLog, Bool.and_eq_false_iff, beq_eq_false_iff_ne]
  rcases h with h | h | h | h | h
  · exact Or.inl (Or.inl (Or.inl (Or.inl h)))
  · exact Or.inl (Or.inl (Or.inl (Or.inr h)))
  · exact Or.inl (Or.inl (Or.inr h))
  · exact Or.inl (Or.inr h)
  · exact Or.inr h

theorem unreadable_descendant_blocks_deletion (cutoff : Nat) (tree : DescendantTree)
    (h : containsUnreadable tree = true) : descendantsOlderThanCutoff cutoff tree = false := by
  cases he : tree with
  | file t => subst tree; simp [containsUnreadable] at h
  | unreadable => subst tree; simp [descendantsOlderThanCutoff]
  | dir children =>
    subst tree
    simp only [containsUnreadable, List.any_eq_true] at h
    obtain ⟨child, hc, hu⟩ := h
    simp only [descendantsOlderThanCutoff, List.all_eq_false]
    exact ⟨child, hc, by simp [unreadable_descendant_blocks_deletion cutoff child hu]⟩
termination_by sizeOf tree
decreasing_by
  have := List.sizeOf_lt_of_mem hc
  simp_wf
  simp_all
  omega

-- Cleanup bypass is valid only for the matching pending tombstone under the lock.
def canResumeCleanup (artifact memory : String) (t : Tombstone) (available : Bool) : Bool :=
  available && t.cleanupPending && t.artifactRoot == artifact && t.memoryRoot == memory

theorem cleanup_requires_lock (a m : String) (t : Tombstone) :
    canResumeCleanup a m t false = false := by simp [canResumeCleanup]

inductive SelectionTrace (p : RetentionPolicy) (now : Nat) (f : SessionFamily) : Nat → Nat → List SessionFamily → Prop where
  | hit {n remaining fs} : classifyFamilyProtection f now == none →
      (ageEligible p now f || capEligible p remaining) = true → SelectionTrace p now f (n + 1) remaining (f :: fs)
  | selectedTail {n remaining x xs} :
      (classifyFamilyProtection x now == none && (ageEligible p now x || capEligible p remaining)) = true →
      SelectionTrace p now f n (remaining - x.bytes) xs → SelectionTrace p now f (n + 1) remaining (x :: xs)
  | skippedTail {n remaining x xs} :
      (classifyFamilyProtection x now == none && (ageEligible p now x || capEligible p remaining)) = false →
      SelectionTrace p now f (n + 1) remaining xs → SelectionTrace p now f (n + 1) remaining (x :: xs)

theorem choose_has_trace (p : RetentionPolicy) (now : Nat) (f : SessionFamily) (xs : List SessionFamily)
    (limit remaining : Nat) (h : f ∈ choose p now limit remaining xs) : SelectionTrace p now f limit remaining xs := by
  induction xs generalizing limit remaining with
  | nil => simp [choose] at h
  | cons x xs ih =>
    cases limit with
    | zero => simp [choose] at h
    | succ n =>
      simp only [choose] at h
      split at h
      · rename_i cond
        simp only [List.mem_cons] at h
        rcases h with rfl | h
        · simp only [Bool.and_eq_true] at cond
          exact .hit cond.1 cond.2
        · exact .selectedTail cond (ih _ _ h)
      · rename_i cond
        have hc : (classifyFamilyProtection x now == none && (ageEligible p now x || capEligible p remaining)) = false := by
          cases hv : (classifyFamilyProtection x now == none && (ageEligible p now x || capEligible p remaining)) <;> simp_all
        exact .skippedTail hc (ih _ _ h)

theorem selected_has_actual_decision_trace (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily)
    (f : SessionFamily) (h : f ∈ (planTerminalRetention p now fs).selected) :
    let ordered := fs.mergeSort (fun a b => a.updatedAt.getD 0 < b.updatedAt.getD 0 || (a.updatedAt.getD 0 == b.updatedAt.getD 0 && a.rootId ≤ b.rootId))
    SelectionTrace p now f p.familyLimit (sumBytes ordered) ordered := by
  exact choose_has_trace p now f _ _ _ h

theorem selected_implies_age_or_cap_and_unprotected (p : RetentionPolicy) (now : Nat)
    (fs : List SessionFamily) (f : SessionFamily) (h : f ∈ (planTerminalRetention p now fs).selected) :
    classifyFamilyProtection f now = none ∧
      (ageEligible p now f = true ∨ ∃ remaining, capEligible p remaining = true) := by
  constructor
  · exact choose_unprotected h
  · have aux : ∀ (xs : List SessionFamily) (limit remaining : Nat),
        f ∈ choose p now limit remaining xs →
        ageEligible p now f = true ∨ ∃ r, capEligible p r = true := by
      intro xs
      induction xs with
      | nil => intro limit remaining hx; simp [choose] at hx
      | cons x xs ih =>
        intro limit remaining hx
        cases limit with
        | zero => simp [choose] at hx
        | succ n =>
          simp only [choose] at hx
          split at hx
          · rename_i cond
            simp only [Bool.and_eq_true, Bool.or_eq_true] at cond
            simp only [List.mem_cons] at hx
            rcases hx with rfl | hx
            · exact cond.2.elim Or.inl (fun v => Or.inr ⟨remaining, v⟩)
            · exact ih _ _ hx
          · exact ih _ _ hx
    exact aux _ _ _ h

theorem selected_bytes_le_before (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily) :
    sumBytes (planTerminalRetention p now fs).selected ≤ (planTerminalRetention p now fs).beforeBytes := by
  simp only [planTerminalRetention]
  exact choose_sum_le _ _ _ _ _

theorem retired_execution_workflow_blocked (ts : List Tombstone) (t : Tombstone) (h : t ∈ ts) (root : String) :
    canWriteSessionRow (.runtimeExecution t.sessionId root) ts = false := by
  exact (retired_session_fenced_from_normal_lock_and_writes ts t h _ (by simp [rowSessionRefs]) false).2

theorem retired_execution_root_blocked (ts : List Tombstone) (t : Tombstone) (h : t ∈ ts) (workflow : String) :
    canWriteSessionRow (.runtimeExecution workflow t.sessionId) ts = false := by
  exact (retired_session_fenced_from_normal_lock_and_writes ts t h _ (by simp [rowSessionRefs]) false).2

def sampleFamily : SessionFamily := ⟨"root", ["root"], [.completed], some 1, 10, false, false, false, false, false, true, true⟩
def sampleTombstone : Tombstone := ⟨"retired", "artifacts", "memory", true⟩
def sampleLog : LogEntry := ⟨"log", .regular, false, 1, 2, 3, 4⟩
#guard classifyFamilyProtection { sampleFamily with hasActiveLease := true } 100 == some .activeLease
#guard checkFamilyAdmission sampleFamily { sampleFamily with isPinned := true } 100 == .changedDuringAdmission
#guard (planTombstoneResume "different" "memory" 1 [sampleTombstone]).resumed.isEmpty
#guard !(canResumeCleanup "artifacts" "memory" sampleTombstone false)
#guard !(canWriteSessionRow (.nestedInvocation "retired" "live") [sampleTombstone])
#guard !(canWriteSessionRow (.nestedInvocation "live" "retired") [sampleTombstone])
#guard canWriteSessionRow (.nestedInvocation "live" "live2") [sampleTombstone]
#guard !(shouldUnlinkLog sampleLog (some { sampleLog with size := 4 }))
#guard !(shouldUnlinkLog sampleLog (some { sampleLog with modifiedAt := 5 }))
#guard !(descendantsOlderThanCutoff 100 (.dir [.dir [.unreadable]]))
#guard (planTerminalRetention ⟨some 1, none, 1⟩ 100 [sampleFamily]).selected.length == 1
#guard (planLogRetention ⟨none, some 5, 3⟩ 100000 [sampleLog, { sampleLog with name := "later", size := 3, modifiedAt := 5 }]).length == 1

#guard (planTerminalRetention ⟨none, some 10, 3⟩ 100 [
  { sampleFamily with rootId := "later", updatedAt := some 20 },
  { sampleFamily with rootId := "earlier", updatedAt := some 2 }]).selected.map SessionFamily.rootId == ["earlier"]
#guard (planLogRetention ⟨none, some 3, 3⟩ 100000 [
  { sampleLog with name := "later", modifiedAt := 10 },
  { sampleLog with name := "earlier", modifiedAt := 1 }]).map LogEntry.name == ["earlier"]

theorem beforeBytes_equals_input (p : RetentionPolicy) (now : Nat) (fs : List SessionFamily) :
    (planTerminalRetention p now fs).beforeBytes = sumBytes fs := by
  simp only [planTerminalRetention, sumBytes]
  exact ((List.mergeSort_perm fs _).map SessionFamily.bytes).sum_nat

end NokoSpec.Runtime.RetentionPolicy
