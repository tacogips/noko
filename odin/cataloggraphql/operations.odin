// Reusable typed registration of the public workflow catalog and execution
// summary roots (docs/migration/noko-graphql-catalog-roots.md). A composing
// host supplies the grants and the typed callbacks. This package opens no
// store, parses no argv and holds no database handle.
package cataloggraphql

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"
import pc "../publiccatalog"

Grant :: enum u8 { Read, Source, Author, Delete, Execution }
Grants :: bit_set[Grant; u8]

Operation :: enum u8 { Workflows, Workflow, Execution, Register, Update, Delete }

// One mounted root with the grants it needs. result and argument name the types
// of schema.odin.
Descriptor :: struct {
 operation: Operation,
 name: string,
 kind: gql.Op_Kind,
 grants: Grants,
 argument, argument_type, result: string,
 argument_required, result_required: bool,
}

DESCRIPTORS := [Operation]Descriptor{
 .Workflows = {.Workflows, "workflows", .Query, {.Read}, "filter", TYPE_FILTER, TYPE_LIST_PAYLOAD, false, true},
 .Workflow = {.Workflow, "workflow", .Query, {.Read}, "target", TYPE_TARGET, TYPE_QUERY_PAYLOAD, true, true},
 .Execution = {.Execution, "workflowExecution", .Query, {.Read, .Execution}, "workflowExecutionId", "String", TYPE_EXECUTION, true, false},
 .Register = {.Register, "registerMutableWorkflow", .Mutation, {.Author}, "input", TYPE_REGISTER, TYPE_MUTATION_PAYLOAD, true, true},
 .Update = {.Update, "updateMutableWorkflow", .Mutation, {.Author}, "input", TYPE_UPDATE, TYPE_MUTATION_PAYLOAD, true, true},
 .Delete = {.Delete, "deleteMutableWorkflow", .Mutation, {.Author, .Delete}, "input", TYPE_DELETE, TYPE_MUTATION_PAYLOAD, true, true},
}

// Protected output needs both rights before it is loaded.
PROTECTED_GRANTS :: Grants{.Read, .Source}

// The historical error enum, owned by the public catalog rules. Uncertain is not
// a wire code and never a rejection.
Code :: pc.Code

Code_Text :: struct { name, message: string }

CODE_TEXT := #partial [Code]Code_Text{
 .Workflow_Not_Found = {"WORKFLOW_NOT_FOUND", "workflow was not found"},
 .Workflow_Deactivated = {"WORKFLOW_DEACTIVATED", "workflow is deactivated"},
 .Immutable_Workflow = {"IMMUTABLE_WORKFLOW", "workflow is immutable"},
 .Duplicate_Workflow = {"DUPLICATE_WORKFLOW", "workflow already exists"},
 .Invalid_Workflow = {"INVALID_WORKFLOW", "workflow input is invalid"},
 .Invalid_Origin = {"INVALID_ORIGIN", "workflow origin is invalid"},
 .Invalid_Filter = {"INVALID_FILTER", "workflow filter is invalid"},
 .Invalid_Retire_Mode = {"INVALID_RETIRE_MODE", "workflow retire mode is invalid"},
 .Unsupported_Bundle_Reference = {"UNSUPPORTED_BUNDLE_REFERENCE", "workflow bundle reference is unavailable"},
 .Workflow_Registry_Unavailable = {"WORKFLOW_REGISTRY_UNAVAILABLE", "workflow registry is unavailable"},
 .Unauthenticated = {"UNAUTHENTICATED", "authentication is required"},
 .Forbidden = {"FORBIDDEN", "workflow operation is forbidden"},
 .Registry_Conflict = {"REGISTRY_CONFLICT", "workflow registry state has changed"},
 .Registry_Io_Failure = {"REGISTRY_IO_FAILURE", "workflow registry operation failed"},
}

// Storage failure of an execution read.
EXECUTION_FAILURE_BODY :: `{"data":null,"errors":[{"message":"Unable to read workflow execution","extensions":{"code":"EXECUTION_READ_FAILED"}}]}`

// One entry as the host observed it. Strings live in the request arena.
// definition is the stored document or nil when it was not loaded.
Entry :: struct {
 workflow_id, origin_id, revision: string,
 active: bool,
 definition: []u8,
}

Target :: struct { workflow_id, origin_id: string }

// Zero strings mean absent. The host compares names case insensitively.
Filter :: struct {
 query, description: string,
 has_query, has_description: bool,
 active, has_active: bool,
}

Register_Request :: struct { workflow_id: string, definition: []u8, active: bool }
Update_Request :: struct { target: Target, revision: string, workflow_id: string, definition: []u8 }
Delete_Request :: struct { target: Target, revision: string }

Execution_Read :: enum u8 { Failed, Missing, Confirmed }

// The typed host. Every callback allocates from the request arena. list returns
// every live user workflow in catalog order. A mutation returns Code.None only
// after its publication is committed.
Host :: struct {
 data: rawptr,
 list: proc(data: rawptr, arena: mem.Allocator) -> ([]Entry, Code),
 detail: proc(data: rawptr, target: Target, with_definition: bool, arena: mem.Allocator) -> (Entry, Code),
 register: proc(data: rawptr, request: Register_Request, with_definition: bool, arena: mem.Allocator) -> (Entry, Code),
 update: proc(data: rawptr, request: Update_Request, with_definition: bool, arena: mem.Allocator) -> (Entry, Code),
 delete: proc(data: rawptr, request: Delete_Request, arena: mem.Allocator) -> Code,
 execution: proc(data: rawptr, id: string, arena: mem.Allocator) -> (string, Execution_Read),
}
