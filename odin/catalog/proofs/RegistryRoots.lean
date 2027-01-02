import Std

-- The publication rule of the public workflow registry mutations. The order of
-- refusals follows catalog.registry_decide and catalog.decide.
namespace RegistryRoots

inductive Op where
  | register | update | delete
  deriving DecidableEq

inductive Outcome where
  | publish | forbidden | invalid | full | duplicate | missing | reserved | conflict | pinned
  deriving DecidableEq

structure Facts where
  op : Op
  principal : Bool
  author : Bool
  delete : Bool
  valid : Bool
  capacity : Bool
  present : Bool
  owned : Bool
  claimed : Bool
  current : Bool
  live : Bool
  fence : Bool

def transition (op : Op) (present owned claimed current live fence : Bool) : Outcome :=
  match op with
  | .register => if present then .duplicate else .publish
  | .update =>
    if !present then .missing else if !owned || claimed then .reserved
    else if !current then .conflict else if !live then .missing else .publish
  | .delete =>
    if !present then .missing else if !owned || claimed then .reserved
    else if !current then .conflict else if !live then .missing
    else if !fence then .pinned else .publish

def fresh (op : Op) (present owned claimed current live fence : Bool) : Bool :=
  match op with
  | .register => !present
  | .update => present && owned && !claimed && current && live
  | .delete => present && owned && !claimed && current && live && fence

def gate (op : Op) (principal author delete valid capacity : Bool) (next : Outcome) : Outcome :=
  if !principal || !author then .forbidden
  else if op == .delete && !delete then .forbidden
  else if !valid then .invalid
  else if !capacity then .full
  else next

def decideR (f : Facts) : Outcome :=
  gate f.op f.principal f.author f.delete f.valid f.capacity
    (transition f.op f.present f.owned f.claimed f.current f.live f.fence)

def admissible (f : Facts) : Bool :=
  f.principal && f.author && (f.op != .delete || f.delete) && f.valid && f.capacity &&
    fresh f.op f.present f.owned f.claimed f.current f.live f.fence

theorem transition_publish (op : Op) (present owned claimed current live fence : Bool) :
    (transition op present owned claimed current live fence == .publish) =
      fresh op present owned claimed current live fence := by
  cases op <;> cases present <;> cases owned <;> cases claimed <;> cases current <;>
    cases live <;> cases fence <;> rfl

theorem gate_publish (op : Op) (principal author delete valid capacity : Bool) (next : Outcome) :
    (gate op principal author delete valid capacity next == .publish) =
      (principal && author && (op != .delete || delete) && valid && capacity && (next == .publish)) := by
  cases op <;> cases principal <;> cases author <;> cases delete <;> cases valid <;>
    cases capacity <;> cases next <;> rfl

theorem publish_iff (f : Facts) : decideR f = .publish ↔ admissible f = true := by
  have same : (decideR f == .publish) = admissible f := by
    unfold decideR admissible
    rw [gate_publish, transition_publish]
  rw [← same]
  exact beq_iff_eq.symm

theorem publish_needs_authority (f : Facts) (ok : decideR f = .publish) :
    f.principal = true ∧ f.author = true ∧ f.valid = true ∧ f.capacity = true := by
  have facts := (publish_iff f).mp ok
  simp only [admissible, Bool.and_eq_true] at facts
  exact ⟨facts.1.1.1.1.1, facts.1.1.1.1.2, facts.1.1.2, facts.1.2⟩

theorem publish_needs_fresh_state (f : Facts) (ok : decideR f = .publish) :
    fresh f.op f.present f.owned f.claimed f.current f.live f.fence = true := by
  have facts := (publish_iff f).mp ok
  simp only [admissible, Bool.and_eq_true] at facts
  exact facts.2

theorem delete_needs_delete_grant (f : Facts) (ok : decideR f = .publish) (isDelete : f.op = .delete) :
    f.delete = true := by
  have facts := (publish_iff f).mp ok
  simp only [admissible, Bool.and_eq_true] at facts
  have grant := facts.1.1.1.2
  rw [isDelete] at grant
  exact grant

theorem stale_never_publishes (f : Facts) (stale : f.current = false) (fenced : f.op ≠ .register) :
    decideR f ≠ .publish := by
  intro ok
  have state := publish_needs_fresh_state f ok
  cases kind : f.op with
  | register => exact fenced kind
  | update => simp [fresh, kind, stale] at state
  | delete => simp [fresh, kind, stale] at state

structure Store where
  present : Bool
  live : Bool
  generation : Nat
  writes : Nat

def commit (s : Store) (f : Facts) : Store :=
  if decideR f = .publish then
    { present := true, live := f.op != .delete, generation := s.generation + 1, writes := s.writes + 1 }
  else s

theorem refusal_preserves_state (s : Store) (f : Facts) (refused : decideR f ≠ .publish) :
    commit s f = s := by
  unfold commit
  split
  next accepted => exact absurd accepted refused
  next => rfl

theorem publication_is_one_transition (s : Store) (f : Facts) (ok : decideR f = .publish) :
    (commit s f).writes = s.writes + 1 ∧ (commit s f).generation = s.generation + 1 := by
  unfold commit
  split
  next => exact ⟨rfl, rfl⟩
  next refused => exact absurd ok refused

def sample : Facts := ⟨.update, true, true, false, true, true, true, true, false, true, true, true⟩

theorem positive_update : decideR sample = .publish := by rfl

theorem negative_stale_update : decideR { sample with current := false } = .conflict := by rfl

end RegistryRoots
