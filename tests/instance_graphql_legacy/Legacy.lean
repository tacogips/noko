-- Obligations of the historical GraphQL callers
-- (docs/migration/noko-instance-public-compatibility.md, "Invariant and
-- ownership"). An implicit choice equals the explicit current revision under the
-- grant. Success advances one eligible key only. Stale, unauthorized and
-- overflowing requests leave the store unchanged. Transport and durability are
-- tested natively. No assumptions are added.

namespace LegacyInstances

inductive Status where
  | unused
  | live
  | deleted
  deriving DecidableEq

structure Record where
  status : Status
  revision : Nat
  deriving DecidableEq

inductive Verb where
  | create
  | update
  | remove
  deriving DecidableEq

def allowed : Verb → Status → Bool
  | .create, .live => false
  | .create, _ => true
  | _, .live => true
  | _, _ => false

def afterStatus : Verb → Status
  | .create => .live
  | .update => .live
  | .remove => .deleted

abbrev Store := Nat → Record

def resolve (granted : Bool) (supplied : Option Nat) (r : Record) : Option Nat :=
  match supplied with
  | some n => some n
  | none => if granted then some r.revision else none

def commit (M : Nat) (s : Store) (admitted : Bool) (key : Nat) (v : Verb) (expected : Nat) : Store :=
  if admitted && allowed v (s key).status && decide (expected = (s key).revision)
      && decide ((s key).revision < M) then
    fun k => if k = key then ⟨afterStatus v, (s key).revision + 1⟩ else s k
  else s

def request (M : Nat) (s : Store) (granted admitted : Bool) (key : Nat) (v : Verb)
    (supplied : Option Nat) : Store :=
  match resolve granted supplied (s key) with
  | some e => commit M s admitted key v e
  | none => s

theorem implicit_is_explicit_current (M : Nat) (s : Store) (admitted : Bool) (key : Nat) (v : Verb) :
    request M s true admitted key v none = request M s true admitted key v (some (s key).revision) :=
  rfl

theorem ungranted_omission_unchanged (M : Nat) (s : Store) (admitted : Bool) (key : Nat) (v : Verb) :
    request M s false admitted key v none = s :=
  rfl

theorem unauthorized_commit_unchanged (M : Nat) (s : Store) (key : Nat) (v : Verb) (e : Nat) :
    commit M s false key v e = s := by
  unfold commit
  split
  next g => simp at g
  next => rfl

theorem stale_unchanged (M : Nat) (s : Store) (granted admitted : Bool) (key : Nat) (v : Verb) (e : Nat)
    (h : e ≠ (s key).revision) : request M s granted admitted key v (some e) = s := by
  show commit M s admitted key v e = s
  unfold commit
  split
  next g =>
    simp only [Bool.and_eq_true, decide_eq_true_eq] at g
    exact absurd g.1.2 h
  next => rfl

theorem overflow_unchanged (M : Nat) (s : Store) (admitted : Bool) (key : Nat) (v : Verb) (e : Nat)
    (h : M ≤ (s key).revision) : commit M s admitted key v e = s := by
  unfold commit
  split
  next g =>
    simp only [Bool.and_eq_true, decide_eq_true_eq] at g
    exact absurd g.2 (Nat.not_lt.mpr h)
  next => rfl

theorem other_keys_unchanged (M : Nat) (s : Store) (admitted : Bool) (key other : Nat) (v : Verb) (e : Nat)
    (h : other ≠ key) : commit M s admitted key v e other = s other := by
  unfold commit
  split
  next => simp [h]
  next => rfl

theorem success_advances_once (M : Nat) (s : Store) (key : Nat) (v : Verb)
    (ha : allowed v (s key).status = true) (hb : (s key).revision < M) :
    (request M s true true key v none key).revision = (s key).revision + 1 := by
  show (commit M s true key v (s key).revision key).revision = (s key).revision + 1
  simp [commit, ha, hb]

-- A bypass of the stale check would accept an old writer.
def bypass (s : Store) (key : Nat) : Record := ⟨.live, (s key).revision + 1⟩

example : bypass (fun _ => ⟨.live, 3⟩) 0 ≠ request 9 (fun _ => ⟨.live, 3⟩) true true 0 .update (some 1) 0 := by
  decide

end LegacyInstances
