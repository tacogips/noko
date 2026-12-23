-- Contract for `odin/eventschedules`.
--
-- Proved here with core Lean only:
--   * the candidate search returns the least matching second that is strictly
--     after the observation and at most `H` later,
--   * it returns nothing exactly when the schedule is paused or no matching
--     second exists in that window,
--   * the day field truth table,
--   * cancel refuses an unknown or non cron id without a change, and otherwise
--     changes only the pause bit of sources with that id. Ids are unique after
--     validation, so that is one source.
-- Assumption: the calendar walk in `calendar.odin` enumerates matching seconds
-- in increasing order without omission. The parser, calendar arithmetic and
-- filesystem are tested natively and are not proved here.

namespace EventSchedules

def H : Nat := 316224000

/-- Same comparison as `within_horizon`. -/
def within (now t : Int) : Bool := decide (now < t) && decide (t - now ≤ (H : Int))

/-- Ordered search over the seconds `now + k`, `now + k + 1`, and so on. -/
def scan (p : Int → Bool) (now : Int) : Nat → Nat → Option Int
  | _, 0 => none
  | k, fuel + 1 =>
    match p (now + (k : Int)) with
    | true => some (now + (k : Int))
    | false => scan p now (k + 1) fuel

def nextFire (p : Int → Bool) (paused : Bool) (now : Int) : Option Int :=
  match paused with
  | true => none
  | false => scan p now 1 H

theorem scan_hit (p : Int → Bool) (now : Int) (k n : Nat) (h : p (now + (k : Int)) = true) :
    scan p now k (n + 1) = some (now + (k : Int)) := by
  simp only [scan, h]

theorem scan_miss (p : Int → Bool) (now : Int) (k n : Nat) (h : p (now + (k : Int)) = false) :
    scan p now k (n + 1) = scan p now (k + 1) n := by
  simp only [scan, h]

theorem scan_some (p : Int → Bool) (now t : Int) (fuel : Nat) :
    ∀ k, scan p now k fuel = some t →
      p t = true ∧ now + (k : Int) ≤ t ∧ t < now + (k : Int) + (fuel : Int) ∧
        ∀ u, now + (k : Int) ≤ u → u < t → p u = false := by
  induction fuel with
  | zero =>
    intro k h
    simp [scan] at h
  | succ n ih =>
    intro k h
    cases hp : p (now + (k : Int)) with
    | true =>
      rw [scan_hit p now k n hp] at h
      have ht : now + (k : Int) = t := Option.some.inj h
      subst ht
      refine ⟨hp, by omega, by omega, ?_⟩
      intro u h1 h2
      omega
    | false =>
      rw [scan_miss p now k n hp] at h
      obtain ⟨a, b, c, d⟩ := ih (k + 1) h
      refine ⟨a, by omega, by omega, ?_⟩
      intro u h1 h2
      by_cases hu : u = now + (k : Int)
      · rw [hu]
        exact hp
      · exact d u (by omega) h2

theorem scan_none (p : Int → Bool) (now : Int) (fuel : Nat) :
    ∀ k, scan p now k fuel = none →
      ∀ u, now + (k : Int) ≤ u → u < now + (k : Int) + (fuel : Int) → p u = false := by
  induction fuel with
  | zero =>
    intro k _ u h1 h2
    omega
  | succ n ih =>
    intro k h u h1 h2
    cases hp : p (now + (k : Int)) with
    | true =>
      rw [scan_hit p now k n hp] at h
      cases h
    | false =>
      rw [scan_miss p now k n hp] at h
      by_cases hu : u = now + (k : Int)
      · rw [hu]
        exact hp
      · exact ih (k + 1) h u (by omega) (by omega)

/-- A returned candidate is in the window, matches and nothing earlier does. -/
theorem next_least (p : Int → Bool) (paused : Bool) (now t : Int)
    (h : nextFire p paused now = some t) :
    paused = false ∧ p t = true ∧ within now t = true ∧ ∀ u, now < u → u < t → p u = false := by
  cases paused with
  | true => simp [nextFire] at h
  | false =>
    simp only [nextFire] at h
    obtain ⟨a, b, c, d⟩ := scan_some p now t H 1 h
    refine ⟨rfl, a, ?_, ?_⟩
    · simp only [within, Bool.and_eq_true, decide_eq_true_eq]
      exact ⟨by omega, by omega⟩
    · intro u h1 h2
      exact d u (by omega) h2

/-- No candidate means paused or no match anywhere in the window. -/
theorem next_absent (p : Int → Bool) (now : Int) (h : nextFire p false now = none) :
    ∀ u, within now u = true → p u = false := by
  intro u hu
  simp only [nextFire] at h
  simp only [within, Bool.and_eq_true, decide_eq_true_eq] at hu
  exact scan_none p now H 1 h u (by omega) (by omega)

theorem next_exists (p : Int → Bool) (now u : Int) (hu : within now u = true) (hp : p u = true) :
    nextFire p false now ≠ none := by
  intro h
  have := next_absent p now h u hu
  rw [hp] at this
  cases this

theorem next_paused (p : Int → Bool) (now : Int) : nextFire p true now = none := rfl

/-- Same table as `day_selected`. -/
def daySelected (month domR dowR dom dow : Bool) : Bool :=
  month &&
    match domR, dowR with
    | true, true => dom || dow
    | true, false => dom
    | false, true => dow
    | false, false => true

theorem day_table (month domR dowR dom dow : Bool) :
    daySelected month domR dowR dom dow =
      (month && ((domR && dom) || (dowR && dow) || (!domR && !dowR))) := by
  cases month <;> cases domR <;> cases dowR <;> cases dom <;> cases dow <;> rfl

structure Source where
  id : Nat
  cron : Bool
  paused : Bool
  deriving DecidableEq

def target (id : Nat) (s : Source) : Bool := s.cron && s.id == id

def pause (id : Nat) (s : Source) : Source :=
  match target id s with
  | true => { s with paused := true }
  | false => s

/-- The guard of `cancel_decide` followed by the patch. -/
def cancel (sources : List Source) (id : Nat) : Option (List Source) :=
  match sources.any (target id) with
  | true => some (sources.map (pause id))
  | false => none

theorem cancel_refuses (sources : List Source) (id : Nat) (h : sources.any (target id) = false) :
    cancel sources id = none := by
  simp only [cancel, h]

theorem pause_other (id : Nat) (s : Source) (h : target id s = false) : pause id s = s := by
  simp only [pause, h]

theorem pause_hit (id : Nat) (s : Source) (h : target id s = true) :
    pause id s = { s with paused := true } := by
  simp only [pause, h]

theorem pause_keeps_identity (id : Nat) (s : Source) :
    (pause id s).id = s.id ∧ (pause id s).cron = s.cron := by
  unfold pause
  cases target id s <;> exact ⟨rfl, rfl⟩

theorem pause_twice (id : Nat) (s : Source) : pause id (pause id s) = pause id s := by
  cases h : target id s with
  | false => rw [pause_other id s h, pause_other id s h]
  | true =>
    have h2 : target id { s with paused := true } = true := h
    rw [pause_hit id s h, pause_hit id _ h2]

theorem cancel_update (sources out : List Source) (id : Nat) (h : cancel sources id = some out) :
    out = sources.map (pause id) := by
  unfold cancel at h
  cases ha : sources.any (target id) with
  | true =>
    rw [ha] at h
    exact (Option.some.inj h).symm
  | false =>
    rw [ha] at h
    cases h

-- Boundary vectors for the comparisons used in Odin.
example : within 100 100 = false := by decide
example : within 100 101 = true := by decide
example : within 100 (100 + 316224000) = true := by decide
example : within 100 (100 + 316224001) = false := by decide
example : within 100 99 = false := by decide
example : scan (fun t => t % 60 == 0) 59 1 120 = some 60 := by decide
example : scan (fun t => t % 60 == 0) 60 1 120 = some 120 := by decide
example : scan (fun t => t % 60 == 0) 61 1 120 = some 120 := by decide
example : cancel [⟨1, false, false⟩] 1 = none := by decide
example : cancel [⟨1, true, false⟩, ⟨2, true, false⟩] 2 = some [⟨1, true, false⟩, ⟨2, true, true⟩] := by
  decide

end EventSchedules
