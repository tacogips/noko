-- Obligations for odin/connectors/host admission (procedure admit in pure.odin).
--
-- 1. Soundness: for arbitrary generations, times and identities, successful admission
--    implies an active slot, exact owner, store, route, release, pin, target and
--    generation equality (request, slot and grant), a strict expiry (issued <= now <
--    expiry) and every requested bound inside the grant and inside the linked ceilings.
-- 2. Stale exclusion: a request whose generation differs from the slot generation is
--    never admitted, and neither is one at equal expiry.
-- 3. A positive witness, so the predicate is not vacuous.
-- Scope: this covers the pure predicate only. Odin compilation, publication, the
-- filesystem and the handlers are held to it by the unit tests, the Quint replay and the
-- real CLI. The gate relaxes the expiry comparison and requires this file to fail at
-- these theorems, then restores it. No holes, no axioms.

namespace Admission

structure Grant where
  owner : Nat
  store : Nat
  issued : Nat
  expiry : Nat
  generation : Nat
  target : Nat
  inputCap : Nat
  outputCap : Nat

structure Slot where
  route : Nat
  active : Bool
  generation : Nat
  release : Nat
  pin : Nat
  grant : Grant

structure Ceil where
  input : Nat
  output : Nat

structure Req where
  owner : Nat
  store : Nat
  route : Nat
  release : Nat
  pin : Nat
  generation : Nat
  target : Nat
  inputSize : Nat
  inputCap : Nat
  outputCap : Nat
  now : Nat

def permits (s : Slot) (c : Ceil) (r : Req) : Bool :=
  s.active
    && r.owner == s.grant.owner
    && r.store == s.grant.store
    && r.generation == s.generation
    && s.grant.generation == s.generation
    && r.route == s.route
    && r.release == s.release
    && r.pin == s.pin
    && r.target == s.grant.target
    && decide (s.grant.issued ≤ r.now)
    && decide (r.now < s.grant.expiry)
    && decide (r.inputCap ≤ s.grant.inputCap)
    && decide (s.grant.inputCap ≤ c.input)
    && decide (r.outputCap ≤ s.grant.outputCap)
    && decide (s.grant.outputCap ≤ c.output)
    && decide (r.inputSize ≤ r.inputCap)

theorem permits_sound (s : Slot) (c : Ceil) (r : Req) (h : permits s c r = true) :
    s.active = true ∧ r.owner = s.grant.owner ∧ r.store = s.grant.store ∧
    r.generation = s.generation ∧ s.grant.generation = s.generation ∧
    r.route = s.route ∧ r.release = s.release ∧ r.pin = s.pin ∧
    r.target = s.grant.target ∧ s.grant.issued ≤ r.now ∧ r.now < s.grant.expiry ∧
    r.inputCap ≤ s.grant.inputCap ∧ s.grant.inputCap ≤ c.input ∧
    r.outputCap ≤ s.grant.outputCap ∧ s.grant.outputCap ≤ c.output ∧
    r.inputSize ≤ r.inputCap := by
  unfold permits at h
  simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq, and_assoc] at h
  exact h

theorem expiry_strict (s : Slot) (c : Ceil) (r : Req) (h : permits s c r = true) :
    r.now < s.grant.expiry := by
  unfold permits at h
  simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq, and_assoc] at h
  exact h.2.2.2.2.2.2.2.2.2.2.1

theorem stale_excluded (s : Slot) (c : Ceil) (r : Req) (h : r.generation ≠ s.generation) :
    permits s c r = false := by
  cases hh : permits s c r with
  | false => rfl
  | true => exact absurd (permits_sound s c r hh).2.2.2.1 h

theorem equal_expiry_refused (s : Slot) (c : Ceil) (r : Req) (h : r.now = s.grant.expiry) :
    permits s c r = false := by
  cases hh : permits s c r with
  | false => rfl
  | true =>
    have lt := expiry_strict s c r hh
    omega

theorem within_ceilings (s : Slot) (c : Ceil) (r : Req) (h : permits s c r = true) :
    r.inputCap ≤ c.input ∧ r.outputCap ≤ c.output ∧ r.inputSize ≤ c.input := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, h1, h2, h3, h4, h5⟩ := permits_sound s c r h
  exact ⟨by omega, by omega, by omega⟩

def wGrant : Grant := { owner := 501, store := 7, issued := 1000, expiry := 2000, generation := 2, target := 9, inputCap := 100, outputCap := 50 }
def wSlot : Slot := { route := 1, active := true, generation := 2, release := 1, pin := 5, grant := wGrant }
def wReq : Req := { owner := 501, store := 7, route := 1, release := 1, pin := 5, generation := 2, target := 9, inputSize := 10, inputCap := 100, outputCap := 50, now := 1500 }

example : permits wSlot { input := 100, output := 50 } wReq = true := by decide
example : permits wSlot { input := 100, output := 50 } { wReq with now := 2000 } = false := by decide
example : permits wSlot { input := 100, output := 50 } { wReq with generation := 1 } = false := by decide
example : permits wSlot { input := 100, output := 50 } { wReq with now := 1999 } = true := by decide

end Admission
