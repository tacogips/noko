-- Decision obligations for odin/workplan.
--
-- Scope: a model of `decide` over natural-number tags (0 register .. 9 promote
-- and 23 unlink .. 26 unblock are edits, 10 list, 11 lanes, 12 show are reads). The theorems say that a
-- dispatch can only come out of an edit whose tag, grant, topic and expected
-- version all match the request and the snapshot, that a read never
-- dispatches, that every edit with a missing grant or a stale version is
-- rejected, and that one decision carries at most one dispatch. The link to
-- production is the Quint model odin/workplan/model.qnt replayed through the
-- real decide (odin/workplan/replay) and the native tests in plan_test.odin.
-- No `sorry`, no admits, no added axioms.

namespace WorkPlan

structure Cap where
  store : Bool
  profile : Nat
  target : Nat
  write : Bool
  grant : Nat
  gop : Nat
  gtopic : Nat
  hasExp : Bool
  exp : Nat

structure Facts where
  ver : Nat
  registered : Bool
  ra : Nat
  rb : Nat
  rc : Nat
  rr : Nat

inductive Refusal where
  | none
  | deniedStore
  | deniedProfile
  | deniedTarget
  | deniedWrite
  | deniedOperation
  | deniedTopic
  | deniedVersion
  | writeOnRead
  | staleStore
  | missingTopic
  | missingTask
  | missingComment
  | scopeMismatch
  | alreadyPromoted

inductive Decision where
  | reject (why : Refusal)
  | query (op : Nat)
  | dispatch (op : Nat) (exp : Nat)

def isEdit (op : Nat) : Bool := decide (op ≤ 9 ∨ (23 ≤ op ∧ op ≤ 26))

/-- Every grant an edit needs. -/
def grantOk (op t : Nat) (c : Cap) : Bool :=
  c.store && decide (c.profile = 1) && decide (c.target = 1) && c.write &&
    decide (c.grant = 2) && decide (c.gop = op) && decide (c.gtopic = t) && c.hasExp

/-- A read carries a store and no write authority at all. -/
def readOk (c : Cap) : Bool :=
  c.store && !c.write && decide (c.profile = 0) && decide (c.target = 0) &&
    decide (c.grant = 0) && !c.hasExp

def grantWhy (op t : Nat) (c : Cap) : Refusal :=
  if c.store = false then Refusal.deniedStore
  else if c.profile ≠ 1 then Refusal.deniedProfile
  else if c.target ≠ 1 then Refusal.deniedTarget
  else if c.write = false then Refusal.deniedWrite
  else if c.grant ≠ 2 ∨ c.gop ≠ op then Refusal.deniedOperation
  else if c.gtopic ≠ t then Refusal.deniedTopic
  else if c.hasExp = false then Refusal.deniedVersion
  else Refusal.none

def readWhy (c : Cap) : Refusal :=
  if c.store = false then Refusal.deniedStore else Refusal.writeOnRead

def refRefusal (r : Nat) : Refusal :=
  if r = 1 then Refusal.missingTask else if r = 2 then Refusal.scopeMismatch else Refusal.none

/-- Topic, object and comment scope after the version check. -/
def scope (op : Nat) (f : Facts) : Option Refusal :=
  if op ≠ 0 ∧ op ≠ 1 ∧ f.registered = false then some Refusal.missingTopic
  else if f.ra = 1 ∨ f.ra = 2 then some (refRefusal f.ra)
  else if f.rb = 1 ∨ f.rb = 2 then some (refRefusal f.rb)
  else if op = 8 ∧ f.rr = 1 then some Refusal.missingComment
  else if op = 8 ∧ f.rr = 2 then some Refusal.scopeMismatch
  else if op = 9 ∧ (f.rc = 0 ∨ f.rc = 1) then some Refusal.missingComment
  else if op = 9 ∧ f.rc = 2 then some Refusal.scopeMismatch
  else if op = 9 ∧ f.rc = 4 then some Refusal.alreadyPromoted
  else none

def decide' (op t : Nat) (c : Cap) (f : Facts) : Decision :=
  if isEdit op = true then
    if grantOk op t c = true then
      if f.ver = c.exp then
        match scope op f with
        | some w => Decision.reject w
        | none => Decision.dispatch op c.exp
      else Decision.reject Refusal.staleStore
    else Decision.reject (grantWhy op t c)
  else
    if readOk c = true then Decision.query op else Decision.reject (readWhy c)

/-- Number of commands one decision hands to the board. -/
def dispatches : Decision → Nat
  | Decision.dispatch _ _ => 1
  | _ => 0

theorem grantOk_unpack {op t : Nat} {c : Cap} (h : grantOk op t c = true) :
    c.store = true ∧ c.profile = 1 ∧ c.target = 1 ∧ c.write = true ∧ c.grant = 2 ∧
      c.gop = op ∧ c.gtopic = t ∧ c.hasExp = true := by
  simp only [grantOk, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, h8⟩ := h
  exact ⟨h1, h2, h3, h4, h5, h6, h7, h8⟩

/-- A dispatch needs an edit tag, every grant matching the request, the
current store version, and carries the request tag and the expected version. -/
theorem dispatch_sound {op t o e : Nat} {c : Cap} {f : Facts}
    (h : decide' op t c f = Decision.dispatch o e) :
    isEdit op = true ∧ grantOk op t c = true ∧ f.ver = c.exp ∧ o = op ∧ e = c.exp := by
  unfold decide' at h
  by_cases h1 : isEdit op = true
  · by_cases h2 : grantOk op t c = true
    · by_cases h3 : f.ver = c.exp
      · simp [h1, h2, h3] at h
        cases hs : scope op f with
        | some w => simp [hs] at h
        | none =>
          simp [hs] at h
          exact ⟨h1, h2, h3, h.1.symm, h.2.symm⟩
      · simp [h1, h2, h3] at h
    · simp [h1, h2] at h
  · by_cases h4 : readOk c = true
    · simp [h1, h4] at h
    · simp [h1, h4] at h

/-- Reads never dispatch. -/
theorem read_never_dispatch {op t : Nat} {c : Cap} {f : Facts} (hr : isEdit op = false) :
    ∀ o e, decide' op t c f ≠ Decision.dispatch o e := by
  intro o e h
  unfold decide' at h
  by_cases h4 : readOk c = true
  · simp [hr, h4] at h
  · simp [hr, h4] at h

/-- A stale expected version rejects every otherwise admitted edit. -/
theorem stale_rejects {op t : Nat} {c : Cap} {f : Facts} (he : isEdit op = true)
    (hg : grantOk op t c = true) (hv : f.ver ≠ c.exp) :
    decide' op t c f = Decision.reject Refusal.staleStore := by
  unfold decide'
  simp [he, hg, hv]

/-- An edit lacking a grant is rejected, never dispatched. -/
theorem ungranted_rejects {op t : Nat} {c : Cap} {f : Facts} (he : isEdit op = true)
    (hg : grantOk op t c = false) :
    decide' op t c f = Decision.reject (grantWhy op t c) := by
  unfold decide'
  simp [he, hg]

/-- The grant names exactly the requested operation and topic. -/
theorem grant_binds_operation {op t : Nat} {c : Cap} (h : grantOk op t c = true) :
    c.gop = op ∧ c.gtopic = t := by
  have := grantOk_unpack h
  exact ⟨this.2.2.2.2.2.1, this.2.2.2.2.2.2.1⟩

/-- One decision hands at most one command to the board. -/
theorem at_most_one_dispatch (d : Decision) : dispatches d ≤ 1 := by
  cases d <;> simp [dispatches]

/-- A dispatch carries the version the request expected. -/
theorem dispatch_carries_expected {op t o e : Nat} {c : Cap} {f : Facts}
    (h : decide' op t c f = Decision.dispatch o e) : e = f.ver := by
  obtain ⟨_, _, h3, _, h5⟩ := dispatch_sound h
  omega

end WorkPlan
