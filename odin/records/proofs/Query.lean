-- Bounds of the records query matcher (odin/records/pattern.odin and the
-- scan in query.odin), as designed in odin/records/query_design.md.
--
-- Part 1 models one sparse FIFO list of slot indices with membership
-- stamps. Stamps survive a pop, so a slot enters a list at most once. The
-- theorems cover:
--   * slot range preservation, the frontier never exceeds the slot count,
--   * a repeated enqueue changes nothing, a fresh one adds exactly one,
--   * closure termination, every pop strictly lowers the unseen measure,
--   * the row step bound (N + 1)(A + 2B) over boundaries and branches,
--   * the slot bound A + B <= P + 1 <= 1025 from the pattern byte cap.
-- Part 2 models the guarded row and step admission of `query`. Every
-- boundary charge and every pop charge is one `step_*` event, every row
-- admission is one `admit_*` event. The theorems cover, by induction over
-- arbitrary runs:
--   * visited, scanned and steps never pass their caps,
--   * a denied row or step leaves every counter unchanged,
--   * the first stop reason is absorbing,
--   * complete means no pending row, no unfinished matcher and no stop,
--   * exhaustion or cancellation can never become a complete miss,
--   * a run of k charges is legal exactly up to the cap, one more stops.
-- Native UTF-8 decoding and language equivalence are separate native tests
-- (query_test.odin). No admit, no sorry, no added axiom.

namespace Query

/-! ## Part 1: sparse frontier lists -/

-- Number of marked slots below n.
def cnt (f : Nat → Bool) : Nat → Nat
  | 0 => 0
  | n + 1 => cnt f n + (if f n = true then 1 else 0)

-- Enqueue marks the slot (the list grows only when it was unmarked).
def upd (f : Nat → Bool) (j : Nat) : Nat → Bool :=
  fun k => if k = j then true else f k

theorem cnt_le (f : Nat → Bool) : ∀ n, cnt f n ≤ n
  | 0 => by simp [cnt]
  | n + 1 => by
    have ih := cnt_le f n
    simp only [cnt]
    split <;> omega

theorem cnt_congr (f g : Nat → Bool) :
    ∀ n, (∀ k, k < n → f k = g k) → cnt f n = cnt g n
  | 0, _ => rfl
  | n + 1, h => by
    have ih := cnt_congr f g n (fun k hk => h k (by omega))
    have hn := h n (by omega)
    simp only [cnt]
    rw [ih, hn]

-- A fresh slot adds exactly one entry.
theorem cnt_upd (f : Nat → Bool) (j : Nat) (hf : f j = false) :
    ∀ n, j < n → cnt (upd f j) n = cnt f n + 1
  | 0, h => by omega
  | n + 1, h => by
    by_cases hj : j = n
    · have h1 : upd f j n = true := by simp [upd, hj]
      have h2 : ¬ (f n = true) := by rw [← hj, hf]; decide
      have h3 : cnt (upd f j) n = cnt f n :=
        cnt_congr _ _ n (fun k hk => by
          have hk' : k ≠ j := by omega
          simp [upd, hk'])
      have e1 : (if upd f j n = true then 1 else 0) = 1 := by simp [h1]
      have e2 : (if f n = true then 1 else 0) = 0 := by simp [h2]
      simp only [cnt]
      omega
    · have hjn : j < n := by omega
      have hne : n ≠ j := by omega
      have h4 : upd f j n = f n := by simp [upd, hne]
      have ih := cnt_upd f j hf n hjn
      simp only [cnt]
      rw [ih, h4]
      omega

-- A repeated enqueue changes nothing.
theorem cnt_upd_dup (f : Nat → Bool) (j : Nat) (hf : f j = true) (n : Nat) :
    cnt (upd f j) n = cnt f n :=
  cnt_congr _ _ n (fun k _ => by
    by_cases hk : k = j
    · simp [upd, hk, hf]
    · simp [upd, hk])

-- The frontier never exceeds the slot count, with or without a new slot.
theorem enq_bound (f : Nat → Bool) (j n : Nat) : cnt (upd f j) n ≤ n :=
  cnt_le _ n

-- A fresh slot below n proves there was room for it.
theorem fresh_room (f : Nat → Bool) (j n : Nat) (hj : j < n) (hf : f j = false) :
    cnt f n < n := by
  have h1 := cnt_upd f j hf n hj
  have h2 := cnt_le (upd f j) n
  omega

-- A branch has atoms at 0 .. n - 2 and its terminal at n - 1. Every target
-- the matcher enqueues, the atom itself and its successor, is a slot.
theorem atom_targets (n j : Nat) (h : j + 1 < n) : j < n ∧ j + 1 < n := by
  omega

/-! ## Closure termination -/

-- head pops done and len entries ever enqueued, at most n unique slots.
def DrInv (n head len : Nat) : Prop := head ≤ len ∧ len ≤ n

theorem pop_inv {n head len : Nat} (hi : DrInv n head len) (h : head < len) :
    DrInv n (head + 1) len := by
  unfold DrInv at hi ⊢
  omega

theorem enq_inv {n head len : Nat} (hi : DrInv n head len) (hroom : len < n) :
    DrInv n head (len + 1) := by
  unfold DrInv at hi ⊢
  omega

-- Every pop strictly lowers the number of slots still unpopped.
theorem pop_measure {n head len : Nat} (hi : DrInv n head len) (h : head < len) :
    n - (head + 1) < n - head := by
  unfold DrInv at hi
  omega

-- So one boundary does at most n pops.
theorem pops_le {n head len : Nat} (hi : DrInv n head len) : head ≤ n := by
  unfold DrInv at hi
  omega

/-! ## Row step bound -/

-- One unit for the boundary, then one per pop at that boundary.
def rowCost : List Nat → Nat
  | [] => 0
  | p :: ps => (1 + p) + rowCost ps

-- N + 1 boundaries, each with at most s pops, cost at most (N + 1)(1 + s).
theorem rowCost_le (s : Nat) :
    ∀ ps : List Nat, (∀ p ∈ ps, p ≤ s) → rowCost ps ≤ ps.length * (1 + s)
  | [], _ => by simp [rowCost]
  | p :: ps, h => by
    have hp : p ≤ s := h p (by simp)
    have ih := rowCost_le s ps (fun q hq => h q (by simp [hq]))
    simp only [rowCost, List.length_cons, Nat.add_mul, Nat.one_mul]
    omega

-- Sum of (1 + n_b) over the slot counts of the branches.
def slotSum : List Nat → Nat
  | [] => 0
  | n :: ns => (1 + n) + slotSum ns

def total : List Nat → Nat
  | [] => 0
  | a :: as => a + total as

-- Slot count of a branch is its atoms plus the terminal.
theorem slotSum_atoms :
    ∀ as : List Nat, slotSum (as.map (· + 1)) = total as + 2 * as.length
  | [] => by simp [slotSum, total]
  | a :: as => by
    have ih := slotSum_atoms as
    simp only [List.map_cons, slotSum, total, List.length_cons]
    omega

-- Per-branch costs c_b <= (N + 1)(1 + n_b) sum to at most (N + 1) * slotSum.
theorem branches_bound (N : Nat) :
    ∀ (cs ns : List Nat), cs.length = ns.length →
      (∀ i (hc : i < cs.length) (hn : i < ns.length), cs[i] ≤ (N + 1) * (1 + ns[i])) →
      total cs ≤ (N + 1) * slotSum ns
  | [], [], _, _ => by simp [total, slotSum]
  | [], _ :: _, h, _ => by
    simp only [List.length_nil, List.length_cons] at h
    omega
  | _ :: _, [], h, _ => by
    simp only [List.length_nil, List.length_cons] at h
    omega
  | c :: cs, n :: ns, hl, hb => by
    have hl' : cs.length = ns.length := by simpa using hl
    have h0 : c ≤ (N + 1) * (1 + n) := by
      have := hb 0 (by simp) (by simp)
      simpa using this
    have ih := branches_bound N cs ns hl' (fun i hc hn => by
      have := hb (i + 1) (by simp; omega) (by simp; omega)
      simpa using this)
    simp only [total, slotSum]
    rw [Nat.mul_add]
    omega

-- The whole bound, with A atoms and B branches: (N + 1)(A + 2B).
theorem total_bound (N A B : Nat) (as : List Nat) (hA : total as = A) (hB : as.length = B)
    (cs : List Nat) (hl : cs.length = (as.map (· + 1)).length)
    (hc : ∀ i (h1 : i < cs.length) (h2 : i < (as.map (· + 1)).length),
      cs[i] ≤ (N + 1) * (1 + (as.map (· + 1))[i])) :
    total cs ≤ (N + 1) * (A + 2 * B) := by
  have h := branches_bound N cs (as.map (· + 1)) hl hc
  rw [slotSum_atoms, hA, hB] at h
  exact h

-- A bar costs a byte: A atoms in B branches fit A + (B - 1) <= P, so a
-- branch has at most P + 1 <= 1025 slots, and so does every frontier.
theorem slot_bound (P A B Ab : Nat) (hB : 1 ≤ B) (hP : A + (B - 1) ≤ P) (hcap : P ≤ 1024)
    (hb : Ab ≤ A) : A + B ≤ P + 1 ∧ Ab + 1 ≤ 1025 := by
  omega

/-! ## Part 2: guarded admission -/

inductive Reason where
  | none
  | rows
  | bytes
  | transitions
  | interrupted
  deriving DecidableEq

-- The three caps after clamping the supplied budget to its hard cap.
structure Caps where
  rows : Nat
  bytes : Nat
  steps : Nat

structure S where
  visited : Nat
  scanned : Nat
  steps : Nat
  stop : Reason
  pending : Bool
  done : Bool

def init : S := ⟨0, 0, 0, Reason.none, false, false⟩

-- Components: visited, scanned, steps, stop, pending, done. A row is admitted
-- by the guard poll, rows, bytes in that order and charged before decoding.
-- Each matcher charge (boundary or pop) polls, then checks the cap, then
-- adds one. A refused guard moves only the stop reason.
inductive Step (c : Caps) : S → S → Prop
  | blocked (v sc st : Nat) (stp : Reason) (pd dn : Bool) (h : stp ≠ Reason.none ∨ dn = true) :
      Step c ⟨v, sc, st, stp, pd, dn⟩ ⟨v, sc, st, stp, pd, dn⟩
  | admit_ok (v sc st len : Nat) (h1 : v < c.rows) (h2 : len ≤ c.bytes - sc) :
      Step c ⟨v, sc, st, Reason.none, false, false⟩
        ⟨v + 1, sc + len, st, Reason.none, true, false⟩
  | admit_poll (v sc st : Nat) :
      Step c ⟨v, sc, st, Reason.none, false, false⟩
        ⟨v, sc, st, Reason.interrupted, false, false⟩
  | admit_rows (v sc st : Nat) (h : c.rows ≤ v) :
      Step c ⟨v, sc, st, Reason.none, false, false⟩ ⟨v, sc, st, Reason.rows, false, false⟩
  | admit_bytes (v sc st len : Nat) (h1 : v < c.rows) (h2 : c.bytes - sc < len) :
      Step c ⟨v, sc, st, Reason.none, false, false⟩ ⟨v, sc, st, Reason.bytes, false, false⟩
  | step_ok (v sc st : Nat) (h : st < c.steps) :
      Step c ⟨v, sc, st, Reason.none, true, false⟩ ⟨v, sc, st + 1, Reason.none, true, false⟩
  | step_poll (v sc st : Nat) :
      Step c ⟨v, sc, st, Reason.none, true, false⟩
        ⟨v, sc, st, Reason.interrupted, true, false⟩
  | step_cap (v sc st : Nat) (h : c.steps ≤ st) :
      Step c ⟨v, sc, st, Reason.none, true, false⟩
        ⟨v, sc, st, Reason.transitions, true, false⟩
  | finish (v sc st : Nat) :
      Step c ⟨v, sc, st, Reason.none, true, false⟩ ⟨v, sc, st, Reason.none, false, false⟩
  | exhaust (v sc st : Nat) :
      Step c ⟨v, sc, st, Reason.none, false, false⟩ ⟨v, sc, st, Reason.none, false, true⟩

-- Reflexive transitive closure from a fixed start.
inductive Path (c : Caps) (s : S) : S → Prop
  | refl : Path c s s
  | tail {b d : S} : Path c s b → Step c b d → Path c s d

theorem Path.trans {c : Caps} {a b d : S} (h1 : Path c a b) (h2 : Path c b d) : Path c a d := by
  induction h2 with
  | refl => exact h1
  | tail _ hst ih => exact Path.tail ih hst

def Inv (c : Caps) : S → Prop
  | ⟨v, sc, st, stp, pd, dn⟩ =>
    v ≤ c.rows ∧ sc ≤ c.bytes ∧ st ≤ c.steps ∧ (dn = true → stp = Reason.none ∧ pd = false)

theorem inv_iff (c : Caps) (v sc st : Nat) (stp : Reason) (pd dn : Bool) :
    Inv c ⟨v, sc, st, stp, pd, dn⟩ ↔
      (v ≤ c.rows ∧ sc ≤ c.bytes ∧ st ≤ c.steps ∧ (dn = true → stp = Reason.none ∧ pd = false)) :=
  Iff.rfl

theorem init_inv (c : Caps) : Inv c init :=
  (inv_iff c 0 0 0 Reason.none false false).mpr
    ⟨Nat.zero_le _, Nat.zero_le _, Nat.zero_le _, fun h => absurd h (by decide)⟩

theorem inv_step {c : Caps} {s t : S} (h : Step c s t) (hi : Inv c s) : Inv c t := by
  cases h with
  | blocked v sc st stp pd dn hb => exact hi
  | admit_ok v sc st len h1 h2 =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨by omega, by omega, d, fun hd => absurd hd (by decide)⟩
  | admit_poll v sc st =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | admit_rows v sc st h =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | admit_bytes v sc st len h1 h2 =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | step_ok v sc st h =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, by omega, fun hd => absurd hd (by decide)⟩
  | step_poll v sc st =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | step_cap v sc st h =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | finish v sc st =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun hd => absurd hd (by decide)⟩
  | exhaust v sc st =>
    rw [inv_iff] at hi ⊢
    obtain ⟨a, b, d, _⟩ := hi
    exact ⟨a, b, d, fun _ => ⟨rfl, rfl⟩⟩

theorem path_inv {c : Caps} {s t : S} (hp : Path c s t) (hi : Inv c s) : Inv c t := by
  induction hp with
  | refl => exact hi
  | tail _ hst ih => exact inv_step hst ih

-- Absorbing stop: once a reason is set no event changes anything.
theorem stopped_stable {c : Caps} {s t : S} (h : Step c s t) (hs : s.stop ≠ Reason.none) :
    t = s := by
  cases h <;> first | rfl | exact (hs rfl).elim

-- A denied row or step is uncharged. Only the stop reason moves.
theorem denied_uncharged {c : Caps} {s t : S} (h : Step c s t) (hne : t.stop ≠ s.stop) :
    t.visited = s.visited ∧ t.scanned = s.scanned ∧ t.steps = s.steps := by
  cases h <;> first | exact ⟨rfl, rfl, rfl⟩ | exact (hne rfl).elim

-- The first reason is stable along any run.
theorem path_stopped {c : Caps} {s t : S} (hp : Path c s t) (hs : s.stop ≠ Reason.none) :
    t = s := by
  induction hp with
  | refl => rfl
  | tail _ hst ih =>
    have hb := stopped_stable hst (by rw [ih]; exact hs)
    exact hb.trans ih

/-! ## Consequences over arbitrary runs from the start -/

theorem reach_counters (c : Caps) (v sc st : Nat) (stp : Reason) (pd dn : Bool)
    (hp : Path c init ⟨v, sc, st, stp, pd, dn⟩) :
    v ≤ c.rows ∧ sc ≤ c.bytes ∧ st ≤ c.steps := by
  have h := (inv_iff c v sc st stp pd dn).mp (path_inv hp (init_inv c))
  exact ⟨h.1, h.2.1, h.2.2.1⟩

-- Complete means no stop, no pending row and no unfinished matcher.
theorem reach_complete (c : Caps) (v sc st : Nat) (stp : Reason) (pd dn : Bool)
    (hp : Path c init ⟨v, sc, st, stp, pd, dn⟩) (hd : dn = true) :
    stp = Reason.none ∧ pd = false :=
  ((inv_iff c v sc st stp pd dn).mp (path_inv hp (init_inv c))).2.2.2 hd

-- Exhaustion, cancellation or lost work never yields a complete miss.
theorem no_complete_after_stop (c : Caps) (v sc st : Nat) (stp : Reason) (pd dn : Bool)
    (hp : Path c init ⟨v, sc, st, stp, pd, dn⟩) (hs : stp ≠ Reason.none) :
    dn = false := by
  by_cases h : dn = true
  · exact absurd (reach_complete c v sc st stp pd dn hp h).1 hs
  · simpa using h

-- From a stopped state every run ends in that same state, so a later
-- poll, row or step can neither clear the reason nor finish the scan.
theorem stop_is_final (c : Caps) (s t : S) (hp : Path c s t) (hs : s.stop ≠ Reason.none) :
    t.stop = s.stop ∧ t.done = s.done := by
  have e := path_stopped hp hs
  rw [e]
  exact ⟨rfl, rfl⟩

/-! ## Charge runs: exact use is legal, one more stops -/

theorem run_ok (c : Caps) (v sc : Nat) :
    ∀ (k st : Nat), st + k ≤ c.steps →
      Path c ⟨v, sc, st, Reason.none, true, false⟩
        ⟨v, sc, st + k, Reason.none, true, false⟩
  | 0, _, _ => Path.refl
  | k + 1, st, h => by
    have h1 : st < c.steps := by omega
    have step1 : Path c ⟨v, sc, st, Reason.none, true, false⟩
        ⟨v, sc, st + 1, Reason.none, true, false⟩ :=
      Path.tail Path.refl (Step.step_ok v sc st h1)
    have rest := run_ok c v sc k (st + 1) (by omega)
    have e : st + 1 + k = st + (k + 1) := by omega
    rw [e] at rest
    exact Path.trans step1 rest

theorem run_cap (c : Caps) (v sc : Nat) :
    ∀ (k st : Nat), st ≤ c.steps → c.steps < st + k →
      Path c ⟨v, sc, st, Reason.none, true, false⟩
        ⟨v, sc, c.steps, Reason.transitions, true, false⟩
  | 0, st, h0, h => by omega
  | k + 1, st, h0, h => by
    by_cases hlt : st < c.steps
    · have step1 : Path c ⟨v, sc, st, Reason.none, true, false⟩
          ⟨v, sc, st + 1, Reason.none, true, false⟩ :=
        Path.tail Path.refl (Step.step_ok v sc st hlt)
      exact Path.trans step1 (run_cap c v sc k (st + 1) (by omega) (by omega))
    · have e : st = c.steps := by omega
      subst e
      exact Path.tail Path.refl (Step.step_cap v sc c.steps (Nat.le_refl _))

-- Equality fits: a row needing exactly the remaining steps ends running.
theorem exact_use_fits (c : Caps) (v sc st k : Nat) (h : st + k = c.steps) :
    Path c ⟨v, sc, st, Reason.none, true, false⟩
      ⟨v, sc, c.steps, Reason.none, true, false⟩ := by
  have r := run_ok c v sc k st (by omega)
  rw [h] at r
  exact r

-- One more charge at the cap is denied and the counter stays at the cap.
theorem one_more_stops (c : Caps) (v sc : Nat) :
    Step c ⟨v, sc, c.steps, Reason.none, true, false⟩
      ⟨v, sc, c.steps, Reason.transitions, true, false⟩ :=
  Step.step_cap v sc c.steps (Nat.le_refl _)

-- A row that was admitted, matched within the cap and finished lets the scan
-- continue or exhaust. A miss is complete only through `exhaust`.
theorem miss_row_then_exhaust (c : Caps) (v sc st k : Nat) (h : st + k ≤ c.steps) :
    Path c ⟨v, sc, st, Reason.none, true, false⟩
      ⟨v, sc, st + k, Reason.none, true, false⟩ ∧
    Step c ⟨v, sc, st + k, Reason.none, true, false⟩
      ⟨v, sc, st + k, Reason.none, false, false⟩ ∧
    Step c ⟨v, sc, st + k, Reason.none, false, false⟩
      ⟨v, sc, st + k, Reason.none, false, true⟩ :=
  ⟨run_ok c v sc k st h, Step.finish v sc (st + k), Step.exhaust v sc (st + k)⟩

/-! ## Boundary vectors -/

-- Rows 2, bytes 10, steps 3. Equality is admitted, one more is refused.
example : Step ⟨2, 10, 3⟩ ⟨1, 6, 0, Reason.none, false, false⟩
    ⟨2, 10, 0, Reason.none, true, false⟩ :=
  Step.admit_ok 1 6 0 4 (by decide) (by decide)
example : Step ⟨2, 10, 3⟩ ⟨1, 6, 0, Reason.none, false, false⟩
    ⟨1, 6, 0, Reason.bytes, false, false⟩ :=
  Step.admit_bytes 1 6 0 5 (by decide) (by decide)
example : Step ⟨2, 10, 3⟩ ⟨2, 10, 0, Reason.none, false, false⟩
    ⟨2, 10, 0, Reason.rows, false, false⟩ :=
  Step.admit_rows 2 10 0 (by decide)
-- Zero caps refuse the first row and the first step.
example : Step ⟨0, 0, 0⟩ ⟨0, 0, 0, Reason.none, false, false⟩
    ⟨0, 0, 0, Reason.rows, false, false⟩ :=
  Step.admit_rows 0 0 0 (by decide)
example : Step ⟨1, 5, 0⟩ ⟨1, 5, 0, Reason.none, true, false⟩
    ⟨1, 5, 0, Reason.transitions, true, false⟩ :=
  Step.step_cap 1 5 0 (by decide)
-- The third step of three is admitted, the fourth is refused.
example : Step ⟨2, 10, 3⟩ ⟨1, 5, 2, Reason.none, true, false⟩
    ⟨1, 5, 3, Reason.none, true, false⟩ :=
  Step.step_ok 1 5 2 (by decide)
example : Step ⟨2, 10, 3⟩ ⟨1, 5, 3, Reason.none, true, false⟩
    ⟨1, 5, 3, Reason.transitions, true, false⟩ :=
  Step.step_cap 1 5 3 (by decide)
-- Cancellation before any row.
example : Step ⟨2, 10, 3⟩ ⟨0, 0, 0, Reason.none, false, false⟩
    ⟨0, 0, 0, Reason.interrupted, false, false⟩ :=
  Step.admit_poll 0 0 0

-- Cost vectors: a miss of `z` on one scalar costs four, boundaries 0 and 1
-- each charge one and pop one slot.
example : rowCost [1, 1] = 4 := by decide
example : slotSum [3, 3] = 8 := by decide
example : (1 + 1) * (1 + 2 * 1) = 6 := by decide

end Query
