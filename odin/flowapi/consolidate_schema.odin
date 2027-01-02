package flowapi

import gql "../../vendor/odin-graphql/graphql"

CONSOLIDATE_FIELD :: "consolidateWorkflows"

// The engine requires one query root. This one is never authorized.
@(private)
CONSOLIDATE_NO_QUERY :: "consolidationBoundary"

// Values follow the inventory names. Keep this storage at a stable address
// until the mounted server is no longer used.
Consolidate_Schema_Storage :: struct {
 scopes: [3]string,
 kinds: [2]string,
 modes: [2]string,
 states: [2]string,
 codes: [len(Consolidate_Refusal)-1]string,
 target_fields: [3]gql.Input_Field,
 reference_fields: [2]gql.Input_Field,
 input_fields: [5]gql.Input_Field,
 entry_fields: [4]gql.Field_Def,
 error_fields: [2]gql.Field_Def,
 payload_fields: [5]gql.Field_Def,
 args: [1]gql.Input_Field,
 types: [11]gql.Type_Def,
 queries: [1]gql.Root,
 mutations: [1]gql.Root,
 schema: gql.Schema,
}

consolidate_schema_init :: proc(s: ^Consolidate_Schema_Storage, resolve: gql.Resolve_Proc) -> bool {
 if s == nil || resolve == nil { return false }
 s^ = {}
 s.scopes = {"AUTO", "PROJECT", "USER"}
 s.kinds = {"LOCAL_PATH", "MANAGED_REFERENCE"}
 s.modes = {"DEACTIVATE", "DELETE"}
 s.states = {"ACTIVE", "DEACTIVATED"}
 for refusal in Consolidate_Refusal {
  if refusal != .None { s.codes[int(refusal)-1] = consolidate_refusal_code(refusal) }
 }
 s.target_fields = {
  {name = "workflowId", type = gql.ty_nn("String")},
  {name = "scope", type = gql.ty("WorkflowRegistryScope"), default = gql.v_enum("AUTO"), has_default = true},
  {name = "originId", type = gql.ty("String")},
 }
 s.reference_fields = {
  {name = "kind", type = gql.ty_nn("WorkflowBundleReferenceKind")},
  {name = "value", type = gql.ty_nn("String")},
 }
 s.input_fields = {
  {name = "sources", type = gql.ty_nn_list_nn_items("WorkflowTargetInput")},
  {name = "replacement", type = gql.ty_nn("WorkflowBundleReferenceInput")},
  {name = "retireMode", type = gql.ty_nn("WorkflowRetireMode")},
  {name = "activateReplacement", type = gql.ty("Boolean"), default = gql.v_bool(true), has_default = true},
  // Optional. Only an explicit key supports a client retry.
  {name = "request", type = gql.ty("String")},
 }
 s.entry_fields = {
  {name = "workflowId", type = gql.ty_nn("String")},
  {name = "originId", type = gql.ty_nn("String")},
  {name = "activationState", type = gql.ty_nn("WorkflowActivationState")},
  {name = "definitionRevision", type = gql.ty_nn("String")},
 }
 s.error_fields = {
  {name = "code", type = gql.ty_nn("WorkflowRegistryErrorCode")},
  {name = "message", type = gql.ty_nn("String")},
 }
 s.payload_fields = {
  {name = "accepted", type = gql.ty_nn("Boolean")},
  {name = "overwritten", type = gql.ty_nn("Boolean")},
  {name = "workflow", type = gql.ty("WorkflowRegistryEntry")},
  {name = "retiredWorkflows", type = gql.ty_nn_list_nn_items("WorkflowRegistryEntry")},
  {name = "errors", type = gql.ty_nn_list_nn_items("WorkflowRegistryError")},
 }
 s.types = {
  {name = "WorkflowRegistryScope", kind = .Enum, values = s.scopes[:]},
  {name = "WorkflowBundleReferenceKind", kind = .Enum, values = s.kinds[:]},
  {name = "WorkflowRetireMode", kind = .Enum, values = s.modes[:]},
  {name = "WorkflowActivationState", kind = .Enum, values = s.states[:]},
  {name = "WorkflowRegistryErrorCode", kind = .Enum, values = s.codes[:]},
  {name = "WorkflowTargetInput", kind = .Input_Object, inputs = s.target_fields[:]},
  {name = "WorkflowBundleReferenceInput", kind = .Input_Object, inputs = s.reference_fields[:]},
  {name = "ConsolidateWorkflowsInput", kind = .Input_Object, inputs = s.input_fields[:]},
  {name = "WorkflowRegistryEntry", kind = .Object, fields = s.entry_fields[:]},
  {name = "WorkflowRegistryError", kind = .Object, fields = s.error_fields[:]},
  {name = "WorkflowMutationPayload", kind = .Object, fields = s.payload_fields[:]},
 }
 s.args = {{name = "input", type = gql.ty_nn("ConsolidateWorkflowsInput")}}
 s.queries = {{name = CONSOLIDATE_NO_QUERY, result = gql.ty("Boolean"), resolve = resolve}}
 s.mutations = {{name = CONSOLIDATE_FIELD, args = s.args[:], result = gql.ty_nn("WorkflowMutationPayload"), resolve = resolve}}
 s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
 return true
}
