import Std

namespace Catalog

structure Key where
  authority : Nat
  workflow : Nat
  sequence : Nat
  deriving DecidableEq

-- Plan identity and compiler results are abstract values at this boundary.
structure Admission where
  key : Key
  revision : Nat
  instanceDigest : Nat
  plan : Nat
  deriving DecidableEq

structure Head where
  key : Key
  ordinal : Nat
  live : Bool
  userOwned : Bool
  claimed : Bool

def maxSequence : Nat := 9223372036854775807

def advance (h : Head) (expected : Key) (live : Bool) : Option Head :=
  if expected = h.key ∧ h.userOwned = true ∧ h.claimed = false ∧
      h.key.sequence < maxSequence then
    some { h with key := { h.key with sequence := h.key.sequence + 1 }, live }
  else none

theorem advance_preserves_identity {h next : Head} {expected : Key} {live : Bool}
    (ok : advance h expected live = some next) :
    expected = h.key ∧ next.key.authority = h.key.authority ∧
    next.key.workflow = h.key.workflow ∧ next.ordinal = h.ordinal ∧
    next.key.sequence = h.key.sequence + 1 ∧ next.key.sequence ≤ maxSequence := by
  unfold advance at ok
  split at ok
  next guards =>
    cases ok
    exact ⟨guards.1, rfl, rfl, rfl, rfl, guards.2.2.2⟩
  next => contradiction

theorem second_edit_conflicts {h next : Head} {expected : Key} {live : Bool}
    (ok : advance h expected live = some next) (secondLive : Bool) :
    advance next expected secondLive = none := by
  obtain ⟨matched, _, _, _, advanced, _⟩ := advance_preserves_identity ok
  have stale : expected ≠ next.key := by
    intro same
    have seq := congrArg Key.sequence (matched.symm.trans same)
    omega
  simp [advance, stale]

structure Content where
  key : Key
  bytes : List UInt8

def restoreBytes (h : Head) (retained : List Content) (target : Key) :
    Option (List UInt8) :=
  if target.authority = h.key.authority ∧ target.workflow = h.key.workflow then
    (retained.find? (fun row => decide (row.key = target))).map Content.bytes
  else none

theorem restore_uses_retained_content {h : Head} {retained : List Content}
    {target : Key} {bytes : List UInt8}
    (ok : restoreBytes h retained target = some bytes) :
    target.authority = h.key.authority ∧ target.workflow = h.key.workflow ∧
    ∃ row ∈ retained, row.key = target ∧ row.bytes = bytes := by
  unfold restoreBytes at ok
  split at ok
  next scope =>
    refine ⟨scope.1, scope.2, ?_⟩
    cases found : retained.find? (fun row => decide (row.key = target)) with
    | none => simp [found] at ok
    | some row =>
      have matched := List.find?_some found
      simp [found] at ok
      exact ⟨row, List.mem_of_find?_eq_some found, of_decide_eq_true matched, ok⟩
  next => contradiction

structure SlotToken where
  registry : Nat
  slot : Nat
  serial : Nat
  deriving DecidableEq

structure Pin where
  token : SlotToken
  ordinal : Nat
  admitted : Admission
  deriving DecidableEq

-- One ID projection. The writer serializes hit testing and fence acquisition.
structure Owner where
  head : Head
  pins : List Pin
  writerHeld : Bool

def select (s : Owner) (expected : Key) (token : SlotToken)
    (compiled : Admission) (authorized verified sharedFence : Bool) : Option Owner :=
  if s.writerHeld = true ∧ s.head.live = true ∧ expected = s.head.key ∧
      compiled.key = expected ∧ authorized = true ∧ verified = true ∧
      sharedFence = true then
    some { s with pins := ⟨token, s.head.ordinal, compiled⟩ :: s.pins }
  else none

def closeWriter (s : Owner) : Owner := { s with writerHeld := false }

def openWriter (s : Owner) : Option Owner :=
  if s.writerHeld then none else some { s with writerHeld := true }

def edit (s : Owner) (expected : Key) : Option Owner :=
  if s.writerHeld then
    (advance s.head expected true).map fun head => { s with head }
  else none

def delete (s : Owner) (expected : Key) (exclusiveFence : Bool) : Option Owner :=
  if s.writerHeld = true ∧ s.head.live = true ∧ s.pins = [] ∧
      exclusiveFence = true then
    (advance s.head expected false).map fun head => { s with head }
  else none

def finish (s : Owner) (token : SlotToken) (drained : Bool) : Owner :=
  if drained then { s with pins := s.pins.filter (fun pin => pin.token != token) }
  else s

theorem admission_binds_current_plan {s next : Owner} {expected : Key}
    {token : SlotToken} {compiled : Admission} {authorized verified fenced : Bool}
    (ok : select s expected token compiled authorized verified fenced = some next) :
    compiled.key = s.head.key ∧ s.head.live = true ∧ authorized = true ∧
    verified = true ∧ fenced = true ∧
    (closeWriter next).writerHeld = false ∧
    (⟨token, s.head.ordinal, compiled⟩ : Pin) ∈ (closeWriter next).pins := by
  unfold select at ok
  split at ok
  next guards =>
    rcases guards with ⟨_, live, current, key, grant, checked, fence⟩
    cases ok
    exact ⟨key.trans current, live, grant, checked, fence, rfl, by simp [closeWriter]⟩
  next => contradiction

theorem stale_selection_refused (s : Owner) (expected : Key) (token : SlotToken)
    (compiled : Admission) (authorized verified fenced : Bool)
    (stale : expected ≠ s.head.key) :
    select s expected token compiled authorized verified fenced = none := by
  simp [select, stale]

theorem writer_close_allows_edit_with_live_pins (s : Owner) (expected : Key)
    (head : Head) (advances : advance s.head expected true = some head) :
    (openWriter (closeWriter s)).bind (fun owner => edit owner expected) =
      some { s with head, writerHeld := true } := by
  simp [openWriter, closeWriter, edit, advances]

theorem competing_writer_refused {s : Owner} (held : s.writerHeld = true) :
    openWriter s = none := by
  simp [openWriter, held]

theorem edit_preserves_selection {s next : Owner} {expected : Key}
    (ok : edit s expected = some next) :
    next.pins = s.pins ∧ next.head.ordinal = s.head.ordinal := by
  unfold edit at ok
  split at ok
  next =>
    cases updated : advance s.head expected true with
    | none => simp [updated] at ok
    | some head =>
      simp [updated] at ok
      subst next
      exact ⟨rfl, (advance_preserves_identity updated).2.2.2.1⟩
  next => contradiction

theorem deletion_requires_exclusion {s next : Owner} {expected : Key} {fenced : Bool}
    (ok : delete s expected fenced = some next) :
    s.pins = [] ∧ fenced = true ∧ next.head.ordinal = s.head.ordinal := by
  unfold delete at ok
  split at ok
  next guards =>
    cases updated : advance s.head expected false with
    | none => simp [updated] at ok
    | some head =>
      simp [updated] at ok
      subst next
      exact ⟨guards.2.2.1, guards.2.2.2, (advance_preserves_identity updated).2.2.2.1⟩
  next => contradiction

theorem pinned_delete_refused {s : Owner} {pin : Pin}
    (held : pin ∈ s.pins) (expected : Key) (fenced : Bool) :
    delete s expected fenced = none := by
  have nonempty : s.pins ≠ [] := by
    intro empty
    simp [empty] at held
  simp [delete, nonempty]

theorem finish_preserves_other_borrowers {s : Owner} {pin : Pin}
    (held : pin ∈ s.pins) (token : SlotToken) (drained : Bool)
    (other : pin.token ≠ token) : pin ∈ (finish s token drained).pins := by
  cases drained <;> simp [finish, held, bne_iff_ne, other]

theorem drained_finish_releases_exact_slot (s : Owner) (token : SlotToken) (pin : Pin)
    (exactToken : pin.token = token) : pin ∉ (finish s token true).pins := by
  simp [finish, exactToken]

theorem finish_before_drain_preserves_pin (s : Owner) (token : SlotToken) :
    finish s token false = s := rfl

theorem stale_serial_preserves_reused_slot {s : Owner} {pin : Pin}
    (held : pin ∈ s.pins) (stale : SlotToken) (older : stale.serial < pin.token.serial) :
    pin ∈ (finish s stale true).pins := by
  apply finish_preserves_other_borrowers held stale true
  intro matched
  have serial := congrArg SlotToken.serial matched
  omega

structure Binding where
  authority : Nat
  inodeIdentity : Nat
  deriving DecidableEq

structure InitState where
  reservation : Option Binding
  committed : Option Binding
  replied : Bool

def commitSchema (s : InitState) : InitState :=
  match s.reservation with
  | none => s
  | some binding => { s with committed := some binding }

def reopen (s : InitState) (candidate : Binding) : Bool :=
  decide (s.reservation = some candidate ∧ s.committed = some candidate)

theorem reservation_alone_cannot_open {s : InitState} (uncommitted : s.committed = none)
    (candidate : Binding) : reopen s candidate = false := by
  simp [reopen, uncommitted]

theorem schema_requires_reservation (s : InitState)
    (absent : s.reservation = none) : commitSchema s = s := by
  simp [commitSchema, absent]

theorem committed_init_opens_after_reply_loss {s : InitState} {binding : Binding}
    (reserved : s.reservation = some binding) (replied : Bool) :
    reopen { commitSchema s with replied } binding = true := by
  simp [reopen, commitSchema, reserved]

theorem substituted_identity_refused {s : InitState} {binding candidate : Binding}
    (reserved : s.reservation = some binding) (different : candidate ≠ binding) :
    reopen s candidate = false := by
  have reversed : binding ≠ candidate := Ne.symm different
  simp [reopen, reserved, reversed]

structure Receipt where
  principal : Nat
  request : Nat
  fingerprint : Nat
  commit : Nat

-- Each batch candidate represents the complete staged heads, history and bytes.
-- The SQLite boundary chooses the recovered commit cut when COMMIT was uncertain.
structure Store (Rows : Type) where
  rows : Rows
  highWater : Nat
  receipts : List Receipt

inductive Cut where
  | beforeCommit
  | committed

private def recover {Rows : Type} (old : Store Rows) (staged : Rows)
    (principal request fingerprint : Nat) (cut : Cut) : Store Rows :=
  match cut with
  | .beforeCommit => old
  | .committed =>
    let commit := old.highWater + 1
    ⟨staged, commit, ⟨principal, request, fingerprint, commit⟩ :: old.receipts⟩

theorem recovery_is_atomic {Rows : Type} (old : Store Rows) (staged : Rows)
    (principal request fingerprint : Nat) (cut : Cut) :
    let recovered := recover old staged principal request fingerprint cut
    recovered = old ∨
      (recovered.rows = staged ∧ recovered.highWater = old.highWater + 1 ∧
        recovered.receipts =
          ⟨principal, request, fingerprint, recovered.highWater⟩ :: old.receipts) := by
  cases cut
  · exact Or.inl rfl
  · exact Or.inr ⟨rfl, rfl, rfl⟩

inductive RequestDecision where
  | fresh
  | replay (commit : Nat)
  | conflict

def requestDecision (receipts : List Receipt) (principal request fingerprint : Nat) :
    RequestDecision :=
  match receipts.find? (fun r => decide (r.principal = principal ∧ r.request = request)) with
  | none => .fresh
  | some r => if r.fingerprint = fingerprint then .replay r.commit else .conflict

theorem lost_reply_replays_original_commit {Rows : Type} (old : Store Rows)
    (staged : Rows) (principal request fingerprint : Nat) :
    requestDecision (recover old staged principal request fingerprint .committed).receipts
      principal request fingerprint = .replay (old.highWater + 1) := by
  simp [recover, requestDecision]

theorem unrelated_receipt_preserves_lookup (receipts : List Receipt) (added : Receipt)
    (principal request fingerprint : Nat)
    (distinct : ¬ (added.principal = principal ∧ added.request = request)) :
    requestDecision (added :: receipts) principal request fingerprint =
      requestDecision receipts principal request fingerprint := by
  simp [requestDecision, distinct]

theorem changed_request_conflicts {Rows : Type} (old : Store Rows) (staged : Rows)
    (principal request original changed : Nat) (different : original ≠ changed) :
    requestDecision (recover old staged principal request original .committed).receipts
      principal request changed = .conflict := by
  simp [recover, requestDecision, different]

-- Ordinals for new IDs come from the writer's validated allocator. A stored
-- head, including a tombstone, keeps its ordinal and reserves the ID.
structure Revision where
  key : Key
  bytes : Option (List UInt8)
  restoredFrom : Option Key
  deriving DecidableEq

structure WorkflowRows where
  head : Option Head
  history : List Revision

def WorkflowRows.reservation (rows : WorkflowRows) : Option Nat :=
  rows.head.map Head.ordinal

structure CatalogRows where
  authority : Nat
  workflows : Nat → WorkflowRows

inductive Mutation where
  | create (ordinal : Nat) (bytes : List UInt8)
  | update (expected : Key) (bytes : List UInt8)
  | restore (expected target : Key)
  | delete (expected : Key) (exclusiveFence : Bool)

structure Change where
  workflow : Nat
  mutation : Mutation

def appendRevision (old : WorkflowRows) (head : Head)
    (bytes : Option (List UInt8)) (restoredFrom : Option Key) : Option WorkflowRows :=
  if old.history.any (fun row => decide (row.key = head.key)) then none
  else some ⟨some head, ⟨head.key, bytes, restoredFrom⟩ :: old.history⟩

def retainedContent (rows : WorkflowRows) : List Content :=
  rows.history.filterMap fun row => row.bytes.map fun bytes => ⟨row.key, bytes⟩

-- These candidates are recomputed from the same current rows that will be
-- replaced on commit. Compilation and the delete fence are writer facts.
def stageChange (rows : CatalogRows) (change : Change) : Option WorkflowRows := do
  let old := rows.workflows change.workflow
  match change.mutation with
  | .create ordinal bytes =>
    if old.head.isSome then none
    else
      let head : Head := ⟨⟨rows.authority, change.workflow, 1⟩, ordinal, true, true, false⟩
      appendRevision old head (some bytes) none
  | .update expected bytes =>
    let head ← old.head
    if !head.live then none
    else
      let next ← advance head expected true
      appendRevision old next (some bytes) none
  | .restore expected target =>
    let head ← old.head
    let next ← advance head expected true
    let bytes ← restoreBytes head (retainedContent old) target
    appendRevision old next (some bytes) (some target)
  | .delete expected exclusiveFence =>
    let head ← old.head
    if head.live && exclusiveFence then
      let next ← advance head expected false
      appendRevision old next none none
    else none

def stageBatch (rows : CatalogRows) (changes : List Change) : Option CatalogRows :=
  if changes ≠ [] ∧ (changes.map Change.workflow).Nodup ∧
      changes.all (fun change => (stageChange rows change).isSome) then
    some { rows with workflows := fun id =>
      let found := changes.find? (fun change => decide (change.workflow = id))
      (found.bind (stageChange rows)).getD (rows.workflows id) }
  else none

def applyBatch (old : Store CatalogRows) (changes : List Change)
    (principal request fingerprint : Nat) (cut : Cut) : Store CatalogRows :=
  match requestDecision old.receipts principal request fingerprint with
  | .fresh =>
    if old.highWater < maxSequence then
      match stageBatch old.rows changes with
      | some staged => recover old staged principal request fingerprint cut
      | none => old
    else old
  | .replay _ | .conflict => old

theorem replay_keeps_published_state (old : Store CatalogRows)
    (changes : List Change) (principal request fingerprint : Nat)
    (cut : Cut) (replay : requestDecision old.receipts principal request fingerprint =
      .replay commit) :
    applyBatch old changes principal request fingerprint cut = old := by
  simp [applyBatch, replay]

theorem exhausted_counter_preserves_state (old : Store CatalogRows)
    (changes : List Change) (principal request fingerprint : Nat) (cut : Cut)
    (full : maxSequence ≤ old.highWater) :
    applyBatch old changes principal request fingerprint cut = old := by
  unfold applyBatch
  split <;> simp [Nat.not_lt.mpr full]

theorem rejected_change_preserves_store (old : Store CatalogRows)
    (changes : List Change) (change : Change) (member : change ∈ changes)
    (rejected : stageChange old.rows change = none)
    (principal request fingerprint : Nat) (cut : Cut) :
    applyBatch old changes principal request fingerprint cut = old := by
  have blocked : changes.all (fun item => (stageChange old.rows item).isSome) ≠ true := by
    intro allowed
    have accepted := List.all_eq_true.mp allowed change member
    simp [rejected] at accepted
  unfold applyBatch
  split <;> simp [stageBatch, blocked]

theorem stale_update_preserves_store (old : Store CatalogRows)
    (changes : List Change) (id : Nat) (expected : Key) (bytes : List UInt8)
    (member : ⟨id, .update expected bytes⟩ ∈ changes)
    (head : Head) (current : (old.rows.workflows id).head = some head)
    (stale : expected ≠ head.key) (principal request fingerprint : Nat) (cut : Cut) :
    applyBatch old changes principal request fingerprint cut = old := by
  apply rejected_change_preserves_store old changes _ member
  simp [stageChange, current, advance, stale]

-- Every changed ID is derived from a successful transition on the old rows.
-- For absent IDs the projection stays identical. Both outcomes compose
-- with the next application of this same commit rule.
theorem batch_publication (old : Store CatalogRows) (changes : List Change)
    (principal request fingerprint : Nat) (cut : Cut) :
    let next := applyBatch old changes principal request fingerprint cut
    next = old ∨
      (next.highWater = old.highWater + 1 ∧ next.highWater ≤ maxSequence ∧
        next.receipts = ⟨principal, request, fingerprint, next.highWater⟩ :: old.receipts ∧
        next.rows.authority = old.rows.authority ∧
        ∀ id, next.rows.workflows id = old.rows.workflows id ∨
          ∃ change ∈ changes, change.workflow = id ∧
            stageChange old.rows change = some (next.rows.workflows id)) := by
  unfold applyBatch
  split
  next =>
    split
    next space =>
      split
      next staged valid =>
        cases cut
        · exact Or.inl rfl
        · right
          unfold stageBatch at valid
          split at valid
          next guards =>
            cases valid
            refine ⟨rfl, space, rfl, rfl, fun id => ?_⟩
            cases found : changes.find? (fun change => decide (change.workflow = id)) with
            | none => exact Or.inl (by simp [recover, found])
            | some change =>
              have member := List.mem_of_find?_eq_some found
              have matchedBool := List.find?_some found
              have matched : change.workflow = id := of_decide_eq_true matchedBool
              cases staged : stageChange old.rows change with
              | none =>
                have accepted := List.all_eq_true.mp guards.2.2 change member
                simp [staged] at accepted
              | some rows =>
                exact Or.inr ⟨change, member, matched, by simp [recover, found, staged]⟩
          next => contradiction
      next => exact Or.inl rfl
    next => exact Or.inl rfl
  next => exact Or.inl rfl
  next => exact Or.inl rfl

theorem append_preserves_history {old next : WorkflowRows} {head : Head}
    {bytes : Option (List UInt8)} {target : Option Key}
    (ok : appendRevision old head bytes target = some next) :
    next.head = some head ∧ next.history = ⟨head.key, bytes, target⟩ :: old.history ∧
      ∀ row ∈ old.history, row.key ≠ head.key := by
  unfold appendRevision at ok
  split at ok
  next => contradiction
  next absent =>
    cases ok
    refine ⟨rfl, rfl, fun row member matched => absent ?_⟩
    exact List.any_eq_true.mpr ⟨row, member, by simp [matched]⟩

theorem stage_appends_revision {old : CatalogRows} {change : Change} {next : WorkflowRows}
    (ok : stageChange old change = some next) :
    ∃ head bytes target,
      next.head = some head ∧
      next.history = ⟨head.key, bytes, target⟩ :: (old.workflows change.workflow).history ∧
      (∀ row ∈ (old.workflows change.workflow).history, row.key ≠ head.key) ∧
      match (old.workflows change.workflow).head with
      | none => head.key.sequence = 1
      | some previous =>
        head.key.sequence = previous.key.sequence + 1 ∧
        head.key.sequence ≤ maxSequence ∧ head.ordinal = previous.ordinal := by
  rcases change with ⟨id, mutation⟩
  have existing (previous head : Head) (live : Bool) (expected : Key)
      (advanced : advance previous expected live = some head)
      (current : (old.workflows id).head = some previous)
      (bytes : Option (List UInt8)) (target : Option Key)
      (appended : appendRevision (old.workflows id) head bytes target = some next) :
      ∃ head bytes target,
        next.head = some head ∧
        next.history = ⟨head.key, bytes, target⟩ :: (old.workflows id).history ∧
        (∀ row ∈ (old.workflows id).history, row.key ≠ head.key) ∧
        match (old.workflows id).head with
        | none => head.key.sequence = 1
        | some previous =>
          head.key.sequence = previous.key.sequence + 1 ∧
          head.key.sequence ≤ maxSequence ∧ head.ordinal = previous.ordinal := by
    obtain ⟨newHead, history, fresh⟩ := append_preserves_history appended
    obtain ⟨_, _, _, ordinal, seq, bound⟩ := advance_preserves_identity advanced
    exact ⟨head, bytes, target, newHead, history, fresh, by rw [current]; exact ⟨seq, bound, ordinal⟩⟩
  cases mutation with
  | create ordinal bytes =>
    cases current : (old.workflows id).head with
    | some previous => simp [stageChange, current] at ok
    | none =>
      simp only [stageChange, current, Option.isSome_none, Bool.false_eq_true,
        ↓reduceIte] at ok
      obtain ⟨newHead, history, fresh⟩ := append_preserves_history ok
      exact ⟨_, _, _, newHead, history, fresh, rfl⟩
  | update expected bytes =>
    cases current : (old.workflows id).head with
    | none => simp [stageChange, current] at ok
    | some previous =>
      cases live : previous.live
      · simp [stageChange, current, live] at ok
      · cases advanced : advance previous expected true with
        | none => simp [stageChange, current, live, advanced] at ok
        | some head =>
          simp [stageChange, current, live, advanced] at ok
          simpa only [current] using existing previous head true expected advanced current _ _ ok
  | restore expected target =>
    cases current : (old.workflows id).head with
    | none => simp [stageChange, current] at ok
    | some previous =>
      cases advanced : advance previous expected true with
      | none => simp [stageChange, current, advanced] at ok
      | some head =>
        cases restored : restoreBytes previous (retainedContent (old.workflows id)) target with
        | none => simp [stageChange, current, advanced, restored] at ok
        | some bytes =>
          simp [stageChange, current, advanced, restored] at ok
          simpa only [current] using existing previous head true expected advanced current _ _ ok
  | delete expected fenced =>
    cases current : (old.workflows id).head with
    | none => simp [stageChange, current] at ok
    | some previous =>
      by_cases allowed : previous.live = true ∧ fenced = true
      · cases advanced : advance previous expected false with
        | none => simp [stageChange, current, advanced] at ok
        | some head =>
          simp [stageChange, current, allowed, advanced] at ok
          simpa only [current] using existing previous head false expected advanced current _ _ ok
      · simp [stageChange, current, allowed] at ok

theorem publication_preserves_history_and_reservations (old : Store CatalogRows)
    (changes : List Change) (principal request fingerprint : Nat) (cut : Cut) (id : Nat) :
    let before := old.rows.workflows id
    let after := (applyBatch old changes principal request fingerprint cut).rows.workflows id
    (∀ row ∈ before.history, row ∈ after.history) ∧
      (∀ ordinal, before.reservation = some ordinal → after.reservation = some ordinal) := by
  dsimp only
  rcases batch_publication old changes principal request fingerprint cut with unchanged | success
  · rw [unchanged]
    exact ⟨fun _ held => held, fun _ held => held⟩
  rcases success.2.2.2.2 id with unchanged | ⟨change, _, rfl, staged⟩
  · rw [unchanged]
    exact ⟨fun _ held => held, fun _ held => held⟩
  obtain ⟨head, _, _, headEq, history, _, sequence⟩ := stage_appends_revision staged
  refine ⟨fun row held => by rw [history]; exact List.mem_cons_of_mem _ held, ?_⟩
  intro ordinal held
  rw [WorkflowRows.reservation, headEq]
  cases previous : (old.rows.workflows change.workflow).head with
  | none => simp [WorkflowRows.reservation, previous] at held
  | some prior =>
    simp [WorkflowRows.reservation, previous] at held
    rw [previous] at sequence
    simp [sequence.2.2, held]

theorem staged_restore_uses_retained_snapshot (rows : CatalogRows) (id : Nat)
    (expected target : Key) (next : WorkflowRows)
    (ok : stageChange rows ⟨id, .restore expected target⟩ = some next) :
    ∃ previous head bytes,
      (rows.workflows id).head = some previous ∧
      advance previous expected true = some head ∧
      (∃ row ∈ retainedContent (rows.workflows id), row.key = target ∧ row.bytes = bytes) ∧
      next.history = ⟨head.key, some bytes, some target⟩ :: (rows.workflows id).history := by
  cases current : (rows.workflows id).head with
  | none => simp [stageChange, current] at ok
  | some previous =>
    cases advanced : advance previous expected true with
    | none => simp [stageChange, current, advanced] at ok
    | some head =>
      cases restored : restoreBytes previous (retainedContent (rows.workflows id)) target with
      | none => simp [stageChange, current, advanced, restored] at ok
      | some bytes =>
        simp [stageChange, current, advanced, restored] at ok
        exact ⟨previous, head, bytes, rfl, advanced,
          (restore_uses_retained_content restored).2.2, (append_preserves_history ok).2.1⟩

theorem precommit_cut_preserves_store (old : Store CatalogRows) (changes : List Change)
    (principal request fingerprint : Nat) :
    applyBatch old changes principal request fingerprint .beforeCommit = old := by
  unfold applyBatch
  split
  next =>
    split
    next => split <;> rfl
    next => rfl
  next => rfl
  next => rfl

theorem winning_update_blocks_stale_batch (old : Store CatalogRows)
    (id : Nat) (previous head : Head) (expected : Key) (firstBytes secondBytes : List UInt8)
    (current : (old.rows.workflows id).head = some previous)
    (live : previous.live = true)
    (advanced : advance previous expected true = some head)
    (freshKey : ∀ row ∈ (old.rows.workflows id).history, row.key ≠ head.key)
    (principal firstRequest secondRequest fingerprint secondFingerprint : Nat)
    (fresh : requestDecision old.receipts principal firstRequest fingerprint = .fresh)
    (space : old.highWater < maxSequence)
    (changes : List Change) (member : ⟨id, .update expected secondBytes⟩ ∈ changes)
    (cut : Cut) :
    let won := applyBatch old [⟨id, .update expected firstBytes⟩]
      principal firstRequest fingerprint .committed
    won.highWater = old.highWater + 1 ∧ (won.rows.workflows id).head = some head ∧
      applyBatch won changes principal secondRequest secondFingerprint cut = won := by
  have staged : stageChange old.rows ⟨id, .update expected firstBytes⟩ =
      some ⟨some head, ⟨head.key, some firstBytes, none⟩ :: (old.rows.workflows id).history⟩ := by
    simp [stageChange, current, live, advanced, appendRevision]
    exact freshKey
  have stale : expected ≠ head.key := by
    obtain ⟨matched, _, _, _, seq, _⟩ := advance_preserves_identity advanced
    intro same
    have seqEq := congrArg Key.sequence (matched.symm.trans same)
    omega
  dsimp only
  have published : ((applyBatch old [⟨id, .update expected firstBytes⟩]
      principal firstRequest fingerprint .committed).rows.workflows id).head = some head := by
    simp [applyBatch, fresh, space, stageBatch, staged, recover]
  refine ⟨?_, published, ?_⟩
  · simp [applyBatch, fresh, space, stageBatch, staged, recover]
  · exact stale_update_preserves_store _ changes id expected secondBytes member head published
      stale principal secondRequest secondFingerprint cut

theorem committed_batch_replays (old : Store CatalogRows) (changes retry : List Change)
    (staged : CatalogRows) (principal request fingerprint : Nat) (cut : Cut)
    (fresh : requestDecision old.receipts principal request fingerprint = .fresh)
    (space : old.highWater < maxSequence) (valid : stageBatch old.rows changes = some staged) :
    let won := applyBatch old changes principal request fingerprint .committed
    requestDecision won.receipts principal request fingerprint = .replay (old.highWater + 1) ∧
      applyBatch won retry principal request fingerprint cut = won := by
  have committed : applyBatch old changes principal request fingerprint .committed =
      recover old staged principal request fingerprint .committed := by
    simp [applyBatch, fresh, space, valid]
  rw [committed]
  exact ⟨lost_reply_replays_original_commit old staged principal request fingerprint,
    replay_keeps_published_state _ retry principal request fingerprint cut
      (lost_reply_replays_original_commit old staged principal request fingerprint)⟩

structure Leaf where
  regular : Bool
  localFilesystem : Bool

def readyToRead (leaf : Leaf) : Bool := leaf.regular && leaf.localFilesystem

def importBatch (old : Store CatalogRows) (leaves : List Leaf)
    (changes : List Change) (principal request fingerprint : Nat) (cut : Cut) : Store CatalogRows :=
  if leaves.all readyToRead then applyBatch old changes principal request fingerprint cut
  else old

theorem rejected_leaf_prevents_batch_publication (old : Store CatalogRows)
    (leaves : List Leaf) (leaf : Leaf) (member : leaf ∈ leaves)
    (rejected : readyToRead leaf = false) (changes : List Change)
    (principal request fingerprint : Nat) (cut : Cut) :
    importBatch old leaves changes principal request fingerprint cut = old := by
  have blocked : leaves.all readyToRead ≠ true := by
    intro allowed
    have accepted := List.all_eq_true.mp allowed leaf member
    simp [rejected] at accepted
  simp [importBatch, blocked]

-- Validated immutable content. A bundle body includes its root. Publication
-- coordinates belong to the enclosing revision and are not cursor content.
inductive SnapshotContent where
  | legacy (root : List UInt8)
  | bundle (root body : List UInt8)
  deriving DecidableEq

structure BoundContent where
  sequence : Nat
  commit : Nat
  content : SnapshotContent

def cursorAgrees (head selected : BoundContent) : Prop :=
  head.content = selected.content

theorem restore_preserves_cursor_content (selected : BoundContent) (sequence commit : Nat) :
    cursorAgrees ⟨sequence, commit, selected.content⟩ selected := rfl

theorem identical_root_cannot_hide_asset_change (hseq hcommit sseq scommit : Nat)
    (root first second : List UInt8) (different : first ≠ second) :
    ¬ cursorAgrees ⟨hseq, hcommit, .bundle root first⟩ ⟨sseq, scommit, .bundle root second⟩ := by
  intro same
  exact different (SnapshotContent.bundle.inj same).2

theorem identical_root_cannot_hide_format_change (hseq hcommit sseq scommit : Nat)
    (root body : List UInt8) :
    ¬ cursorAgrees ⟨hseq, hcommit, .legacy root⟩ ⟨sseq, scommit, .bundle root body⟩ := by
  intro same
  cases same

end Catalog
