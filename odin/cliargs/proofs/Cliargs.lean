/-
Cliargs: byte-level Lean model of odin/cliargs/design.md section 4 and proofs
of the section 5 contract (T1-T10).

Arguments are byte lists (`List Nat`, each element is one byte of the Odin
string). `classify`, `remoteNameCheck`, option resolution and the scan are
defined concretely over bytes, so the string facts C1, C2 and
"Terminator iff the argument is `--`" are theorems here, not hypotheses.

Scope: this file proves properties of the model. It says nothing about the
Odin code by itself; the Odin code is tied to this model by the correspondence
obligations in design-review.md.
-/
set_option linter.unusedVariables false
set_option linter.unusedSimpArgs false
set_option linter.unnecessarySimpa false

namespace Cliargs

abbrev Bytes := List Nat

/-! ## Byte constants -/

/-- `--` -/
def dd : Bytes := [45, 45]
/-- `help` -/
def helpN : Bytes := [104, 101, 108, 112]
/-- `remote` -/
def remoteN : Bytes := [114, 101, 109, 111, 116, 101]
/-- `all-remotes` -/
def allN : Bytes := [97, 108, 108, 45, 114, 101, 109, 111, 116, 101, 115]
/-- `--remote` -/
def remoteLit : Bytes := 45 :: 45 :: remoteN
/-- `--all-remotes` -/
def allLit : Bytes := 45 :: 45 :: allN
/-- `--remote=` -/
def remoteEq : Bytes := 45 :: 45 :: (remoteN ++ [61])
/-- `--all-remotes=` -/
def allEq : Bytes := 45 :: 45 :: (allN ++ [61])

/-! ## 4.1 Classification -/

/-- Split at the first `=`. -/
def splitEq : Bytes → Option (Bytes × Bytes)
  | [] => none
  | c :: cs =>
    if c = 61 then some ([], cs)
    else match splitEq cs with
      | some (n, v) => some (c :: n, v)
      | none => none

inductive Tok where
  | pos
  | term
  | long (n : Bytes)
  | att (n v : Bytes)
  | short (n : Bytes)
  deriving DecidableEq, Repr

def classify : Bytes → Tok
  | [] => .pos
  | c :: rest =>
    if c ≠ 45 then .pos
    else match rest with
      | [] => .pos
      | d :: b =>
        if d ≠ 45 then .short (d :: b)
        else if b = [] then .term
        else match splitEq b with
          | some (n, v) => .att n v
          | none => .long b

/-- `len(a) >= 2 and a[0] == '-'` -/
def flaglike : Bytes → Bool
  | c :: _ :: _ => c == 45
  | _ => false

/-- The value after the first `=` of an attached long option. -/
def attVal (a : Bytes) : Option Bytes :=
  match classify a with
  | .att _ v => some v
  | _ => none

/-! ## 4.2 Remote names -/

inductive Code where
  | none
  | invalidSpec
  | unknownOption
  | missingValue
  | flagLikeValue
  | unexpectedValue
  | duplicateOption
  | unexpectedPositional
  | tooManyItems
  | remoteUnsupported
  | duplicateRemote
  | duplicateAllRemotes
  | remoteConflict
  | remoteNameEmpty
  | remoteNameWildcard
  | remoteNameUnsafe
  | tooManyArgs
  deriving DecidableEq, Repr

def isAlnum (c : Nat) : Bool :=
  (48 ≤ c && c ≤ 57) || (65 ≤ c && c ≤ 90) || (97 ≤ c && c ≤ 122)

def isNameByte (c : Nat) : Bool :=
  isAlnum c || c == 46 || c == 95 || c == 45

def isWild (c : Nat) : Bool := c == 42 || c == 63

def remoteNameCheck (v : Bytes) : Code :=
  match v with
  | [] => .remoteNameEmpty
  | c :: cs =>
    if v.any isWild then .remoteNameWildcard
    else if isAlnum c && cs.all isNameByte && v.length ≤ 63 then .none
    else .remoteNameUnsafe

def safe (v : Bytes) : Bool := remoteNameCheck v == .none

/-! ## 4.3 Option resolution -/

structure OptSpec where
  long : Bytes
  short : Nat
  value : Bool
  multi : Bool

structure Spec where
  options : List OptSpec
  named : Bool
  all : Bool
  maxPos : Int

inductive Res where
  | help
  | remote
  | all
  | opt (k : Nat) (o : OptSpec)
  | unknown

def findOpt (p : OptSpec → Bool) : List OptSpec → Nat → Option (Nat × OptSpec)
  | [], _ => none
  | o :: os, k => if p o then some (k, o) else findOpt p os (k + 1)

def resolveLong (S : Spec) (n : Bytes) : Res :=
  if n = helpN then .help
  else if n = remoteN then .remote
  else if n = allN then .all
  else if n = [] then .unknown
  else match findOpt (fun o => o.long == n) S.options 0 with
    | some (k, o) => .opt k o
    | none => .unknown

def resolveShort (S : Spec) (n : Bytes) : Res :=
  match n with
  | [c] =>
    if c = 104 then .help
    else if c = 0 then .unknown
    else match findOpt (fun o => o.short == c) S.options 0 with
      | some (k, o) => .opt k o
      | none => .unknown
  | _ => .unknown

/-! ## 4.4 Scan -/

inductive IKind where
  | positional
  | flag
  | value
  deriving DecidableEq, Repr

structure Item where
  kind : IKind
  opt : Int
  value : Bytes
  idx : Nat

structure Diag where
  code : Code
  idx : Int
  opt : Int

def optNone : Int := -1
def optRemote : Int := -2
def optAll : Int := -3
def optHelp : Int := -4

structure St where
  named : Option Bytes
  all : Bool
  help : Bool
  seen : List Nat
  npos : Nat
  items : List Item

def St.init : St := ⟨none, false, false, [], 0, []⟩

inductive StepRes where
  | err (d : Diag)
  | term
  | next1 (st : St)
  | next2 (st : St)

def mkErr (c : Code) (i : Nat) (o : Int) : StepRes := .err ⟨c, (i : Int), o⟩

def optStep (S : Spec) (B i : Nat) (st : St) (r : Res) (att nxt : Option Bytes) : StepRes :=
  match r with
  | .unknown => mkErr .unknownOption i optNone
  | .help =>
    if att.isSome then mkErr .unexpectedValue i optHelp
    else .next1 { st with help := true }
  | .all =>
    if att.isSome then mkErr .unexpectedValue i optAll
    else if !S.all then mkErr .remoteUnsupported i optAll
    else if st.all then mkErr .duplicateAllRemotes i optAll
    else if st.named.isSome then mkErr .remoteConflict i optAll
    else .next1 { st with all := true }
  | .remote =>
    if !S.named then mkErr .remoteUnsupported i optRemote
    else if st.named.isSome then mkErr .duplicateRemote i optRemote
    else if st.all then mkErr .remoteConflict i optRemote
    else match att with
      | some v =>
        if safe v then .next1 { st with named := some v }
        else mkErr (remoteNameCheck v) i optRemote
      | none =>
        match nxt with
        | none => mkErr .missingValue i optRemote
        | some v =>
          if flaglike v then mkErr .flagLikeValue (i + 1) optRemote
          else if safe v then .next2 { st with named := some v }
          else mkErr (remoteNameCheck v) (i + 1) optRemote
  | .opt k o =>
    if !o.value then
      if att.isSome then mkErr .unexpectedValue i k
      else if st.seen.contains k && !o.multi then mkErr .duplicateOption i k
      else if B ≤ st.items.length then mkErr .tooManyItems i k
      else .next1 { st with seen := k :: st.seen, items := ⟨.flag, k, [], i⟩ :: st.items }
    else
      if st.seen.contains k && !o.multi then mkErr .duplicateOption i k
      else match att with
        | some v =>
          if B ≤ st.items.length then mkErr .tooManyItems i k
          else .next1 { st with seen := k :: st.seen, items := ⟨.value, k, v, i⟩ :: st.items }
        | none =>
          match nxt with
          | none => mkErr .missingValue i k
          | some v =>
            if flaglike v then mkErr .flagLikeValue (i + 1) k
            else if B ≤ st.items.length then mkErr .tooManyItems i k
            else .next2 { st with seen := k :: st.seen, items := ⟨.value, k, v, i⟩ :: st.items }

def step (S : Spec) (B i : Nat) (st : St) (a : Bytes) (nxt : Option Bytes) : StepRes :=
  match classify a with
  | .term => .term
  | .pos =>
    if S.maxPos ≤ (st.npos : Int) then mkErr .unexpectedPositional i optNone
    else if B ≤ st.items.length then mkErr .tooManyItems i optNone
    else .next1 { st with npos := st.npos + 1, items := ⟨.positional, optNone, a, i⟩ :: st.items }
  | .long n => optStep S B i st (resolveLong S n) none nxt
  | .att n v => optStep S B i st (resolveLong S n) (some v) nxt
  | .short n => optStep S B i st (resolveShort S n) none nxt

/-- Bound on scanned argument indices; keeps every index inside `i32`. -/
def maxArgs : Nat := 1048576

inductive Out where
  | err (d : Diag)
  | done (st : St) (term : Bool) (rest : List Bytes)

def scan (S : Spec) (B : Nat) : Nat → St → List Bytes → Out
  | _, st, [] => .done st false []
  | i, st, a :: tl =>
    if maxArgs ≤ i then .err ⟨.tooManyArgs, (i : Int), optNone⟩
    else match step S B i st a tl.head? with
      | .err d => .err d
      | .term => .done st true tl
      | .next1 st' => scan S B (i + 1) st' tl
      | .next2 st' =>
        match tl with
        | [] => .err ⟨.missingValue, (i : Int), optNone⟩
        | _ :: tl' => scan S B (i + 2) st' tl'

/-! ## Result -/

inductive Outcome where
  | reject
  | help
  | dispatch
  deriving DecidableEq, Repr

inductive Target where
  | none
  | loc
  | named
  | all
  deriving DecidableEq, Repr

structure Parsed where
  outcome : Outcome
  target : Target
  remote : Bytes
  items : List Item
  rest : List Bytes
  hasTerm : Bool
  diag : Diag

def noDiag : Diag := ⟨.none, 0, 0⟩

def rejectR (d : Diag) : Parsed := ⟨.reject, .none, [], [], [], false, d⟩

def MAX_OPTIONS : Nat := 64

def helpR : Parsed := ⟨.help, .none, [], [], [], false, noDiag⟩

def dispR (st : St) (t : Bool) (r : List Bytes) : Parsed :=
  match st.named with
  | some v => ⟨.dispatch, .named, v, st.items.reverse, r, t, noDiag⟩
  | none => ⟨.dispatch, if st.all then .all else .loc, [], st.items.reverse, r, t, noDiag⟩

def parse (S : Spec) (B : Nat) (A : List Bytes) : Parsed :=
  if MAX_OPTIONS < S.options.length then rejectR ⟨.invalidSpec, -1, optNone⟩
  else match scan S B 0 St.init A with
    | .err d => rejectR d
    | .done st t r => if st.help then helpR else dispR st t r

/-! ## Contract vocabulary -/

/-- An argument that resolves to REMOTE or ALL. -/
def spelled (a : Bytes) : Bool :=
  match classify a with
  | .long n => n == remoteN || n == allN
  | .att n _ => n == remoteN || n == allN
  | _ => false

/-- Arguments before the first `--` (`A[0:T]`). -/
def pre (A : List Bytes) : List Bytes := A.takeWhile (fun a => a != dd)

/-- Every diagnostic option id is an `OPT_` constant or a spec index. -/
def optOK (S : Spec) (o : Int) : Prop :=
  o = optNone ∨ o = optRemote ∨ o = optAll ∨ o = optHelp ∨ (0 ≤ o ∧ o < S.options.length)

/-- T10 for one item, against the arguments `Q` before the terminator. -/
def borrowed (S : Spec) (Q : List Bytes) (it : Item) : Prop :=
  it.idx < Q.length ∧
  match it.kind with
  | .positional => it.opt = optNone ∧ Q[it.idx]? = some it.value
  | .flag => 0 ≤ it.opt ∧ it.opt < S.options.length ∧ it.value = []
  | .value => 0 ≤ it.opt ∧ it.opt < S.options.length ∧
      ((Q[it.idx]?).bind attVal = some it.value ∨ Q[it.idx + 1]? = some it.value)

/-! ## String facts -/

theorem splitEq_spec : ∀ (b n v : Bytes), splitEq b = some (n, v) → b = n ++ 61 :: v ∧ 61 ∉ n
  | [], n, v, h => by simp [splitEq] at h
  | c :: cs, n, v, h => by
    unfold splitEq at h
    by_cases hc : c = 61
    · simp [hc] at h
      obtain ⟨rfl, rfl⟩ := h
      simp [hc]
    · simp only [hc, ite_false] at h
      split at h
      · rename_i n' v' he
        simp at h
        obtain ⟨rfl, rfl⟩ := h
        have := splitEq_spec cs n' v' he
        refine ⟨by simp [this.1], ?_⟩
        simp only [List.mem_cons, not_or]
        exact ⟨fun h => hc h.symm, this.2⟩
      · simp at h

/-- Terminator iff the argument is exactly `--`. -/
theorem classify_term_iff (a : Bytes) : classify a = .term ↔ a = dd := by
  constructor
  · intro h
    match a with
    | [] => simp [classify] at h
    | c :: rest =>
      unfold classify at h
      by_cases hc : c = 45
      · simp only [hc, ne_eq, not_true_eq_false, ite_false] at h
        match rest with
        | [] => simp at h
        | d :: b =>
          by_cases hd : d = 45
          · simp only [hd, ne_eq, not_true_eq_false, ite_false] at h
            by_cases hb : b = []
            · subst hb; subst hc; subst hd; rfl
            · simp only [hb, ite_false] at h
              split at h <;> simp at h
          · simp [hd] at h
      · simp [hc] at h
  · intro h; subst h; decide

/-- Fact C1. -/
theorem flaglike_iff (a : Bytes) : flaglike a = true ↔ classify a ≠ .pos := by
  match a with
  | [] => simp [flaglike, classify]
  | [c] =>
    by_cases hc : c = 45
    · subst hc; simp [flaglike, classify]
    · simp [flaglike, classify, hc]
  | c :: d :: b =>
    by_cases hc : c = 45
    · subst hc
      simp only [flaglike, classify, ne_eq, not_true_eq_false, ite_false, beq_self_eq_true, true_iff]
      by_cases hd : d = 45
      · simp only [hd, not_true_eq_false, ite_false]
        by_cases hb : b = []
        · simp [hb]
        · simp only [hb, ite_false]
          split <;> simp
      · simp [hd]
    · simp [flaglike, classify, hc]

theorem isAlnum_dash : isAlnum 45 = false := by decide

theorem safe_cons (v : Bytes) (h : safe v = true) :
    ∃ c cs, v = c :: cs ∧ isAlnum c = true ∧ cs.all isNameByte = true ∧ v.length ≤ 63 := by
  match v with
  | [] => simp [safe, remoteNameCheck] at h
  | c :: cs =>
    refine ⟨c, cs, rfl, ?_⟩
    simp only [safe, remoteNameCheck] at h
    split at h
    · simp at h
    · split at h
      · rename_i h2
        simp only [Bool.and_eq_true, decide_eq_true_eq] at h2
        exact ⟨h2.1.1, h2.1.2, h2.2⟩
      · simp at h

theorem safe_ne_nil (v : Bytes) (h : safe v = true) : v ≠ [] := by
  obtain ⟨c, cs, rfl, _⟩ := safe_cons v h
  simp

/-- Fact C2: a safe remote name is a positional argument. -/
theorem safe_pos (v : Bytes) (h : safe v = true) : classify v = .pos := by
  obtain ⟨c, cs, rfl, hc, _⟩ := safe_cons v h
  have : c ≠ 45 := by
    intro h; subst h; rw [isAlnum_dash] at hc; exact Bool.false_ne_true hc
  simp [classify, this]

theorem safe_not_flaglike (v : Bytes) (h : safe v = true) : flaglike v = false := by
  have := safe_pos v h
  cases hf : flaglike v
  · rfl
  · exact absurd this ((flaglike_iff v).1 hf)

theorem safe_not_spelled (v : Bytes) (h : safe v = true) : spelled v = false := by
  simp [spelled, safe_pos v h]

theorem remoteNameCheck_cases (v : Bytes) :
    remoteNameCheck v = .none ∨ remoteNameCheck v = .remoteNameEmpty ∨
    remoteNameCheck v = .remoteNameWildcard ∨ remoteNameCheck v = .remoteNameUnsafe := by
  unfold remoteNameCheck
  split
  · simp
  · split
    · simp
    · split <;> simp

theorem classify_long (a n : Bytes) (h : classify a = .long n) : a = 45 :: 45 :: n := by
  match a with
  | [] => simp [classify] at h
  | c :: rest =>
    unfold classify at h
    by_cases hc : c = 45
    · subst hc
      simp only [ne_eq, not_true_eq_false, ite_false] at h
      match rest with
      | [] => simp at h
      | d :: b =>
        by_cases hd : d = 45
        · subst hd
          simp only [not_true_eq_false, ite_false] at h
          by_cases hb : b = []
          · simp [hb] at h
          · simp only [hb, ite_false] at h
            split at h
            · simp at h
            · simp at h; subst h; rfl
        · simp [hd] at h
    · simp [hc] at h

theorem classify_att (a n v : Bytes) (h : classify a = .att n v) :
    a = 45 :: 45 :: (n ++ 61 :: v) ∧ 61 ∉ n := by
  match a with
  | [] => simp [classify] at h
  | c :: rest =>
    unfold classify at h
    by_cases hc : c = 45
    · subst hc
      simp only [ne_eq, not_true_eq_false, ite_false] at h
      match rest with
      | [] => simp at h
      | d :: b =>
        by_cases hd : d = 45
        · subst hd
          simp only [not_true_eq_false, ite_false] at h
          by_cases hb : b = []
          · simp [hb] at h
          · simp only [hb, ite_false] at h
            split at h
            · rename_i n' v' he
              simp at h
              obtain ⟨rfl, rfl⟩ := h
              have := splitEq_spec b n' v' he
              exact ⟨by rw [this.1], this.2⟩
            · simp at h
        · simp [hd] at h
    · simp [hc] at h

/-- The attached value is the suffix after the first `=` of the argument. -/
theorem attVal_spec (a v : Bytes) (h : attVal a = some v) :
    ∃ n, a = 45 :: 45 :: (n ++ 61 :: v) ∧ 61 ∉ n := by
  unfold attVal at h
  split at h
  · rename_i n v' hc
    simp at h; subst h
    exact ⟨n, classify_att a n v' hc⟩
  · simp at h

theorem classify_dd : classify dd = .term := (classify_term_iff dd).2 rfl

/-! ## Resolution facts -/

theorem findOpt_bound (p : OptSpec → Bool) :
    ∀ (l : List OptSpec) (j k : Nat) (o : OptSpec), findOpt p l j = some (k, o) → k < j + l.length
  | [], j, k, o, h => by simp [findOpt] at h
  | x :: xs, j, k, o, h => by
    unfold findOpt at h
    split at h
    · simp at h; obtain ⟨rfl, rfl⟩ := h; simp
    · have := findOpt_bound p xs (j + 1) k o h
      simp; omega

theorem resolveLong_remote (S : Spec) (n : Bytes) : resolveLong S n = .remote ↔ n = remoteN := by
  constructor
  · intro h
    unfold resolveLong at h
    by_cases h1 : n = helpN
    · simp [h1] at h
    · by_cases h2 : n = remoteN
      · exact h2
      · exfalso
        simp only [h1, h2, ite_false] at h
        split at h <;> (try split at h) <;> (try split at h) <;> simp at h
  · intro h; subst h; simp [resolveLong, remoteN, helpN]

theorem resolveLong_all (S : Spec) (n : Bytes) : resolveLong S n = .all ↔ n = allN := by
  constructor
  · intro h
    unfold resolveLong at h
    by_cases h1 : n = helpN
    · simp [h1] at h
    · by_cases h2 : n = remoteN
      · subst h2; simp [helpN, remoteN] at h
      · by_cases h3 : n = allN
        · exact h3
        · exfalso
          simp only [h1, h2, h3, ite_false] at h
          split at h <;> (try split at h) <;> simp at h
  · intro h; subst h; simp [resolveLong, allN, helpN, remoteN]

theorem resolveLong_opt (S : Spec) (n : Bytes) (k : Nat) (o : OptSpec)
    (h : resolveLong S n = .opt k o) : k < S.options.length := by
  unfold resolveLong at h
  split at h
  · simp at h
  · split at h
    · simp at h
    · split at h
      · simp at h
      · split at h
        · simp at h
        · split at h
          · rename_i k' o' he
            simp at h; obtain ⟨rfl, rfl⟩ := h
            have := findOpt_bound _ _ 0 k' o' he; omega
          · simp at h

theorem resolveShort_opt (S : Spec) (n : Bytes) (k : Nat) (o : OptSpec)
    (h : resolveShort S n = .opt k o) : k < S.options.length := by
  unfold resolveShort at h
  split at h
  · split at h
    · simp at h
    · split at h
      · simp at h
      · split at h
        · rename_i k' o' he
          simp at h; obtain ⟨rfl, rfl⟩ := h
          have := findOpt_bound _ _ 0 k' o' he; omega
        · simp at h
  · simp at h

theorem resolveShort_not_sel (S : Spec) (n : Bytes) :
    resolveShort S n ≠ .remote ∧ resolveShort S n ≠ .all := by
  unfold resolveShort
  split
  · split
    · simp
    · split
      · simp
      · split <;> simp
  · simp

theorem spelled_long (S : Spec) (a n : Bytes) (h : classify a = .long n) :
    spelled a = true ↔ (resolveLong S n = .remote ∨ resolveLong S n = .all) := by
  rw [resolveLong_remote, resolveLong_all]
  simp [spelled, h]

theorem spelled_att (S : Spec) (a n v : Bytes) (h : classify a = .att n v) :
    spelled a = true ↔ (resolveLong S n = .remote ∨ resolveLong S n = .all) := by
  rw [resolveLong_remote, resolveLong_all]
  simp [spelled, h]

theorem not_spelled_long (S : Spec) (a n : Bytes) (h : classify a = .long n)
    (h1 : resolveLong S n ≠ .remote) (h2 : resolveLong S n ≠ .all) : spelled a = false := by
  cases hs : spelled a
  · rfl
  · rcases (spelled_long S a n h).1 hs with h' | h' <;> contradiction

theorem not_spelled_att (S : Spec) (a n v : Bytes) (h : classify a = .att n v)
    (h1 : resolveLong S n ≠ .remote) (h2 : resolveLong S n ≠ .all) : spelled a = false := by
  cases hs : spelled a
  · rfl
  · rcases (spelled_att S a n v h).1 hs with h' | h' <;> contradiction

theorem not_spelled_short (a n : Bytes) (h : classify a = .short n) : spelled a = false := by
  simp [spelled, h]

theorem not_spelled_pos (a : Bytes) (h : classify a = .pos) : spelled a = false := by
  simp [spelled, h]

theorem ne_dd_of_pos (a : Bytes) (h : classify a = .pos) : a ≠ dd := by
  intro he; subst he; rw [classify_dd] at h; cases h

theorem spelled_remoteEq (v : Bytes) : spelled (remoteEq ++ v) = true := by
  have : classify (remoteEq ++ v) = .att remoteN v := by
    simp [remoteEq, remoteN, classify, splitEq]
  simp [spelled, this]

theorem spelled_remoteLit : spelled remoteLit = true := by decide

theorem spelled_allLit : spelled allLit = true := by decide

theorem spelled_allEq (v : Bytes) : spelled (allEq ++ v) = true := by
  have : classify (allEq ++ v) = .att allN v := by
    simp [allEq, allN, classify, splitEq]
  simp [spelled, this]

/-! ## Step characterisation -/

theorem step_next1 {S : Spec} {B i : Nat} {st st' : St} {a : Bytes} {nxt : Option Bytes}
    (h : step S B i st a nxt = .next1 st') :
    a ≠ dd ∧ (
      (classify a = .pos ∧ st.items.length < B ∧
        st' = { st with npos := st.npos + 1, items := ⟨.positional, optNone, a, i⟩ :: st.items }) ∨
      (spelled a = false ∧ st' = { st with help := true }) ∨
      (a = allLit ∧ S.all = true ∧ st.all = false ∧ st.named = none ∧ st' = { st with all := true }) ∨
      (∃ v, a = remoteEq ++ v ∧ S.named = true ∧ st.named = none ∧ st.all = false ∧
        safe v = true ∧ st' = { st with named := some v }) ∨
      (spelled a = false ∧ ∃ k : Nat, k < S.options.length ∧ st.items.length < B ∧
        st' = { st with seen := k :: st.seen, items := ⟨.flag, k, [], i⟩ :: st.items }) ∨
      (spelled a = false ∧ ∃ (k : Nat) (n v : Bytes), k < S.options.length ∧ classify a = .att n v ∧
        st.items.length < B ∧
        st' = { st with seen := k :: st.seen, items := ⟨.value, k, v, i⟩ :: st.items })) := by
  unfold step at h
  split at h
  · cases h
  · rename_i hc
    refine ⟨ne_dd_of_pos a hc, Or.inl ⟨hc, ?_⟩⟩
    split at h
    · simp [mkErr] at h
    · split at h
      · simp [mkErr] at h
      · cases h; exact ⟨by omega, rfl⟩
  · rename_i n hc
    have hne : a ≠ dd := by intro he; subst he; rw [classify_dd] at hc; cases hc
    refine ⟨hne, ?_⟩
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · rename_i hr
      simp at h; subst h
      exact Or.inr (Or.inl ⟨not_spelled_long S a n hc (by rw [hr]; simp) (by rw [hr]; simp), rfl⟩)
    · rename_i hr
      have hn := (resolveLong_all S n).1 hr
      simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
      split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · rename_i h1 h2 h3
            cases h
            refine Or.inr (Or.inr (Or.inl ⟨?_, ?_, ?_, ?_, rfl⟩))
            · rw [classify_long a n hc, hn]; rfl
            · simpa using h1
            · simpa using h2
            · simpa using h3
    · rename_i hr
      split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · simp only at h
            split at h
            · simp [mkErr] at h
            · split at h
              · simp [mkErr] at h
              · split at h <;> simp [mkErr] at h
    · rename_i k o hr
      have hk := resolveLong_opt S n k o hr
      have hsp := not_spelled_long S a n hc (by rw [hr]; simp) (by rw [hr]; simp)
      split at h
      · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
        split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · cases h
            exact Or.inr (Or.inr (Or.inr (Or.inr (Or.inl ⟨hsp, k, hk, by omega, rfl⟩))))
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h
          · simp [mkErr] at h
          · split at h
            · simp [mkErr] at h
            · split at h <;> simp [mkErr] at h
  · rename_i n v hc
    have hne : a ≠ dd := by intro he; subst he; rw [classify_dd] at hc; cases hc
    refine ⟨hne, ?_⟩
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · simp [mkErr] at h
    · simp [mkErr] at h
    · rename_i hr
      have hn := (resolveLong_remote S n).1 hr
      split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · rename_i h1 h2 h3
            simp only at h
            split at h
            · rename_i hs
              cases h
              refine Or.inr (Or.inr (Or.inr (Or.inl ⟨v, ?_, by simpa using h1, by simpa using h2,
                by simpa using h3, hs, rfl⟩)))
              rw [(classify_att a n v hc).1, hn]; simp [remoteEq]
            · simp [mkErr] at h
    · rename_i k o hr
      have hk := resolveLong_opt S n k o hr
      have hsp := not_spelled_att S a n v hc (by rw [hr]; simp) (by rw [hr]; simp)
      split at h
      · simp only [Option.isSome_some, ite_true] at h
        simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h
          · simp [mkErr] at h
          · cases h
            exact Or.inr (Or.inr (Or.inr (Or.inr (Or.inr ⟨hsp, k, n, v, hk, hc, by omega, rfl⟩))))
  · rename_i n hc
    have hne : a ≠ dd := by intro he; subst he; rw [classify_dd] at hc; cases hc
    have hsp := not_spelled_short a n hc
    refine ⟨hne, ?_⟩
    have hns := resolveShort_not_sel S n
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · simp at h; subst h
      exact Or.inr (Or.inl ⟨hsp, rfl⟩)
    · rename_i hr; exact absurd hr hns.2
    · rename_i hr; exact absurd hr hns.1
    · rename_i k o hr
      have hk := resolveShort_opt S n k o hr
      split at h
      · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
        split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · cases h
            exact Or.inr (Or.inr (Or.inr (Or.inr (Or.inl ⟨hsp, k, hk, by omega, rfl⟩))))
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h
          · simp [mkErr] at h
          · split at h
            · simp [mkErr] at h
            · split at h <;> simp [mkErr] at h

theorem step_next2 {S : Spec} {B i : Nat} {st st' : St} {a : Bytes} {nxt : Option Bytes}
    (h : step S B i st a nxt = .next2 st') :
    a ≠ dd ∧ ∃ v, nxt = some v ∧ classify v = .pos ∧ (
      (a = remoteLit ∧ S.named = true ∧ st.named = none ∧ st.all = false ∧ safe v = true ∧
        st' = { st with named := some v }) ∨
      (spelled a = false ∧ ∃ k : Nat, k < S.options.length ∧ st.items.length < B ∧
        st' = { st with seen := k :: st.seen, items := ⟨.value, k, v, i⟩ :: st.items })) := by
  have hpos : ∀ v, flaglike v = false → classify v = .pos := by
    intro v hv
    by_cases hc : classify v = .pos
    · exact hc
    · rw [(flaglike_iff v).2 hc] at hv; cases hv
  unfold step at h
  split at h
  · cases h
  · split at h
    · simp [mkErr] at h
    · split at h
      · simp [mkErr] at h
      · cases h
  · rename_i n hc
    have hne : a ≠ dd := by intro he; subst he; rw [classify_dd] at hc; cases hc
    refine ⟨hne, ?_⟩
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · simp at h
    · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
      split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · cases h
    · rename_i hr
      have hn := (resolveLong_remote S n).1 hr
      split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · rename_i h1 h2 h3
            simp only at h
            split at h
            · simp [mkErr] at h
            · split at h
              · simp [mkErr] at h
              · rename_i v hfl
                simp only [Bool.not_eq_true] at hfl
                split at h
                · rename_i hs
                  cases h
                  refine ⟨v, rfl, hpos v hfl, Or.inl ⟨?_, by simpa using h1, by simpa using h2,
                    by simpa using h3, hs, rfl⟩⟩
                  rw [classify_long a n hc, hn]; rfl
                · simp [mkErr] at h
    · rename_i k o hr
      have hk := resolveLong_opt S n k o hr
      have hsp := not_spelled_long S a n hc (by rw [hr]; simp) (by rw [hr]; simp)
      split at h
      · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
        split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · cases h
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h
          · simp [mkErr] at h
          · split at h
            · simp [mkErr] at h
            · rename_i v hfl
              simp only [Bool.not_eq_true] at hfl
              split at h
              · simp [mkErr] at h
              · cases h
                exact ⟨v, rfl, hpos v hfl, Or.inr ⟨hsp, k, hk, by omega, rfl⟩⟩
  · rename_i n v hc
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · simp [mkErr] at h
    · simp [mkErr] at h
    · split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · simp only at h
            split at h <;> simp [mkErr] at h
    · split at h
      · simp [mkErr] at h
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h <;> simp [mkErr] at h
  · rename_i n hc
    have hne : a ≠ dd := by intro he; subst he; rw [classify_dd] at hc; cases hc
    have hsp := not_spelled_short a n hc
    refine ⟨hne, ?_⟩
    have hns := resolveShort_not_sel S n
    unfold optStep at h
    split at h
    · simp [mkErr] at h
    · simp at h
    · rename_i hr; exact absurd hr hns.2
    · rename_i hr; exact absurd hr hns.1
    · rename_i k o hr
      have hk := resolveShort_opt S n k o hr
      split at h
      · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
        split at h
        · simp [mkErr] at h
        · split at h
          · simp [mkErr] at h
          · cases h
      · split at h
        · simp [mkErr] at h
        · simp only at h
          split at h
          · simp [mkErr] at h
          · split at h
            · simp [mkErr] at h
            · rename_i v hfl
              simp only [Bool.not_eq_true] at hfl
              split at h
              · simp [mkErr] at h
              · cases h
                exact ⟨v, rfl, hpos v hfl, Or.inr ⟨hsp, k, hk, by omega, rfl⟩⟩

theorem step_term {S : Spec} {B i : Nat} {st : St} {a : Bytes} {nxt : Option Bytes}
    (h : step S B i st a nxt = .term) : a = dd := by
  unfold step at h
  split at h
  · rename_i hc; exact (classify_term_iff a).1 hc
  · split at h
    · simp [mkErr] at h
    · split at h
      · simp [mkErr] at h
      · cases h
  all_goals
    unfold optStep at h
    repeat (first | (split at h) | simp [mkErr] at h)

/-- Errors: index range, code and option id. -/
theorem step_err {S : Spec} {B i : Nat} {st : St} {a : Bytes} {nxt : Option Bytes} {d : Diag}
    (h : step S B i st a nxt = .err d) :
    (d.idx = i ∨ (d.idx = i + 1 ∧ nxt.isSome = true)) ∧ d.code ≠ .none ∧
    d.code ≠ .invalidSpec ∧ d.code ≠ .tooManyArgs ∧ optOK S d.opt := by
  have hrnc : ∀ v, safe v = false →
      remoteNameCheck v ≠ .none ∧ remoteNameCheck v ≠ .invalidSpec ∧ remoteNameCheck v ≠ .tooManyArgs := by
    intro v hs
    rcases remoteNameCheck_cases v with h | h | h | h
    · simp [safe, h] at hs
    all_goals simp [h]
  unfold step at h
  split at h
  · cases h
  · split at h
    · simp [mkErr] at h; subst h; simp [optOK]
    · split at h
      · simp [mkErr] at h; subst h; simp [optOK]
      · cases h
  · rename_i n hc
    unfold optStep at h
    split at h
    · simp [mkErr] at h; subst h; simp [optOK]
    · simp at h
    · simp only [Option.isSome_none, Bool.false_eq_true, ite_false] at h
      repeat (first | (split at h) | (simp [mkErr] at h; subst h; simp [optOK]) | cases h)
    · split at h
      · simp [mkErr] at h; subst h; simp [optOK]
      · split at h
        · simp [mkErr] at h; subst h; simp [optOK]
        · split at h
          · simp [mkErr] at h; subst h; simp [optOK]
          · simp only at h
            split at h
            · simp [mkErr] at h; subst h; simp [optOK]
            · split at h
              · simp [mkErr] at h; subst h; simp [optOK]
              · split at h
                · cases h
                · rename_i v _ hs
                  simp [mkErr] at h; subst h
                  have := hrnc v (by simpa using hs)
                  simp [optOK, this]
    · rename_i k o hr
      have hk := resolveLong_opt S n k o hr
      have hok : optOK S k := by simp [optOK]; omega
      repeat (first | (split at h) | (simp [mkErr] at h; subst h; simp [hok]) | cases h)
  · rename_i n v hc
    unfold optStep at h
    split at h
    · simp [mkErr] at h; subst h; simp [optOK]
    · simp [mkErr] at h; subst h; simp [optOK]
    · simp [mkErr] at h; subst h; simp [optOK]
    · split at h
      · simp [mkErr] at h; subst h; simp [optOK]
      · split at h
        · simp [mkErr] at h; subst h; simp [optOK]
        · split at h
          · simp [mkErr] at h; subst h; simp [optOK]
          · simp only at h
            split at h
            · cases h
            · rename_i hs
              simp [mkErr] at h; subst h
              have := hrnc v (by simpa using hs)
              simp [optOK, this]
    · rename_i k o hr
      have hk := resolveLong_opt S n k o hr
      have hok : optOK S k := by simp [optOK]; omega
      repeat (first | (split at h) | (simp [mkErr] at h; subst h; simp [hok]) | cases h)
  · rename_i n hc
    have hns := resolveShort_not_sel S n
    unfold optStep at h
    split at h
    · simp [mkErr] at h; subst h; simp [optOK]
    · simp at h
    · rename_i hr; exact absurd hr hns.2
    · rename_i hr; exact absurd hr hns.1
    · rename_i k o hr
      have hk := resolveShort_opt S n k o hr
      have hok : optOK S k := by simp [optOK]; omega
      repeat (first | (split at h) | (simp [mkErr] at h; subst h; simp [hok]) | cases h)

/-! ## Scan invariant -/

/-- Selection state against the scanned prefix `Q`. -/
def sel (S : Spec) (Q : List Bytes) : Option Bytes → Bool → Prop
  | none, false => ∀ z ∈ Q, spelled z = false
  | none, true => S.all = true ∧
      ∃ P1 P2, Q = P1 ++ allLit :: P2 ∧ ∀ z ∈ P1 ++ P2, spelled z = false
  | some v, false => S.named = true ∧ safe v = true ∧
      ∃ P1 P2, (Q = P1 ++ (remoteEq ++ v) :: P2 ∨ Q = P1 ++ remoteLit :: v :: P2) ∧
        ∀ z ∈ P1 ++ P2, spelled z = false
  | some _, true => False

structure Inv (S : Spec) (B : Nat) (Q : List Bytes) (st : St) : Prop where
  noTerm : dd ∉ Q
  sel : sel S Q st.named st.all
  len : st.items.length ≤ B
  bor : ∀ it ∈ st.items, borrowed S Q it
  ord : st.items.Pairwise (fun x y => y.idx < x.idx)

theorem get?_app {α : Type} : ∀ (Q R : List α) (j : Nat) (x : α), Q[j]? = some x → (Q ++ R)[j]? = some x
  | [], R, j, x, h => by simp at h
  | q :: Q, R, 0, x, h => by simpa using h
  | q :: Q, R, j + 1, x, h => by
    simp only [List.cons_append, List.getElem?_cons_succ] at h ⊢
    exact get?_app Q R j x h

theorem get?_len {α : Type} : ∀ (Q R : List α) (a : α), (Q ++ a :: R)[Q.length]? = some a
  | [], R, a => by simp
  | q :: Q, R, a => by
    simp only [List.cons_append, List.length_cons, List.getElem?_cons_succ]
    exact get?_len Q R a

theorem get?_len1 {α : Type} (Q : List α) (a v : α) : (Q ++ [a, v])[Q.length + 1]? = some v := by
  have : Q ++ [a, v] = (Q ++ [a]) ++ v :: [] := by simp
  rw [this]
  have h2 : Q.length + 1 = (Q ++ [a]).length := by simp
  rw [h2]
  exact get?_len _ _ _

theorem sel_app (S : Spec) (Q R : List Bytes) (n : Option Bytes) (al : Bool)
    (h : sel S Q n al) (hR : ∀ z ∈ R, spelled z = false) : sel S (Q ++ R) n al := by
  cases n with
  | none =>
    cases al with
    | false =>
      simp only [sel] at h ⊢
      intro z hz
      rcases List.mem_append.1 hz with h1 | h1
      · exact h z h1
      · exact hR z h1
    | true =>
      simp only [sel] at h ⊢
      obtain ⟨ha, P1, P2, rfl, hP⟩ := h
      refine ⟨ha, P1, P2 ++ R, by simp, ?_⟩
      intro z hz
      simp only [List.mem_append] at hz hP
      rcases hz with h1 | h1 | h1
      · exact hP z (Or.inl h1)
      · exact hP z (Or.inr h1)
      · exact hR z h1
  | some v =>
    cases al with
    | false =>
      simp only [sel] at h ⊢
      obtain ⟨hn, hs, P1, P2, hQ, hP⟩ := h
      refine ⟨hn, hs, P1, P2 ++ R, ?_, ?_⟩
      · rcases hQ with rfl | rfl
        · exact Or.inl (by simp)
        · exact Or.inr (by simp)
      · intro z hz
        simp only [List.mem_append] at hz hP
        rcases hz with h1 | h1 | h1
        · exact hP z (Or.inl h1)
        · exact hP z (Or.inr h1)
        · exact hR z h1
    | true => simp [sel] at h

theorem borrowed_app (S : Spec) (Q R : List Bytes) (it : Item) (h : borrowed S Q it) :
    borrowed S (Q ++ R) it := by
  obtain ⟨hlt, hk⟩ := h
  have he : (Q ++ R)[it.idx]? = Q[it.idx]? := List.getElem?_append_left hlt
  refine ⟨by simp; omega, ?_⟩
  revert hk
  cases it.kind with
  | positional => intro hk; simp only at hk ⊢; rw [he]; exact hk
  | flag => intro hk; exact hk
  | value =>
    intro hk
    simp only at hk ⊢
    obtain ⟨h0, h1, h2⟩ := hk
    refine ⟨h0, h1, ?_⟩
    rcases h2 with h2 | h2
    · left; rw [he]; exact h2
    · right; exact get?_app Q R _ _ h2

theorem inv_init (S : Spec) (B : Nat) : Inv S B [] St.init := by
  refine ⟨by simp, ?_, by simp [St.init], by simp [St.init], by simp [St.init]⟩
  simp [St.init, sel]

theorem inv_next1 {S : Spec} {B : Nat} {Q : List Bytes} {st st' : St} {a : Bytes}
    {nxt : Option Bytes} (hI : Inv S B Q st) (h : step S B Q.length st a nxt = .next1 st') :
    Inv S B (Q ++ [a]) st' := by
  obtain ⟨hne, hc⟩ := step_next1 h
  have noTerm : dd ∉ Q ++ [a] := by
    simp only [List.mem_append, List.mem_singleton, not_or]
    exact ⟨hI.noTerm, fun h => hne h.symm⟩
  rcases hc with ⟨hp, hl, rfl⟩ | ⟨hs, rfl⟩ | ⟨rfl, hSa, hall, hnm, rfl⟩ |
      ⟨v, rfl, hSn, hnm, hall, hsafe, rfl⟩ | ⟨hs, k, hk, hl, rfl⟩ | ⟨hs, k, n, v, hk, hc, hl, rfl⟩
  · refine ⟨noTerm, sel_app S Q [a] _ _ hI.sel (by simp [not_spelled_pos a hp]), by simp; omega, ?_, ?_⟩
    · intro it hit
      simp only [List.mem_cons] at hit
      rcases hit with rfl | hit
      · refine ⟨by simp, ?_⟩
        simp only
        exact ⟨trivial, get?_len Q [] a⟩
      · exact borrowed_app S Q [a] it (hI.bor it hit)
    · exact List.pairwise_cons.2 ⟨fun it hit => (hI.bor it hit).1, hI.ord⟩
  · exact ⟨noTerm, sel_app S Q [a] _ _ hI.sel (by simp [hs]), hI.len,
      fun it hit => borrowed_app S Q [a] it (hI.bor it hit), hI.ord⟩
  · have hs0 := hI.sel
    rw [hnm, hall] at hs0
    simp only [sel] at hs0
    refine ⟨noTerm, ?_, hI.len, fun it hit => borrowed_app S Q [allLit] it (hI.bor it hit), hI.ord⟩
    show sel S (Q ++ [allLit]) st.named true
    rw [hnm]
    simp only [sel]
    exact ⟨hSa, Q, [], by simp, by simpa using hs0⟩
  · have hs0 := hI.sel
    rw [hnm, hall] at hs0
    simp only [sel] at hs0
    refine ⟨noTerm, ?_, hI.len, fun it hit => borrowed_app S Q _ it (hI.bor it hit), hI.ord⟩
    show sel S (Q ++ [remoteEq ++ v]) (some v) st.all
    rw [hall]
    simp only [sel]
    exact ⟨hSn, hsafe, Q, [], Or.inl (by simp), by simpa using hs0⟩
  · refine ⟨noTerm, sel_app S Q [a] _ _ hI.sel (by simp [hs]), by simp; omega, ?_, ?_⟩
    · intro it hit
      simp only [List.mem_cons] at hit
      rcases hit with rfl | hit
      · refine ⟨by simp, ?_⟩
        simp only
        exact ⟨by omega, by omega, trivial⟩
      · exact borrowed_app S Q [a] it (hI.bor it hit)
    · exact List.pairwise_cons.2 ⟨fun it hit => (hI.bor it hit).1, hI.ord⟩
  · refine ⟨noTerm, sel_app S Q [a] _ _ hI.sel (by simp [hs]), by simp; omega, ?_, ?_⟩
    · intro it hit
      simp only [List.mem_cons] at hit
      rcases hit with rfl | hit
      · refine ⟨by simp, ?_⟩
        simp only
        refine ⟨by omega, by omega, Or.inl ?_⟩
        rw [get?_len Q [] a]
        simp [attVal, hc]
      · exact borrowed_app S Q [a] it (hI.bor it hit)
    · exact List.pairwise_cons.2 ⟨fun it hit => (hI.bor it hit).1, hI.ord⟩

theorem inv_next2 {S : Spec} {B : Nat} {Q : List Bytes} {st st' : St} {a v : Bytes}
    (hI : Inv S B Q st) (h : step S B Q.length st a (some v) = .next2 st') :
    Inv S B (Q ++ [a, v]) st' := by
  obtain ⟨hne, v', hv, hpos, hc⟩ := step_next2 h
  cases hv
  have noTerm : dd ∉ Q ++ [a, v] := by
    simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false, not_or]
    exact ⟨hI.noTerm, fun h => hne h.symm, fun h => ne_dd_of_pos v hpos h.symm⟩
  rcases hc with ⟨rfl, hSn, hnm, hall, hsafe, rfl⟩ | ⟨hs, k, hk, hl, rfl⟩
  · have hs0 := hI.sel
    rw [hnm, hall] at hs0
    simp only [sel] at hs0
    refine ⟨noTerm, ?_, hI.len, fun it hit => borrowed_app S Q _ it (hI.bor it hit), hI.ord⟩
    show sel S (Q ++ [remoteLit, v]) (some v) st.all
    rw [hall]
    simp only [sel]
    exact ⟨hSn, hsafe, Q, [], Or.inr (by simp), by simpa using hs0⟩
  · refine ⟨noTerm, sel_app S Q [a, v] _ _ hI.sel
      (by simp [hs, not_spelled_pos v hpos]), by simp; omega, ?_, ?_⟩
    · intro it hit
      simp only [List.mem_cons] at hit
      rcases hit with rfl | hit
      · refine ⟨by simp, ?_⟩
        simp only
        exact ⟨by omega, by omega, Or.inr (get?_len1 Q a v)⟩
      · exact borrowed_app S Q _ it (hI.bor it hit)
    · exact List.pairwise_cons.2 ⟨fun it hit => (hI.bor it hit).1, hI.ord⟩

/-! ## Scan lemmas -/

theorem scan_done (S : Spec) (B : Nat) : ∀ (n : Nat) (l Q : List Bytes) (st st' : St) (t : Bool)
    (r : List Bytes), l.length ≤ n → Inv S B Q st → scan S B Q.length st l = .done st' t r →
    ∃ P, l = P ++ (if t then dd :: r else []) ∧ (t = false → r = []) ∧ Inv S B (Q ++ P) st' := by
  intro n
  induction n with
  | zero =>
    intro l Q st st' t r hl hI h
    match l with
    | [] =>
      simp only [scan, Out.done.injEq] at h
      obtain ⟨rfl, rfl, rfl⟩ := h
      exact ⟨[], by simp, fun _ => rfl, by simpa using hI⟩
    | _ :: _ => simp at hl
  | succ n ih =>
    intro l Q st st' t r hl hI h
    match l with
    | [] =>
      simp only [scan, Out.done.injEq] at h
      obtain ⟨rfl, rfl, rfl⟩ := h
      exact ⟨[], by simp, fun _ => rfl, by simpa using hI⟩
    | a :: tl =>
      simp only [scan] at h
      split at h
      · cases h
      · cases hs : step S B Q.length st a tl.head? with
        | err d => rw [hs] at h; cases h
        | term =>
          rw [hs] at h
          simp only [Out.done.injEq] at h
          obtain ⟨rfl, rfl, rfl⟩ := h
          have := step_term hs
          subst this
          exact ⟨[], by simp, by simp, by simpa using hI⟩
        | next1 st1 =>
          rw [hs] at h
          have hI1 := inv_next1 hI hs
          have hlen : (Q ++ [a]).length = Q.length + 1 := by simp
          obtain ⟨P, hP, hr, hI2⟩ :=
            ih tl (Q ++ [a]) st1 st' t r (by simp at hl; omega) hI1 (by rw [hlen]; exact h)
          refine ⟨a :: P, by simp [hP], hr, ?_⟩
          have : Q ++ a :: P = Q ++ [a] ++ P := by simp
          rw [this]; exact hI2
        | next2 st1 =>
          rw [hs] at h
          cases tl with
          | nil => cases h
          | cons v tl' =>
            simp only at h
            have hI1 := inv_next2 hI hs
            have hlen : (Q ++ [a, v]).length = Q.length + 2 := by simp
            obtain ⟨P, hP, hr, hI2⟩ :=
              ih tl' (Q ++ [a, v]) st1 st' t r (by simp at hl; omega) hI1 (by rw [hlen]; exact h)
            refine ⟨a :: v :: P, by simp [hP], hr, ?_⟩
            have : Q ++ a :: v :: P = Q ++ [a, v] ++ P := by simp
            rw [this]; exact hI2

theorem scan_err (S : Spec) (B : Nat) : ∀ (n : Nat) (l : List Bytes) (i : Nat) (st : St) (d : Diag),
    l.length ≤ n → scan S B i st l = .err d →
    (i : Int) ≤ d.idx ∧ d.idx < i + l.length ∧ d.code ≠ .none ∧ d.code ≠ .invalidSpec ∧
    optOK S d.opt := by
  intro n
  induction n with
  | zero =>
    intro l i st d hl h
    match l with
    | [] => simp [scan] at h
    | _ :: _ => simp at hl
  | succ n ih =>
    intro l i st d hl h
    match l with
    | [] => simp [scan] at h
    | a :: tl =>
      simp only [scan] at h
      split at h
      · simp only [Out.err.injEq] at h; subst h
        refine ⟨Int.le_refl _, by simp <;> omega, by simp, by simp, by simp [optOK]⟩
      · cases hs : step S B i st a tl.head? with
        | err d' =>
          rw [hs] at h; simp only [Out.err.injEq] at h; subst h
          obtain ⟨hidx, h1, h2, _, h4⟩ := step_err hs
          refine ⟨?_, ?_, h1, h2, h4⟩
          · rcases hidx with h | ⟨h, _⟩ <;> rw [h] <;> omega
          · rcases hidx with h | ⟨h, hsome⟩
            · rw [h]; simp; omega
            · rw [h]
              cases tl with
              | nil => simp at hsome
              | cons _ _ => simp; omega
        | term => rw [hs] at h; cases h
        | next1 st1 =>
          rw [hs] at h
          obtain ⟨h0, h1, h2, h3, h4⟩ := ih tl (i + 1) st1 d (by simp at hl; omega) h
          refine ⟨by push_cast at h0; omega, by simp; push_cast at h1; omega, h2, h3, h4⟩
        | next2 st1 =>
          rw [hs] at h
          cases tl with
          | nil =>
            simp only [Out.err.injEq] at h; subst h
            refine ⟨Int.le_refl _, by simp <;> omega, by simp, by simp, by simp [optOK]⟩
          | cons v tl' =>
            simp only at h
            obtain ⟨h0, h1, h2, h3, h4⟩ := ih tl' (i + 2) st1 d (by simp at hl; omega) h
            refine ⟨by push_cast at h0; omega, by simp; push_cast at h1; omega, h2, h3, h4⟩

theorem optStep_none (S : Spec) (B i : Nat) (st : St) (r : Res) (att : Option Bytes) :
    (∃ o, optStep S B i st r att none = .err ⟨.missingValue, (i : Int), o⟩) ∨
    ∀ nxt, optStep S B i st r att nxt = optStep S B i st r att none := by
  cases r with
  | unknown => right; intro; rfl
  | help => right; intro; rfl
  | all => right; intro; rfl
  | remote =>
    cases att with
    | some v => right; intro; rfl
    | none =>
      by_cases h1 : S.named = true <;> by_cases h2 : st.named.isSome = true <;>
        by_cases h3 : st.all = true <;> simp [optStep, h1, h2, h3, mkErr]
  | opt k o =>
    cases att with
    | some v => right; intro; rfl
    | none =>
      by_cases h1 : o.value = true <;> by_cases hk : k ∈ st.seen <;> cases hm : o.multi <;>
        simp [optStep, h1, hk, hm, mkErr]

theorem step_none (S : Spec) (B i : Nat) (st : St) (a : Bytes) :
    (∃ o, step S B i st a none = .err ⟨.missingValue, (i : Int), o⟩) ∨
    ∀ nxt, step S B i st a nxt = step S B i st a none := by
  cases hc : classify a with
  | term => right; intro; simp [step, hc]
  | pos => right; intro; simp [step, hc]
  | long n => simp only [step, hc]; exact optStep_none S B i st _ none
  | att n v => simp only [step, hc]; exact optStep_none S B i st _ (some v)
  | short n => simp only [step, hc]; exact optStep_none S B i st _ none

theorem scan_stable (S : Spec) (B : Nat) : ∀ (n : Nat) (P Z : List Bytes) (i : Nat) (st : St)
    (d : Diag), P.length ≤ n → scan S B i st P = .err d → d.code ≠ .missingValue →
    scan S B i st (P ++ Z) = .err d := by
  intro n
  induction n with
  | zero =>
    intro P Z i st d hl h hd
    match P with
    | [] => simp [scan] at h
    | _ :: _ => simp at hl
  | succ n ih =>
    intro P Z i st d hl h hd
    match P with
    | [] => simp [scan] at h
    | a :: tl =>
      simp only [List.cons_append, scan] at h ⊢
      by_cases hm : maxArgs ≤ i
      · simp only [hm, ite_true] at h ⊢; exact h
      · simp only [hm, ite_false] at h ⊢
        have hstep : step S B i st a (tl ++ Z).head? = step S B i st a tl.head? := by
          cases tl with
          | cons v _ => rfl
          | nil =>
            rcases step_none S B i st a with ⟨o, ho⟩ | hall
            · exfalso
              simp only [List.head?_nil] at h
              rw [ho] at h
              simp only [Out.err.injEq] at h
              subst h
              exact hd rfl
            · exact hall _
        rw [hstep]
        cases hs : step S B i st a tl.head? with
        | err d' => rw [hs] at h; exact h
        | term => rw [hs] at h; cases h
        | next1 st1 =>
          rw [hs] at h
          exact ih tl Z (i + 1) st1 d (by simp at hl; omega) h hd
        | next2 st1 =>
          rw [hs] at h
          cases tl with
          | nil =>
            simp only [Out.err.injEq] at h; subst h
            exact absurd rfl hd
          | cons v tl' =>
            simp only [List.cons_append] at h ⊢
            exact ih tl' Z (i + 2) st1 d (by simp at hl; omega) h hd

def Out.forget : Out → Out
  | .err d => .err d
  | .done st t _ => .done st t []

theorem scan_tail (S : Spec) (B : Nat) : ∀ (n : Nat) (P X Y : List Bytes) (i : Nat) (st : St),
    P.length ≤ n →
    (scan S B i st (P ++ dd :: X)).forget = (scan S B i st (P ++ dd :: Y)).forget := by
  have hterm : ∀ i st nxt, step S B i st dd nxt = .term := by
    intro i st nxt; simp [step, classify_dd]
  intro n
  induction n with
  | zero =>
    intro P X Y i st hl
    match P with
    | [] =>
      simp only [List.nil_append, scan]
      by_cases hm : maxArgs ≤ i
      · simp [hm]
      · simp [hm, hterm, Out.forget]
    | _ :: _ => simp at hl
  | succ n ih =>
    intro P X Y i st hl
    match P with
    | [] =>
      simp only [List.nil_append, scan]
      by_cases hm : maxArgs ≤ i
      · simp [hm]
      · simp [hm, hterm, Out.forget]
    | a :: P' =>
      have hh : (P' ++ dd :: X).head? = (P' ++ dd :: Y).head? := by cases P' <;> rfl
      simp only [List.cons_append, scan]
      by_cases hm : maxArgs ≤ i
      · simp [hm]
      · simp only [hm, ite_false]
        rw [hh]
        cases hs : step S B i st a (P' ++ dd :: Y).head? with
        | err d => rfl
        | term => rfl
        | next1 st1 => exact ih P' X Y (i + 1) st1 (by simp at hl; omega)
        | next2 st1 =>
          cases P' with
          | nil =>
            exfalso
            obtain ⟨_, v, hv, hpos, _⟩ := step_next2 hs
            simp only [List.nil_append, List.head?_cons, Option.some.injEq] at hv
            subst hv
            rw [classify_dd] at hpos
            cases hpos
          | cons v P'' =>
            simp only [List.cons_append]
            exact ih P'' X Y (i + 2) st1 (by simp at hl; omega)

/-! ## List helpers -/

theorem pre_self : ∀ (P : List Bytes), dd ∉ P → pre P = P
  | [], _ => rfl
  | a :: P, h => by
    simp only [List.mem_cons, not_or] at h
    have ha : (a != dd) = true := by simp; exact fun e => h.1 e.symm
    simp only [pre, List.takeWhile_cons, ha, ite_true]
    exact congrArg (a :: ·) (pre_self P h.2)

theorem pre_term : ∀ (P r : List Bytes), dd ∉ P → pre (P ++ dd :: r) = P
  | [], r, _ => by simp [pre, List.takeWhile_cons]
  | a :: P, r, h => by
    simp only [List.mem_cons, not_or] at h
    have ha : (a != dd) = true := by simp; exact fun e => h.1 e.symm
    simp only [List.cons_append, pre, List.takeWhile_cons, ha, ite_true]
    exact congrArg (a :: ·) (pre_term P r h.2)

theorem drop_split {α : Type} : ∀ (P r : List α) (x : α), (P ++ x :: r).drop (P.length + 1) = r
  | [], r, x => by simp
  | p :: P, r, x => by simp

theorem split_unique {α : Type} (p : α → Bool) : ∀ (P1 s : List α) (x y : α) (L1 L2 : List α),
    P1 ++ x :: L1 = s ++ y :: L2 → (∀ z ∈ P1, p z = false) → (∀ z ∈ L1, p z = false) →
    p y = true → P1 = s ∧ x = y ∧ L1 = L2
  | [], [], x, y, L1, L2, h, _, _, _ => by
    simp only [List.nil_append, List.cons.injEq] at h
    exact ⟨rfl, h.1, h.2⟩
  | [], s0 :: s', x, y, L1, L2, h, _, h2, hy => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    obtain ⟨_, rfl⟩ := h
    have := h2 y (by simp)
    rw [hy] at this; cases this
  | z :: P1', [], x, y, L1, L2, h, h1, _, hy => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    obtain ⟨rfl, _⟩ := h
    have := h1 z (by simp)
    rw [hy] at this; cases this
  | z :: P1', s0 :: s', x, y, L1, L2, h, h1, h2, hy => by
    simp only [List.cons_append, List.cons.injEq] at h
    obtain ⟨rfl, h'⟩ := h
    have := split_unique p P1' s' x y L1 L2 h' (fun w hw => h1 w (by simp [hw])) h2 hy
    exact ⟨by rw [this.1], this.2⟩

theorem count_decomp (P1 P2 : List Bytes) (x : Bytes) (h : ∀ z ∈ P1 ++ P2, spelled z = false) :
    (P1 ++ x :: P2).countP spelled = if spelled x then 1 else 0 := by
  have h1 : P1.countP spelled = 0 :=
    List.countP_eq_zero.2 (fun z hz => by simp [h z (List.mem_append_left _ hz)])
  have h2 : P2.countP spelled = 0 :=
    List.countP_eq_zero.2 (fun z hz => by simp [h z (List.mem_append_right _ hz)])
  rw [List.countP_append, List.countP_cons, h1, h2]
  cases spelled x <;> simp

theorem mem_decomp (P1 P2 : List Bytes) (x y : Bytes) (h : ∀ z ∈ P1 ++ P2, spelled z = false)
    (hy : y ∈ P1 ++ x :: P2) (hs : spelled y = true) : y = x := by
  simp only [List.mem_append, List.mem_cons] at hy
  rcases hy with h1 | h1 | h1
  · have := h y (List.mem_append_left _ h1); rw [hs] at this; cases this
  · exact h1
  · have := h y (List.mem_append_right _ h1); rw [hs] at this; cases this

/-! ## Parse-level facts -/

theorem parse_cases (S : Spec) (B : Nat) (A : List Bytes) :
    (∃ d, parse S B A = rejectR d ∧
      ((MAX_OPTIONS < S.options.length ∧ d = ⟨.invalidSpec, -1, optNone⟩) ∨
       (S.options.length ≤ MAX_OPTIONS ∧ scan S B 0 St.init A = .err d))) ∨
    parse S B A = helpR ∨
    (∃ st t r, scan S B 0 St.init A = .done st t r ∧ st.help = false ∧ parse S B A = dispR st t r) := by
  unfold parse
  split
  · rename_i hm; exact Or.inl ⟨_, rfl, Or.inl ⟨hm, rfl⟩⟩
  · rename_i hm
    split
    · rename_i d hs; exact Or.inl ⟨d, rfl, Or.inr ⟨by omega, hs⟩⟩
    · rename_i st t r hs
      split
      · exact Or.inr (Or.inl rfl)
      · rename_i hh
        exact Or.inr (Or.inr ⟨st, t, r, hs, by simpa using hh, rfl⟩)

theorem done_facts {S : Spec} {B : Nat} {A : List Bytes} {st : St} {t : Bool} {r : List Bytes}
    (h : scan S B 0 St.init A = .done st t r) :
    Inv S B (pre A) st ∧ (t = true ↔ dd ∈ A) ∧ r = A.drop ((pre A).length + 1) := by
  obtain ⟨P, hA, hr, hI⟩ :=
    scan_done S B A.length A [] St.init st t r (Nat.le_refl _) (inv_init S B) (by simpa using h)
  simp only [List.nil_append] at hI
  have hP := hI.noTerm
  cases t with
  | true =>
    simp only [ite_true] at hA
    subst hA
    rw [pre_term P r hP]
    exact ⟨hI, by simp, (drop_split P r dd).symm⟩
  | false =>
    simp only [Bool.false_eq_true, ite_false, List.append_nil] at hA
    rw [hA, pre_self P hP, hr rfl]
    exact ⟨hI, by simp [hP], by simp⟩

theorem dispR_named (S : Spec) (B : Nat) (Q : List Bytes) (st : St) (t : Bool) (r : List Bytes)
    (hI : Inv S B Q st) (h : (dispR st t r).target = .named) :
    st.named = some (dispR st t r).remote ∧ sel S Q (some (dispR st t r).remote) false := by
  have hs := hI.sel
  unfold dispR at h ⊢
  cases hn : st.named with
  | none =>
    rw [hn] at h; simp only at h
    split at h <;> cases h
  | some v =>
    rw [hn] at hs
    cases ha : st.all with
    | true => rw [ha] at hs; simp [sel] at hs
    | false => rw [ha] at hs; exact ⟨rfl, hs⟩

theorem dispR_all (S : Spec) (B : Nat) (Q : List Bytes) (st : St) (t : Bool) (r : List Bytes)
    (hI : Inv S B Q st) (h : (dispR st t r).target = .all) : sel S Q none true := by
  have hs := hI.sel
  unfold dispR at h
  cases hn : st.named with
  | some v => rw [hn] at h; cases h
  | none =>
    rw [hn] at h hs; simp only at h
    cases ha : st.all with
    | true => rw [ha] at hs; exact hs
    | false => rw [ha] at h; cases h

theorem dispR_loc (S : Spec) (B : Nat) (Q : List Bytes) (st : St) (t : Bool) (r : List Bytes)
    (hI : Inv S B Q st) (h : (dispR st t r).target = .loc) : sel S Q none false := by
  have hs := hI.sel
  unfold dispR at h
  cases hn : st.named with
  | some v => rw [hn] at h; cases h
  | none =>
    rw [hn] at h hs; simp only at h
    cases ha : st.all with
    | true => rw [ha] at h; cases h
    | false => rw [ha] at hs; exact hs

theorem dispR_basic (st : St) (t : Bool) (r : List Bytes) :
    (dispR st t r).outcome = .dispatch ∧ (dispR st t r).target ≠ .none ∧
    (dispR st t r).diag = noDiag ∧ (dispR st t r).items = st.items.reverse ∧
    (dispR st t r).rest = r ∧ (dispR st t r).hasTerm = t ∧
    ((dispR st t r).target = .named ∨ (dispR st t r).remote = []) := by
  unfold dispR
  cases st.named with
  | some v => simp
  | none => cases st.all <;> simp

theorem dispatch_done {S : Spec} {B : Nat} {A : List Bytes}
    (h : (parse S B A).outcome = .dispatch) :
    ∃ st t r, scan S B 0 St.init A = .done st t r ∧ parse S B A = dispR st t r := by
  rcases parse_cases S B A with ⟨d, hR, _⟩ | hR | ⟨st, t, r, hs, _, hR⟩
  · rw [hR] at h; cases h
  · rw [hR] at h; cases h
  · exact ⟨st, t, r, hs, hR⟩

/-! ## Contract theorems (design.md section 5) -/

/-- T1: totality and result shape. `parse` is a total Lean function. -/
theorem T1_shape (S : Spec) (B : Nat) (A : List Bytes) :
    ((parse S B A).outcome = .dispatch ↔ (parse S B A).target ≠ .none) ∧
    ((parse S B A).outcome = .reject ↔ (parse S B A).diag.code ≠ .none) ∧
    ((parse S B A).outcome ≠ .dispatch →
      (parse S B A).remote = [] ∧ (parse S B A).items = [] ∧ (parse S B A).rest = [] ∧
      (parse S B A).hasTerm = false) ∧
    ((parse S B A).target = .named ↔ (parse S B A).remote ≠ []) ∧
    ((parse S B A).target = .named → safe (parse S B A).remote = true) := by
  rcases parse_cases S B A with ⟨d, hR, hd⟩ | hR | ⟨st, t, r, hs, _, hR⟩
  · have hc : d.code ≠ .none := by
      rcases hd with ⟨_, rfl⟩ | ⟨_, hd⟩
      · simp
      · exact (scan_err S B A.length A 0 St.init d (Nat.le_refl _) hd).2.2.1
    rw [hR]; simp [rejectR, hc]
  · rw [hR]; simp [helpR, noDiag]
  · rw [hR]
    obtain ⟨hI, _, _⟩ := done_facts hs
    obtain ⟨ho, ht, hdg, _, _, _, hnr⟩ := dispR_basic st t r
    have hnamed : (dispR st t r).target = .named → safe (dispR st t r).remote = true := by
      intro hn
      have := (dispR_named S B _ st t r hI hn).2
      simp only [sel] at this
      exact this.2.1
    refine ⟨by simp [ho, ht], by simp [ho, hdg, noDiag], by simp [ho], ⟨?_, ?_⟩, hnamed⟩
    · intro hn; exact safe_ne_nil _ (hnamed hn)
    · intro hne; rcases hnr with h | h
      · exact h
      · exact absurd h hne

/-- T2: on dispatch, the terminator is the first `--` and `rest` is the verbatim tail. -/
theorem T2_terminator (S : Spec) (B : Nat) (A : List Bytes)
    (h : (parse S B A).outcome = .dispatch) :
    ((parse S B A).hasTerm = true ↔ dd ∈ A) ∧
    (parse S B A).rest = A.drop ((pre A).length + 1) := by
  obtain ⟨st, t, r, hs, hR⟩ := dispatch_done h
  obtain ⟨_, ht, hr⟩ := done_facts hs
  obtain ⟨_, _, _, _, hrest, hterm, _⟩ := dispR_basic st t r
  rw [hR, hrest, hterm]
  exact ⟨ht, hr⟩

/-- T3: everything except `rest` is independent of the arguments after the first `--`. -/
theorem T3_tail (S : Spec) (B : Nat) (P X Y : List Bytes) :
    { parse S B (P ++ dd :: X) with rest := [] } = { parse S B (P ++ dd :: Y) with rest := [] } := by
  have hf := scan_tail S B P.length P X Y 0 St.init (Nat.le_refl _)
  unfold parse
  split
  · rfl
  · cases hx : scan S B 0 St.init (P ++ dd :: X) with
    | err d =>
      cases hy : scan S B 0 St.init (P ++ dd :: Y) with
      | err d' => rw [hx, hy] at hf; simp only [Out.forget, Out.err.injEq] at hf; subst hf; rfl
      | done st t r => rw [hx, hy] at hf; simp [Out.forget] at hf
    | done st t r =>
      cases hy : scan S B 0 St.init (P ++ dd :: Y) with
      | err d' => rw [hx, hy] at hf; simp [Out.forget] at hf
      | done st' t' r' =>
        rw [hx, hy] at hf
        simp only [Out.forget, Out.done.injEq] at hf
        obtain ⟨rfl, rfl, _⟩ := hf
        simp only
        split
        · rfl
        · unfold dispR
          cases st.named <;> rfl

/-- T4: Local is exact: no argument before the terminator selects a remote. -/
theorem T4_local (S : Spec) (B : Nat) (A : List Bytes) (h : (parse S B A).target = .loc) :
    ∀ z ∈ pre A, spelled z = false := by
  have hd : (parse S B A).outcome = .dispatch := (T1_shape S B A).1.2 (by rw [h]; simp)
  obtain ⟨st, t, r, hs, hR⟩ := dispatch_done hd
  obtain ⟨hI, _, _⟩ := done_facts hs
  rw [hR] at h
  have := dispR_loc S B _ st t r hI h
  simpa [sel] using this

/-- T5: All is exact. -/
theorem T5_all (S : Spec) (B : Nat) (A : List Bytes) (h : (parse S B A).target = .all) :
    S.all = true ∧ ∃ P1 P2, pre A = P1 ++ allLit :: P2 ∧ ∀ z ∈ P1 ++ P2, spelled z = false := by
  have hd : (parse S B A).outcome = .dispatch := (T1_shape S B A).1.2 (by rw [h]; simp)
  obtain ⟨st, t, r, hs, hR⟩ := dispatch_done hd
  obtain ⟨hI, _, _⟩ := done_facts hs
  rw [hR] at h
  have := dispR_all S B _ st t r hI h
  simpa [sel] using this

/-- T6: Named is exact, attached or separate, and the name is safe. -/
theorem T6_named (S : Spec) (B : Nat) (A : List Bytes) (h : (parse S B A).target = .named) :
    S.named = true ∧ safe (parse S B A).remote = true ∧
    ∃ P1 P2, (pre A = P1 ++ (remoteEq ++ (parse S B A).remote) :: P2 ∨
              pre A = P1 ++ remoteLit :: (parse S B A).remote :: P2) ∧
      ∀ z ∈ P1 ++ P2, spelled z = false := by
  have hd : (parse S B A).outcome = .dispatch := (T1_shape S B A).1.2 (by rw [h]; simp)
  obtain ⟨st, t, r, hs, hR⟩ := dispatch_done hd
  obtain ⟨hI, _, _⟩ := done_facts hs
  rw [hR] at h ⊢
  have := (dispR_named S B _ st t r hI h).2
  simpa [sel] using this

/-- Counting forms of T4-T6. -/
theorem T456_count (S : Spec) (B : Nat) (A : List Bytes) :
    ((parse S B A).target = .loc → (pre A).countP spelled = 0) ∧
    ((parse S B A).target = .all → (pre A).countP spelled = 1) ∧
    ((parse S B A).target = .named → (pre A).countP spelled = 1) := by
  refine ⟨fun h => ?_, fun h => ?_, fun h => ?_⟩
  · exact List.countP_eq_zero.2 (fun z hz => by simp [T4_local S B A h z hz])
  · obtain ⟨_, P1, P2, he, hP⟩ := T5_all S B A h
    rw [he, count_decomp P1 P2 _ hP, spelled_allLit]; rfl
  · obtain ⟨_, hsafe, P1, P2, he, hP⟩ := T6_named S B A h
    rcases he with he | he
    · rw [he, count_decomp P1 P2 _ hP, spelled_remoteEq]; rfl
    · have hP' : ∀ z ∈ P1 ++ ((parse S B A).remote :: P2), spelled z = false := by
        intro z hz
        simp only [List.mem_append, List.mem_cons] at hz
        rcases hz with h1 | rfl | h1
        · exact hP z (List.mem_append_left _ h1)
        · exact safe_not_spelled _ hsafe
        · exact hP z (List.mem_append_right _ h1)
      rw [he, count_decomp P1 _ _ hP', spelled_remoteLit]; rfl

theorem dispatch_target (S : Spec) (B : Nat) (A : List Bytes)
    (h : (parse S B A).outcome = .dispatch) :
    (parse S B A).target = .loc ∨ (parse S B A).target = .all ∨ (parse S B A).target = .named := by
  have := (T1_shape S B A).1.1 h
  cases ht : (parse S B A).target with
  | none => exact absurd ht this
  | loc => exact Or.inl rfl
  | all => exact Or.inr (Or.inl rfl)
  | named => exact Or.inr (Or.inr rfl)

/-- T7a: two or more selection flags before the terminator never dispatch. -/
theorem T7_two_selections (S : Spec) (B : Nat) (A : List Bytes)
    (h : 2 ≤ (pre A).countP spelled) : (parse S B A).outcome ≠ .dispatch := by
  intro hd
  have hc := T456_count S B A
  rcases dispatch_target S B A hd with ht | ht | ht
  · have := hc.1 ht; omega
  · have := hc.2.1 ht; omega
  · have := hc.2.2 ht; omega

theorem remoteEq_ne_remoteLit (v : Bytes) : remoteEq ++ v ≠ remoteLit := by
  intro h
  have := congrArg List.length h
  simp [remoteEq, remoteLit, remoteN] at this

theorem remoteEq_ne_allLit (v : Bytes) : remoteEq ++ v ≠ allLit := by
  simp [remoteEq, allLit, remoteN, allN]

theorem allEq_ne_allLit (v : Bytes) : allEq ++ v ≠ allLit := by
  intro h
  have := congrArg List.length h
  simp [allEq, allLit, allN] at this

theorem allEq_ne_remoteEq (v w : Bytes) : allEq ++ v ≠ remoteEq ++ w := by
  simp [allEq, remoteEq, remoteN, allN]

theorem allEq_ne_remoteLit (v : Bytes) : allEq ++ v ≠ remoteLit := by
  simp [allEq, remoteLit, remoteN, allN]

theorem remoteLit_ne_allLit : remoteLit ≠ allLit := by decide

/-- Shared shape of the T7 corollaries: a spelled argument `y` in `pre A` that differs
from every argument a successful selection could consist of. -/
theorem no_dispatch_of_spelled (S : Spec) (B : Nat) (A : List Bytes) (y : Bytes)
    (hy : y ∈ pre A) (hs : spelled y = true) (hall : y ≠ allLit)
    (hnamed : ∀ w, safe w = true → y ≠ remoteEq ++ w)
    (hsep : ∀ w, safe w = true → ∀ P1 P2, pre A = P1 ++ remoteLit :: w :: P2 →
       (∀ z ∈ P1 ++ P2, spelled z = false) → False) :
    (parse S B A).outcome ≠ .dispatch := by
  intro hd
  rcases dispatch_target S B A hd with ht | ht | ht
  · have := T4_local S B A ht y hy; rw [hs] at this; cases this
  · obtain ⟨_, P1, P2, he, hP⟩ := T5_all S B A ht
    rw [he] at hy
    exact hall (mem_decomp P1 P2 _ y hP hy hs)
  · obtain ⟨_, hsafe, P1, P2, he, hP⟩ := T6_named S B A ht
    rcases he with he | he
    · rw [he] at hy
      exact hnamed _ hsafe (mem_decomp P1 P2 _ y hP hy hs)
    · exact hsep _ hsafe P1 P2 he hP

/-- T7b: `--remote=V` with an empty, wildcard or unsafe `V` never dispatches. -/
theorem T7_bad_attached_name (S : Spec) (B : Nat) (A : List Bytes) (v : Bytes)
    (hm : remoteEq ++ v ∈ pre A) (hv : safe v = false) : (parse S B A).outcome ≠ .dispatch := by
  refine no_dispatch_of_spelled S B A _ hm (spelled_remoteEq v) (remoteEq_ne_allLit v) ?_ ?_
  · intro w hw he
    have := List.append_cancel_left he
    subst this; rw [hw] at hv; cases hv
  · intro w hw P1 P2 he hP
    rw [he] at hm
    simp only [List.mem_append, List.mem_cons] at hm
    rcases hm with h1 | h1 | h1 | h1
    · have := hP _ (List.mem_append_left _ h1); rw [spelled_remoteEq] at this; cases this
    · exact remoteEq_ne_remoteLit v h1
    · have := safe_not_spelled w hw; rw [← h1, spelled_remoteEq] at this; cases this
    · have := hP _ (List.mem_append_right _ h1); rw [spelled_remoteEq] at this; cases this

/-- T7c: `--remote V` with an unsafe or flag-like separate `V` never dispatches. -/
theorem T7_bad_separate_name (S : Spec) (B : Nat) (A : List Bytes) (P1 P2 : List Bytes) (v : Bytes)
    (he : pre A = P1 ++ remoteLit :: v :: P2) (hv : safe v = false) :
    (parse S B A).outcome ≠ .dispatch := by
  have hm : remoteLit ∈ pre A := by rw [he]; simp
  refine no_dispatch_of_spelled S B A _ hm spelled_remoteLit remoteLit_ne_allLit ?_ ?_
  · intro w _ h; exact remoteEq_ne_remoteLit w h.symm
  · intro w hw Q1 Q2 he' hQ
    rw [he] at he'
    have hL : ∀ z ∈ w :: Q2, spelled z = false := by
      intro z hz
      simp only [List.mem_cons] at hz
      rcases hz with rfl | hz
      · exact safe_not_spelled _ hw
      · exact hQ z (List.mem_append_right _ hz)
    have := split_unique spelled Q1 P1 remoteLit remoteLit (w :: Q2) (v :: P2) he'.symm
      (fun z hz => hQ z (List.mem_append_left _ hz)) hL spelled_remoteLit
    simp only [List.cons.injEq] at this
    obtain ⟨_, _, rfl, _⟩ := this
    rw [hw] at hv; cases hv

/-- T7d: `--remote` as the last argument before the terminator never dispatches. -/
theorem T7_missing_name (S : Spec) (B : Nat) (A : List Bytes) (P1 : List Bytes)
    (he : pre A = P1 ++ [remoteLit]) : (parse S B A).outcome ≠ .dispatch := by
  have hm : remoteLit ∈ pre A := by rw [he]; simp
  refine no_dispatch_of_spelled S B A _ hm spelled_remoteLit remoteLit_ne_allLit ?_ ?_
  · intro w _ h; exact remoteEq_ne_remoteLit w h.symm
  · intro w hw Q1 Q2 he' hQ
    rw [he] at he'
    have hL : ∀ z ∈ w :: Q2, spelled z = false := by
      intro z hz
      simp only [List.mem_cons] at hz
      rcases hz with rfl | hz
      · exact safe_not_spelled _ hw
      · exact hQ z (List.mem_append_right _ hz)
    have := split_unique spelled Q1 P1 remoteLit remoteLit (w :: Q2) [] he'.symm
      (fun z hz => hQ z (List.mem_append_left _ hz)) hL spelled_remoteLit
    simp at this

/-- T7e: `--all-remotes=V` never dispatches, for every `V`. -/
theorem T7_all_attached (S : Spec) (B : Nat) (A : List Bytes) (v : Bytes)
    (hm : allEq ++ v ∈ pre A) : (parse S B A).outcome ≠ .dispatch := by
  refine no_dispatch_of_spelled S B A _ hm (spelled_allEq v) (allEq_ne_allLit v) ?_ ?_
  · intro w _ h; exact allEq_ne_remoteEq v w h
  · intro w hw P1 P2 he hP
    rw [he] at hm
    simp only [List.mem_append, List.mem_cons] at hm
    rcases hm with h1 | h1 | h1 | h1
    · have := hP _ (List.mem_append_left _ h1); rw [spelled_allEq] at this; cases this
    · exact allEq_ne_remoteLit v h1
    · have := safe_not_spelled w hw; rw [← h1, spelled_allEq] at this; cases this
    · have := hP _ (List.mem_append_right _ h1); rw [spelled_allEq] at this; cases this

/-- T7f: a command without a capability never dispatches to that target. -/
theorem T7_unsupported (S : Spec) (B : Nat) (A : List Bytes) :
    (S.named = false → (parse S B A).target ≠ .named) ∧
    (S.all = false → (parse S B A).target ≠ .all) := by
  refine ⟨fun hn ht => ?_, fun ha ht => ?_⟩
  · have := (T6_named S B A ht).1; rw [hn] at this; cases this
  · have := (T5_all S B A ht).1; rw [ha] at this; cases this

/-- T8: a rejection other than `Missing_Value` is stable under appending arguments. -/
theorem T8_stable (S : Spec) (B : Nat) (P Z : List Bytes)
    (h : (parse S B P).outcome = .reject) (hc : (parse S B P).diag.code ≠ .missingValue) :
    parse S B (P ++ Z) = parse S B P := by
  rcases parse_cases S B P with ⟨d, hR, hd⟩ | hR | ⟨st, t, r, hs, _, hR⟩
  · rw [hR] at hc ⊢
    simp only [rejectR] at hc
    rcases hd with ⟨hm, rfl⟩ | ⟨hm, hs⟩
    · unfold parse; simp [hm]
    · have := scan_stable S B P.length P Z 0 St.init d (Nat.le_refl _) hs hc
      unfold parse
      have hm' : ¬ MAX_OPTIONS < S.options.length := by omega
      simp only [hm', ite_false, this]
  · rw [hR] at h; cases h
  · rw [hR] at h
    have := (dispR_basic st t r).1
    rw [h] at this; cases this

/-- T9: diagnostic range. -/
theorem T9_diag (S : Spec) (B : Nat) (A : List Bytes) (h : (parse S B A).outcome = .reject) :
    -1 ≤ (parse S B A).diag.idx ∧ (parse S B A).diag.idx < A.length ∧
    ((parse S B A).diag.idx = -1 ↔ (parse S B A).diag.code = .invalidSpec) ∧
    optOK S (parse S B A).diag.opt := by
  rcases parse_cases S B A with ⟨d, hR, hd⟩ | hR | ⟨st, t, r, hs, _, hR⟩
  · rw [hR]; simp only [rejectR]
    rcases hd with ⟨_, rfl⟩ | ⟨_, hs⟩
    · refine ⟨Int.le_refl _, by show (-1 : Int) < (A.length : Int); omega, by simp, by simp [optOK]⟩
    · obtain ⟨h0, h1, _, h3, h4⟩ := scan_err S B A.length A 0 St.init d (Nat.le_refl _) hs
      push_cast at h0 h1
      refine ⟨by omega, by omega, ⟨fun e => by omega, fun e => absurd e h3⟩, h4⟩
  · rw [hR] at h; cases h
  · rw [hR] at h
    have := (dispR_basic st t r).1
    rw [h] at this; cases this

/-- T10: borrowing, item bound and argument order. -/
theorem T10_borrow (S : Spec) (B : Nat) (A : List Bytes) (h : (parse S B A).outcome = .dispatch) :
    (∀ it ∈ (parse S B A).items, borrowed S (pre A) it) ∧
    (parse S B A).items.length ≤ B ∧
    (parse S B A).items.Pairwise (fun x y => x.idx < y.idx) := by
  obtain ⟨st, t, r, hs, hR⟩ := dispatch_done h
  obtain ⟨hI, _, _⟩ := done_facts hs
  rw [hR, (dispR_basic st t r).2.2.2.1]
  refine ⟨fun it hit => hI.bor it (List.mem_reverse.1 hit), by simp [hI.len], ?_⟩
  exact List.pairwise_reverse.2 hI.ord

/-! ## Index width (T9, `i32` fields) -/

theorem scan_err_le (S : Spec) (B : Nat) : ∀ (n : Nat) (l : List Bytes) (i : Nat) (st : St) (d : Diag),
    l.length ≤ n → i ≤ maxArgs + 1 → scan S B i st l = .err d → d.idx ≤ maxArgs + 1 := by
  intro n
  induction n with
  | zero =>
    intro l i st d hl hi h
    match l with
    | [] => simp [scan] at h
    | _ :: _ => simp at hl
  | succ n ih =>
    intro l i st d hl hi h
    match l with
    | [] => simp [scan] at h
    | a :: tl =>
      simp only [scan] at h
      split at h
      · simp only [Out.err.injEq] at h; subst h
        show (i : Int) ≤ (maxArgs : Int) + 1
        omega
      · rename_i hm
        cases hs : step S B i st a tl.head? with
        | err d' =>
          rw [hs] at h; simp only [Out.err.injEq] at h; subst h
          obtain ⟨hidx, _⟩ := step_err hs
          rcases hidx with e | ⟨e, _⟩ <;> rw [e] <;> omega
        | term => rw [hs] at h; cases h
        | next1 st1 =>
          rw [hs] at h
          exact ih tl (i + 1) st1 d (by simp at hl; omega) (by omega) h
        | next2 st1 =>
          rw [hs] at h
          cases tl with
          | nil =>
            simp only [Out.err.injEq] at h; subst h
            show (i : Int) ≤ (maxArgs : Int) + 1
            omega
          | cons v tl' =>
            simp only at h
            exact ih tl' (i + 2) st1 d (by simp at hl; omega) (by omega) h

theorem step_items {S : Spec} {B i : Nat} {st st' : St} {a : Bytes} {nxt : Option Bytes}
    (h : step S B i st a nxt = .next1 st' ∨ step S B i st a nxt = .next2 st') :
    ∀ it ∈ st'.items, it ∈ st.items ∨ it.idx = i := by
  rcases h with h | h
  · obtain ⟨_, hc⟩ := step_next1 h
    rcases hc with ⟨_, _, rfl⟩ | ⟨_, rfl⟩ | ⟨_, _, _, _, rfl⟩ | ⟨v, _, _, _, _, _, rfl⟩ |
        ⟨_, k, _, _, rfl⟩ | ⟨_, k, n, v, _, _, _, rfl⟩
    all_goals
      intro it hit
      first
        | exact Or.inl hit
        | (rcases List.mem_cons.1 hit with rfl | hit'
           · exact Or.inr rfl
           · exact Or.inl hit')
  · obtain ⟨_, v, _, _, hc⟩ := step_next2 h
    rcases hc with ⟨_, _, _, _, _, rfl⟩ | ⟨_, k, _, _, rfl⟩
    all_goals
      intro it hit
      first
        | exact Or.inl hit
        | (rcases List.mem_cons.1 hit with rfl | hit'
           · exact Or.inr rfl
           · exact Or.inl hit')

theorem scan_items_lt (S : Spec) (B : Nat) : ∀ (n : Nat) (l : List Bytes) (i : Nat) (st st' : St)
    (t : Bool) (r : List Bytes), l.length ≤ n → (∀ it ∈ st.items, it.idx < maxArgs) →
    scan S B i st l = .done st' t r → ∀ it ∈ st'.items, it.idx < maxArgs := by
  intro n
  induction n with
  | zero =>
    intro l i st st' t r hl hb h
    match l with
    | [] => simp only [scan, Out.done.injEq] at h; obtain ⟨rfl, _, _⟩ := h; exact hb
    | _ :: _ => simp at hl
  | succ n ih =>
    intro l i st st' t r hl hb h
    match l with
    | [] => simp only [scan, Out.done.injEq] at h; obtain ⟨rfl, _, _⟩ := h; exact hb
    | a :: tl =>
      simp only [scan] at h
      split at h
      · cases h
      · rename_i hm
        have hstep : ∀ st1, (step S B i st a tl.head? = .next1 st1 ∨
            step S B i st a tl.head? = .next2 st1) → ∀ it ∈ st1.items, it.idx < maxArgs := by
          intro st1 hs1 it hit
          rcases step_items hs1 it hit with h' | h'
          · exact hb it h'
          · omega
        cases hs : step S B i st a tl.head? with
        | err d => rw [hs] at h; cases h
        | term =>
          rw [hs] at h; simp only [Out.done.injEq] at h; obtain ⟨rfl, _, _⟩ := h; exact hb
        | next1 st1 =>
          rw [hs] at h
          exact ih tl (i + 1) st1 st' t r (by simp at hl; omega) (hstep st1 (Or.inl hs)) h
        | next2 st1 =>
          rw [hs] at h
          cases tl with
          | nil => cases h
          | cons v tl' =>
            simp only at h
            exact ih tl' (i + 2) st1 st' t r (by simp at hl; omega) (hstep st1 (Or.inr hs)) h

/-- T9 (index width): a rejected index is at most `MAX_ARGS + 1` and every item index is
below `MAX_ARGS`, for every argument count, so the `i32` fields never truncate. -/
theorem T9_width (S : Spec) (B : Nat) (A : List Bytes) :
    ((parse S B A).outcome = .reject → (parse S B A).diag.idx ≤ maxArgs + 1) ∧
    (∀ it ∈ (parse S B A).items, it.idx < maxArgs) := by
  rcases parse_cases S B A with ⟨d, hR, hd⟩ | hR | ⟨st, t, r, hs, _, hR⟩
  · rw [hR]
    constructor
    · intro _
      rcases hd with ⟨_, rfl⟩ | ⟨_, hs⟩
      · show (-1 : Int) ≤ (maxArgs : Int) + 1
        omega
      · exact scan_err_le S B A.length A 0 St.init d (Nat.le_refl _) (by omega) hs
    · intro it hit; simp [rejectR] at hit
  · rw [hR]; simp [helpR]
  · rw [hR, (dispR_basic st t r).2.2.2.1]
    refine ⟨fun h => ?_, fun it hit => scan_items_lt S B A.length A 0 St.init st t r
      (Nat.le_refl _) (by simp [St.init]) hs it (List.mem_reverse.1 hit)⟩
    have := (dispR_basic st t r).1
    rw [h] at this; cases this

end Cliargs
