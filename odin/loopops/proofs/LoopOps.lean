/-
The pure decision laws of `noko loop diff|promote|recover|start`
(docs/migration/noko-legacy-loop-ops.md). This says nothing about files,
stores, locks or the run host. A readiness check is one Boolean fact of the
decoded metadata, and a start tail is its closed token classes.
-/
namespace NokoLoopOps

inductive RecoveryError
  | conflicting
  | missing
  | noGates
  | gateNotFound
  deriving DecidableEq, Repr

def lookup (gate : String) : List (String × String) → Option String
  | [] => none
  | (g, s) :: rest => if g = gate then some s else lookup gate rest

def selectRecovery (fromStep fromGate : Option String) (table : List (String × String)) :
    Except RecoveryError String :=
  match fromStep, fromGate with
  | some _, some _ => .error .conflicting
  | none, none => .error .missing
  | some s, none => .ok s
  | none, some g =>
    match table with
    | [] => .error .noGates
    | e :: es =>
      match lookup g (e :: es) with
      | some s => .ok s
      | none => .error .gateNotFound

theorem both_conflict (a b : String) (t : List (String × String)) :
    selectRecovery (some a) (some b) t = .error .conflicting := rfl

theorem neither_missing (t : List (String × String)) :
    selectRecovery none none t = .error .missing := rfl

theorem empty_table (g : String) : selectRecovery none (some g) [] = .error .noGates := rfl

theorem unknown_gate (g : String) (t : List (String × String)) (filled : t ≠ [])
    (h : lookup g t = none) : selectRecovery none (some g) t = .error .gateNotFound := by
  cases t with
  | nil => exact absurd rfl filled
  | cons e es => simp [selectRecovery, h]

theorem succeeds_iff (fs fg : Option String) (t : List (String × String)) :
    (∃ s, selectRecovery fs fg t = .ok s) ↔
      (fg = none ∧ ∃ s, fs = some s) ∨ (fs = none ∧ ∃ g s, fg = some g ∧ lookup g t = some s) := by
  cases fs with
  | some a =>
    cases fg with
    | some b => simp [selectRecovery]
    | none => simp [selectRecovery]
  | none =>
    cases fg with
    | none => simp [selectRecovery]
    | some g =>
      cases t with
      | nil => simp [selectRecovery, lookup]
      | cons e es =>
        cases h : lookup g (e :: es) with
        | none => simp [selectRecovery, h]
        | some s => simp [selectRecovery, h]

/-- `none` is the missing baseline refusal. -/
def selectBaseline (explicit stored : Option Nat) : Option Nat :=
  match explicit with
  | some e => some e
  | none => stored

theorem explicit_wins (e : Nat) (stored : Option Nat) : selectBaseline (some e) stored = some e := rfl

theorem stored_fallback (s : Nat) : selectBaseline none (some s) = some s := rfl

theorem missing_iff (e s : Option Nat) : selectBaseline e s = none ↔ e = none ∧ s = none := by
  cases e with
  | none => simp [selectBaseline]
  | some v => simp [selectBaseline]

structure Metadata where
  checks : List Bool
  warnings : Nat

def issues (m : Metadata) : Nat := (m.checks.filter (fun passed => !passed)).length

structure Verdict where
  ready : Bool
  issueCount : Nat
  warningCount : Nat

/-- `none` is the absent loop metadata refusal. -/
def evaluateReadiness : Option Metadata → Option Verdict
  | none => none
  | some m => some ⟨issues m == 0, issues m, m.warnings⟩

theorem absent_refused : evaluateReadiness none = none := rfl

theorem ready_iff_no_issues (m : Metadata) (v : Verdict) (h : evaluateReadiness (some m) = some v) :
    v.ready = true ↔ v.issueCount = 0 := by
  have same : v = ⟨issues m == 0, issues m, m.warnings⟩ := (Option.some.inj h).symm
  subst same
  exact beq_iff_eq

theorem warnings_never_alter (checks : List Bool) (w w' : Nat) :
    (evaluateReadiness (some ⟨checks, w⟩)).map Verdict.ready =
      (evaluateReadiness (some ⟨checks, w'⟩)).map Verdict.ready := rfl

inductive Token
  | endpoint
  | reviewFlag
  | store
  | other
  deriving DecidableEq, Repr

inductive Route
  | review
  | durable
  | standalone
  deriving DecidableEq, Repr

inductive Refusal
  | remoteUnsupported
  | misplacedStore
  deriving DecidableEq, Repr

def classifyStart (tail : List Token) : Except Refusal Route :=
  if Token.endpoint ∈ tail then .error .remoteUnsupported
  else if Token.reviewFlag ∈ tail then .ok .review
  else if tail.head? = some Token.store then .ok .durable
  else if Token.store ∈ tail then .error .misplacedStore
  else .ok .standalone

theorem endpoint_refused (tail : List Token) (h : Token.endpoint ∈ tail) :
    classifyStart tail = .error .remoteUnsupported := by
  simp [classifyStart, h]

theorem local_tail_has_one_route (tail : List Token) (h : Token.endpoint ∉ tail) :
    (∃ r, classifyStart tail = .ok r) ∨ classifyStart tail = .error .misplacedStore := by
  unfold classifyStart
  split
  · exact absurd ‹_› h
  · split
    · exact Or.inl ⟨_, rfl⟩
    · split
      · exact Or.inl ⟨_, rfl⟩
      · split
        · exact Or.inr rfl
        · exact Or.inl ⟨_, rfl⟩

/-! Boundary examples. -/

example : selectRecovery none (some "g") [("g", "s")] = .ok "s" := by
  simp [selectRecovery, lookup]
example : selectBaseline none none = none := rfl
example : (evaluateReadiness (some ⟨[], 3⟩)).map Verdict.ready = some true := rfl
example : (evaluateReadiness (some ⟨[true, false], 0⟩)).map Verdict.issueCount = some 1 := rfl
example : classifyStart [Token.reviewFlag, Token.endpoint] = .error .remoteUnsupported := by
  simp [classifyStart]
example : classifyStart [Token.other, Token.store] = .error .misplacedStore := by
  simp [classifyStart]

end NokoLoopOps
