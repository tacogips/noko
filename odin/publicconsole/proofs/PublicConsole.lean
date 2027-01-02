/-!
Model of the decisions in `odin/publicconsole/publicconsole.odin`. Store
reads, run receipts and transport admission are native obligations and are not
proved here.
-/

namespace PublicConsole

inductive Outcome where
  | ok
  | unauthenticated
  | consoleUnavailable
  deriving DecidableEq

structure Grant where
  composite : Bool
  console : Bool
  store : Bool

structure Caller where
  authenticated : Bool
  readScope : Bool
  live : Bool

structure Reading where
  overview : Bool
  sources : Nat
  storeOk : Bool
  maxRevision : Nat
  runsOk : Bool

def published (g : Grant) : Bool := g.composite && g.console && g.store

/- Production `admit`. -/
def admission (g : Grant) (c : Caller) : Outcome :=
  if c.authenticated && c.readScope && c.live && published g then .ok else .unauthenticated

def maxAccepted : Nat := 2147483647

def revisionOk (revision : Nat) : Bool := decide (revision ≤ maxAccepted)

def overviewReady (overview : Bool) (sources : Nat) : Bool := !overview || decide (0 < sources)

def classify (entry : Outcome) (r : Reading) : Outcome :=
  if entry = .ok then
    if overviewReady r.overview r.sources && r.storeOk && revisionOk r.maxRevision && (!r.overview || r.runsOk) then
      .ok
    else .consoleUnavailable
  else entry

def shown (total : Nat) : Nat := total

theorem accepted_requires_grant (g : Grant) (c : Caller) (h : admission g c = .ok) :
    c.authenticated = true ∧ c.readScope = true ∧ c.live = true ∧
      g.composite = true ∧ g.console = true ∧ g.store = true := by
  obtain ⟨composite, console, store⟩ := g
  obtain ⟨authenticated, readScope, live⟩ := c
  revert h
  cases composite <;> cases console <;> cases store <;> cases authenticated <;> cases readScope <;>
    cases live <;> decide

theorem unauthenticated_never_reads (g : Grant) (c : Caller) (r : Reading) (h : c.authenticated = false) :
    classify (admission g c) r = .unauthenticated := by
  have refused : admission g c = .unauthenticated := by simp [admission, h]
  simp [classify, refused]

theorem store_failure_is_unavailable (r : Reading) (h : r.storeOk = false) :
    classify .ok r = .consoleUnavailable := by
  simp [classify, h]

theorem missing_sources_are_unavailable (r : Reading) (h : r.overview = true) (empty : r.sources = 0) :
    classify .ok r = .consoleUnavailable := by
  simp [classify, overviewReady, h, empty]

theorem run_drift_is_unavailable (r : Reading) (h : r.overview = true) (drift : r.runsOk = false) :
    classify .ok r = .consoleUnavailable := by
  simp [classify, h, drift]

theorem revision_overflow_is_unavailable (r : Reading) (h : maxAccepted < r.maxRevision) :
    classify .ok r = .consoleUnavailable := by
  have over : revisionOk r.maxRevision = false := decide_eq_false (Nat.not_le.mpr h)
  simp [classify, over]

theorem accepted_revision_is_bounded (r : Reading) (h : classify .ok r = .ok) :
    r.maxRevision ≤ maxAccepted := by
  by_cases bounded : r.maxRevision ≤ maxAccepted
  · exact bounded
  · have over : revisionOk r.maxRevision = false := decide_eq_false bounded
    simp [classify, over] at h

theorem shown_never_truncates (total : Nat) : shown total = total := rfl

end PublicConsole
