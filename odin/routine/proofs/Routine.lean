/-
Lifecycle theorem of the local routine registry.

The definitions restate the lifecycle part of `routine.decide`. The Quint
replay ties the Odin decision to an independent model. This file proves the
selected invariant over every finite history.

Atomic storage, truthful catalog approval and truthful launch grants are native
assumptions. They are not proved here.
-/
namespace RoutineProof

inductive Status where
  | active
  | disabled
  | completed
  deriving DecidableEq

inductive Action where
  | setStatus (next : Status)
  | setOverlap (policy cap : Nat)
  | complete (note : Option Nat)
  | delete

structure Routine where
  status : Status
  policy : Nat
  cap : Nat
  note : Option Nat
  completedAt : Nat
  updated : Nat
  revision : Nat
  deleted : Bool

structure Input where
  expected : Nat
  now : Nat
  approved : Bool
  action : Action

/-- The checked revision bound, the largest signed 64 bit value. -/
def bound : Nat := 9223372036854775807

def edit (r : Routine) (now : Nat) : Action → Bool → Option Routine
  | .setStatus next, approved =>
      if r.status = .completed ∨ next = .completed ∨ next = r.status then none
      else if next = .active ∧ approved = false then none
      else some { r with status := next }
  | .setOverlap policy cap, _ =>
      if r.status = .completed ∨ (policy = r.policy ∧ cap = r.cap) then none
      else some { r with policy := policy, cap := cap }
  | .complete note, _ =>
      if r.status = .completed then none
      else some { r with status := .completed, completedAt := now, note := note }
  | .delete, _ => some { r with deleted := true }

def transition (r : Routine) (i : Input) : Option Routine :=
  if r.deleted = true ∨ i.expected ≠ r.revision ∨ bound ≤ r.revision ∨ i.now < r.updated then none
  else (edit r i.now i.action i.approved).map
    fun m => { m with updated := i.now, revision := r.revision + 1 }

/-- A refusal keeps the stored record. -/
def step (r : Routine) (i : Input) : Routine :=
  (transition r i).getD r

/-- A stored receipt answers without applying the command again. -/
def deliver (r : Routine) (hasReceipt : Bool) (i : Input) : Routine :=
  if hasReceipt then r else step r i

def run : Routine → List Input → Routine
  | r, [] => r
  | r, i :: rest => run (step r i) rest

theorem accepted {r n : Routine} {i : Input} (h : transition r i = some n) :
    ∃ m, edit r i.now i.action i.approved = some m ∧ r.deleted = false ∧
      i.expected = r.revision ∧ r.revision < bound ∧
      n = { m with updated := i.now, revision := r.revision + 1 } := by
  unfold transition at h
  split at h
  · exact absurd h (by simp)
  · next guard =>
    have hd : r.deleted = false := by
      cases hx : r.deleted
      · rfl
      · exact absurd (Or.inl hx) guard
    have he : i.expected = r.revision :=
      Decidable.byContradiction fun ne => guard (Or.inr (Or.inl ne))
    have hb : r.revision < bound :=
      Nat.lt_of_not_le fun le => guard (Or.inr (Or.inr (Or.inl le)))
    cases hm : edit r i.now i.action i.approved with
    | none => simp [hm] at h
    | some m =>
      simp [hm] at h
      exact ⟨m, rfl, hd, he, hb, h.symm⟩

theorem edit_frozen {r m : Routine} {now : Nat} {a : Action} {ok : Bool}
    (h : r.status = .completed) (he : edit r now a ok = some m) :
    m.status = .completed ∧ m.completedAt = r.completedAt ∧ m.note = r.note := by
  cases a with
  | setStatus next => simp [edit, h] at he
  | setOverlap policy cap => simp [edit, h] at he
  | complete note => simp [edit, h] at he
  | delete =>
    simp only [edit, Option.some.injEq] at he
    subst he
    exact ⟨h, rfl, rfl⟩

theorem refusal_unchanged {r : Routine} {i : Input} (h : transition r i = none) :
    step r i = r := by
  simp [step, h]

theorem replay_unchanged (r : Routine) (i : Input) : deliver r true i = r := rfl

theorem accepted_advances_once {r n : Routine} {i : Input} (h : transition r i = some n) :
    (step r i).revision = r.revision + 1 ∧ (step r i).revision ≤ bound ∧ r.deleted = false := by
  obtain ⟨m, _, hd, _, hb, hn⟩ := accepted h
  have hs : step r i = n := by simp [step, h]
  rw [hs, hn]
  exact ⟨rfl, hb, hd⟩

theorem completed_frozen_step (r : Routine) (i : Input) (h : r.status = .completed) :
    (step r i).status = .completed ∧ (step r i).completedAt = r.completedAt ∧
      (step r i).note = r.note := by
  cases ht : transition r i with
  | none =>
    rw [refusal_unchanged ht]
    exact ⟨h, rfl, rfl⟩
  | some n =>
    obtain ⟨m, hm, _, _, _, hn⟩ := accepted ht
    have hs : step r i = n := by simp [step, ht]
    rw [hs, hn]
    have frozen := edit_frozen h hm
    exact frozen

/-- Completion fixes the time and note on every later history, delete included. -/
theorem completed_frozen (history : List Input) :
    ∀ r : Routine, r.status = .completed →
      (run r history).status = .completed ∧ (run r history).completedAt = r.completedAt ∧
        (run r history).note = r.note := by
  induction history with
  | nil => intro r h; exact ⟨h, rfl, rfl⟩
  | cons i rest ih =>
    intro r h
    have s := completed_frozen_step r i h
    have t := ih (step r i) s.1
    exact ⟨t.1, t.2.1.trans s.2.1, t.2.2.trans s.2.2⟩

theorem tombstone_step (r : Routine) (i : Input) (h : r.deleted = true) : step r i = r := by
  simp [step, transition, h]

/-- A tombstone never revives and never changes. -/
theorem tombstone_final (history : List Input) :
    ∀ r : Routine, r.deleted = true → run r history = r := by
  induction history with
  | nil => intro r _; rfl
  | cons i rest ih =>
    intro r h
    show run (step r i) rest = r
    rw [tombstone_step r i h]
    exact ih r h

theorem revision_step (r : Routine) (i : Input) (h : r.revision ≤ bound) :
    (step r i).revision ≤ bound ∧ r.revision ≤ (step r i).revision := by
  cases ht : transition r i with
  | none =>
    rw [refusal_unchanged ht]
    exact ⟨h, Nat.le_refl _⟩
  | some n =>
    have a := accepted_advances_once ht
    exact ⟨a.2.1, by rw [a.1]; exact Nat.le_succ _⟩

/-- Revisions never move backwards or pass the checked bound. -/
theorem revision_bounded (history : List Input) :
    ∀ r : Routine, r.revision ≤ bound →
      (run r history).revision ≤ bound ∧ r.revision ≤ (run r history).revision := by
  induction history with
  | nil => intro r h; exact ⟨h, Nat.le_refl _⟩
  | cons i rest ih =>
    intro r h
    have s := revision_step r i h
    have t := ih (step r i) s.1
    exact ⟨t.1, Nat.le_trans s.2 t.2⟩

/-! Admission of one write on an existing row. The definitions restate
`routine.admit`, `routine.visible` and `routine.commit_allowed`. Token checking,
HTTP and SQLite are not modelled. -/

inductive Scope where
  | none
  | read
  | operate
  | admin
  deriving DecidableEq

def Scope.rank : Scope → Nat
  | .none => 0
  | .read => 1
  | .operate => 2
  | .admin => 3

inductive Admission where
  | allow
  | unauthenticated
  | scopeInsufficient
  | grantMismatch
  deriving DecidableEq

def admit (authenticated : Bool) (held need : Scope) (granted : Bool) : Admission :=
  if authenticated = false then .unauthenticated
  else if need = .none ∨ held.rank < need.rank then .scopeInsufficient
  else if granted = true then .allow
  else .grantMismatch

def visible (rowOwner actor : String) (admin : Bool) : Bool :=
  actor != "" && (admin || rowOwner == actor)

def commitAllowed (changed : Nat) (receiptStored : Bool) : Bool :=
  changed == 1 && receiptStored

/-- One row with the receipts keyed by caller and request ID. -/
structure Stored where
  owner : String
  row : Routine
  receipts : List (String × Nat)

structure Call where
  authenticated : Bool
  held : Scope
  granted : Bool
  actor : String
  request : Nat
  receiptStored : Bool
  input : Input

def serve (s : Stored) (c : Call) : Stored :=
  if admit c.authenticated c.held .operate c.granted = .allow ∧
      visible s.owner c.actor (decide (c.held = .admin)) = true ∧
      (c.actor, c.request) ∉ s.receipts then
    match transition s.row c.input with
    | some n =>
        if commitAllowed 1 c.receiptStored then
          { s with row := n, receipts := (c.actor, c.request) :: s.receipts }
        else s
    | Option.none => s
  else s

def serveAll : Stored → List Call → Stored
  | s, [] => s
  | s, c :: rest => serveAll (serve s c) rest

theorem admitted_requires {authenticated granted : Bool} {held need : Scope}
    (h : admit authenticated held need granted = .allow) :
    authenticated = true ∧ need ≠ .none ∧ need.rank ≤ held.rank ∧ granted = true := by
  unfold admit at h
  split at h
  · cases h
  · next known =>
    split at h
    · cases h
    · next enough =>
      split at h
      · next matched =>
        exact ⟨by simpa using known, fun e => enough (Or.inl e),
          Nat.le_of_not_lt (fun l => enough (Or.inr l)), matched⟩
      · cases h

theorem visible_requires {rowOwner actor : String} {admin : Bool}
    (h : visible rowOwner actor admin = true) :
    actor ≠ "" ∧ (admin = true ∨ rowOwner = actor) := by
  simp [visible] at h
  exact h

theorem commit_exactly_one (changed : Nat) (receiptStored : Bool) :
    commitAllowed changed receiptStored = true ↔ changed = 1 ∧ receiptStored = true := by
  simp [commitAllowed]

theorem denied_unchanged (s : Stored) (c : Call)
    (h : admit c.authenticated c.held .operate c.granted ≠ .allow) : serve s c = s := by
  unfold serve
  split
  · next g => exact absurd g.1 h
  · rfl

theorem foreign_unchanged (s : Stored) (c : Call)
    (h : visible s.owner c.actor (decide (c.held = .admin)) = false) : serve s c = s := by
  unfold serve
  split
  · next g => exact absurd g.2.1 (by simp [h])
  · rfl

theorem receipted_unchanged (s : Stored) (c : Call)
    (h : (c.actor, c.request) ∈ s.receipts) : serve s c = s := by
  unfold serve
  split
  · next g => exact absurd h g.2.2
  · rfl

theorem failed_receipt_unchanged (s : Stored) (c : Call)
    (h : c.receiptStored = false) : serve s c = s := by
  unfold serve
  split
  · split
    · simp [commitAllowed, h]
    · rfl
  · rfl

/-- No write moves ownership, an admin write included. -/
theorem serve_keeps_owner (s : Stored) (c : Call) : (serve s c).owner = s.owner := by
  unfold serve
  split
  · split
    · split <;> rfl
    · rfl
  · rfl

/-- A changed row or receipt set was admitted, visible and not yet receipted. -/
theorem change_requires_admission (s : Stored) (c : Call) (h : serve s c ≠ s) :
    admit c.authenticated c.held .operate c.granted = .allow ∧
      visible s.owner c.actor (decide (c.held = .admin)) = true ∧
      (c.actor, c.request) ∉ s.receipts := by
  unfold serve at h
  split at h
  · next g => exact g
  · exact absurd rfl h

/-- No history of other non admin callers changes the row or its receipts. -/
theorem foreign_history_unchanged (calls : List Call) :
    ∀ s : Stored, (∀ c ∈ calls, c.actor ≠ s.owner ∧ c.held ≠ .admin) → serveAll s calls = s := by
  induction calls with
  | nil => intro s _; rfl
  | cons c rest ih =>
    intro s h
    have hc := h c (by simp)
    have other : (s.owner == c.actor) = false := beq_eq_false_iff_ne.mpr (fun e => hc.1 e.symm)
    have plain : decide (c.held = .admin) = false := decide_eq_false hc.2
    have hidden : visible s.owner c.actor (decide (c.held = .admin)) = false := by
      simp [visible, other, plain]
    show serveAll (serve s c) rest = s
    rw [foreign_unchanged s c hidden]
    exact ih s (fun d hd => h d (by simp [hd]))

end RoutineProof

namespace BoundCompletion

structure Key where
  project : Nat
  owner : Nat
  routine : Nat
  revision : Nat
  request : Nat
  workflow : Nat
  sequence : Nat
  deriving DecidableEq, Repr

structure Grant where
  key : Key
  generation : Nat
  deriving DecidableEq, Repr

structure Completion where
  grant : Grant
  time : Nat
  note : Option Nat
  deriving DecidableEq, Repr

structure State where
  grant : Option Grant := none
  lastGeneration : Nat := 0
  receipt : Option Completion := none
  right : Option Completion := none
  commits : Nat := 0
  attempts : Nat := 0
  head : Nat := 1
  workflow : Nat := 1
  active : Bool := true

inductive Event where
  | issue (g : Grant)
  | revoke
  | cancel
  | complete (requested : Grant) (time : Nat) (note : Option Nat) (receiptStored : Bool)
  | replay
  | crash
  | setHead (workflow sequence : Nat) (active : Bool)
  | toggle (catalogCommit : Bool)

def canComplete (target : Key) (desire : Bool) (s : State) (g : Grant) (stored : Bool) : Prop :=
  desire = true ∧ g.key = target ∧ s.grant = some g ∧ s.receipt = none ∧ stored = true

instance (target : Key) (desire : Bool) (s : State) (g : Grant) (stored : Bool) :
    Decidable (canComplete target desire s g stored) := by unfold canComplete; infer_instance

def canToggle (s : State) (c : Completion) : Prop :=
  s.right = some c ∧ s.grant = some c.grant ∧ s.workflow = c.grant.key.workflow ∧
    s.head = c.grant.key.sequence ∧ s.active = true

instance (s : State) (c : Completion) : Decidable (canToggle s c) := by
  unfold canToggle; infer_instance

def step (target : Key) (desire : Bool) (s : State) : Event → State
  | .issue g =>
    if g.generation > s.lastGeneration then {s with grant := some g, lastGeneration := g.generation} else s
  | .revoke => {s with grant := none}
  | .cancel => {s with grant := none, right := none}
  | .complete g t n stored =>
    if canComplete target desire s g stored then
      let c : Completion := ⟨g, t, n⟩
      {s with receipt := some c, right := some c, commits := s.commits + 1}
    else s
  | .replay => s
  | .crash => {s with right := none}
  | .setHead w seq a => {s with workflow := w, head := seq, active := a}
  | .toggle commit =>
    match s.right with
    | none => s
    | some c =>
      if canToggle s c then
        {s with grant := none, right := none, attempts := s.attempts + 1, active := if commit then false else s.active}
      else {s with right := none}

def history (target : Key) (desire : Bool) (events : List Event) : State :=
  events.foldl (step target desire) {}

def Safe (target : Key) (s : State) : Prop :=
  (s.receipt = none → s.commits = 0 ∧ s.attempts = 0) ∧
  (∀ c, s.receipt = some c → s.commits = 1 ∧ c.grant.key = target) ∧
  (∀ c, s.right = some c → s.receipt = some c ∧ s.attempts = 0) ∧ s.attempts ≤ 1

theorem safe_empty (target : Key) : Safe target {} := by simp [Safe]

theorem safe_edge (target : Key) (desire : Bool) (s : State) (e : Event) (hs : Safe target s) :
    Safe target (step target desire s e) := by
  cases e with
  | complete g t n stored =>
    simp only [step]
    split
    · rename_i h
      have counts := hs.1 h.2.2.2.1
      simp [Safe, counts, h.2.1]
    · exact hs
  | toggle commit =>
    cases h : s.right with
    | none => simpa [step, h] using hs
    | some c =>
      have right := hs.2.2.1 c h
      have receipt : s.receipt ≠ none := by rw [right.1]; simp
      simp only [step, h]
      split
      · simpa [Safe, receipt, right.2] using hs.2.1
      · simpa [Safe, receipt] using ⟨hs.2.1, hs.2.2.2⟩
  | issue g => simp only [step]; split <;> exact hs
  | revoke | replay | setHead => exact hs
  | crash | cancel => simpa [step, Safe] using ⟨hs.1, hs.2.1, hs.2.2.2⟩

theorem safe_history (target : Key) (desire : Bool) (events : List Event) :
    Safe target (history target desire events) := by
  have preserve (s : State) (h : Safe target s) (es : List Event) :
      Safe target (es.foldl (step target desire) s) := by
    induction es generalizing s with
    | nil => exact h
    | cons e rest ih => exact ih _ (safe_edge target desire s e h)
  exact preserve _ (safe_empty target) events

theorem denied_preserves_stores (target : Key) (desire : Bool) (s : State) (g : Grant)
    (time : Nat) (note : Option Nat) (stored : Bool) (deny : ¬canComplete target desire s g stored) :
    step target desire s (.complete g time note stored) = s := by simp [step, deny]

theorem attempts_require_unique_matching_commit (target : Key) (desire : Bool) (events : List Event)
    (commit : Bool) (inc : (step target desire (history target desire events) (.toggle commit)).attempts >
      (history target desire events).attempts) :
    let s := history target desire events
    ∃ c, s.receipt = some c ∧ s.commits = 1 ∧ c.grant.key = target ∧ canToggle s c := by
  let s := history target desire events
  have safe := safe_history target desire events
  change (step target desire s (.toggle commit)).attempts > s.attempts at inc
  cases h : s.right with
  | none => simp [step, h] at inc
  | some c =>
    by_cases g : canToggle s c
    · have receipt := (safe.2.2.1 c h).1
      have found := safe.2.1 c receipt
      exact ⟨c, receipt, found.1, found.2, g⟩
    · simp [step, h, g] at inc

theorem attempt_at_most_once (target : Key) (desire : Bool) (events : List Event) :
    (history target desire events).attempts ≤ 1 := (safe_history target desire events).2.2.2

theorem durable_completion (target : Key) (desire : Bool) (s : State) (c : Completion)
    (h : s.receipt = some c) (e : Event) : (step target desire s e).receipt = some c := by
  cases e with
  | complete => simp [step, canComplete, h]
  | toggle =>
    cases q : s.right with
    | none => simpa [step, q] using h
    | some d => simp only [step, q]; split <;> exact h
  | issue g => simp only [step]; split <;> exact h
  | revoke | cancel | replay | crash | setHead => exact h

theorem completion_survives_history (target : Key) (desire : Bool) (events : List Event) (s : State)
    (c : Completion) (h : s.receipt = some c) :
    (events.foldl (step target desire) s).receipt = some c := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih _ (durable_completion target desire s c h e)

theorem revoked_grant_blocks_effect (target : Key) (desire : Bool) (s : State) (commit : Bool) :
    let revoked := step target desire s .revoke
    let after := step target desire revoked (.toggle commit)
    after.receipt = s.receipt ∧ after.active = s.active ∧ after.attempts = s.attempts := by
  cases h : s.right <;> simp [step, h, canToggle]

theorem crash_replay_cannot_arm (target : Key) (desire : Bool) (s : State) (c : Completion)
    (h : s.receipt = some c) (t : Nat) (n : Option Nat) (stored : Bool) :
    let restarted := step target desire (step target desire s .crash) .replay
    (step target desire restarted (.complete c.grant t n stored)).right = none := by
  simp [step, canComplete, h]

theorem changed_only_matching_active_head (target : Key) (desire : Bool) (s : State)
    (change : s.active = true ∧ (step target desire s (.toggle true)).active = false) :
    ∃ c, canToggle s c := by
  cases h : s.right with
  | none => simp [step, h, change.1] at change
  | some c =>
    by_cases g : canToggle s c
    · exact ⟨c, g⟩
    · simp [step, h, g, change.1] at change

theorem stale_grant_cannot_be_reissued (target : Key) (desire : Bool) (s : State)
    (g : Grant) (h : g.generation ≤ s.lastGeneration) :
    (step target desire (step target desire s .revoke) (.issue g)).grant = none := by
  simp [step, Nat.not_lt.mpr h]

def witness : Key := ⟨1, 1, 1, 1, 1, 1, 1⟩
def witnessGrant : Grant := ⟨witness, 1⟩

theorem success_reachable :
    let final := history witness true [.issue witnessGrant, .complete witnessGrant 2 (some 3) true, .toggle true]
    final.active = false ∧ final.attempts = 1 ∧ final.receipt = some ⟨witnessGrant, 2, some 3⟩ := by decide

end BoundCompletion
