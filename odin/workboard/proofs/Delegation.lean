-- The live-claim rule of delegated leases. `Matches` is written independently
-- of the implementation. `publish` mirrors the fences that a successful worker
-- publication passes in odin/workboard/delegation.odin. Persistence, signature
-- verification, clocks and memory are native checks, not premises here.

structure Claim where
  scope : Nat
  owner : Nat
  name : Nat
  version : Nat
  attempt : Nat
  epoch : Nat
  deadline : Nat
  snapshot : Nat
deriving DecidableEq

structure Board where
  lease : Claim
  running : Bool

def Matches (b : Board) (c : Claim) (now : Nat) : Prop :=
  b.running = true ∧ c.scope = b.lease.scope ∧ c.owner = b.lease.owner ∧
  c.name = b.lease.name ∧ c.version = b.lease.version ∧
  c.attempt = b.lease.attempt ∧ c.epoch = b.lease.epoch ∧
  c.deadline = b.lease.deadline ∧ c.snapshot = b.lease.snapshot ∧
  now < b.lease.deadline

def publish (b : Board) (c : Claim) (now : Nat) : Board × Bool :=
  if b.running = true ∧ c = b.lease ∧ now < b.lease.deadline then
    ({ b with running := false }, true)
  else (b, false)

theorem publish_requires_match (b : Board) (c : Claim) (now : Nat)
    (h : (publish b c now).2 = true) : Matches b c now := by
  unfold publish at h
  split at h
  · rename_i g
    obtain ⟨running, same, live⟩ := g
    subst same
    exact ⟨running, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, live⟩
  · simp at h

theorem refusal_unchanged (b : Board) (c : Claim) (now : Nat)
    (h : (publish b c now).2 = false) : (publish b c now).1 = b := by
  unfold publish at h ⊢
  split at h
  · simp at h
  · rename_i g
    simp only [g, ↓reduceIte]

theorem publish_once (b : Board) (c d : Claim) (now later : Nat)
    (h : (publish b c now).2 = true) :
    (publish (publish b c now).1 d later).2 = false := by
  unfold publish at h ⊢
  split at h
  · rename_i g
    simp [g]
  · simp at h

def takeover (b : Board) (deadline : Nat) : Board :=
  { lease := { b.lease with epoch := b.lease.epoch + 1, attempt := b.lease.attempt + 1,
                            deadline := deadline },
    running := true }

theorem advanced_epoch_excludes_old_claim (b : Board) (deadline now : Nat) :
    (publish (takeover b deadline) b.lease now).2 = false := by
  have differs : b.lease ≠ (takeover b deadline).lease := by
    intro same
    have e := congrArg Claim.epoch same
    simp [takeover] at e
  unfold publish
  split
  · rename_i g
    exact absurd g.2.1 differs
  · rfl

def witness : Board :=
  { lease := { scope := 1, owner := 1, name := 1, version := 5, attempt := 1,
               epoch := 1, deadline := 160, snapshot := 9 },
    running := true }

-- An executable positive witness and the exclusive deadline.
example : (publish witness witness.lease 159).2 = true := by decide
example : (publish witness witness.lease 160).2 = false := by decide

#print axioms publish_requires_match
#print axioms advanced_epoch_excludes_old_claim
#print axioms publish_once
#print axioms refusal_unchanged
