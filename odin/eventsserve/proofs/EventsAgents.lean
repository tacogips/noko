/-!
Decisions of events that start agent workflows: who may launch, under which
ceiling, and that a correction replaces the first receipt. The model mirrors
`agent_verdict` and `match_and_deduplicate` of odin/eventsserve. Process control,
file locks and runhost are native obligations and are not modeled.
-/

namespace EventsAgents

inductive Access where
  | unstated
  | none
  | readOnly
  | workspaceWrite
  | full
deriving DecidableEq

def Access.rank : Access → Nat
  | .unstated => 0
  | .none => 1
  | .readOnly => 2
  | .workspaceWrite => 3
  | .full => 4

structure Facts where
  agents : Bool
  mock : Bool
  granted : Bool
  routeOk : Bool
  level : Access
  limit : Access

inductive Verdict where
  | refused
  | inProcess
  | launch
  | mock
  | notGranted
  | aboveLimit
  | route
deriving DecidableEq

def ranked (a : Access) : Bool := decide (2 ≤ a.rank)

def withinLimit (level limit : Access) : Bool := decide (level.rank ≤ limit.rank)

def verdict (f : Facts) : Verdict :=
  if !f.agents then .inProcess
  else if f.mock then .mock
  else if !f.granted then .notGranted
  else if !(ranked f.level) || !(ranked f.limit) then .refused
  else if !(withinLimit f.level f.limit) then .aboveLimit
  else if !f.routeOk then .route
  else .launch

theorem launch_needs_grant (f : Facts) (h : verdict f = .launch) :
    f.granted = true ∧ f.mock = false ∧ f.agents = true := by
  unfold verdict at h
  repeat' split at h
  all_goals first | contradiction | simp_all

theorem launch_within_limit (f : Facts) (h : verdict f = .launch) :
    Access.readOnly.rank ≤ f.level.rank ∧ f.level.rank ≤ f.limit.rank := by
  unfold verdict at h
  repeat' split at h
  all_goals first
    | contradiction
    | (simp only [ranked, withinLimit, Bool.or_eq_true, Bool.not_eq_true', decide_eq_false_iff_not,
        not_or, Nat.not_le, Nat.not_lt] at *
       have low : Access.readOnly.rank = 2 := rfl
       omega)

theorem no_agents_in_process (f : Facts) : verdict f = .inProcess ↔ f.agents = false := by
  constructor
  · intro h
    unfold verdict at h
    repeat' split at h
    all_goals first | contradiction | simp_all
  · intro h
    simp [verdict, h]

inductive Kind where
  | dispatched
  | failed
deriving DecidableEq

/-- The state of a key is the kind of its last line. -/
def state (log : List (Nat × Kind)) (key : Nat) : Option Kind :=
  (log.filter (fun entry => entry.1 == key)).getLast?.map (·.2)

theorem last_wins (log : List (Nat × Kind)) (key : Nat) :
    state (log ++ [(key, Kind.failed)]) key = some Kind.failed ∧
      (log ++ [(key, Kind.failed)]).any (fun entry => entry.1 == key) = true := by
  constructor
  · simp [state, List.filter_append]
  · simp

/-- A log takes `length` more bytes only up to the size a reader accepts.
Mirrors `log_fits`. -/
def fits (size length limit : Nat) : Bool :=
  decide (size ≤ limit) && decide (length ≤ limit - size)

theorem accepted_append_fits (size length limit : Nat) (h : fits size length limit = true) :
    size + length ≤ limit := by
  simp [fits] at h
  omega

/-- Mirrors `MAX_NODES`, the cap of a document from outside. -/
def inputNodes : Nat := 65536

/-- Mirrors `MAX_RECEIPT_NODES`: `ENVELOPE_NODES` is 4 and `RECEIPT_NODES` is 8. -/
def receiptNodes : Nat := inputNodes + 4 + 8

/-- A log line holds the payload, four envelope nodes outside it, seven record
nodes and one more when the access is stated. -/
def lineNodes (payload : Nat) (access : Bool) : Nat :=
  payload + 4 + 7 + (if access then 1 else 0)

/-- Every line written for an admitted payload is read again. -/
theorem admitted_line_readable (payload : Nat) (access : Bool) (h : payload ≤ inputNodes) :
    lineNodes payload access ≤ receiptNodes := by
  unfold lineNodes receiptNodes
  cases access <;> simp <;> omega

/-- The allowance is no larger than the longest line needs. -/
theorem receipt_allowance_is_tight : lineNodes inputNodes true = receiptNodes := by
  rfl

#print axioms admitted_line_readable
#print axioms receipt_allowance_is_tight
#print axioms accepted_append_fits
#print axioms launch_needs_grant
#print axioms launch_within_limit
#print axioms no_agents_in_process
#print axioms last_wins

def retainedLaunch (current selected : Bool) (f : Facts) : Bool :=
  current && selected && decide (verdict f = .launch)

theorem redispatch_launch_needs_current_grant (current selected : Bool) (f : Facts)
    (h : retainedLaunch current selected f = true) :
    current = true ∧ selected = true ∧ f.granted = true ∧
    Access.readOnly.rank ≤ f.level.rank ∧ f.level.rank ≤ f.limit.rank := by
  simp [retainedLaunch] at h
  exact ⟨h.1.1, h.1.2, (launch_needs_grant f h.2).1, launch_within_limit f h.2⟩

def projectOrdinary (rows : List ((Nat × Kind) × Bool)) : List (Nat × Kind) :=
  (rows.filter (fun row => !row.2)).map Prod.fst

theorem redispatch_correction_last_wins (rows : List ((Nat × Kind) × Bool)) (key : Nat) :
    state (projectOrdinary (rows ++ [((key, .dispatched), true), ((key, .failed), false)]))
      key = some .failed := by
  simpa [projectOrdinary, List.filter_append] using (last_wins (projectOrdinary rows) key).1

theorem redispatch_line_readable (payload : Nat) (h : payload ≤ inputNodes - 2) :
    lineNodes payload true + 2 ≤ receiptNodes := by
  unfold lineNodes receiptNodes inputNodes at *
  simp
  omega

theorem redispatch_escaped_line_fits (size base lineage limit : Nat)
    (h : fits size (base + lineage) limit = true) : size + base + lineage ≤ limit := by
  have bound := accepted_append_fits size (base + lineage) limit h
  omega

#print axioms redispatch_launch_needs_current_grant
#print axioms redispatch_correction_last_wins
#print axioms redispatch_line_readable
#print axioms redispatch_escaped_line_fits

end EventsAgents
