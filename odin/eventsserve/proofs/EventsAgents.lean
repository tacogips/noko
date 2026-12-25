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
    | (simp_all [ranked, withinLimit, Access.rank]; done)
    | (simp_all [ranked, withinLimit, Access.rank]; omega)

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

#print axioms accepted_append_fits
#print axioms launch_needs_grant
#print axioms launch_within_limit
#print axioms no_agents_in_process
#print axioms last_wins

end EventsAgents
