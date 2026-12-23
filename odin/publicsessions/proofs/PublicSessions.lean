-- Laws of the public session reads
-- (docs/migration/noko-legacy-graphql-public-sessions.md). The status part
-- restates the lifecycle and filter tables of odin/publicsessions. The rollup
-- part is the admit decision applied to any candidate order, so it covers the
-- preorder walk. Store reads, ordering and projection are checked by the Odin,
-- Quint and process gates. The depth and node caps are parameters here.

namespace PublicSessions

inductive Cause
  | unset | succeeded | failed | stepLimit | timeout | cancelled | stalled
  | ambiguous | exhausted | internal | outOfMemory
  deriving DecidableEq

inductive Status
  | created | paused | running | completed | cancelled | failed
  deriving DecidableEq

def lifecycle : Cause → Nat → Bool → Option Status
  | _, 0, _ => none
  | .unset, 1, _ => some .created
  | .unset, _ + 2, true => some .paused
  | .unset, _ + 2, false => some .running
  | .succeeded, _ + 1, _ => some .completed
  | .cancelled, _ + 1, _ => some .cancelled
  | _, _ + 1, _ => some .failed

def nonterminal : List Status := [.created, .paused, .running]

def table : List (String × List Status) :=
  [("created", [.created]), ("paused", [.paused]), ("suspended", [.paused]),
   ("running", [.running]), ("nonterminal", nonterminal), ("completed", [.completed]),
   ("cancelled", [.cancelled]), ("failed", [.failed])]

def parse (text : String) : Option (List Status) := table.lookup text

theorem lookup_absent {β : Type} (key : String) :
    ∀ xs : List (String × β), key ∉ xs.map Prod.fst → xs.lookup key = none
  | [], _ => rfl
  | (k, v) :: rest, h => by
    have differs : (key == k) = false := by
      rw [beq_eq_false_iff_ne]
      intro e
      exact h (by simp [e])
    have tail : key ∉ rest.map Prod.fst := fun m => h (List.mem_cons_of_mem _ m)
    simp only [List.lookup, differs]
    exact lookup_absent key rest tail

theorem unknown_status_refused (text : String) (h : text ∉ table.map Prod.fst) :
    parse text = none :=
  lookup_absent text table h

theorem nonterminal_iff_no_cause (c : Cause) (rev : Nat) (wait : Bool) (s : Status)
    (h : lifecycle c rev wait = some s) : s ∈ nonterminal ↔ c = Cause.unset := by
  revert h
  match rev with
  | 0 => cases c <;> simp [lifecycle]
  | 1 => cases c <;> cases wait <;> cases s <;> simp [lifecycle, nonterminal]
  | n + 2 => cases c <;> cases wait <;> cases s <;> simp [lifecycle, nonterminal]

theorem completed_iff_succeeded (c : Cause) (rev : Nat) (wait : Bool) (s : Status)
    (h : lifecycle c rev wait = some s) : s = Status.completed ↔ c = Cause.succeeded := by
  revert h
  match rev with
  | 0 => cases c <;> simp [lifecycle]
  | 1 => cases c <;> cases wait <;> cases s <;> simp [lifecycle]
  | n + 2 => cases c <;> cases wait <;> cases s <;> simp [lifecycle]

theorem cancelled_iff_cancelled (c : Cause) (rev : Nat) (wait : Bool) (s : Status)
    (h : lifecycle c rev wait = some s) : s = Status.cancelled ↔ c = Cause.cancelled := by
  revert h
  match rev with
  | 0 => cases c <;> simp [lifecycle]
  | 1 => cases c <;> cases wait <;> cases s <;> simp [lifecycle]
  | n + 2 => cases c <;> cases wait <;> cases s <;> simp [lifecycle]

theorem paused_needs_a_pending_wait (c : Cause) (rev : Nat) (wait : Bool)
    (h : lifecycle c rev wait = some Status.paused) :
    c = Cause.unset ∧ wait = true ∧ 1 < rev := by
  revert h
  match rev with
  | 0 => cases c <;> simp [lifecycle]
  | 1 => cases c <;> cases wait <;> simp [lifecycle]
  | n + 2 => cases c <;> cases wait <;> simp [lifecycle]

structure State where
  visited : List Nat
  truncated : Bool

structure Candidate where
  id : Nat
  depth : Nat

def skipped (limit cap : Nat) (s : State) (c : Candidate) : Prop :=
  c.id ∉ s.visited ∧ (limit ≤ s.visited.length ∨ cap < c.depth)

def step (limit cap : Nat) (s : State) (c : Candidate) : State :=
  if c.id ∈ s.visited then s
  else if limit ≤ s.visited.length ∨ cap < c.depth then { s with truncated := true }
  else { s with visited := c.id :: s.visited }

def run (limit cap : Nat) : State → List Candidate → State
  | s, [] => s
  | s, c :: cs => run limit cap (step limit cap s c) cs

def start (root : Nat) : State := { visited := [root], truncated := false }

def Bounded (limit : Nat) (s : State) : Prop := s.visited.Nodup ∧ s.visited.length ≤ limit

theorem step_keeps (limit cap : Nat) (s : State) (c : Candidate) (h : Bounded limit s) :
    Bounded limit (step limit cap s c) := by
  unfold step
  by_cases known : c.id ∈ s.visited
  · simp only [known, ite_true]
    exact h
  · by_cases full : limit ≤ s.visited.length ∨ cap < c.depth
    · simp only [known, full, ite_true, ite_false]
      exact h
    · simp only [known, full, ite_false]
      have room : s.visited.length < limit := Nat.lt_of_not_le (fun x => full (Or.inl x))
      exact ⟨List.nodup_cons.mpr ⟨known, h.1⟩, room⟩

theorem run_keeps (limit cap : Nat) (cs : List Candidate) :
    ∀ s : State, Bounded limit s → Bounded limit (run limit cap s cs) := by
  induction cs with
  | nil => intro s h; exact h
  | cons c cs ih => intro s h; exact ih _ (step_keeps limit cap s c h)

-- No id is visited twice and the visited count stays within a positive limit.
theorem rollup_is_bounded (limit cap root : Nat) (cs : List Candidate) (positive : 0 < limit) :
    Bounded limit (run limit cap (start root) cs) :=
  run_keeps limit cap cs (start root) ⟨by simp [start], positive⟩

theorem step_truncated_iff (limit cap : Nat) (s : State) (c : Candidate) :
    (step limit cap s c).truncated = true ↔ s.truncated = true ∨ skipped limit cap s c := by
  unfold step skipped
  by_cases known : c.id ∈ s.visited
  · simp [known]
  · by_cases full : limit ≤ s.visited.length ∨ cap < c.depth
    · simp [known, full]
    · simp [known, full]

def SkippedOn (limit cap : Nat) : State → List Candidate → Prop
  | _, [] => False
  | s, c :: cs => skipped limit cap s c ∨ SkippedOn limit cap (step limit cap s c) cs

-- Truncated is set exactly when some unvisited candidate was skipped by a cap.
theorem run_truncated_iff (limit cap : Nat) (cs : List Candidate) :
    ∀ s : State, (run limit cap s cs).truncated = true ↔
      s.truncated = true ∨ SkippedOn limit cap s cs := by
  induction cs with
  | nil => intro s; simp [run, SkippedOn]
  | cons c cs ih =>
    intro s
    simp only [run, SkippedOn]
    rw [ih, step_truncated_iff, or_assoc]

#print axioms unknown_status_refused
#print axioms nonterminal_iff_no_cause
#print axioms rollup_is_bounded
#print axioms run_truncated_iff

end PublicSessions
