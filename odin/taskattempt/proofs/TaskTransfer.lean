-- Claim and receipt replay of one sealed task packet. These statements cover the
-- comparisons only, not SQLite, ownership or the clock.
namespace TaskTransfer

structure Head where
  version : Nat
  revision : Nat
  fence : Nat
deriving DecidableEq

structure Grant where
  version : Nat
  revision : Nat
  fence : Nat

def claim (head : Head) (spent : Bool) (grant : Grant) : Option Head :=
  if grant.version = head.version ∧ grant.revision = head.revision ∧ grant.fence = head.fence ∧ spent = false then
    some ⟨head.version + 1, head.revision + 1, head.fence + 1⟩
  else
    none

-- A retry compares the receipt and never the current write version.
def replay (head : Head) (stored asked : Nat) (credential payload : Bool) (now expiry : Nat) : Bool × Head :=
  (decide (asked = stored) && credential && payload && decide (now < expiry), head)

theorem claim_compares {head next : Head} {spent : Bool} {grant : Grant}
    (done : claim head spent grant = some next) :
    grant.version = head.version ∧ grant.revision = head.revision ∧ grant.fence = head.fence ∧ spent = false := by
  unfold claim at done
  split at done
  · assumption
  · cases done

theorem claim_advances_fence {head next : Head} {spent : Bool} {grant : Grant}
    (done : claim head spent grant = some next) : next.fence = head.fence + 1 := by
  unfold claim at done
  split at done
  · injection done with same
    subst same
    rfl
  · cases done

theorem spent_seal_refused (head : Head) (grant : Grant) : claim head true grant = none := by
  simp [claim]

theorem replay_preserves_state (head : Head) (stored asked : Nat) (credential payload : Bool) (now expiry : Nat) :
    (replay head stored asked credential payload now expiry).2 = head := rfl

theorem replay_ignores_version (left right : Head) (stored asked : Nat) (credential payload : Bool) (now expiry : Nat) :
    (replay left stored asked credential payload now expiry).1 = (replay right stored asked credential payload now expiry).1 := rfl

theorem replay_expires (head : Head) (stored asked : Nat) (credential payload : Bool) (now : Nat) :
    (replay head stored asked credential payload now now).1 = false := by
  simp [replay]

example : claim ⟨3, 3, 1⟩ false ⟨3, 3, 1⟩ = some ⟨4, 4, 2⟩ := by decide

example : claim ⟨3, 3, 1⟩ false ⟨3, 3, 2⟩ = none := by decide

example : (replay ⟨9, 5, 3⟩ 4 4 true true 10 11).1 = true := by decide

end TaskTransfer
