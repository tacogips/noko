package flowapi

import gql "../../vendor/odin-graphql/graphql"

// GraphQL names of the two activation mutations. They keep the surface names of
// the legacy registry. The local definition revision is the full snapshot token
// AUTHORITY/ID/N and originId is AUTHORITY/ID.
ACTIVATION_INPUT_TYPE :: "SetWorkflowActivationInput"
ACTIVATION_TARGET_TYPE :: "WorkflowTargetInput"
ACTIVATION_SCOPE_TYPE :: "WorkflowRegistryScope"
ACTIVATION_STATE_TYPE :: "WorkflowActivationState"
ACTIVATION_PAYLOAD_TYPE :: "WorkflowMutationPayload"
ACTIVATION_ENTRY_TYPE :: "WorkflowRegistryEntry"
ACTIVATION_ERROR_TYPE :: "WorkflowRegistryError"
ACTIVATION_CODE_TYPE :: "WorkflowRegistryErrorCode"

ACTIVATION_SCOPES := [3]string{"AUTO", "PROJECT", "USER"}
ACTIVATION_STATES := [2]string{"ACTIVE", "DEACTIVATED"}
ACTIVATION_CODES := [7]string{
 "WORKFLOW_NOT_FOUND", "INVALID_WORKFLOW", "INVALID_ORIGIN", "FORBIDDEN",
 "REGISTRY_CONFLICT", "WORKFLOW_REGISTRY_UNAVAILABLE", "REGISTRY_IO_FAILURE",
}

// Room for one payload with every bounded string escaped six bytes per byte.
// The envelope and field names take far less than the remaining space.
CATALOG_ACTIVATION_RESPONSE_BYTES :: 4096

// Member storage of the activation types, borrowed by the schema.
Catalog_Activation_Types :: struct {
 input: [3]gql.Input_Field,
 target: [3]gql.Input_Field,
 error: [2]gql.Field_Def,
 entry: [4]gql.Field_Def,
 payload: [5]gql.Field_Def,
}

// Fill eight type definitions. storage and types must outlive the schema.
catalog_activation_types :: proc(storage: ^Catalog_Activation_Types, types: []gql.Type_Def) {
 assert(len(types) == 8)
 storage.input = {
  {name = "target", type = gql.ty_nn(ACTIVATION_TARGET_TYPE)},
  {name = "expectedDefinitionRevision", type = gql.ty_nn("String")},
  {name = "expectedActivationState", type = gql.ty_nn(ACTIVATION_STATE_TYPE)},
 }
 storage.target = {
  {name = "workflowId", type = gql.ty_nn("String")},
  {name = "scope", type = gql.ty_nn(ACTIVATION_SCOPE_TYPE)},
  {name = "originId", type = gql.ty_nn("String")},
 }
 storage.error = {{name = "code", type = gql.ty_nn(ACTIVATION_CODE_TYPE)}, {name = "message", type = gql.ty_nn("String")}}
 storage.entry = {
  {name = "workflowId", type = gql.ty_nn("String")},
  {name = "originId", type = gql.ty_nn("String")},
  {name = "definitionRevision", type = gql.ty_nn("String")},
  {name = "activationState", type = gql.ty_nn(ACTIVATION_STATE_TYPE)},
 }
 storage.payload = {
  {name = "accepted", type = gql.ty_nn("Boolean")},
  {name = "overwritten", type = gql.ty_nn("Boolean")},
  {name = "workflow", type = gql.ty(ACTIVATION_ENTRY_TYPE)},
  {name = "retiredWorkflows", type = gql.ty_nn_list_nn_items(ACTIVATION_ENTRY_TYPE)},
  {name = "errors", type = gql.ty_nn_list_nn_items(ACTIVATION_ERROR_TYPE)},
 }
 types[0] = {name = ACTIVATION_INPUT_TYPE, kind = .Input_Object, inputs = storage.input[:]}
 types[1] = {name = ACTIVATION_TARGET_TYPE, kind = .Input_Object, inputs = storage.target[:]}
 types[2] = {name = ACTIVATION_SCOPE_TYPE, kind = .Enum, values = ACTIVATION_SCOPES[:]}
 types[3] = {name = ACTIVATION_STATE_TYPE, kind = .Enum, values = ACTIVATION_STATES[:]}
 types[4] = {name = ACTIVATION_CODE_TYPE, kind = .Enum, values = ACTIVATION_CODES[:]}
 types[5] = {name = ACTIVATION_ERROR_TYPE, kind = .Object, fields = storage.error[:]}
 types[6] = {name = ACTIVATION_ENTRY_TYPE, kind = .Object, fields = storage.entry[:]}
 types[7] = {name = ACTIVATION_PAYLOAD_TYPE, kind = .Object, fields = storage.payload[:]}
}
