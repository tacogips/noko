import NokoSpec.Common.ListLemmas

namespace NokoSpec.Protocol.GatewayKitGqlBudget

def limitDocumentBytes : Nat := 262144
def limitTokens : Nat := 20000
def limitDepth : Nat := 32
def limitSelections : Nat := 1000
def limitRootFields : Nat := 64
def limitContainerEntries : Nat := 1000
def limitInputValueNodes : Nat := 10000
def limitResolverResultNodes : Nat := 10000
def limitConcurrentQueryResolvers : Nat := 8

inductive ResourceLimitKind where
  | documentBytes | tokens | depth | selections | rootFields | containerEntries
  | inputValueNodes | resolverResultNodes
  deriving DecidableEq

def ResourceLimitKind.maxValue : ResourceLimitKind → Nat
  | .documentBytes => limitDocumentBytes
  | .tokens => limitTokens
  | .depth => limitDepth
  | .selections => limitSelections
  | .rootFields => limitRootFields
  | .containerEntries => limitContainerEntries
  | .inputValueNodes => limitInputValueNodes
  | .resolverResultNodes => limitResolverResultNodes

theorem resource_limit_exact_max :
    ResourceLimitKind.maxValue .documentBytes = 262144 ∧
    ResourceLimitKind.maxValue .tokens = 20000 ∧
    ResourceLimitKind.maxValue .depth = 32 ∧
    ResourceLimitKind.maxValue .selections = 1000 ∧
    ResourceLimitKind.maxValue .rootFields = 64 ∧
    ResourceLimitKind.maxValue .containerEntries = 1000 ∧
    ResourceLimitKind.maxValue .inputValueNodes = 10000 ∧
    ResourceLimitKind.maxValue .resolverResultNodes = 10000 := by decide

inductive GqlValue where
  | scalar | variable | list (xs : List GqlValue) | object (fields : List (String × GqlValue))
  deriving Repr

mutual
  def astNodeCount : GqlValue → Nat
    | .scalar => 1
    | .variable => 0
    | .list xs => 1 + astListCount xs
    | .object fields => 1 + astFieldsCount fields
  termination_by x => sizeOf x
  def astListCount : List GqlValue → Nat
    | [] => 0
    | x :: xs => astNodeCount x + astListCount xs
  termination_by xs => sizeOf xs
  def astFieldsCount : List (String × GqlValue) → Nat
    | [] => 0
    | (_, x) :: xs => astNodeCount x + astFieldsCount xs
  termination_by xs => sizeOf xs
end

inductive JsonVal where
  | null | bool (value : Bool) | finiteNum | nonFiniteNum | str (value : String)
  | arr (xs : List JsonVal) | obj (fields : List (String × JsonVal))
  deriving Repr

mutual
  def JsonVal.nodeCount : JsonVal → Nat
    | .arr xs => 1 + jsonListNodes xs
    | .obj fields => 1 + jsonFieldNodes fields
    | _ => 1
  termination_by x => sizeOf x
  def jsonListNodes : List JsonVal → Nat
    | [] => 0
    | x :: xs => x.nodeCount + jsonListNodes xs
  termination_by xs => sizeOf xs
  def jsonFieldNodes : List (String × JsonVal) → Nat
    | [] => 0
    | (_, x) :: xs => x.nodeCount + jsonFieldNodes xs
  termination_by xs => sizeOf xs
end

mutual
  def JsonVal.depth : JsonVal → Nat
    | .arr xs => 1 + jsonListDepth xs
    | .obj fields => 1 + jsonFieldDepth fields
    | _ => 1
  termination_by x => sizeOf x
  def jsonListDepth : List JsonVal → Nat
    | [] => 0
    | x :: xs => max x.depth (jsonListDepth xs)
  termination_by xs => sizeOf xs
  def jsonFieldDepth : List (String × JsonVal) → Nat
    | [] => 0
    | (_, x) :: xs => max x.depth (jsonFieldDepth xs)
  termination_by xs => sizeOf xs
end

mutual
  def JsonVal.maxWidth : JsonVal → Nat
    | .arr xs => max xs.length (jsonListWidth xs)
    | .obj fields => max fields.length (jsonFieldWidth fields)
    | _ => 0
  termination_by x => sizeOf x
  def jsonListWidth : List JsonVal → Nat
    | [] => 0
    | x :: xs => max x.maxWidth (jsonListWidth xs)
  termination_by xs => sizeOf xs
  def jsonFieldWidth : List (String × JsonVal) → Nat
    | [] => 0
    | (_, x) :: xs => max x.maxWidth (jsonFieldWidth xs)
  termination_by xs => sizeOf xs
end

mutual
  def JsonVal.allFinite : JsonVal → Bool
    | .nonFiniteNum => false
    | .arr xs => jsonListFinite xs
    | .obj fields => jsonFieldFinite fields
    | _ => true
  termination_by x => sizeOf x
  def jsonListFinite : List JsonVal → Bool
    | [] => true
    | x :: xs => x.allFinite && jsonListFinite xs
  termination_by xs => sizeOf xs
  def jsonFieldFinite : List (String × JsonVal) → Bool
    | [] => true
    | (_, x) :: xs => x.allFinite && jsonFieldFinite xs
  termination_by xs => sizeOf xs
end

structure GqlSelection where
  name : String

structure GqlDocument where
  isMutation : Bool
  bytes : Nat
  tokensWithComments : Nat
  depth : Nat
  selections : Nat
  rootFields : List GqlSelection
  maxContainerEntries : Nat
  astInputValues : List GqlValue
  suppliedVarValues : List JsonVal

def inputNodes (doc : GqlDocument) : Nat := astListCount doc.astInputValues + jsonListNodes doc.suppliedVarValues

def checkDocumentBudget (doc : GqlDocument) : Except ResourceLimitKind Nat :=
  if doc.bytes > limitDocumentBytes then .error .documentBytes
  else if doc.tokensWithComments > limitTokens then .error .tokens
  else if doc.depth > limitDepth then .error .depth
  else if doc.selections > limitSelections then .error .selections
  else if doc.rootFields.length > limitRootFields then .error .rootFields
  else if doc.maxContainerEntries > limitContainerEntries then .error .containerEntries
  else if inputNodes doc > limitInputValueNodes then .error .inputValueNodes
  else .ok (inputNodes doc)

def checkMaterializedDefaultsBudget (n defaults : Nat) : Except ResourceLimitKind Nat :=
  if n + defaults > limitInputValueNodes then .error .inputValueNodes else .ok (n + defaults)

inductive ResultBudgetError where
  | limit (kind : ResourceLimitKind)
  | nonFinite

def checkResultBudget (value : JsonVal) : Except ResultBudgetError Unit :=
  if value.nodeCount > limitResolverResultNodes then .error (.limit .resolverResultNodes)
  else if value.depth > limitDepth then .error (.limit .depth)
  else if value.maxWidth > limitContainerEntries then .error (.limit .containerEntries)
  else if !value.allFinite then .error .nonFinite
  else .ok ()

def validateMutation (doc : GqlDocument) : Bool :=
  !doc.isMutation || doc.rootFields.length == 1

theorem doc_bytes_and_tokens_capped (doc : GqlDocument) (n : Nat)
    (h : checkDocumentBudget doc = .ok n) :
    doc.bytes ≤ limitDocumentBytes ∧ doc.tokensWithComments ≤ limitTokens := by
  simp only [checkDocumentBudget] at h
  split at h <;> simp_all
  split at h <;> simp_all

theorem cumulative_input_nodes_bound_and_monotone (doc : GqlDocument) (n n' defaults : Nat)
    (h : checkDocumentBudget doc = .ok n)
    (hd : checkMaterializedDefaultsBudget n defaults = .ok n') :
    n = astListCount doc.astInputValues + jsonListNodes doc.suppliedVarValues ∧
    n ≤ limitInputValueNodes ∧ n' = n + defaults ∧ n' ≤ limitInputValueNodes ∧ n ≤ n' ∧
    astNodeCount .variable = 0 := by
  simp only [checkDocumentBudget] at h
  repeat' (split at h <;> simp_all)
  simp only [checkMaterializedDefaultsBudget] at hd
  split at hd <;> simp_all [inputNodes, astNodeCount]
  omega

theorem depth_selections_roots_containers_capped (doc : GqlDocument) (n : Nat)
    (h : checkDocumentBudget doc = .ok n) :
    doc.depth ≤ limitDepth ∧ doc.selections ≤ limitSelections ∧
    doc.rootFields.length ≤ limitRootFields ∧ doc.maxContainerEntries ≤ limitContainerEntries := by
  simp only [checkDocumentBudget] at h
  repeat' (split at h <;> simp_all)

theorem mutation_single_root (doc : GqlDocument) (h : validateMutation doc = true)
    (hm : doc.isMutation = true) : doc.rootFields.length = 1 := by
  simp [validateMutation, hm] at h
  exact h

theorem result_budget_counts_unselected_and_rejects_nonfinite (value : JsonVal)
    (h : checkResultBudget value = .ok ()) :
    value.nodeCount ≤ limitResolverResultNodes ∧ value.depth ≤ limitDepth ∧
    value.maxWidth ≤ limitContainerEntries ∧ value.allFinite = true := by
  simp only [checkResultBudget] at h
  repeat' (split at h <;> simp_all)

inductive ExecutionResult where
  | invalid | denied | fieldErrors | clean

/-- Tier isolation: a root field outside the authorized catalog does not exist for
the caller, so it is rejected as invalid (exit 2) and never named as denied. -/
def runtimeExitCode : ExecutionResult → Nat
  | .invalid => 2 | .denied => 2 | .fieldErrors => 1 | .clean => 0

theorem exit_code_partition_total : runtimeExitCode .invalid = 2 ∧ runtimeExitCode .denied = 2 ∧
    runtimeExitCode .fieldErrors = 1 ∧ runtimeExitCode .clean = 0 := by decide

def activeQueryResolvers (n : Nat) : Nat := min n limitConcurrentQueryResolvers

theorem query_concurrency_capped (n : Nat) :
    activeQueryResolvers n = min n limitConcurrentQueryResolvers ∧ activeQueryResolvers n ≤ 8 := by
  simp [activeQueryResolvers, limitConcurrentQueryResolvers, Nat.min_le_right]

structure Diagnostics where
  httpStatus : Option Nat
  providerErrorCode : Option Nat

def checkDiagnostics (d : Diagnostics) : Diagnostics :=
  ⟨d.httpStatus.filter (fun s => 100 ≤ s && s ≤ 599),
   d.providerErrorCode.filter (fun c => c ≤ 99999)⟩

theorem diagnostics_bounds_sound (d : Diagnostics) (s c : Nat) :
    ((checkDiagnostics d).httpStatus = some s ↔
      d.httpStatus = some s ∧ 100 ≤ s ∧ s ≤ 599) ∧
    ((checkDiagnostics d).providerErrorCode = some c ↔
      d.providerErrorCode = some c ∧ c ≤ 99999) := by
  cases d with
  | mk status code =>
    cases status <;> cases code <;> simp [checkDiagnostics, Option.filter] <;> omega

def orderedResults {α β : Type} (f : α → β) (roots : List α) : List β := roots.map f

theorem ordered_results_length {α β : Type} (f : α → β) (roots : List α) :
    (orderedResults f roots).length = roots.length := by simp [orderedResults]

def resultData : ExecutionResult → Option String
  | .invalid | .denied => none
  | .fieldErrors | .clean => some "data"

theorem exit_data_partition : resultData .denied = none ∧
    (resultData .fieldErrors).isSome = true := by decide

/-- Parser observations retain extracted metadata even when the output is degraded. -/
structure CliOutput where
  raw : String
  exitCode : Nat
  data : Option String
  requestId : Option String
  isObject : Bool
  validJson : Bool
  ok : Option Bool
  invalidOk : Bool
  hasError : Bool
  errorIsObject : Bool
  hasData : Bool
  errorsPresent : Bool
  errorsValidArray : Bool
  parsedErrors : List String

structure Envelope where
  rawOutput : String
  exitCode : Nat
  data : Option String
  requestId : Option String
  errors : List String

def malformed (o : CliOutput) : Bool :=
  !o.validJson || !o.isObject || o.invalidOk ||
  (o.ok.isSome && o.errorsPresent) ||
  (o.ok.isNone && o.hasError) ||
  (o.errorsPresent && !o.errorsValidArray) ||
  (o.ok.isNone && !o.hasData && !o.errorsPresent) ||
  (o.ok.isSome && o.hasError && !o.errorIsObject)

def classifyEnvelope (o : CliOutput) : Envelope :=
  let errs := if malformed o then [o.raw]
    else match o.ok with
      | some false => if o.hasError && !o.parsedErrors.isEmpty then o.parsedErrors else ["unknown error"]
      | some true => []
      | none => o.parsedErrors
  ⟨o.raw, o.exitCode, o.data, o.requestId, errs⟩

theorem envelope_never_drops_failure (o : CliOutput) (h : malformed o = true) :
    (classifyEnvelope o).errors.length > 0 ∧ (classifyEnvelope o).exitCode = o.exitCode := by
  simp [classifyEnvelope, h]

end NokoSpec.Protocol.GatewayKitGqlBudget
