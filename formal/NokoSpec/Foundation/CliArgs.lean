namespace NokoSpec.Foundation.CliArgs

inductive Token where
  | longFlag (name : String)
  | shortFlag (name : String)
  | attachedValue (flag value : String)
  | terminator
  | positional (value : String)
  deriving Repr, DecidableEq

structure ScanState where
  args : List String
  afterTerminator : Bool
  deriving Repr, DecidableEq

def isHelpToken : Token → Bool
  | .longFlag "help" => true
  | .shortFlag "h" => true
  | _ => false

/-- Split at the first equals sign, keeping all subsequent characters in the value. -/
def splitEquals : List Char → Option (List Char × List Char)
  | [] => none
  | '=' :: rest => some ([], rest)
  | c :: rest => (splitEquals rest).map fun (name, value) => (c :: name, value)

def classifyChars : List Char → Token
  | ['-', '-'] => .terminator
  | '-' :: '-' :: rest =>
    match splitEquals rest with
    | some (name, value) => .attachedValue (String.ofList name) (String.ofList value)
    | none => .longFlag (String.ofList rest)
  | ['-'] => .positional "-"
  | '-' :: rest => .shortFlag (String.ofList rest)
  | chars => .positional (String.ofList chars)

def classifyArg (arg : String) : Token := classifyChars arg.toList

def nextToken (st : ScanState) : Option (Token × ScanState) :=
  match st.args with
  | [] => none
  | arg :: rest =>
    if st.afterTerminator then some (.positional arg, ⟨rest, true⟩)
    else let tok := classifyArg arg
         some (tok, ⟨rest, tok == .terminator⟩)

inductive ValueError where
  | missingValue | leadingDashValue
  deriving Repr, DecidableEq

def startsDash (s : String) : Bool := s.toList.head? == some '-'

def consumeValue (st : ScanState) (rejectLeadingDash : Bool) : Except ValueError (String × ScanState) :=
  match st.args with
  | [] => .error .missingValue
  | arg :: rest =>
    if rejectLeadingDash && startsDash arg then .error .leadingDashValue
    else .ok (arg, ⟨rest, st.afterTerminator⟩)

def scanList : List String → Bool → List Token
  | [], _ => []
  | arg :: rest, after =>
    if after then .positional arg :: scanList rest true
    else let tok := classifyArg arg
         tok :: scanList rest (tok == .terminator)

def scanFrom (st : ScanState) : List Token := scanList st.args st.afterTerminator

def scanAll (args : List String) : List Token := scanFrom ⟨args, false⟩

inductive RemoteSelector where
  | localHost | named (name : String) | allRemotes
  deriving Repr, DecidableEq
inductive RemoteSelectorError where
  | mutuallyExclusive | wildcardRejected | emptyName
  deriving Repr, DecidableEq

def validateRemoteSelector (remote : Option String) (allRemotes : Bool) : Except RemoteSelectorError RemoteSelector :=
  match remote, allRemotes with
  | some _, true => .error .mutuallyExclusive
  | none, true => .ok .allRemotes
  | none, false => .ok .localHost
  | some name, false =>
    if name == "" then .error .emptyName
    else if name == "*" then .error .wildcardRejected
    else .ok (.named name)

theorem nextToken_decreases_length (st : ScanState) (tok : Token) (st' : ScanState)
    (h : nextToken st = some (tok, st')) : st'.args.length + 1 = st.args.length := by
  cases st with
  | mk args after =>
    cases args with
    | nil => simp [nextToken] at h
    | cons arg rest =>
      simp only [nextToken] at h
      split at h <;> simp only [Option.some.injEq, Prod.mk.injEq] at h <;> obtain ⟨_, rfl⟩ := h <;> rfl

theorem scanList_length (args : List String) (after : Bool) :
    (scanList args after).length = args.length := by
  induction args generalizing after with
  | nil => rfl
  | cons arg rest ih =>
    simp only [scanList]
    split <;> simp [ih]

theorem scanFrom_length (st : ScanState) : (scanFrom st).length = st.args.length :=
  scanList_length st.args st.afterTerminator

theorem scanAll_length (args : List String) : (scanAll args).length = args.length := scanFrom_length _

theorem afterTerminator_only_positional (args : List String) :
    scanFrom ⟨args, true⟩ = args.map Token.positional := by
  induction args with
  | nil => simp [scanFrom, scanList]
  | cons a rest ih => simpa [scanFrom, scanList] using ih

theorem afterTerminator_no_help (args : List String) (t : Token)
    (h : t ∈ scanFrom ⟨args, true⟩) : isHelpToken t = false := by
  rw [afterTerminator_only_positional] at h
  simp only [List.mem_map] at h
  obtain ⟨a, _, rfl⟩ := h
  rfl

theorem splitEquals_append (xs ys : List Char) (h : '=' ∉ xs) :
    splitEquals (xs ++ '=' :: ys) = some (xs, ys) := by
  induction xs with
  | nil => rfl
  | cons x rest ih =>
    have hx : x ≠ '=' := by
      intro e
      apply h
      simp [e]
    have ht : '=' ∉ rest := by
      intro e
      exact h (List.mem_cons_of_mem x e)
    simp only [List.cons_append, splitEquals]
    simp [ih ht]

theorem attachedValue_allows_leading_dash (flag val : String)
    (h : '=' ∉ flag.toList) :
    classifyArg ("--" ++ flag ++ "=" ++ val) = .attachedValue flag val := by
  simp [classifyArg, String.toList_append, classifyChars, splitEquals_append flag.toList val.toList h]

theorem consumeValue_rejects_leading_dash (arg : String) (rest : List String) (after : Bool)
    (h : startsDash arg = true) : consumeValue ⟨arg :: rest, after⟩ true = .error .leadingDashValue := by
  simp [consumeValue, h]

theorem validateRemoteSelector_no_conflict (r : String) :
    validateRemoteSelector (some r) true = .error .mutuallyExclusive := rfl

theorem validateRemoteSelector_rejects_wildcard (all : Bool) :
    ∃ e, validateRemoteSelector (some "*") all = .error e := by
  cases all <;> simp [validateRemoteSelector]

theorem validateRemoteSelector_rejects_empty (all : Bool) :
    ∃ e, validateRemoteSelector (some "") all = .error e := by
  cases all <;> simp [validateRemoteSelector]

theorem validateRemoteSelector_named_valid (name : String)
    (h : validateRemoteSelector (some name) false = .ok (.named name)) : name ≠ "" ∧ name ≠ "*" := by
  simp only [validateRemoteSelector] at h
  split at h <;> simp_all

#guard scanAll ["--output=json", "--", "--help", "-h"] ==
  [.attachedValue "output" "json", .terminator, .positional "--help", .positional "-h"]
#guard classifyArg "-" == .positional "-"
#guard classifyArg "--opt=a=b" == .attachedValue "opt" "a=b"
#guard classifyArg "--opt=-x" == .attachedValue "opt" "-x"
#guard classifyArg "--opt=" == .attachedValue "opt" ""
#guard match consumeValue ⟨["-x"], false⟩ true with | .error .leadingDashValue => true | _ => false
#guard match consumeValue ⟨["val"], false⟩ true with | .ok ("val", ⟨[], false⟩) => true | _ => false
#guard match validateRemoteSelector (some "prod") true with | .error .mutuallyExclusive => true | _ => false
#guard match validateRemoteSelector (some "*") false with | .error .wildcardRejected => true | _ => false
#guard match validateRemoteSelector (some "") false with | .error .emptyName => true | _ => false
#guard match validateRemoteSelector none false with | .ok .localHost => true | _ => false
#guard match validateRemoteSelector none true with | .ok .allRemotes => true | _ => false
#guard match validateRemoteSelector (some "prod") false with | .ok (.named "prod") => true | _ => false

end NokoSpec.Foundation.CliArgs
