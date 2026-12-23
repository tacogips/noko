// Package definitiongraphql is the public wire contract of workflow definition
// queries and mutations. Storage, audit, projection and authored source IO are
// supplied by the host through Host_Hooks. No request can name a store, path,
// principal or grant.
package definitiongraphql

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"

// ---------------------------------------------------------------------------
// Operations and grants
// ---------------------------------------------------------------------------

Operation :: enum u8 {
	History,
	Definition,
	Diff,
	Update,
	Update_Prompt,
	Restore,
	Undo,
	Redo,
	Import,
	Export,
}

QUERY_COUNT :: 3
MUTATION_COUNT :: 7

OPERATION_NAMES := [Operation]string {
	.History       = "workflowDefinitionHistory",
	.Definition    = "workflowDefinition",
	.Diff          = "workflowDefinitionDiff",
	.Update        = "updateWorkflowDefinition",
	.Update_Prompt = "updateWorkflowDefinitionPrompt",
	.Restore       = "restoreWorkflowDefinition",
	.Undo          = "undoWorkflowDefinition",
	.Redo          = "redoWorkflowDefinition",
	.Import        = "importWorkflowDefinition",
	.Export        = "exportWorkflowDefinition",
}

Grant :: enum u8 {
	Read,
	Author,
	Source,
}
Grants :: bit_set[Grant; u8]

// Unconditional grants. Fields that expose a document need Source as well and
// are found by probing the selection.
REQUIRED_GRANTS := [Operation]Grants {
	.History       = {.Read},
	.Definition    = {.Read},
	.Diff          = {.Read, .Source},
	.Update        = {.Read, .Author, .Source},
	.Update_Prompt = {.Read, .Author},
	.Restore       = {.Read, .Author},
	.Undo          = {.Read, .Author},
	.Redo          = {.Read, .Author},
	.Import        = {.Read, .Author, .Source},
	.Export        = {.Read, .Author, .Source},
}

Principal :: struct {
	id:     string,
	grants: Grants,
}

// ---------------------------------------------------------------------------
// Errors and host interface
// ---------------------------------------------------------------------------

Domain_Error :: enum u8 {
	None,
	Scope_Insufficient,
	Workflow_Not_Found,
	Projection_Failed,
	Definition_Unavailable,
	Invalid_Limit,
	Invalid_Version,
	Invalid_Prompt,
	Invalid_Patch,
	Definition_Conflict_Or_Invalid,
	Revision_Out_Of_Range,
	Invalid_Retention,
}

DOMAIN_MESSAGES := [Domain_Error]string {
	.None                           = "",
	.Scope_Insufficient             = "scope_insufficient",
	.Workflow_Not_Found             = "workflow_not_found",
	.Projection_Failed              = "projection_failed",
	.Definition_Unavailable         = "definition_unavailable",
	.Invalid_Limit                  = "invalid_limit",
	.Invalid_Version                = "invalid_version",
	.Invalid_Prompt                 = "invalid_prompt",
	.Invalid_Patch                  = "invalid_patch",
	.Definition_Conflict_Or_Invalid = "definition_conflict_or_invalid",
	.Revision_Out_Of_Range          = "revision_out_of_range",
	.Invalid_Retention              = "invalid_retention",
}

// version is the sequence of the content at the cursor and revision is the
// live head. document is nil for a principal without the source grant.
Version_Info :: struct {
	version, revision: i64,
	document:          []u8,
}

Audit_Row :: struct {
	audit_id, version_id:     i64,
	operation, actor, reason: string,
	created_at:               string,
	has_created_at:           bool,
	retained:                 bool,
}

Change_Kind :: enum u8 {
	Document, // replace the live document
	Prompt,
	Restore,
	Undo,
	Redo,
	Seed, // first publication of an absent workflow
	Force, // replace the live document by a forced import
}

// A host calls admit with every candidate document before it commits and
// publishes nothing unless the answer is None.
Admit_Proc :: #type proc(gate: rawptr, document: []u8) -> Domain_Error

// One fenced publication. version and revision must both match the live
// definition, or an exact replay of request_id must be recognized.
Publication :: struct {
	kind:                      Change_Kind,
	workflow:                  string,
	version, revision, target: i64,
	reason, request_id:        string,
	node, text:                string,
	document:                  []u8,
	has_retention:             bool,
	retention:                 int,
	admit:                     Admit_Proc,
	gate:                      rawptr,
}

// Every returned slice and string lives in the given arena or outlives the
// request.
Host_Hooks :: struct {
	ctx:                rawptr,
	// False when the store cannot set history retention atomically with an import.
	supports_retention: bool,
	resolve_workflow:   proc(ctx: rawptr, principal: Principal, name: string) -> (string, bool),
	current:            proc(ctx: rawptr, principal: Principal, workflow: string, arena: mem.Allocator) -> (Version_Info, bool, Domain_Error),
	// The content published at one sequence owned by this workflow.
	version:            proc(ctx: rawptr, principal: Principal, workflow: string, sequence: i64, arena: mem.Allocator) -> ([]u8, Domain_Error),
	// Newest first, at most limit rows.
	history:            proc(ctx: rawptr, principal: Principal, workflow: string, limit: int, arena: mem.Allocator) -> ([]Audit_Row, Domain_Error),
	publish:            proc(ctx: rawptr, principal: Principal, publication: Publication, arena: mem.Allocator) -> (Version_Info, Domain_Error),
	project_document:   proc(ctx: rawptr, principal: Principal, raw: []u8, arena: mem.Allocator) -> ([]u8, bool),
	project_audit:      proc(ctx: rawptr, principal: Principal, actor, reason: string, arena: mem.Allocator) -> (string, string, bool),
	load_source:        proc(ctx: rawptr, principal: Principal, workflow: string, arena: mem.Allocator) -> ([]u8, bool),
	export_source:      proc(ctx: rawptr, principal: Principal, workflow: string, bytes: []u8) -> bool,
}

// ---------------------------------------------------------------------------
// Limits
// ---------------------------------------------------------------------------

DEFAULT_REASON :: "definition mutation"
MAX_REASON_BYTES :: 1024
DEFAULT_HISTORY_LIMIT :: 100
MAX_HISTORY_LIMIT :: 1000
MAX_HISTORY_RETENTION :: 10000
// The revision must stay representable as a GraphQL Int.
MAX_REVISION :: i64(max(i32))

// The engine also applies container_entries to result lists, so it must admit
// MAX_HISTORY_LIMIT audit rows.
limits :: proc "contextless" () -> gql.Limits {
	return gql.Limits {
		body_bytes          = 2 * 1024 * 1024,
		document_bytes      = 2 * 1024 * 1024,
		tokens              = 20000,
		depth               = 12,
		container_entries   = 16384,
		input_value_nodes   = 256,
		selections          = 64,
		aliases             = 32,
		root_fields         = 1,
		fragment_expansions = 16,
		result_nodes        = 16384,
		projected_nodes     = 16384,
		response_bytes      = 8 * 1024 * 1024,
	}
}

// ---------------------------------------------------------------------------
// Registration
// ---------------------------------------------------------------------------

// Caller-owned storage of the whole schema. Keep it at one address while the
// registration is in use.
Schema_Storage :: struct {
	version_fields:    [3]gql.Field_Def,
	navigation_fields: [1]gql.Field_Def,
	history:           History_Storage,
	diff_fields:      [4]gql.Field_Def,
	import_fields:     [3]gql.Field_Def,
	export_fields:     [2]gql.Field_Def,
	file_fields:       [2]gql.Field_Def,
	update_inputs:     [9]gql.Input_Field,
	navigation_inputs: [6]gql.Input_Field,
	import_inputs:     [7]gql.Input_Field,
	export_inputs:     [3]gql.Input_Field,
	definition_args:   [3]gql.Input_Field,
	diff_args:         [5]gql.Input_Field,
	update_args:       [1]gql.Input_Field,
	navigation_args:   [1]gql.Input_Field,
	import_args:       [1]gql.Input_Field,
	export_args:       [1]gql.Input_Field,
	types:             [11]gql.Type_Def,
	queries:           [QUERY_COUNT]gql.Root,
	mutations:         [MUTATION_COUNT]gql.Root,
}

Registration :: struct {
	types:              []gql.Type_Def,
	queries, mutations: []gql.Root,
}

// resolver receives the host pointer given to gql.mount. A composing host
// forwards it to resolve with the Request of this package.
register :: proc(s: ^Schema_Storage, resolver: gql.Resolve_Proc) -> Registration {
	text := gql.ty_nn("String")
	optional := gql.ty("String")
	number := gql.ty_nn("Int")
	flag := gql.ty_nn("Boolean")
	s.version_fields = {{"versionId", text}, {"revision", number}, {"documentJson", text}}
	s.navigation_fields = {{"version", gql.ty_nn("WorkflowDefinitionVersion")}}
	history := register_history(&s.history, resolver)
	s.diff_fields = {{"path", text}, {"op", text}, {"before", optional}, {"after", optional}}
	s.import_fields = {
		{"outcome", text},
		{"version", gql.ty_nn("WorkflowDefinitionVersion")},
		{"diff", gql.ty_nn_list_nn_items("WorkflowDefinitionDiffEntry")},
	}
	s.export_fields = {{"files", gql.ty_nn_list_nn_items("DefinitionExportFile")}, {"wroteToSource", flag}}
	s.file_fields = {{"path", text}, {"content", text}}

	name := gql.Input_Field{name = "workflowName", type = text}
	expected_version := gql.Input_Field{name = "expectedVersionId", type = text}
	expected_revision := gql.Input_Field{name = "expectedRevision", type = number}
	reason := gql.Input_Field{name = "reason", type = optional}
	// Only an explicit key supports a client retry.
	request := gql.Input_Field{name = "requestId", type = optional}
	s.update_inputs = {
		name,
		expected_version,
		expected_revision,
		reason,
		request,
		{name = "patchJson", type = optional},
		{name = "nodeId", type = optional},
		{name = "field", type = optional},
		{name = "text", type = optional},
	}
	s.navigation_inputs = {name, expected_version, expected_revision, reason, request, {name = "versionId", type = optional}}
	s.import_inputs = {
		name,
		{name = "force", type = gql.ty("Boolean")},
		{name = "expectedVersionId", type = optional},
		{name = "expectedRevision", type = gql.ty("Int")},
		reason,
		{name = "historyRetention", type = gql.ty("Int")},
		request,
	}
	s.export_inputs = {name, {name = "versionId", type = optional}, {name = "writeToSource", type = gql.ty("Boolean")}}

	store_scope := gql.Input_Field{name = "storeScope", type = optional}
	s.definition_args = {name, {name = "versionId", type = optional}, store_scope}
	s.diff_args = {
		name,
		{name = "fromVersionId", type = optional},
		{name = "toVersionId", type = optional},
		{name = "againstFile", type = gql.ty("Boolean")},
		store_scope,
	}
	s.update_args = {{name = "input", type = gql.ty_nn("DefinitionUpdateInput")}}
	s.navigation_args = {{name = "input", type = gql.ty_nn("DefinitionNavigationInput")}}
	s.import_args = {{name = "input", type = gql.ty_nn("DefinitionImportInput")}}
	s.export_args = {{name = "input", type = gql.ty_nn("DefinitionExportInput")}}

	s.types = {
		{name = "WorkflowDefinitionVersion", kind = .Object, fields = s.version_fields[:]},
		{name = "DefinitionNavigationPayload", kind = .Object, fields = s.navigation_fields[:]},
		history.types[0],
		{name = "WorkflowDefinitionDiffEntry", kind = .Object, fields = s.diff_fields[:]},
		{name = "DefinitionImportPayload", kind = .Object, fields = s.import_fields[:]},
		{name = "DefinitionExportPayload", kind = .Object, fields = s.export_fields[:]},
		{name = "DefinitionExportFile", kind = .Object, fields = s.file_fields[:]},
		{name = "DefinitionUpdateInput", kind = .Input_Object, inputs = s.update_inputs[:]},
		{name = "DefinitionNavigationInput", kind = .Input_Object, inputs = s.navigation_inputs[:]},
		{name = "DefinitionImportInput", kind = .Input_Object, inputs = s.import_inputs[:]},
		{name = "DefinitionExportInput", kind = .Input_Object, inputs = s.export_inputs[:]},
	}

	root :: proc(op: Operation, args: []gql.Input_Field, result: gql.Type_Ref, resolver: gql.Resolve_Proc) -> gql.Root {
		return {name = OPERATION_NAMES[op], args = args, result = result, resolve = resolver}
	}
	navigation := gql.ty_nn("DefinitionNavigationPayload")
	s.queries = {
		history.queries[0],
		root(.Definition, s.definition_args[:], gql.ty("WorkflowDefinitionVersion"), resolver),
		root(.Diff, s.diff_args[:], gql.ty_nn_list_nn_items("WorkflowDefinitionDiffEntry"), resolver),
	}
	s.mutations = {
		root(.Update, s.update_args[:], navigation, resolver),
		root(.Update_Prompt, s.update_args[:], navigation, resolver),
		root(.Restore, s.navigation_args[:], navigation, resolver),
		root(.Undo, s.navigation_args[:], navigation, resolver),
		root(.Redo, s.navigation_args[:], navigation, resolver),
		root(.Import, s.import_args[:], gql.ty_nn("DefinitionImportPayload"), resolver),
		root(.Export, s.export_args[:], gql.ty_nn("DefinitionExportPayload"), resolver),
	}
	return {s.types[:], s.queries[:], s.mutations[:]}
}

// Join registrations into one schema. A repeated type name or a repeated root
// name of one kind is refused.
compose :: proc(parts: []Registration, a: mem.Allocator) -> (gql.Schema, bool) {
	types := make([dynamic]gql.Type_Def, a)
	queries := make([dynamic]gql.Root, a)
	mutations := make([dynamic]gql.Root, a)
	for part in parts {
		for type in part.types {
			for known in types {
				if known.name == type.name {return {}, false}
			}
			append(&types, type)
		}
		for root in part.queries {
			for known in queries {
				if known.name == root.name {return {}, false}
			}
			append(&queries, root)
		}
		for root in part.mutations {
			for known in mutations {
				if known.name == root.name {return {}, false}
			}
			append(&mutations, root)
		}
	}
	return {types = types[:], queries = queries[:], mutations = mutations[:]}, true
}
