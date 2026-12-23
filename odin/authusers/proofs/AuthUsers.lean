/-!
Invitation admission and user revocation of local web users
(docs/migration/noko-local-user-management.md).

The model keeps the comparisons and transitions of `odin/authusers`: an
invitation is live when `now < expires`, insertion needs fewer than 256
survivors and a safe addition, and revocation disables one name and drops its
invitations. Names stand for users. The proof covers decision logic only. It
does not cover the store, the clock, entropy, hashing or passkeys.
-/

namespace AuthUsers

def ttl : Nat := 900
def maxInvites : Nat := 256
def maxUsers : Nat := 1024

structure User where
  name : Nat
  enabled : Bool

structure Invite where
  owner : Nat
  expires : Nat

structure State where
  users : List User
  invites : List Invite

def live (now : Nat) (i : Invite) : Bool := decide (now < i.expires)

def survivors (now : Nat) (s : State) : List Invite := s.invites.filter (live now)

inductive Outcome where
  | ok
  | invalid
  | disabled
  | capacity
deriving DecidableEq

/-- `limit` is the largest representable time. -/
def decideInvite (limit now : Nat) (s : State) (name : Nat) : Outcome :=
  if limit < now + ttl then .invalid
  else if maxInvites ≤ (survivors now s).length then .capacity
  else match s.users.find? (fun u => u.name == name) with
    | some u => if u.enabled then .ok else .disabled
    | none => if maxUsers ≤ s.users.length then .capacity else .ok

def commitInvite (now : Nat) (s : State) (name : Nat) : State :=
  { users := if s.users.any (fun u => u.name == name) then s.users else s.users ++ [⟨name, true⟩]
    invites := survivors now s ++ [⟨name, now + ttl⟩] }

def invite (limit now : Nat) (s : State) (name : Nat) : Outcome × State :=
  if decideInvite limit now s name = .ok then (.ok, commitInvite now s name)
  else (decideInvite limit now s name, s)

theorem equality_expires (now owner : Nat) : live now ⟨owner, now⟩ = false := by
  simp [live]

theorem invite_ok_admits (limit now : Nat) (s : State) (name : Nat)
    (h : (invite limit now s name).1 = .ok) : decideInvite limit now s name = .ok := by
  unfold invite at h
  split at h
  · assumption
  · exact h

theorem invite_ok_bounds (limit now : Nat) (s : State) (name : Nat)
    (h : (invite limit now s name).1 = .ok) :
    (survivors now s).length < maxInvites ∧ now + ttl ≤ limit := by
  have ha := invite_ok_admits limit now s name h
  unfold decideInvite at ha
  split at ha
  · cases ha
  · split at ha
    · cases ha
    · constructor <;> omega

theorem refusal_preserves (limit now : Nat) (s : State) (name : Nat)
    (h : (invite limit now s name).1 ≠ .ok) : (invite limit now s name).2 = s := by
  unfold invite at h ⊢
  split at h
  · exact absurd rfl h
  · next ha => simp [ha]

theorem disabled_is_refused (limit now : Nat) (s : State) (name : Nat) (u : User)
    (hfind : s.users.find? (fun v => v.name == name) = some u) (hoff : u.enabled = false) :
    (invite limit now s name).1 ≠ .ok := by
  intro h
  have ha := invite_ok_admits limit now s name h
  unfold decideInvite at ha
  split at ha
  · cases ha
  · split at ha
    · cases ha
    · rw [hfind] at ha
      simp [hoff] at ha

def disable (name : Nat) (u : User) : User :=
  if u.name = name then ⟨u.name, false⟩ else u

def revoke (name : Nat) (s : State) : State :=
  { users := s.users.map (disable name)
    invites := s.invites.filter (fun i => !(i.owner == name)) }

theorem disable_idempotent (name : Nat) (u : User) :
    disable name (disable name u) = disable name u := by
  by_cases h : u.name = name
  · simp [disable, h]
  · simp [disable, h]

theorem map_disable_idempotent (name : Nat) (l : List User) :
    (l.map (disable name)).map (disable name) = l.map (disable name) := by
  induction l with
  | nil => rfl
  | cons u rest ih => simp only [List.map_cons, disable_idempotent, ih]

theorem filter_twice (p : Invite → Bool) (l : List Invite) :
    (l.filter p).filter p = l.filter p := by
  induction l with
  | nil => rfl
  | cons i rest ih =>
    by_cases h : p i = true
    · rw [List.filter_cons_of_pos h, List.filter_cons_of_pos h, ih]
    · rw [List.filter_cons_of_neg h, ih]

theorem revoke_idempotent (name : Nat) (s : State) :
    revoke name (revoke name s) = revoke name s := by
  simp only [revoke, map_disable_idempotent, filter_twice]

theorem revoke_leaves_no_invite (name : Nat) (s : State) :
    ∀ i, i ∈ (revoke name s).invites → i.owner ≠ name := by
  intro i h
  have kept := (List.mem_filter.mp h).2
  simpa using kept

theorem revoke_keeps_peer (name : Nat) (s : State) (u : User)
    (hu : u ∈ s.users) (hne : u.name ≠ name) : u ∈ (revoke name s).users := by
  have same : disable name u = u := by simp [disable, hne]
  exact List.mem_map.mpr ⟨u, hu, same⟩

theorem revoke_keeps_peer_invite (name : Nat) (s : State) (i : Invite)
    (hi : i ∈ s.invites) (hne : i.owner ≠ name) : i ∈ (revoke name s).invites := by
  exact List.mem_filter.mpr ⟨hi, by simp [hne]⟩

-- Executable boundaries: 899, 900 and 901 seconds after issuance at time 0.
#guard live 899 ⟨1, ttl⟩ == true
#guard live 900 ⟨1, ttl⟩ == false
#guard live 901 ⟨1, ttl⟩ == false
-- 255 survivors accept, 256 refuse, and expired entries do not count.
#guard (invite 10000 1 ⟨[⟨1, true⟩], List.replicate 255 ⟨1, 5⟩⟩ 1).1 == .ok
#guard (invite 10000 1 ⟨[⟨1, true⟩], List.replicate 256 ⟨1, 5⟩⟩ 1).1 == .capacity
#guard (invite 10000 5 ⟨[⟨1, true⟩], List.replicate 256 ⟨1, 5⟩⟩ 1).1 == .ok
-- 1023 users accept a new name, 1024 refuse it and still serve a known one.
#guard (invite 10000 1 ⟨List.replicate 1023 ⟨1, true⟩, []⟩ 2).1 == .ok
#guard (invite 10000 1 ⟨List.replicate 1024 ⟨1, true⟩, []⟩ 2).1 == .capacity
#guard (invite 10000 1 ⟨List.replicate 1024 ⟨1, true⟩, []⟩ 1).1 == .ok
-- The largest time.
#guard (invite 900 0 ⟨[], []⟩ 1).1 == .ok
#guard (invite 900 1 ⟨[], []⟩ 1).1 == .invalid

end AuthUsers
