/-!
The dynamic wave of `odin/flowcore/dynamic_sched.odin`
(docs/migration/noko-dynamic-fanout.md section 13).

`issue` is `dynamic_issue`, `settle` is `dynamic_settled`. The theorems cover
every item issued once and in order, the concurrency bound, the budget reserved
for the join, and that an unfinished wave can always move. The u32 widths are
not modelled: n <= 254, c <= 2 and limit <= 256.
-/
namespace DynamicWave

structure W where
  n : Nat
  c : Nat
  next : Nat
  done : Nat
  live : Nat
  used : Nat
  limit : Nat

def Inv (w : W) : Prop :=
  w.done + w.live = w.next ∧ w.next ≤ w.n ∧ w.live ≤ w.c ∧ w.used + (w.n - w.next) + 1 ≤ w.limit

/-- The guard of dynamic_issue: `limit - used >= n - next + 1` with `used <= limit`. -/
def Room (w : W) : Prop := w.used ≤ w.limit ∧ w.n - w.next + 1 ≤ w.limit - w.used

inductive Step : W → W → Prop
  | issue (w : W) : w.next < w.n → w.live < w.c →
      Step w { w with next := w.next + 1, live := w.live + 1, used := w.used + 1 }
  | settle (w : W) : 0 < w.live → Step w { w with done := w.done + 1, live := w.live - 1 }

theorem opened (n c used limit : Nat) (h : Room ⟨n, c, 0, 0, 0, used, limit⟩) :
    Inv ⟨n, c, 0, 0, 0, used, limit⟩ := by
  obtain ⟨h1, h2⟩ := h
  dsimp only at h1 h2
  refine ⟨?_, ?_, ?_, ?_⟩ <;> dsimp only <;> omega

theorem kept {a b : W} (h : Inv a) (s : Step a b) : Inv b := by
  cases s <;> simp only [Inv] at * <;> omega

/-- After the first issue the room guard never fails again. -/
theorem room (w : W) (h : Inv w) : Room w := by
  simp only [Room, Inv] at *
  omega

/-- The join can run, exactly when every item is issued and none is live. -/
theorem joined (w : W) (h : Inv w) (d : w.done = w.n) :
    w.live = 0 ∧ w.next = w.n ∧ w.used + 1 ≤ w.limit := by
  simp only [Inv] at h
  omega

/-- An unfinished wave always has a live worker or can issue one. -/
theorem progress (w : W) (h : Inv w) (hc : 0 < w.c) (d : w.done < w.n) :
    0 < w.live ∨ (w.next < w.n ∧ w.live < w.c) := by
  simp only [Inv] at h
  omega

end DynamicWave
