import NokoSpec.Services.PluginSystem

namespace NokoSpec.Services.PluginGraphqlAdmission

open NokoSpec.Services.PluginSystem

inductive RootKind where
  | query
  | mutation
  | subscription
  deriving DecidableEq, Repr

-- The transport supplies resolved root fields and validated scalar IDs.
structure Field where
  kind : RootKind
  name : String
  target : Option PluginId
  deriving DecidableEq, Repr

def requiredScope (field : Field) : Option HostScope :=
  match field.kind with
  | .query => if field.name = "plugin" then some "plugin:read" else none
  | .mutation => if field.name = "runPluginAction" then some "plugin:run" else none
  | .subscription => none

def authorizeField (invocation : PluginInvocationContext) (field : Field) : Bool :=
  match requiredScope field, field.target with
  | some scope, some id => authorizeHostCall .apiHttp invocation (.scoped (some id) scope)
  | _, _ => false

def authorizeDocument (invocation : PluginInvocationContext) (operations : List (List Field)) :
    Bool :=
  operations.all (fun fields => fields.all (authorizeField invocation))

theorem authorizeField_requires_scope_and_exact_target (invocation : PluginInvocationContext)
    (field : Field) (allowed : authorizeField invocation field = true) :
    ∃ scope, requiredScope field = some scope ∧ scope ∈ invocation.effectiveScopes ∧
      field.target = some invocation.pluginId := by
  cases hScope : requiredScope field with
  | none => simp [authorizeField, hScope] at allowed
  | some scope =>
    cases hId : field.target with
    | none => simp [authorizeField, hScope, hId] at allowed
    | some id =>
      simp only [authorizeField, hScope, hId] at allowed
      have conditions := (authorizeHostCall_scoped_iff .apiHttp invocation (some id) scope).mp allowed
      simp at conditions
      exact ⟨scope, rfl, conditions.2.2.1, congrArg some conditions.2.2.2⟩

theorem rejected_field_denies_document (invocation : PluginInvocationContext)
    (operations : List (List Field)) (fields : List Field) (field : Field)
    (hasOperation : fields ∈ operations) (hasField : field ∈ fields)
    (denied : authorizeField invocation field = false) :
    authorizeDocument invocation operations = false := by
  cases h : authorizeDocument invocation operations with
  | false => rfl
  | true =>
    simp only [authorizeDocument, List.all_eq_true] at h
    have accepted := h fields hasOperation field hasField
    simp [denied] at accepted

theorem owner_control_denied (invocation : PluginInvocationContext) (target : Option PluginId) :
    authorizeField invocation ⟨.mutation, "enablePlugin", target⟩ = false ∧
    authorizeField invocation ⟨.mutation, "disablePlugin", target⟩ = false := by
  simp [authorizeField, requiredScope]

theorem listing_and_introspection_denied (invocation : PluginInvocationContext)
    (target : Option PluginId) :
    authorizeField invocation ⟨.query, "plugins", target⟩ = false ∧
    authorizeField invocation ⟨.query, "__schema", target⟩ = false := by
  simp [authorizeField, requiredScope]

theorem nested_scope_stays_under_caller_ceiling (invocation : PluginInvocationContext)
    (declared : List HostScope) (scope : HostScope)
    (granted : scope ∈ effectiveScopes declared invocation.effectiveScopes) :
    scope ∈ invocation.effectiveScopes :=
  ((effectiveScopes_subset_and_empty_default declared invocation.effectiveScopes).1 scope granted).2

end NokoSpec.Services.PluginGraphqlAdmission
