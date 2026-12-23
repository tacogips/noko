-- Proofs for the pure decisions of `odin/pkgview` (see decide.odin):
--   1. The installed join accepts exactly when every claimed fact equals the
--      observed fact, including the ordered workflow pairs.
--   2. Ready implies the join, a nonempty definition set, complete
--      dependencies and no required loop issue.
--   3. Any sequence of refused or interrupted attempts keeps the previous
--      accepted value.
--   4. Filtering keeps a lock row exactly when a kept record has its name.
--   5. Init authority admits no destination with existing content.
-- Out of scope: Odin compilation, parsing, hashing, locking, publication.

namespace Pkgview

structure Facts where
  storeRoot : String
  lockRoot : String
  installation : String
  lockName : String
  generation : String
  name : String
  version : String
  kind : String
  pin : String
  fingerprint : String
  workflows : List (String × String)
  deriving DecidableEq

inductive Reason where
  | none | roots | evidence | identity | version | pin | fingerprint | workflows
  deriving DecidableEq

def compareFacts (c o : Facts) : Reason :=
  if c.storeRoot = o.storeRoot ∧ c.lockRoot = o.lockRoot ∧ c.installation = o.installation then
    if c.lockName = o.lockName ∧ c.generation = o.generation then
      if c.name = o.name ∧ c.kind = o.kind then
        if c.version = o.version then
          if c.pin = o.pin then
            if c.fingerprint = o.fingerprint then
              if c.workflows = o.workflows then Reason.none else Reason.workflows
            else Reason.fingerprint
          else Reason.pin
        else Reason.version
      else Reason.identity
    else Reason.evidence
  else Reason.roots

theorem compare_self (c : Facts) : compareFacts c c = Reason.none := by
  simp [compareFacts]

theorem compare_accepts_iff (c o : Facts) : compareFacts c o = Reason.none ↔ c = o := by
  constructor
  · intro h
    unfold compareFacts at h
    repeat' split at h
    all_goals first
      | (cases c; cases o; simp_all; done)
      | cases h
  · intro h
    subst h
    exact compare_self c

def ready (join : Reason) (definitions : Nat) (closure : Bool) (issues : Nat) : Bool :=
  decide (join = Reason.none) && decide (definitions ≠ 0) && closure && decide (issues = 0)

theorem ready_implies (c o : Facts) (definitions : Nat) (closure : Bool) (issues : Nat)
    (h : ready (compareFacts c o) definitions closure issues = true) :
    c = o ∧ definitions ≠ 0 ∧ closure = true ∧ issues = 0 := by
  simp only [ready, Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨(compare_accepts_iff c o).mp h.1.1.1, h.1.1.2, h.1.2, h.2⟩

def commit (previous candidate : Nat) (reason : Reason) (cancelled : Bool) : Nat :=
  match cancelled with
  | true => previous
  | false => if reason = Reason.none then candidate else previous

def refused (step : Nat × Reason × Bool) : Prop :=
  step.2.2 = true ∨ step.2.1 ≠ Reason.none

def runSteps (previous : Nat) : List (Nat × Reason × Bool) → Nat
  | [] => previous
  | step :: rest => runSteps (commit previous step.1 step.2.1 step.2.2) rest

theorem refusal_keeps (previous : Nat) (step : Nat × Reason × Bool) (h : refused step) :
    commit previous step.1 step.2.1 step.2.2 = previous := by
  unfold refused at h
  unfold commit
  cases hc : step.2.2 with
  | true => rfl
  | false =>
    cases h with
    | inl hx => simp [hc] at hx
    | inr hr => simp [hr]

theorem refusals_preserve (steps : List (Nat × Reason × Bool)) (previous : Nat)
    (h : ∀ step ∈ steps, refused step) : runSteps previous steps = previous := by
  induction steps generalizing previous with
  | nil => rfl
  | cons step rest ih =>
    simp only [runSteps]
    rw [refusal_keeps previous step (h step List.mem_cons_self)]
    exact ih previous (fun s hs => h s (List.mem_cons_of_mem step hs))

def selected (rows members : List String) : List String :=
  rows.filter (fun name => decide (name ∈ members))

theorem selected_iff (rows members : List String) (name : String) :
    name ∈ selected rows members ↔ name ∈ rows ∧ name ∈ members := by
  simp [selected]

def initAdmits (ancestor present directory : Bool) (entries : Nat) : Bool :=
  !ancestor && (!present || (directory && decide (entries = 0)))

theorem init_never_replaces (ancestor directory : Bool) (entries : Nat) (h : entries ≠ 0) :
    initAdmits ancestor true directory entries = false := by
  simp [initAdmits, h]

def sample : Facts :=
  { storeRoot := "s", lockRoot := "l", installation := "i", lockName := "n", generation := "g",
    name := "p", version := "1", kind := "workflow", pin := "d", fingerprint := "f",
    workflows := [("one", "a"), ("two", "b")] }

example : compareFacts sample sample = Reason.none := compare_self sample
example : compareFacts { sample with pin := "x" } sample = Reason.pin := by
  simp [compareFacts, sample]
example : compareFacts { sample with workflows := [("two", "b"), ("one", "a")] } sample = Reason.workflows := by
  simp [compareFacts, sample]
example : runSteps 1 [(2, Reason.pin, false), (3, Reason.none, true)] = 1 := by
  simp [runSteps, commit]
example : selected ["a", "b"] ["b"] = ["b"] := by
  simp [selected]

end Pkgview
