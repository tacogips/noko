/-!
Ceremony consumption, subject admission, sign counter and session capacity of
passkey accounts (docs/migration/noko-legacy-web-auth-accounts.md).

The model keeps the comparisons of `odin/webauth/policy.odin`. A pending map
holds at most one ceremony per ID, so a taken ID is removed before expiry is
judged. The proof covers decision logic only. It does not cover signatures,
encodings, the clock, entropy or storage.
-/

namespace AccountAuth

structure Ceremony where
  id : Nat
  expiresAt : Nat

inductive TakeResult where
  | taken
  | expired
deriving DecidableEq

def lookup (pending : List Ceremony) (id : Nat) : Option Ceremony :=
  pending.find? (fun c => c.id == id)

def remove (pending : List Ceremony) (id : Nat) : List Ceremony :=
  pending.filter (fun c => c.id != id)

def takeCeremony (pending : List Ceremony) (id now : Nat) : TakeResult × List Ceremony :=
  match lookup pending id with
  | none => (.expired, pending)
  | some c => (if now < c.expiresAt then .taken else .expired, remove pending id)

theorem lookup_remove (pending : List Ceremony) (id : Nat) :
    lookup (remove pending id) id = none := by
  unfold lookup remove
  rw [List.find?_eq_none]
  intro c member
  have kept := (List.mem_filter.mp member).2
  simpa using kept

/-- After a present ID is taken it is absent, whatever the outcome was. -/
theorem take_removes (pending : List Ceremony) (id now : Nat) :
    lookup (takeCeremony pending id now).2 id = none := by
  unfold takeCeremony
  cases found : lookup pending id with
  | none => exact found
  | some c => exact lookup_remove pending id

theorem take_twice_expires (pending : List Ceremony) (id first second : Nat) :
    (takeCeremony (takeCeremony pending id first).2 id second).1 = TakeResult.expired := by
  have absent := take_removes pending id first
  generalize (takeCeremony pending id first).2 = rest at absent ⊢
  unfold takeCeremony
  rw [absent]

theorem expiry_boundary_refused (pending : List Ceremony) (id now : Nat) (c : Ceremony)
    (found : lookup pending id = some c) (late : c.expiresAt ≤ now) :
    (takeCeremony pending id now).1 = TakeResult.expired := by
  have notLive : ¬ now < c.expiresAt := Nat.not_lt.mpr late
  unfold takeCeremony
  rw [found]
  simp only [notLive, ite_false]

def subjectAdmit (userExists userEnabled credExists credRevoked : Bool) : Bool :=
  userExists && userEnabled && credExists && !credRevoked

theorem subject_admit_exact (userExists userEnabled credExists credRevoked : Bool) :
    subjectAdmit userExists userEnabled credExists credRevoked = true ↔
      userExists = true ∧ userEnabled = true ∧ credExists = true ∧ credRevoked = false := by
  cases userExists <;> cases userEnabled <;> cases credExists <;> cases credRevoked <;> decide

theorem revoked_credential_denied (userExists userEnabled credExists : Bool) :
    subjectAdmit userExists userEnabled credExists true = false := by
  cases userExists <;> cases userEnabled <;> cases credExists <;> decide

theorem disabled_user_denied (userExists credExists credRevoked : Bool) :
    subjectAdmit userExists false credExists credRevoked = false := by
  cases userExists <;> cases credExists <;> cases credRevoked <;> decide

def signCountAdmit (stored incoming : Nat) : Bool :=
  (stored == 0 && incoming == 0) || decide (stored < incoming)

theorem stalled_counter_refused (stored incoming : Nat)
    (used : stored ≠ 0 ∨ incoming ≠ 0) (stalled : incoming ≤ stored) :
    signCountAdmit stored incoming = false := by
  have notNewer : ¬ stored < incoming := Nat.not_lt.mpr stalled
  have notZero : (stored == 0 && incoming == 0) = false := by
    cases used with
    | inl h => simp [h]
    | inr h => simp [h]
  unfold signCountAdmit
  rw [notZero]
  simp [notNewer]

def sessionAdmit (active limit : Nat) : Bool := decide (active < limit)

/-- A refused admission leaves every active session, an admitted one adds one. -/
def admitSession (active : List Nat) (limit token : Nat) : List Nat :=
  if sessionAdmit active.length limit then token :: active else active

theorem capacity_keeps_sessions (active : List Nat) (limit token : Nat)
    (full : limit ≤ active.length) : admitSession active limit token = active := by
  have refused : sessionAdmit active.length limit = false := by
    unfold sessionAdmit
    exact decide_eq_false (Nat.not_lt.mpr full)
  unfold admitSession
  simp [refused]

theorem sessions_stay_bounded (active : List Nat) (limit token : Nat)
    (bounded : active.length ≤ limit) : (admitSession active limit token).length ≤ limit := by
  unfold admitSession sessionAdmit
  by_cases room : active.length < limit
  · rw [decide_eq_true room]
    exact room
  · rw [decide_eq_false room]
    exact bounded

#guard signCountAdmit 0 0
#guard signCountAdmit 1 2
#guard !signCountAdmit 2 2
#guard !subjectAdmit true true true true
#guard !sessionAdmit 1024 1024

end AccountAuth
