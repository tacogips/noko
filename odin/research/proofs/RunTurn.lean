namespace Research.RunTurn

inductive State where
  | live | committed | cancelled | expired | failed
  deriving DecidableEq

structure Evidence where
  authorized : Bool
  generation : Nat
  projection : List UInt8
  citation : List UInt8
  deriving DecidableEq

structure Attempt where
  state : State
  registeredAt : Nat
  expiresAt : Nat
  evidence : Evidence

def liveAt (a : Attempt) (now : Nat) : Prop :=
  a.state = .live ∧ 0 < a.registeredAt ∧ a.registeredAt ≤ now ∧ now < a.expiresAt

inductive Publish (a : Attempt) (now : Nat) (observed : Evidence) (citations : List (List UInt8)) : State → Prop where
  | commit (live : liveAt a now) (authorized : observed.authorized = true)
      (generation : 0 < observed.generation) (same : observed = a.evidence)
      (key : observed.citation ≠ []) (cites : citations = [a.evidence.citation]) :
      Publish a now observed citations .committed

inductive Cancel (a : Attempt) (now : Nat) : State → Prop where
  | settle (live : liveAt a now) : Cancel a now .cancelled

theorem publicationUsesExactEvidence
    {a now observed citations state} (h : Publish a now observed citations state) :
    liveAt a now ∧ observed.authorized = true ∧ observed = a.evidence ∧
      citations = [a.evidence.citation] := by
  cases h with
  | commit live auth _ same _ cites => exact ⟨live, auth, same, cites⟩

theorem cancellationFencesPublication
    {a cancelAt now observed citations state final}
    (h : Cancel a cancelAt state) (p : Publish {a with state} now observed citations final) :
    False := by
  cases h
  have live := (publicationUsesExactEvidence p).1.1
  cases live

theorem publicationFencesCancellation
    {a now observed citations state cancelAt final}
    (p : Publish a now observed citations state) (h : Cancel {a with state} cancelAt final) :
    False := by
  cases p
  cases h with
  | settle live => cases live.1

structure History where
  retained : Bool
  removed : Bool
  receipts : List Nat

def remove (h : History) (receipt : Nat) : History :=
  if h.retained && !h.removed then { h with removed := true, receipts := h.receipts ++ [receipt] }
  else h

def create (h : History) : History :=
  if h.retained || h.removed then h else { h with retained := true }

theorem removalMonotonic (h : History) (r : Nat) (gone : h.removed = true) :
    (remove h r).removed = true := by
  simp [remove, gone]

theorem removedKeepsReceipts (h : History) (r : Nat) :
    ∃ rest, (remove h r).receipts = h.receipts ++ rest := by
  unfold remove
  split
  · exact ⟨[r], rfl⟩
  · exact ⟨[], by simp⟩

theorem removedCannotBeReused (h : History) (gone : h.removed = true) :
    create h = h := by
  simp [create, gone]

end Research.RunTurn
