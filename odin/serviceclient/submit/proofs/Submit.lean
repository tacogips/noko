/-!
One invocation owns a single launch socket. These transition proofs assume
the native adapter supplies the observations under the documented lock and
uses one monotone clock. They do not prove transport, filesystem or parsing.
-/
namespace Submit

structure Authority where
  peer : Bool
  saved : Bool
  current : Bool
  human : Bool
  managed : Bool
  stopped : Bool
  now : Nat
  deadline : Nat

def live (a : Authority) : Prop := a.stopped = false ∧ a.now < a.deadline

def allowed (a : Authority) : Prop :=
  live a ∧ (a.saved = true → a.current = true ∧ a.human = true ∧ a.managed = true)

instance (a : Authority) : Decidable (live a) := by unfold live; infer_instance
instance (a : Authority) : Decidable (allowed a) := by unfold allowed; infer_instance

inductive Attempt where
  | unsent
  | sent
  | replied
  | published
  | closed
  deriving DecidableEq

def firstWrite (s : Attempt) (a : Authority) (wrote : Bool) : Attempt :=
  if s = .unsent ∧ allowed a ∧ a.peer = true ∧ wrote = true then .sent else s

def receive (s : Attempt) (matching : Bool) : Attempt :=
  if s = .sent ∧ matching = true then .replied else .closed

def publish (s : Attempt) (a : Authority) : Attempt :=
  if s = .replied ∧ allowed a then .published else .closed

theorem write_requires_authority (a : Authority) (wrote : Bool)
    (h : firstWrite .unsent a wrote = .sent) :
    allowed a ∧ a.peer = true ∧ wrote = true := by
  simpa [firstWrite] using h

theorem spent_cannot_write_again (s : Attempt) (a : Authority) (wrote : Bool)
    (h : s ≠ .unsent) : firstWrite s a wrote = s := by
  simp [firstWrite, h]

theorem receive_does_not_reopen (s : Attempt) (matching : Bool) :
    receive s matching ≠ .unsent := by
  unfold receive
  split <;> decide

theorem publication_requires_reply (s : Attempt) (a : Authority)
    (h : publish s a = .published) : s = .replied ∧ allowed a := by
  simpa [publish] using h

theorem saved_publication_needs_both_grants (s : Attempt) (a : Authority)
    (saved : a.saved = true) (h : publish s a = .published) :
    a.current = true ∧ a.human = true ∧ a.managed = true :=
  (publication_requires_reply s a h).2.2 saved

theorem deadline_never_reopens (a b : Authority) (same : b.deadline = a.deadline)
    (monotone : a.now ≤ b.now) (expired : a.deadline ≤ a.now) : ¬ allowed b := by
  intro h
  exact Nat.not_lt_of_ge (same ▸ Nat.le_trans expired monotone) h.1.2
end Submit
