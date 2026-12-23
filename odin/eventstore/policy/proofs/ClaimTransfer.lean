-- Mutual exclusion for RC4 single-shot ownership transfer.
--
-- Scope: one routine. A state holds the current generation, the trusted time,
-- the lease deadline, the winning generation of each occurrence key and an
-- independent count of insert actions per key. Histories interleave time,
-- transfer, compare-and-claim, lost replies and replayed requests in any order.
-- Every action is one serialized atomic commit. The process cases in
-- tests/claim_transfer own that assumption. The link to production decisions is
-- the Quint replay in tests/claim_transfer/replay.

namespace ClaimTransfer

/-- The largest signed 64-bit generation. -/
def MAX : Nat := 9223372036854775807

structure St where
  gen : Nat
  now : Nat
  deadline : Nat
  won : Nat → Option Nat
  inserts : Nat → Nat

def init : St :=
  { gen := 1, now := 0, deadline := 5, won := fun _ => none, inserts := fun _ => 0 }

inductive Act where
  | tick (d : Nat)
  | transfer (expected deadline : Nat)
  | claim (key gen : Nat)
  | replyLost
  | replay (key gen : Nat)

def step (s : St) : Act → St
  | .tick d => { s with now := s.now + d }
  | .transfer g d =>
      if g = s.gen ∧ s.gen < MAX then { s with gen := s.gen + 1, deadline := d } else s
  | .claim k g =>
      if g = s.gen ∧ s.now < s.deadline ∧ s.won k = none then
        { s with
          won := fun q => if q = k then some g else s.won q
          inserts := fun q => if q = k then s.inserts q + 1 else s.inserts q }
      else s
  | .replyLost => s
  | .replay _ _ => s

def run (s : St) (acts : List Act) : St := acts.foldl step s

def Inv (s : St) : Prop :=
  (∀ k, s.inserts k = if s.won k = none then 0 else 1) ∧ s.gen ≤ MAX ∧
  (∀ k g, s.won k = some g → g ≤ s.gen)

theorem init_inv : Inv init := by
  refine ⟨fun _ => rfl, ?_, ?_⟩
  · show 1 ≤ MAX
    decide
  · intro k g h
    cases h

theorem step_inv (s : St) (a : Act) (h : Inv s) : Inv (step s a) := by
  obtain ⟨h1, h2, h3⟩ := h
  cases a with
  | tick _ => exact ⟨h1, h2, h3⟩
  | replyLost => exact ⟨h1, h2, h3⟩
  | replay _ _ => exact ⟨h1, h2, h3⟩
  | transfer g d =>
      simp only [step]
      split
      · rename_i hc
        have hlt : s.gen < MAX := hc.2
        refine ⟨h1, ?_, ?_⟩
        · show s.gen + 1 ≤ MAX
          omega
        · intro k w hw
          exact Nat.le_succ_of_le (h3 k w hw)
      · exact ⟨h1, h2, h3⟩
  | claim k g =>
      simp only [step]
      split
      · rename_i hc
        have hgen : g = s.gen := hc.1
        have hfree : s.won k = none := hc.2.2
        have hzero : s.inserts k = 0 := by
          simp only [h1 k, hfree, ite_true]
        refine ⟨?_, h2, ?_⟩
        · intro q
          show (if q = k then s.inserts q + 1 else s.inserts q)
            = if (if q = k then some g else s.won q) = none then 0 else 1
          by_cases hq : q = k
          · simp [hq, hzero]
          · simp only [hq, ite_false]
            exact h1 q
        · intro q w hw
          change (if q = k then some g else s.won q) = some w at hw
          show w ≤ s.gen
          by_cases hq : q = k
          · have : g = w := by simpa [hq] using hw
            omega
          · simp only [hq, ite_false] at hw
            exact h3 q w hw
      · exact ⟨h1, h2, h3⟩

theorem run_inv (acts : List Act) : ∀ s, Inv s → Inv (run s acts) := by
  induction acts with
  | nil => intro s h; exact h
  | cons a rest ih => intro s h; exact ih (step s a) (step_inv s a h)

/-- Two successful fresh inserts for one key are impossible. -/
theorem at_most_one_insert (acts : List Act) (k : Nat) : (run init acts).inserts k ≤ 1 := by
  have h := (run_inv acts init init_inv).1 k
  rw [h]
  split <;> omega

theorem step_keeps_winner (s : St) (a : Act) (k w : Nat) (h : s.won k = some w) :
    (step s a).won k = some w := by
  cases a with
  | tick _ => exact h
  | replyLost => exact h
  | replay _ _ => exact h
  | transfer _ _ =>
      simp only [step]
      split <;> exact h
  | claim key g =>
      simp only [step]
      split
      · rename_i hc
        show (if k = key then some g else s.won k) = some w
        by_cases hq : k = key
        · have hfree : s.won key = none := hc.2.2
          rw [← hq, h] at hfree
          cases hfree
        · simp only [hq, ite_false]
          exact h
      · exact h

/-- A committed winner keeps its binding through every later history. -/
theorem winner_pinned (acts : List Act) (k w : Nat) :
    ∀ s : St, s.won k = some w → (run s acts).won k = some w := by
  induction acts with
  | nil => intro s h; exact h
  | cons a rest ih => intro s h; exact ih (step s a) (step_keeps_winner s a k w h)

theorem stale_generation_excluded (s : St) (k g : Nat) (h : g ≠ s.gen) :
    step s (.claim k g) = s := by
  simp [step, h]

theorem expired_claim_excluded (s : St) (k g : Nat) (h : s.deadline ≤ s.now) :
    step s (.claim k g) = s := by
  have hn : ¬ s.now < s.deadline := by omega
  simp [step, hn]

theorem lost_reply_and_replay_change_nothing (s : St) (k g : Nat) :
    step s .replyLost = s ∧ step s (.replay k g) = s :=
  ⟨rfl, rfl⟩

-- Boundary examples.
example : (run init [.tick 4, .claim 0 1]).inserts 0 = 1 := by decide
example : (run init [.tick 5, .claim 0 1]).inserts 0 = 0 := by decide
example : (run init [.claim 0 1, .transfer 1 9, .claim 0 2]).inserts 0 = 1 := by decide
example : (run init [.transfer 1 9, .claim 0 1, .claim 0 2]).won 0 = some 2 := by decide

end ClaimTransfer
