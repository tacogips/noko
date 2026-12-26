-- Age, health and replacement rules of local mesh administration
-- (odin/meshrules). Integers are mathematical. The signed 64 bit bounds are
-- explicit hypotheses and the unsigned wrapping subtraction is modelled by
-- remainders. SQLite atomicity is outside these theorems and has native tests.

namespace MeshRules

def wrapDiff (now received : Int) : Int :=
  (now % 18446744073709551616 - received % 18446744073709551616) % 18446744073709551616

-- The same branches as age_ms.
def ageImpl (now received : Int) : Int :=
  if now ≤ received then 0
  else if wrapDiff now received > 9223372036854775807 then 9223372036854775807
  else wrapDiff now received

def ageSpec (now received : Int) : Int :=
  min 9223372036854775807 (max 0 (now - received))

theorem age_exact (now received : Int)
    (_nowLow : -9223372036854775808 ≤ now) (_nowHigh : now ≤ 9223372036854775807)
    (_recLow : -9223372036854775808 ≤ received) (_recHigh : received ≤ 9223372036854775807) :
    ageImpl now received = ageSpec now received := by
  unfold ageImpl ageSpec
  split
  · omega
  · have unwrapped : wrapDiff now received = now - received := by
      unfold wrapDiff
      omega
    rw [unwrapped]
    split <;> omega

inductive Health where
  | online | suspected | offline
  deriving DecidableEq

def health (age : Int) : Health :=
  if age < 25000 then .online else if age < 35000 then .suspected else .offline

theorem online_iff (age : Int) : health age = .online ↔ age < 25000 := by
  unfold health
  split
  · exact ⟨fun _ => by omega, fun _ => rfl⟩
  · split
    · exact ⟨fun h => (nomatch h), fun h => by omega⟩
    · exact ⟨fun h => (nomatch h), fun h => by omega⟩

theorem suspected_iff (age : Int) : health age = .suspected ↔ 25000 ≤ age ∧ age < 35000 := by
  unfold health
  split
  · exact ⟨fun h => (nomatch h), fun h => by omega⟩
  · split
    · exact ⟨fun _ => by omega, fun _ => rfl⟩
    · exact ⟨fun h => (nomatch h), fun h => by omega⟩

theorem offline_iff (age : Int) : health age = .offline ↔ 35000 ≤ age := by
  unfold health
  split
  · exact ⟨fun h => (nomatch h), fun h => by omega⟩
  · split
    · exact ⟨fun h => (nomatch h), fun h => by omega⟩
    · exact ⟨fun _ => by omega, fun _ => rfl⟩

structure Ident where
  env : Nat
  main : Bool
  deriving DecidableEq

structure Store where
  cfg : Option Ident
  rows : Nat
  -- A sub task that is neither pending nor ended.
  active : Bool

inductive Reply where
  | none | roleChange | envChange | activeWork
  deriving DecidableEq

-- The same order as decide_init.
def reply (s : Store) (i : Ident) (reset : Bool) : Reply :=
  match s.cfg with
  | Option.none => if reset && s.active then .activeWork else .none
  | Option.some c =>
    if reset then (if s.active then .activeWork else .none)
    else if c.main ≠ i.main then .roleChange
    else if c.env ≠ i.env then .envChange
    else .none

def step (s : Store) (i : Ident) (reset : Bool) : Store :=
  if reply s i reset = .none then
    ⟨Option.some i, if reset then 0 else s.rows, if reset then false else s.active⟩
  else s

theorem changed_identity_refuses (s : Store) (c i : Ident)
    (stored : s.cfg = Option.some c) (changed : c ≠ i) : reply s i false ≠ .none := by
  intro admitted
  apply changed
  unfold reply at admitted
  rw [stored] at admitted
  obtain ⟨oldEnv, oldMain⟩ := c
  obtain ⟨newEnv, newMain⟩ := i
  by_cases sameMain : oldMain = newMain
  · by_cases sameEnv : oldEnv = newEnv
    · subst sameMain
      subst sameEnv
      rfl
    · simp [sameMain, sameEnv] at admitted
  · simp [sameMain] at admitted

theorem refusal_preserves (s : Store) (i : Ident) (reset : Bool)
    (refused : reply s i reset ≠ .none) : step s i reset = s := by
  unfold step
  split
  · contradiction
  · rfl

theorem active_work_refuses_reset (s : Store) (i : Ident) (busy : s.active = true) :
    reply s i true ≠ .none := by
  unfold reply
  cases s.cfg <;> simp [busy]

-- Local rewrite of a taken branch, independent of core lemma deprecations.
theorem iteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t e : α} :
    (ite c t e) = t := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem replacement_idempotent (s : Store) (i : Ident) (reset : Bool)
    (admitted : reply s i reset = .none) : step (step s i reset) i reset = step s i reset := by
  have stepped : step s i reset =
      ⟨Option.some i, if reset then 0 else s.rows, if reset then false else s.active⟩ := by
    unfold step
    split
    · rfl
    · contradiction
  have repeated : reply
      ⟨Option.some i, if reset then 0 else s.rows, if reset then false else s.active⟩ i reset
      = .none := by
    unfold reply
    cases reset <;> simp
  rw [stepped]
  unfold step
  rw [iteT repeated]
  cases reset <;> rfl

-- The boundary values the Odin tests also assert against production.
example : ageImpl 9223372036854775807 (-9223372036854775808) = 9223372036854775807 := by decide
example : ageImpl (-9223372036854775808) 9223372036854775807 = 0 := by decide
example : health 24999 = .online := by decide
example : health 25000 = .suspected := by decide
example : health 34999 = .suspected := by decide
example : health 35000 = .offline := by decide

end MeshRules
