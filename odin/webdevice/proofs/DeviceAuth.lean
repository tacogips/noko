/-!
Device authorization decisions (docs/migration/noko-legacy-web-auth-device.md).

The model keeps the comparisons of `odin/webdevice`: a device is live when
`now < expires`, only pending and authorized devices are open, and a poll or a
cancel needs the bound secret digest. A digest stands for a secret. The proof
covers decision logic only. It does not cover SHA-256, the store, the clock,
entropy or transport.
-/

namespace DeviceAuth

inductive Status where
  | pending
  | authorized
  | consumed
  | cancelled
deriving DecidableEq

inductive Poll where
  | pending
  | authorized
  | expired
  | unauthorized
deriving DecidableEq

structure Record where
  status : Status
  digest : Nat
  expires : Nat
  revoked : Bool

def isOpen : Status → Bool
  | .pending => true
  | .authorized => true
  | .consumed => false
  | .cancelled => false

def admits (r : Record) (presented now : Nat) : Bool :=
  (presented == r.digest) && decide (now < r.expires) && isOpen r.status

def decidePoll (r : Record) (presented now : Nat) : Status × Poll :=
  if admits r presented now = false then (r.status, .expired)
  else if r.status = .pending then (.pending, .pending)
  else if r.revoked = true then (.consumed, .unauthorized)
  else (.consumed, .authorized)

def decideCancel (r : Record) (presented now : Nat) : Status × Bool :=
  if admits r presented now = true then (.cancelled, true) else (r.status, false)

def decideInfo (r : Record) (now : Nat) : Bool :=
  decide (r.status = .pending ∧ now < r.expires)

def decideApprove (r : Record) (now : Nat) (validUser : Bool) : Bool :=
  decideInfo r now && validUser

def decideStart (maxPending maxStarts active recent : Nat) : Bool :=
  decide (active < maxPending ∧ recent < maxStarts)

/-- A refused poll or cancel leaves the status as it was. -/
theorem refused_of_not_admits (r : Record) (presented now : Nat)
    (h : admits r presented now = false) :
    decidePoll r presented now = (r.status, .expired) ∧
      decideCancel r presented now = (r.status, false) := by
  constructor
  · simp [decidePoll, h]
  · simp [decideCancel, h]

/-- Secret binding. -/
theorem wrong_secret_refused (r : Record) (presented now : Nat) (h : presented ≠ r.digest) :
    decidePoll r presented now = (r.status, .expired) ∧
      decideCancel r presented now = (r.status, false) := by
  apply refused_of_not_admits
  simp [admits, h]

/-- Expiry dominance. Equality is expired. -/
theorem expiry_dominates (r : Record) (presented now : Nat) (h : r.expires ≤ now) :
    decideInfo r now = false ∧ (∀ valid, decideApprove r now valid = false) ∧
      decidePoll r presented now = (r.status, .expired) ∧
      decideCancel r presented now = (r.status, false) := by
  have late : ¬ now < r.expires := by omega
  have hidden : decideInfo r now = false := by simp [decideInfo, late]
  have refused : admits r presented now = false := by simp [admits, late]
  refine ⟨hidden, ?_, refused_of_not_admits r presented now refused⟩
  intro valid
  simp [decideApprove, hidden]

/-- Consumed and cancelled devices stay where they are. -/
theorem terminal_dominates (r : Record) (presented now : Nat) (h : isOpen r.status = false) :
    decideInfo r now = false ∧ (∀ valid, decideApprove r now valid = false) ∧
      decidePoll r presented now = (r.status, .expired) ∧
      decideCancel r presented now = (r.status, false) := by
  have closed : r.status ≠ .pending := by
    intro e
    rw [e] at h
    cases h
  have hidden : decideInfo r now = false := by simp [decideInfo, closed]
  have refused : admits r presented now = false := by simp [admits, h]
  refine ⟨hidden, ?_, refused_of_not_admits r presented now refused⟩
  intro valid
  simp [decideApprove, hidden]

/-- The bound secret of a live authorized device is answered and consumes it. -/
theorem authorized_poll_consumes (r : Record) (now : Nat) (hs : r.status = .authorized)
    (hl : now < r.expires) (hr : r.revoked = false) :
    decidePoll r r.digest now = (.consumed, .authorized) := by
  have ok : admits r r.digest now = true := by simp [admits, isOpen, hs, hl]
  simp [decidePoll, ok, hs, hr]

/-- One use. After an authorized answer every later poll is refused. -/
theorem one_use (r : Record) (presented now : Nat)
    (h : (decidePoll r presented now).2 = .authorized) (again later : Nat) :
    decidePoll { r with status := (decidePoll r presented now).1 } again later =
      (.consumed, .expired) := by
  have consumed : (decidePoll r presented now).1 = .consumed := by
    unfold decidePoll at h ⊢
    split at h
    · cases h
    · split at h
      · cases h
      · split at h
        · cases h
        · simp [*]
  rw [consumed]
  have refused : admits { r with status := .consumed } again later = false := by
    simp [admits, isOpen]
  exact (refused_of_not_admits _ _ _ refused).1

/-- After a successful cancel no poll succeeds. -/
theorem cancel_dominates (r : Record) (presented now : Nat)
    (h : (decideCancel r presented now).2 = true) (again later : Nat) :
    decidePoll { r with status := (decideCancel r presented now).1 } again later =
      (.cancelled, .expired) := by
  have cancelled : (decideCancel r presented now).1 = .cancelled := by
    unfold decideCancel at h ⊢
    split at h
    · simp [*]
    · cases h
  rw [cancelled]
  have refused : admits { r with status := .cancelled } again later = false := by
    simp [admits, isOpen]
  exact (refused_of_not_admits _ _ _ refused).1

/-- An admitted start keeps both bounds after it is counted. -/
theorem start_bounds (maxPending maxStarts active recent : Nat)
    (h : decideStart maxPending maxStarts active recent = true) :
    active + 1 ≤ maxPending ∧ recent + 1 ≤ maxStarts := by
  have both : active < maxPending ∧ recent < maxStarts := of_decide_eq_true h
  exact ⟨both.1, both.2⟩

end DeviceAuth
