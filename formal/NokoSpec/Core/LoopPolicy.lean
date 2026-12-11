import Std

namespace NokoSpec.Core.LoopPolicy

inductive EffectiveConvergencePolicy where
  | declared (maxVisits maxRepeated : Nat)
  | defaultPolicy (maxVisits maxRepeated : Nat)
  | authoredInactive | disabled
  deriving DecidableEq, Repr

/-- Runner policy selection (Riela `1ef4e014`): an authored `loop` block decides
alone; without one the default guard applies unless the session disabled it. -/
def effectiveConvergencePolicy (hasLoopBlock : Bool) (authoredEnabled : Option Bool)
    (disableDefault : Bool) (authoredMaxVisits authoredMaxRepeated : Nat) :
    EffectiveConvergencePolicy :=
  if hasLoopBlock then
    match authoredEnabled with
    | none => .authoredInactive
    | some true => .declared authoredMaxVisits authoredMaxRepeated
    | some false => .disabled
  else if disableDefault then .disabled
  else .defaultPolicy 4 2

theorem effectiveConvergencePolicy_total_and_default (v r : Nat) (e : Option Bool) (d : Bool) :
    effectiveConvergencePolicy false e false v r = .defaultPolicy 4 2 ∧
    effectiveConvergencePolicy false e true v r = .disabled ∧
    effectiveConvergencePolicy true none d v r = .authoredInactive ∧
    effectiveConvergencePolicy true (some false) d v r = .disabled ∧
    effectiveConvergencePolicy true (some true) d v r = .declared v r := by
  simp [effectiveConvergencePolicy]

def isDelim (c : Char) : Bool :=
  c.isWhitespace || c == ';' || c == '&' || c == '|' || c == '(' || c == ')'

/-- Scan only positions at the beginning of a token, comparing case-insensitively. -/
def stripToken : List Char → List Char → Option (List Char)
  | [], s => some s
  | _ :: _, [] => none
  | a :: as, b :: bs => if a.toLower == b.toLower then stripToken as bs else none

def matchHere (target cmd : List Char) : Bool :=
  match stripToken target cmd with
  | none => false
  | some [] => true
  | some (c :: _) => isDelim c

def scanToken (target : List Char) : Bool → List Char → Bool
  | _, [] => false
  | atBoundary, c :: rest =>
    (atBoundary && matchHere target (c :: rest)) || scanToken target (isDelim c) rest

def matchesProcessToken (cmd target : List Char) : Bool :=
  !target.isEmpty && scanToken target true cmd

theorem matchHere_rejects_non_delimited_suffix (target cmd rest : List Char) (c : Char)
    (hstrip : stripToken target cmd = some (c :: rest)) (hdelim : isDelim c = false) :
    matchHere target cmd = false := by
  simp [matchHere, hstrip, hdelim]

theorem boundary_matcher_rejects_embedded_examples :
    matchesProcessToken "my_noko_tool".toList "noko".toList = false ∧
    matchesProcessToken "xNOKOy".toList "noko".toList = false := by decide

theorem boundary_matcher_accepts_standalone_examples :
    matchesProcessToken "noko".toList "noko".toList = true ∧
    matchesProcessToken "echo;NOKO --help".toList "noko".toList = true := by decide

structure BudgetConfig where
  maxTotalTokens : Option Nat
  maxWallClockMs : Option Nat
  maxSessionAttempts : Option Nat
  deriving Repr
structure BudgetUsage where
  totalTokens : Option Nat
  wallClockMs : Option Nat
  attemptNumber : Nat
  deriving Repr
inductive BudgetViolation where
  | none | tokensExceeded | wallClockExceeded | attemptsExceeded
  deriving DecidableEq, Repr

def exceeds (limit usage : Option Nat) : Bool :=
  match limit, usage with
  | some l, some u => u > l
  | _, _ => false

def checkBudget (cfg : BudgetConfig) (usage : BudgetUsage) : BudgetViolation :=
  if exceeds cfg.maxTotalTokens usage.totalTokens then .tokensExceeded
  else if exceeds cfg.maxWallClockMs usage.wallClockMs then .wallClockExceeded
  else if exceeds cfg.maxSessionAttempts (some usage.attemptNumber) then .attemptsExceeded
  else .none

theorem absent_usage_never_trips_token_budget (cfg : BudgetConfig) (usage : BudgetUsage)
    (ht : usage.totalTokens = none) (hw : usage.wallClockMs = none)
    (ha : exceeds cfg.maxSessionAttempts (some usage.attemptNumber) = false) :
    checkBudget cfg usage = .none := by
  simp only [checkBudget, ht, hw]
  simp [exceeds] at *
  exact ha

structure BudgetEmitState where
  emitted : Bool
  deriving DecidableEq, Repr

def recordBudgetCheck (st : BudgetEmitState) (v : BudgetViolation) : BudgetEmitState × Bool :=
  if st.emitted || v == .none then (st, false) else (⟨true⟩, true)

theorem budget_single_trigger_monotonic (st : BudgetEmitState) (v next : BudgetViolation) :
    (st.emitted = true → (recordBudgetCheck st v).1.emitted = true) ∧
    ((recordBudgetCheck st v).2 = true →
      (recordBudgetCheck (recordBudgetCheck st v).1 next).2 = false) ∧
    (st.emitted = true → (recordBudgetCheck st v).2 = false) := by
  cases st with | mk e => cases e <;> cases v <;> simp [recordBudgetCheck]


theorem stripToken_self_append (target rest : List Char) :
    stripToken target (target ++ rest) = some rest := by
  induction target with
  | nil => rfl
  | cons a as ih => simp [stripToken, ih]

theorem boundary_matcher_accepts_standalone (target : List Char) (hne : target ≠ []) :
    matchesProcessToken target target = true := by
  cases target with
  | nil => contradiction
  | cons a rest =>
    have hs : stripToken (a :: rest) (a :: rest) = some [] := by
      simpa only [List.append_nil] using stripToken_self_append (a :: rest) []
    simp [matchesProcessToken, scanToken, matchHere, hs]

theorem boundary_matcher_accepts_delimited (target rest : List Char) (c : Char)
    (hne : target ≠ []) (hd : isDelim c = true) :
    matchesProcessToken (target ++ c :: rest) target = true := by
  cases target with
  | nil => contradiction
  | cons a tail =>
    have hs : stripToken (a :: tail) (a :: (tail ++ c :: rest)) = some (c :: rest) := by
      simpa only [List.cons_append] using stripToken_self_append (a :: tail) (c :: rest)
    simp [matchesProcessToken, scanToken, matchHere, hs, hd]


theorem scan_after_delimiter (target pre suffix : List Char) (c : Char)
    (boundary : Bool) (hd : isDelim c = true)
    (hm : scanToken target true suffix = true) :
    scanToken target boundary (pre ++ c :: suffix) = true := by
  induction pre generalizing boundary with
  | nil => simp [scanToken, hd, hm]
  | cons x xs ih => simp [scanToken, ih]

theorem token_surrounded_general (target pre suffix : List Char) (left right : Char)
    (hne : target ≠ []) (hl : isDelim left = true) (hr : isDelim right = true) :
    matchesProcessToken (pre ++ left :: target ++ right :: suffix) target = true := by
  have ht := boundary_matcher_accepts_delimited target suffix right hne hr
  have hs : scanToken target true (target ++ right :: suffix) = true := by
    cases target with
    | nil => contradiction
    | cons a rest => simpa [matchesProcessToken] using ht
  cases target with
  | nil => contradiction
  | cons a rest =>
    simp only [matchesProcessToken, List.isEmpty_cons, Bool.not_false, Bool.true_and]
    simpa only [List.cons_append, List.append_assoc] using
      scan_after_delimiter (a :: rest) pre ((a :: rest) ++ right :: suffix) left true hl hs


theorem stripToken_length (t cmd rest : List Char) (h : stripToken t cmd = some rest) :
    t.length + rest.length = cmd.length := by
  induction t generalizing cmd with
  | nil => simp [stripToken] at h; subst cmd; simp
  | cons a t ih =>
    cases cmd with
    | nil => simp [stripToken] at h
    | cons b cmd =>
      simp only [stripToken] at h
      split at h
      · have hh := ih cmd h
        simp only [List.length_cons] at *
        omega
      · contradiction

theorem scan_no_boundary (target cmd : List Char)
    (h : cmd.all (fun c => !isDelim c) = true) : scanToken target false cmd = false := by
  induction cmd with
  | nil => rfl
  | cons c cs ih =>
    simp only [List.all_cons, Bool.and_eq_true] at h
    have hc : isDelim c = false := by simpa using h.1
    simp [scanToken, hc, ih h.2]

theorem stripToken_all (target cmd rest : List Char) (p : Char → Bool)
    (hs : stripToken target cmd = some rest) (h : cmd.all p = true) : rest.all p = true := by
  induction target generalizing cmd with
  | nil => simp [stripToken] at hs; subst cmd; exact h
  | cons a t ih =>
    cases cmd with
    | nil => simp [stripToken] at hs
    | cons b cs =>
      simp only [stripToken] at hs
      split at hs
      · have hh : p b = true ∧ cs.all p = true := by simpa only [List.all_cons, Bool.and_eq_true] using h
        exact ih cs hs hh.2
      · contradiction

theorem matchHere_no_boundary (target cmd : List Char)
    (hlen : target.length < cmd.length)
    (h : cmd.all (fun c => !isDelim c) = true) : matchHere target cmd = false := by
  unfold matchHere
  cases hs : stripToken target cmd with
  | none => rfl
  | some r =>
    have hl := stripToken_length target cmd r hs
    cases r with
    | nil => simp at hl; omega
    | cons c cs =>
      have hc : isDelim c = false := by
        have ha := stripToken_all target cmd (c :: cs) (fun c => !isDelim c) hs h
        have hh : (!isDelim c) = true ∧ cs.all (fun c => !isDelim c) = true := by
          simpa only [List.all_cons, Bool.and_eq_true] using ha
        simpa using hh.1
      simp [hc]

theorem boundary_matcher_rejects_embedded (target cmd : List Char)
    (hlen : target.length < cmd.length)
    (h : cmd.all (fun c => !isDelim c) = true) :
    matchesProcessToken cmd target = false := by
  cases cmd with
  | nil => simp at hlen
  | cons c cs =>
    have hh : (!isDelim c) = true ∧ cs.all (fun c => !isDelim c) = true := by
      simpa only [List.all_cons, Bool.and_eq_true] using h
    have hc : isDelim c = false := by simpa using hh.1
    have hm := matchHere_no_boundary target (c :: cs) hlen h
    simp [matchesProcessToken, scanToken, hm, hc, scan_no_boundary target cs hh.2]

end NokoSpec.Core.LoopPolicy
