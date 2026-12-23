-- Proofs for the session handover admission of `odin/workboard/session.odin`.
--   1. Creation requires exactly one binding, task equality, authority, equal
--      identity, current fences, an active attempt and no outstanding request.
--   2. Any mismatch neither creates nor returns a request.
--   3. At most one request is outstanding in every reachable book, including
--      withdrawal and retirement, and a retired book never creates again.
--   4. Replay of an original receipt writes nothing.
--   5. The version successor is checked against its bound.
-- Signature validity and durable input and output are premises.

namespace SessionHandover

structure Gate where
  bindings : Nat
  taskOk : Bool
  authority : Bool
  identity : Bool
  fences : Bool
  active : Bool
  pending : Nat

inductive Decision where
  | unbound
  | ambiguous
  | task
  | authority
  | identity
  | stale
  | inactive
  | corrupt
  | create
  | existing
  deriving DecidableEq

def gateDecide (g : Gate) : Decision :=
  if g.bindings = 0 then Decision.unbound
  else if 1 < g.bindings then Decision.ambiguous
  else if g.taskOk = false then Decision.task
  else if g.authority = false then Decision.authority
  else if g.identity = false then Decision.identity
  else if g.fences = false then Decision.stale
  else if g.active = false then Decision.inactive
  else if g.pending = 0 then Decision.create
  else if g.pending = 1 then Decision.existing
  else Decision.corrupt

theorem create_requires (g : Gate) (h : gateDecide g = Decision.create) :
    g.bindings = 1 ∧ g.taskOk = true ∧ g.authority = true ∧ g.identity = true ∧
      g.fences = true ∧ g.active = true ∧ g.pending = 0 := by
  unfold gateDecide at h
  repeat' split at h
  all_goals first | cases h | skip
  all_goals (refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all <;> omega)

theorem mismatch_refused (g : Gate)
    (h : g.taskOk = false ∨ g.authority = false ∨ g.identity = false ∨ g.fences = false ∨ g.active = false) :
    gateDecide g ≠ Decision.create ∧ gateDecide g ≠ Decision.existing := by
  unfold gateDecide
  repeat' split
  all_goals simp_all

def versionLimit : Nat := 18446744073709551615

structure Book where
  openIds : List Nat
  retired : Bool
  version : Nat

def observed (s : Book) (g : Gate) : Gate :=
  { g with pending := s.openIds.length, active := g.active && !s.retired }

def request (s : Book) (g : Gate) (fresh : Nat) : Book :=
  if gateDecide (observed s g) = Decision.create ∧ s.version < versionLimit then
    { s with openIds := fresh :: s.openIds, version := s.version + 1 }
  else s

def withdraw (s : Book) (target : Nat) : Book :=
  { s with openIds := s.openIds.filter (fun x => x != target) }

def retire (s : Book) : Book :=
  { s with retired := true }

theorem request_bounded (s : Book) (g : Gate) (fresh : Nat) (h : s.openIds.length ≤ 1) :
    (request s g fresh).openIds.length ≤ 1 := by
  unfold request
  split
  · rename_i hc
    have hp : s.openIds.length = 0 := (create_requires _ hc.1).2.2.2.2.2.2
    show (fresh :: s.openIds).length ≤ 1
    rw [List.length_cons]
    omega
  · exact h

theorem outstanding_preserved (s : Book) (g : Gate) (fresh : Nat) (h : s.openIds.length = 1) :
    request s g fresh = s := by
  unfold request
  split
  · rename_i hc
    have hp : s.openIds.length = 0 := (create_requires _ hc.1).2.2.2.2.2.2
    omega
  · rfl

theorem retired_never_creates (s : Book) (g : Gate) (fresh : Nat) (h : s.retired = true) :
    request s g fresh = s := by
  unfold request
  split
  · rename_i hc
    have ha : (g.active && !s.retired) = true := (create_requires _ hc.1).2.2.2.2.2.1
    rw [h] at ha
    cases hg : g.active <;> rw [hg] at ha <;> cases ha
  · rfl

inductive Reach : Book → Prop where
  | start (version : Nat) : Reach ⟨[], false, version⟩
  | ask (s : Book) (g : Gate) (fresh : Nat) : Reach s → Reach (request s g fresh)
  | take (s : Book) (target : Nat) : Reach s → Reach (withdraw s target)
  | lose (s : Book) : Reach s → Reach (retire s)

theorem reach_bounded (s : Book) (h : Reach s) : s.openIds.length ≤ 1 := by
  induction h with
  | start version => exact Nat.zero_le 1
  | ask s g fresh _ ih => exact request_bounded s g fresh ih
  | take s target _ ih => exact Nat.le_trans (List.length_filter_le _ _) ih
  | lose s _ ih => exact ih

def replay (s : Book) (original : Nat) : Book × Option Nat :=
  (s, if s.openIds = [original] ∧ s.retired = false then some original else none)

theorem replay_writes_nothing (s : Book) (original : Nat) : (replay s original).1 = s := rfl

theorem replay_only_current (s : Book) (original receipt : Nat)
    (h : (replay s original).2 = some receipt) :
    receipt = original ∧ s.openIds = [original] ∧ s.retired = false := by
  change (if s.openIds = [original] ∧ s.retired = false then some original else none) = some receipt at h
  split at h
  · rename_i hc
    cases h
    exact ⟨rfl, hc.1, hc.2⟩
  · cases h

theorem version_bounded (s : Book) (g : Gate) (fresh : Nat) (h : s.version ≤ versionLimit) :
    (request s g fresh).version ≤ versionLimit := by
  unfold request
  split
  · rename_i hc
    show s.version + 1 ≤ versionLimit
    exact hc.2
  · exact h

example : gateDecide ⟨1, true, true, true, true, true, 0⟩ = Decision.create := rfl
example : gateDecide ⟨1, true, true, true, true, true, 1⟩ = Decision.existing := rfl
example : gateDecide ⟨2, true, true, true, true, true, 0⟩ = Decision.ambiguous := rfl
example : gateDecide ⟨0, true, true, true, true, true, 0⟩ = Decision.unbound := rfl
example : (request ⟨[], false, versionLimit⟩ ⟨1, true, true, true, true, true, 0⟩ 1).version = versionLimit := rfl

end SessionHandover
