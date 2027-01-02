-- Revocation monotonicity, bounded capacity and secret non-persistence of the
-- settings transitions in odin/websettings/decide.odin
-- (docs/migration/noko-legacy-web-settings.md, "Core invariants").
--
-- Keys keep their positions, as in the bounded production array. The hash is an
-- arbitrary function. This covers the pure decisions only, not SQLite,
-- filesystem locking or the SHA-256 implementation.

namespace Bound

def maxKeys : Nat := 64

inductive Activation where
  | provisional
  | active
  | revoked
  deriving DecidableEq

-- A persistent entry has no field that could hold a token.
structure Entry where
  id : Nat
  activation : Activation
  revokedAt : Option Nat
  digest : Nat
  deriving DecidableEq

structure Store where
  requireKey : Bool
  keys : List Entry

inductive Op where
  | issue (id token : Nat)
  | policy (requireKey : Bool)
  | revoke (id now : Nat)

def effective (e : Entry) : Activation :=
  if e.revokedAt.isSome || e.activation == .revoked then .revoked else e.activation

def revokeEntry (now : Nat) (e : Entry) : Entry :=
  match e.revokedAt with
  | some _ => e
  | none => { e with activation := .revoked, revokedAt := some now }

def revokeMatching (id now : Nat) (e : Entry) : Entry :=
  if e.id = id then revokeEntry now e else e

def step (hash : Nat → Nat) (s : Store) : Op → Store
  | .issue id token =>
    if s.keys.length < maxKeys then
      { s with keys := s.keys ++ [⟨id, .active, none, hash token⟩] }
    else s
  | .policy requireKey => { s with requireKey := requireKey }
  | .revoke id now => { s with keys := s.keys.map (revokeMatching id now) }

def run (hash : Nat → Nat) (s : Store) : List Op → Store
  | [] => s
  | op :: rest => run hash (step hash s op) rest

theorem kept_by_append (x r : Entry) :
    ∀ (l : List Entry) (i : Nat), l[i]? = some r → (l ++ [x])[i]? = some r := by
  intro l
  induction l with
  | nil =>
    intro i h
    simp at h
  | cons a l ih =>
    intro i h
    cases i with
    | zero => simpa using h
    | succ n => simpa using ih n (by simpa using h)

theorem seen_through_map (f : Entry → Entry) (r : Entry) :
    ∀ (l : List Entry) (i : Nat), l[i]? = some r → (l.map f)[i]? = some (f r) := by
  intro l
  induction l with
  | nil =>
    intro i h
    simp at h
  | cons a l ih =>
    intro i h
    cases i with
    | zero =>
      have same : a = r := by simpa using h
      simp [same]
    | succ n => simpa using ih n (by simpa using h)

theorem revoked_is_fixed (id now t : Nat) (e : Entry) (h : e.revokedAt = some t) :
    revokeMatching id now e = e := by
  unfold revokeMatching revokeEntry
  rw [h]
  exact ite_self e

theorem revoked_step (hash : Nat → Nat) (s : Store) (op : Op) (i t : Nat) (e : Entry)
    (found : s.keys[i]? = some e) (h : e.revokedAt = some t) :
    (step hash s op).keys[i]? = some e := by
  cases op with
  | issue id token =>
    unfold step
    by_cases room : s.keys.length < maxKeys
    · simp only [room, ite_true]
      exact kept_by_append _ e s.keys i found
    · simp only [room, ite_false]
      exact found
  | policy requireKey => exact found
  | revoke id now =>
    have mapped := seen_through_map (revokeMatching id now) e s.keys i found
    rw [revoked_is_fixed id now t e h] at mapped
    exact mapped

-- A revoked entry keeps its time and every other field across any history.
theorem revoked_forever (hash : Nat → Nat) (ops : List Op) (s : Store) (i t : Nat) (e : Entry)
    (found : s.keys[i]? = some e) (h : e.revokedAt = some t) :
    (run hash s ops).keys[i]? = some e := by
  induction ops generalizing s with
  | nil => exact found
  | cons op rest ih => exact ih (step hash s op) (revoked_step hash s op i t e found h)

theorem revoked_effective (t : Nat) (e : Entry) (h : e.revokedAt = some t) :
    effective e = .revoked := by
  simp [effective, h]

theorem revoke_sets_revoked (now : Nat) (e : Entry) : effective (revokeEntry now e) = .revoked := by
  cases h : e.revokedAt with
  | none => simp [revokeEntry, effective, h]
  | some t => simp [revokeEntry, effective, h]

theorem capacity_step (hash : Nat → Nat) (s : Store) (op : Op) (h : s.keys.length ≤ maxKeys) :
    (step hash s op).keys.length ≤ maxKeys := by
  cases op with
  | issue id token =>
    unfold step
    by_cases room : s.keys.length < maxKeys
    · simp only [room, ite_true, List.length_append, List.length_cons, List.length_nil]
      omega
    · simp only [room, ite_false]
      exact h
  | policy requireKey => exact h
  | revoke id now =>
    simp only [step, List.length_map]
    exact h

theorem capacity_forever (hash : Nat → Nat) (ops : List Op) (s : Store) (h : s.keys.length ≤ maxKeys) :
    (run hash s ops).keys.length ≤ maxKeys := by
  induction ops generalizing s with
  | nil => exact h
  | cons op rest ih => exact ih (step hash s op) (capacity_step hash s op h)

theorem full_refuses (hash : Nat → Nat) (s : Store) (id token : Nat) (full : ¬ s.keys.length < maxKeys) :
    step hash s (.issue id token) = s := by
  simp only [step, full, ite_false]

-- The stored result depends on a token only through its digest.
theorem token_only_through_digest (hash : Nat → Nat) (s : Store) (id a b : Nat) (h : hash a = hash b) :
    step hash s (.issue id a) = step hash s (.issue id b) := by
  simp only [step, h]

-- The read projection carries metadata only.
def project (e : Entry) : Nat × Activation × Option Nat :=
  (e.id, effective e, e.revokedAt)

theorem projection_ignores_digest (e : Entry) (other : Nat) :
    project { e with digest := other } = project e := rfl

#guard (run id ⟨true, []⟩ [.issue 1 7, .revoke 1 5, .revoke 1 9]).keys.map project == [(1, .revoked, some 5)]
#guard (run id ⟨true, []⟩ [.issue 1 7, .revoke 2 5]).keys.map effective == [.active]

end Bound
