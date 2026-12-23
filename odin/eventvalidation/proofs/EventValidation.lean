-- Ordinal consumption, lookup guard and success equivalence of
-- odin/eventvalidation/decide.odin, the decisions of `noko events validate`.
--
-- The theorems assume the host facts. They prove nothing about the
-- filesystem, the decoder or SQLite. The link to production is the decision
-- replay in odin/eventvalidation/replay.

namespace EventValidation

inductive Phase where
  | start | parsed | scoped | authorized | reading | settled | published
  deriving DecidableEq

inductive Verdict where
  | pending | success | diagnostics | usage | failure
  deriving DecidableEq

inductive Status where
  | failed | rejected | clean
  deriving DecidableEq

inductive Resolution where
  | unresolved | live | absent | deactivated | refused
  deriving DecidableEq

structure St where
  phase : Phase
  verdict : Verdict
  rules : Nat
  consumed : Nat
  misses : Nat

inductive Ev where
  | parse (ok : Bool)
  | load (status : Status) (rules : Nat)
  | authorize (admitted : Bool)
  | openRead (ok : Bool)
  | resolve (ordinal : Nat) (resolution : Resolution)
  | close (ok : Bool)
  | publish (written : Bool)

def start : St := { phase := .start, verdict := .pending, rules := 0, consumed := 0, misses := 0 }

def refuse (s : St) : St := { s with phase := .settled, verdict := .failure }

def settle (s : St) (v : Verdict) : St := { s with phase := .settled, verdict := v }

def step (s : St) : Ev → St
  | .parse ok =>
      if s.phase = .start then
        if ok = true then { s with phase := .parsed } else settle s .usage
      else refuse s
  | .load status rules =>
      if s.phase = .parsed then
        match status with
        | .failed => refuse s
        | .rejected => settle s .diagnostics
        | .clean => if rules = 0 then settle s .success else { s with phase := .scoped, rules := rules }
      else refuse s
  | .authorize admitted =>
      if s.phase = .scoped ∧ admitted = true then { s with phase := .authorized } else refuse s
  | .openRead ok =>
      if s.phase = .authorized ∧ ok = true then { s with phase := .reading } else refuse s
  | .resolve ordinal resolution =>
      if s.phase = .reading ∧ ordinal = s.consumed ∧ ordinal < s.rules ∧ resolution ≠ .unresolved then
        { s with consumed := s.consumed + 1, misses := s.misses + (if resolution = .live then 0 else 1) }
      else refuse s
  | .close ok =>
      if s.phase = .reading ∧ ok = true ∧ s.consumed = s.rules then
        settle s (if s.misses = 0 then .success else .diagnostics)
      else refuse s
  | .publish written =>
      if s.phase = .settled then
        { s with
          phase := .published
          verdict := if written = false ∧ (s.verdict = .success ∨ s.verdict = .diagnostics) then .failure else s.verdict }
      else refuse s

def run (s : St) : List Ev → St
  | [] => s
  | e :: rest => run (step s e) rest

/-- Outcomes delivered at exactly the expected ordinals. -/
def feed (s : St) : List Resolution → St
  | [] => s
  | r :: rest => feed (step s (.resolve s.consumed r)) rest

def missCount : List Resolution → Nat
  | [] => 0
  | r :: rest => (if r = .live then 0 else 1) + missCount rest

/-- The state after a clean configuration, admitted authority and an open read. -/
def opened (n : Nat) : St := { phase := .reading, verdict := .pending, rules := n, consumed := 0, misses := 0 }

theorem opened_reached (n : Nat) (h : n ≠ 0) :
    run start [.parse true, .load .clean n, .authorize true, .openRead true] = opened n := by
  simp [run, step, start, opened, h]

/-- Induction over outcomes: each one consumes one ordinal and counts one miss when not live. -/
theorem feed_reading (rs : List Resolution) :
    ∀ s : St, s.phase = .reading → (∀ r ∈ rs, r ≠ .unresolved) → s.consumed + rs.length ≤ s.rules →
      (feed s rs).consumed = s.consumed + rs.length ∧ (feed s rs).misses = s.misses + missCount rs ∧
      (feed s rs).phase = .reading ∧ (feed s rs).rules = s.rules := by
  induction rs with
  | nil =>
    intro s hp _ _
    exact ⟨rfl, rfl, hp, rfl⟩
  | cons r rest ih =>
    intro s hp hr hb
    have hr0 : r ≠ .unresolved := hr r (List.mem_cons_self ..)
    have hb' : s.consumed + 1 + rest.length ≤ s.rules := by
      simp only [List.length_cons] at hb
      omega
    have hlt : s.consumed < s.rules := by omega
    have hstep : step s (.resolve s.consumed r) =
        { s with consumed := s.consumed + 1, misses := s.misses + (if r = .live then 0 else 1) } := by
      simp only [step]
      split
      · rfl
      · rename_i h
        simp [hp, hlt, hr0] at h
    have h := ih { s with consumed := s.consumed + 1, misses := s.misses + (if r = .live then 0 else 1) } hp
      (fun x hx => hr x (List.mem_cons_of_mem _ hx)) hb'
    rw [feed, hstep]
    refine ⟨?_, ?_, h.2.2.1, h.2.2.2⟩
    · rw [h.1]
      show s.consumed + 1 + rest.length = s.consumed + (rest.length + 1)
      omega
    · rw [h.2.1]
      exact Nat.add_assoc _ _ _

theorem missCount_zero (rs : List Resolution) : missCount rs = 0 ↔ ∀ r ∈ rs, r = .live := by
  induction rs with
  | nil => simp [missCount]
  | cons r rest ih =>
    by_cases h : r = .live
    · simp [missCount, h, ih]
    · simp [missCount, h]

/-- Success holds exactly when every rule was consumed, each was live and the read closed. -/
theorem success_iff (n : Nat) (rs : List Resolution) (hr : ∀ r ∈ rs, r ≠ .unresolved) (hlen : rs.length ≤ n) :
    (step (feed (opened n) rs) (.close true)).verdict = .success ↔ rs.length = n ∧ ∀ r ∈ rs, r = .live := by
  have h := feed_reading rs (opened n) rfl hr (by show 0 + rs.length ≤ n; omega)
  have hc : (feed (opened n) rs).consumed = rs.length := by
    rw [h.1]
    exact Nat.zero_add _
  have hm : (feed (opened n) rs).misses = missCount rs := by
    rw [h.2.1]
    exact Nat.zero_add _
  have hp : (feed (opened n) rs).phase = .reading := h.2.2.1
  have hn : (feed (opened n) rs).rules = n := h.2.2.2
  have hstep : step (feed (opened n) rs) (.close true) =
      if rs.length = n then settle (feed (opened n) rs) (if missCount rs = 0 then .success else .diagnostics)
      else refuse (feed (opened n) rs) := by
    simp only [step, hp, hc, hm, hn, true_and]
  rw [hstep, ← missCount_zero]
  by_cases hfull : rs.length = n
  · by_cases hz : missCount rs = 0
    · simp [settle, hfull, hz]
    · simp [settle, hfull, hz]
  · simp [refuse, hfull]

/-- A lookup scope exists only after a clean configuration with rules. -/
theorem scoped_only (s : St) (e : Ev) (h : (step s e).phase = .scoped) :
    s.phase = .parsed ∧ ∃ n, n ≠ 0 ∧ e = .load .clean n := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all [refuse, settle]

theorem authorized_only (s : St) (e : Ev) (h : (step s e).phase = .authorized) :
    s.phase = .scoped ∧ e = .authorize true := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all [refuse, settle]

/-- The catalog is read only from an admitted authority. -/
theorem reading_only (s : St) (e : Ev) (h : (step s e).phase = .reading) :
    (s.phase = .authorized ∧ e = .openRead true) ∨ (s.phase = .reading ∧ ∃ o r, e = .resolve o r) := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all [refuse, settle]

theorem failure_step (s : St) (e : Ev) (hp : s.phase = .settled ∨ s.phase = .published) (hv : s.verdict = .failure) :
    ((step s e).phase = .settled ∨ (step s e).phase = .published) ∧ (step s e).verdict = .failure := by
  cases e <;> simp only [step] <;> (repeat' split) <;> simp_all [refuse]

/-- A terminal failure never becomes a success. -/
theorem failure_absorbs (es : List Ev) :
    ∀ s : St, (s.phase = .settled ∨ s.phase = .published) → s.verdict = .failure → (run s es).verdict = .failure := by
  induction es with
  | nil =>
    intro s _ hv
    exact hv
  | cons e rest ih =>
    intro s hp hv
    have h := failure_step s e hp hv
    exact ih (step s e) h.1 h.2

/-- Empty rules succeed. -/
example : (run start [.parse true, .load .clean 0]).verdict = .success := by decide

/-- The last ordinal completes the batch. -/
example : (run start [.parse true, .load .clean 1, .authorize true, .openRead true,
    .resolve 0 .live, .close true]).verdict = .success := by decide

/-- A surplus outcome fails. -/
example : (run start [.parse true, .load .clean 1, .authorize true, .openRead true,
    .resolve 0 .live, .resolve 1 .live, .close true]).verdict = .failure := by decide

/-- A failed close fails. -/
example : (run start [.parse true, .load .clean 1, .authorize true, .openRead true,
    .resolve 0 .live, .close false]).verdict = .failure := by decide

#print axioms feed_reading
#print axioms success_iff
#print axioms scoped_only
#print axioms authorized_only
#print axioms reading_only
#print axioms failure_absorbs

end EventValidation
