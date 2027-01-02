namespace SchedulePreview

inductive Token where
  | dryRun | readOnly | other
  deriving DecidableEq

def flag : Token → Bool
  | .dryRun | .readOnly => true
  | .other => false

def intent (initial : Bool) (tokens : List Token) : Bool :=
  tokens.foldl (fun seen token => seen || flag token) initial

theorem intent_membership (tokens : List Token) (initial : Bool) :
    intent initial tokens = (initial || decide (Token.dryRun ∈ tokens ∨ Token.readOnly ∈ tokens)) := by
  induction tokens generalizing initial with
  | nil => simp [intent]
  | cons token rest ih =>
    change intent (initial || flag token) rest = _
    rw [ih]
    cases token <;> simp [flag, List.mem_cons]

inductive Operation where
  | invalid | list | inspect | cancel
  deriving DecidableEq

inductive Admission where
  | usage | help | read | cancel
  deriving DecidableEq

def admission (syntaxOK help arityOK : Bool) (op : Operation) (tokens : List Token) : Admission :=
  if !syntaxOK then .usage
  else if help then .help
  else if !arityOK then .usage
  else match op with
    | .invalid => .usage
    | .list | .inspect => .read
    | .cancel => if intent false tokens then .usage else .cancel

def execute (decision : Admission) (store : α) (read cancel : α → α) : α × List Admission :=
  match decision with
  | .usage | .help => (store, [])
  | .read => (read store, [.read])
  | .cancel => (cancel store, [.cancel])

theorem preview_refuses (tokens : List Token) (store : α) (read cancel : α → α)
    (h : Token.dryRun ∈ tokens ∨ Token.readOnly ∈ tokens) :
    admission true false true .cancel tokens = .usage ∧
      execute (admission true false true .cancel tokens) store read cancel = (store, []) := by
  simp [admission, intent_membership, h, execute]

theorem help_bypasses (op : Operation) (arity : Bool) (tokens : List Token)
    (store : α) (read cancel : α → α) :
    admission true true arity op tokens = .help ∧
      execute (admission true true arity op tokens) store read cancel = (store, []) := by
  simp [admission, execute]

theorem read_compatible (op : Operation) (tokens : List Token) (h : op = .list ∨ op = .inspect) :
    admission true false true op tokens = .read := by
  rcases h with h | h <;> subst op <;> rfl

theorem plain_delegates (tokens : List Token) (store : α) (read cancel : α → α)
    (h : ¬ (Token.dryRun ∈ tokens ∨ Token.readOnly ∈ tokens)) :
    execute (admission true false true .cancel tokens) store read cancel = (cancel store, [.cancel]) := by
  simp [admission, intent_membership, h, execute]

open EventSchedules

theorem plain_cancel_missing (tokens : List Token) (sources : List Source) (id : Nat)
    (plain : ¬ (Token.dryRun ∈ tokens ∨ Token.readOnly ∈ tokens))
    (missing : sources.any (target id) = false) :
    execute (admission true false true .cancel tokens) (some sources) (fun x => x)
        (fun rows => rows.bind (fun ss => cancel ss id)) = (none, [.cancel]) := by
  rw [plain_delegates tokens _ _ _ plain]
  change (cancel sources id, [Admission.cancel]) = _
  rw [cancel_refuses sources id missing]

theorem plain_cancel_updates (tokens : List Token) (sources out : List Source) (id : Nat)
    (plain : ¬ (Token.dryRun ∈ tokens ∨ Token.readOnly ∈ tokens))
    (success : cancel sources id = some out) :
    execute (admission true false true .cancel tokens) (some sources) (fun x => x)
        (fun rows => rows.bind (fun ss => cancel ss id)) = (some (sources.map (pause id)), [.cancel]) ∧
      out.map (pause id) = out := by
  rw [plain_delegates tokens _ _ _ plain]
  change (cancel sources id, [Admission.cancel]) = _ ∧ _
  have updated := cancel_update sources out id success
  constructor
  · rw [success, updated]
  · rw [updated, List.map_map]
    exact congrArg (fun f => sources.map f) (funext (pause_twice id))

end SchedulePreview
