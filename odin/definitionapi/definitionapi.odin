// Package definitionapi is the GraphQL schema and handler of local definition
// edits. The host authenticates the channel and fixes the root and grants. No
// request can name a store, principal or grant.
package definitionapi

import "core:crypto"
import "core:mem"
import "core:strings"
import catalog "../catalog"
import de "../definitionedit"
import gql "../../vendor/odin-graphql/graphql"

QUERY_FIELD :: "workflowDefinition"
UPDATE_FIELD :: "updateWorkflowDefinitionPrompt"
UNDO_FIELD :: "undoWorkflowDefinition"
REDO_FIELD :: "redoWorkflowDefinition"
DEFAULT_REASON :: "GraphQL definition operation"

// A document is at most 1 MiB, so its escaped form always fits the response.
// A committed mutation therefore cannot fail on the response size.
limits :: proc "contextless" () -> gql.Limits {
	return gql.Limits {
		body_bytes          = 64 * 1024,
		document_bytes      = 32 * 1024,
		tokens              = 1024,
		depth               = 8,
		container_entries   = 32,
		input_value_nodes   = 64,
		selections          = 32,
		aliases             = 16,
		root_fields         = 1,
		fragment_expansions = 8,
		result_nodes        = 64,
		projected_nodes     = 64,
		response_bytes      = 8 * 1024 * 1024,
	}
}

Schema_Storage :: struct {
	version_fields: [3]gql.Field_Def,
	payload_fields: [1]gql.Field_Def,
	update_inputs:  [8]gql.Input_Field,
	move_inputs:    [5]gql.Input_Field,
	query_args:     [1]gql.Input_Field,
	update_args:    [1]gql.Input_Field,
	move_args:      [1]gql.Input_Field,
	types:          [4]gql.Type_Def,
	queries:        [1]gql.Root,
	mutations:      [3]gql.Root,
	schema:         gql.Schema,
}

// Keep the Api at one address while it is in use. root descriptors and the
// principal string are borrowed from the host. caller holds the current grants
// and the host may lower them between requests.
Api :: struct {
	root:      catalog.Verified_Root,
	caller:    catalog.Caller,
	allocator: mem.Allocator,
	marker:    u8, // its address is the one principal of this channel
	schema:    Schema_Storage,
}

init :: proc(api: ^Api, root: catalog.Verified_Root, caller: catalog.Caller, allocator: mem.Allocator) {
	api^ = {root = root, caller = caller, allocator = allocator}
	schema_init(&api.schema, resolve)
}

principal :: proc(api: ^Api) -> rawptr {
	return rawptr(&api.marker)
}

@(private)
schema_init :: proc(s: ^Schema_Storage, resolver: gql.Resolve_Proc) {
	s.version_fields = {
		{name = "versionId", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("Int")},
		{name = "documentJson", type = gql.ty("String")},
	}
	s.payload_fields = {{name = "version", type = gql.ty_nn("DefinitionVersion")}}
	s.update_inputs = {
		{name = "workflowName", type = gql.ty_nn("String")},
		{name = "expectedVersionId", type = gql.ty_nn("String")},
		{name = "expectedRevision", type = gql.ty_nn("Int")},
		{name = "reason", type = gql.ty("String")},
		// Optional. Only an explicit key supports a client retry.
		{name = "requestId", type = gql.ty("String")},
		{name = "nodeId", type = gql.ty_nn("String")},
		{name = "field", type = gql.ty_nn("String")},
		{name = "text", type = gql.ty_nn("String")},
	}
	copy(s.move_inputs[:], s.update_inputs[:5])
	s.query_args = {{name = "workflowName", type = gql.ty_nn("String")}}
	s.update_args = {{name = "input", type = gql.ty_nn("UpdateWorkflowDefinitionPromptInput")}}
	s.move_args = {{name = "input", type = gql.ty_nn("WorkflowDefinitionMoveInput")}}
	s.types = {
		{name = "DefinitionVersion", kind = .Object, fields = s.version_fields[:]},
		{name = "DefinitionNavigationPayload", kind = .Object, fields = s.payload_fields[:]},
		{name = "UpdateWorkflowDefinitionPromptInput", kind = .Input_Object, inputs = s.update_inputs[:]},
		{name = "WorkflowDefinitionMoveInput", kind = .Input_Object, inputs = s.move_inputs[:]},
	}
	result := gql.ty_nn("DefinitionNavigationPayload")
	s.queries = {{name = QUERY_FIELD, args = s.query_args[:], result = result, resolve = resolver}}
	s.mutations = {
		{name = UPDATE_FIELD, args = s.update_args[:], result = result, resolve = resolver},
		{name = UNDO_FIELD, args = s.move_args[:], result = result, resolve = resolver},
		{name = REDO_FIELD, args = s.move_args[:], result = result, resolve = resolver},
	}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

@(private)
allowed :: proc(api: ^Api, kind: gql.Op_Kind, field: string) -> bool {
	if !api.caller.read {return false}
	if kind == .Query {return field == QUERY_FIELD}
	if !api.caller.author {return false}
	return field == UPDATE_FIELD || field == UNDO_FIELD || field == REDO_FIELD
}

@(private)
authorize :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	api := cast(^Api)host
	if api == nil || who != principal(api) || !allowed(api, kind, field) {return .Deny}
	return .Allow
}

@(private)
text_arg :: proc(v: gql.Value, name: string) -> string {
	member, found := gql.value_get(v, name)
	if !found || member.kind != .String {return ""}
	return member.s
}

// Decimal positive sequence without sign or leading zero.
@(private)
sequence_arg :: proc(text: string) -> i64 {
	if len(text) == 0 || len(text) > 18 || text[0] == '0' {return 0}
	n: i64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0}
		n = n * 10 + i64(c - '0')
	}
	return n
}

@(private)
mutation_request :: proc(field: string, args: gql.Value) -> (req: catalog.Definition_Request, ok: bool) {
	input, found := gql.value_get(args, "input")
	if !found || input.kind != .Object {return {}, false}
	req.id = text_arg(input, "workflowName")
	req.version = sequence_arg(text_arg(input, "expectedVersionId"))
	revision, has_revision := gql.value_get(input, "expectedRevision")
	if !has_revision || revision.kind != .Int {return {}, false}
	req.revision = revision.i
	// An unkeyed publication gets a fresh internal key once.
	if key, has := gql.value_get(input, "requestId"); has && key.kind == .String {
		req.request = catalog.cli_key(key.s) or_return
	} else {
		crypto.rand_bytes(req.request[:])
	}
	req.reason = DEFAULT_REASON
	if reason, has := gql.value_get(input, "reason"); has && reason.kind == .String {req.reason = reason.s}
	req.actor = "graphql"
	switch field {
	case UPDATE_FIELD:
		req.action = .Update
		req.node = text_arg(input, "nodeId")
		req.text = text_arg(input, "text")
		// The only admitted spelling of the literal text field.
		if text_arg(input, "field") != "prompt" || req.node == "" {return {}, false}
	case UNDO_FIELD:
		req.action = de.Action.Undo
	case REDO_FIELD:
		req.action = de.Action.Redo
	case:
		return {}, false
	}
	return req, true
}

@(private)
project :: proc(value: catalog.Definition_Result, arena: mem.Allocator) -> (gql.Value, bool) {
	version, verr := make([]gql.Field_Value, 3, arena)
	payload, perr := make([]gql.Field_Value, 1, arena)
	id, ierr := make([]u8, 20, arena)
	if verr != nil || perr != nil || ierr != nil {return {}, false}
	at := len(id)
	for n := value.version; n > 0; n /= 10 {
		at -= 1
		id[at] = u8('0' + n % 10)
	}
	document := gql.v_null()
	if value.document != nil {
		text, derr := strings.clone(string(value.document), arena)
		if derr != nil {return {}, false}
		document = gql.v_str(text)
	}
	version[0] = {"versionId", gql.v_str(string(id[at:]))}
	version[1] = {"revision", gql.v_int(value.revision)}
	version[2] = {"documentJson", document}
	payload[0] = {"version", gql.v_obj(version)}
	return gql.v_obj(payload), true
}

// Every failure is the fixed resolver error. No request or definition bytes
// enter a diagnostic.
@(private)
resolve :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	api := cast(^Api)host
	if api == nil || who != principal(api) || !allowed(api, kind, field) {return {}, .Failed}
	req: catalog.Definition_Request
	if kind == .Mutation {
		ok: bool
		req, ok = mutation_request(field, args)
		if !ok {return {}, .Failed}
	}
	owner, open_err := catalog.open(api.root, .Existing, api.allocator)
	if open_err != .None {return {}, .Failed}
	defer _ = catalog.close(&owner)
	result: catalog.Definition_Result
	defer catalog.release_definition_result(&result)
	err: catalog.Error
	if kind == .Mutation {
		result, err = catalog.edit_definition(&owner, api.caller, req, api.allocator)
	} else {
		result, err = catalog.current_definition(&owner, api.caller, text_arg(args, "workflowName"), api.allocator)
	}
	if err != .None {return {}, .Failed}
	value, projected := project(result, arena)
	if !projected {return {}, .Failed}
	return value, .None
}

@(private)
refuse :: proc(code: gql.Error_Code, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	r := gql.error_response(code, .None, allocator)
	if r.body == nil {return {}, .Out_Of_Memory}
	return r, .None
}

// Answer one JSON request body. The caller releases the response with
// gql.destroy_response.
execute :: proc(api: ^Api, who: rawptr, body: []byte, allocator := context.allocator) -> (gql.Response, gql.Exec_Error) {
	if api == nil || who != principal(api) {return refuse(.Unauthenticated, allocator)}
	lim := limits()
	if len(body) > lim.body_bytes {return refuse(.Resource_Limit, allocator)}
	// A caller without the source right may not select documentJson, so the
	// refusal happens before any mutation runs.
	if !api.caller.source {
		response, probe_err, cleared := without_source(api, body, allocator)
		if !cleared {return response, probe_err}
	}
	server, err := gql.mount(api.schema.schema, authorize, rawptr(api), lim)
	if err != .None {return refuse(.Internal, allocator)}
	return gql.execute_json(&server, who, body, lim, allocator)
}

// The transport callback shape. The service limits are fixed.
transport_execute :: proc(ctx, who: rawptr, body: []byte, _: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return execute(cast(^Api)ctx, who, body, allocator)
}
