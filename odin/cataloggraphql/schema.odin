package cataloggraphql

import gql "../../vendor/odin-graphql/graphql"

TYPE_FILTER :: "WorkflowFilter"
TYPE_TARGET :: "WorkflowTargetInput"
TYPE_BUNDLE :: "WorkflowBundleReferenceInput"
TYPE_REGISTER :: "RegisterMutableWorkflowInput"
TYPE_UPDATE :: "UpdateMutableWorkflowInput"
TYPE_DELETE :: "DeleteMutableWorkflowInput"
TYPE_SCOPE :: "WorkflowRegistryScope"
TYPE_SOURCE_KIND :: "WorkflowSourceKind"
TYPE_PROVENANCE :: "WorkflowProvenance"
TYPE_STATE :: "WorkflowActivationState"
TYPE_BUNDLE_KIND :: "WorkflowBundleReferenceKind"
TYPE_JSON_OBJECT :: "JSONObject"
TYPE_CODE :: "WorkflowRegistryErrorCode"
TYPE_LIST_PAYLOAD :: "WorkflowListPayload"
TYPE_QUERY_PAYLOAD :: "WorkflowQueryPayload"
TYPE_MUTATION_PAYLOAD :: "WorkflowMutationPayload"
TYPE_ENTRY :: "WorkflowRegistryEntry"
TYPE_DIAGNOSTIC :: "WorkflowRegistryDiagnostic"
TYPE_ERROR :: "WorkflowRegistryError"
TYPE_EXECUTION :: "WorkflowExecutionSummary"
TYPE_SESSION :: "WorkflowExecutionSessionSummary"

SCOPE_USER :: "USER"
SOURCE_WORKFLOW :: "WORKFLOW"
PROVENANCE_MUTABLE :: "MUTABLE"
STATE_ACTIVE :: "ACTIVE"
STATE_DEACTIVATED :: "DEACTIVATED"

@(private) SCOPES := [3]string{"AUTO", "PROJECT", SCOPE_USER}
@(private) SOURCE_KINDS := [2]string{SOURCE_WORKFLOW, "PACKAGE"}
@(private) PROVENANCES := [2]string{PROVENANCE_MUTABLE, "IMMUTABLE"}
@(private) STATES := [2]string{STATE_ACTIVE, STATE_DEACTIVATED}
@(private) BUNDLE_KINDS := [2]string{"LOCAL_PATH", "MANAGED_REFERENCE"}

// The schema borrows every array here. Keep the storage at a stable address
// until the mounted server is no longer used.
Schema_Storage :: struct {
 filter: [7]gql.Input_Field,
 target: [3]gql.Input_Field,
 bundle: [2]gql.Input_Field,
 register: [4]gql.Input_Field,
 update: [4]gql.Input_Field,
 remove: [2]gql.Input_Field,
 list_payload: [2]gql.Field_Def,
 query_payload: [2]gql.Field_Def,
 mutation_payload: [5]gql.Field_Def,
 entry: [15]gql.Field_Def,
 diagnostic: [3]gql.Field_Def,
 error: [4]gql.Field_Def,
 execution: [1]gql.Field_Def,
 session: [1]gql.Field_Def,
 codes: [14]string,
 types: [21]gql.Type_Def,
 args: [Operation][1]gql.Input_Field,
 queries: [3]gql.Root,
 mutations: [3]gql.Root,
 schema: gql.Schema,
}

schema_init :: proc(s: ^Schema_Storage, resolve: gql.Resolve_Proc) {
 s^ = {}
 s.filter = {
  {name = "query", type = gql.ty("String")}, {name = "description", type = gql.ty("String")},
  {name = "scope", type = gql.ty(TYPE_SCOPE)}, {name = "sourceKind", type = gql.ty(TYPE_SOURCE_KIND)},
  {name = "provenance", type = gql.ty(TYPE_PROVENANCE)}, {name = "mutable", type = gql.ty("Boolean")},
  {name = "activationState", type = gql.ty(TYPE_STATE)},
 }
 s.target = {{name = "workflowId", type = gql.ty_nn("String")}, {name = "scope", type = gql.ty(TYPE_SCOPE)}, {name = "originId", type = gql.ty("String")}}
 s.bundle = {{name = "kind", type = gql.ty_nn(TYPE_BUNDLE_KIND)}, {name = "value", type = gql.ty_nn("String")}}
 s.register = {
  {name = "definition", type = gql.ty(TYPE_JSON_OBJECT)}, {name = "bundle", type = gql.ty(TYPE_BUNDLE)},
  {name = "overwrite", type = gql.ty("Boolean")}, {name = "activationState", type = gql.ty(TYPE_STATE)},
 }
 s.update = {
  {name = "target", type = gql.ty_nn(TYPE_TARGET)}, {name = "definition", type = gql.ty(TYPE_JSON_OBJECT)},
  {name = "bundle", type = gql.ty(TYPE_BUNDLE)}, {name = "expectedDefinitionRevision", type = gql.ty("String")},
 }
 s.remove = {{name = "target", type = gql.ty_nn(TYPE_TARGET)}, {name = "expectedDefinitionRevision", type = gql.ty("String")}}
 s.list_payload = {{name = "workflows", type = gql.ty_nn_list_nn_items(TYPE_ENTRY)}, {name = "errors", type = gql.ty_nn_list_nn_items(TYPE_ERROR)}}
 s.query_payload = {{name = "workflow", type = gql.ty(TYPE_ENTRY)}, {name = "errors", type = gql.ty_nn_list_nn_items(TYPE_ERROR)}}
 s.mutation_payload = {
  {name = "accepted", type = gql.ty_nn("Boolean")}, {name = "overwritten", type = gql.ty_nn("Boolean")},
  {name = "workflow", type = gql.ty(TYPE_ENTRY)}, {name = "retiredWorkflows", type = gql.ty_nn_list_nn_items(TYPE_ENTRY)},
  {name = "errors", type = gql.ty_nn_list_nn_items(TYPE_ERROR)},
 }
 s.entry = {
  {name = "originId", type = gql.ty_nn("String")}, {name = "workflowId", type = gql.ty_nn("String")},
  {name = "name", type = gql.ty_nn("String")}, {name = "description", type = gql.ty("String")},
  {name = "scope", type = gql.ty_nn(TYPE_SCOPE)}, {name = "sourceKind", type = gql.ty_nn(TYPE_SOURCE_KIND)},
  {name = "provenance", type = gql.ty_nn(TYPE_PROVENANCE)}, {name = "mutable", type = gql.ty_nn("Boolean")},
  {name = "activationState", type = gql.ty_nn(TYPE_STATE)}, {name = "valid", type = gql.ty_nn("Boolean")},
  {name = "packageName", type = gql.ty("String")}, {name = "packageVersion", type = gql.ty("String")},
  {name = "definition", type = gql.ty(TYPE_JSON_OBJECT)}, {name = "definitionRevision", type = gql.ty("String")},
  {name = "diagnostics", type = gql.ty_nn_list_nn_items(TYPE_DIAGNOSTIC)},
 }
 s.diagnostic = {{name = "severity", type = gql.ty_nn("String")}, {name = "path", type = gql.ty("String")}, {name = "message", type = gql.ty_nn("String")}}
 s.error = {{name = "code", type = gql.ty_nn(TYPE_CODE)}, {name = "message", type = gql.ty_nn("String")}, {name = "workflowId", type = gql.ty("String")}, {name = "originId", type = gql.ty("String")}}
 // Only facts the durable read proves are declared. Selecting any other
 // historical member is refused as an unknown field before a read.
 s.execution = {{name = "session", type = gql.ty_nn(TYPE_SESSION)}}
 s.session = {{name = "sessionId", type = gql.ty_nn("String")}}
 count := 0
 for text in CODE_TEXT {
  if len(text.name) == 0 { continue }
  s.codes[count] = text.name
  count += 1
 }
 s.types = {
  {name = TYPE_FILTER, kind = .Input_Object, inputs = s.filter[:]},
  {name = TYPE_TARGET, kind = .Input_Object, inputs = s.target[:]},
  {name = TYPE_BUNDLE, kind = .Input_Object, inputs = s.bundle[:]},
  {name = TYPE_REGISTER, kind = .Input_Object, inputs = s.register[:]},
  {name = TYPE_UPDATE, kind = .Input_Object, inputs = s.update[:]},
  {name = TYPE_DELETE, kind = .Input_Object, inputs = s.remove[:]},
  {name = TYPE_SCOPE, kind = .Enum, values = SCOPES[:]},
  {name = TYPE_SOURCE_KIND, kind = .Enum, values = SOURCE_KINDS[:]},
  {name = TYPE_PROVENANCE, kind = .Enum, values = PROVENANCES[:]},
  {name = TYPE_STATE, kind = .Enum, values = STATES[:]},
  {name = TYPE_BUNDLE_KIND, kind = .Enum, values = BUNDLE_KINDS[:]},
  {name = TYPE_JSON_OBJECT, kind = .JSON_Object},
  {name = TYPE_CODE, kind = .Enum, values = s.codes[:count]},
  {name = TYPE_LIST_PAYLOAD, kind = .Object, fields = s.list_payload[:]},
  {name = TYPE_QUERY_PAYLOAD, kind = .Object, fields = s.query_payload[:]},
  {name = TYPE_MUTATION_PAYLOAD, kind = .Object, fields = s.mutation_payload[:]},
  {name = TYPE_ENTRY, kind = .Object, fields = s.entry[:]},
  {name = TYPE_DIAGNOSTIC, kind = .Object, fields = s.diagnostic[:]},
  {name = TYPE_ERROR, kind = .Object, fields = s.error[:]},
  {name = TYPE_EXECUTION, kind = .Object, fields = s.execution[:]},
  {name = TYPE_SESSION, kind = .Object, fields = s.session[:]},
 }
 queries, mutations := 0, 0
 for descriptor, operation in DESCRIPTORS {
  argument := gql.ty_nn(descriptor.argument_type) if descriptor.argument_required else gql.ty(descriptor.argument_type)
  s.args[operation][0] = {name = descriptor.argument, type = argument}
  result := gql.ty_nn(descriptor.result) if descriptor.result_required else gql.ty(descriptor.result)
  root := gql.Root{name = descriptor.name, args = s.args[operation][:], result = result, resolve = resolve}
  if descriptor.kind == .Query { s.queries[queries] = root; queries += 1 } else { s.mutations[mutations] = root; mutations += 1 }
 }
 s.schema = {types = s.types[:], queries = s.queries[:queries], mutations = s.mutations[:mutations]}
}
