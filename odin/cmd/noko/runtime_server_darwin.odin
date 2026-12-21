#+build darwin
package main

// The GraphQL side of `noko workflow serve --runtime`: one query root,
// `sessionStatus`, resolved from one confirmed session receipt.
//
// The mounted schema, principal, run operands and the runtime session wrapper
// live in one stable Runtime_Server for the whole run. Every transition goes
// through odin/runtimesession, and only an accepted rs_dispatch reaches the
// store read, so a request that fails admission performs no read and a request
// that passes performs at most one. The receipt decision itself is
// runhost.session_read plus runhost.session_status, the same pair that backs
// `noko session status`; nothing here parses CLI output.

import "core:mem"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

RUNTIME_ROOT_FIELD :: "sessionStatus"

// The store read, injected so tests can count and fail it. Production uses
// runtime_read_confirmed. ok is the CLI's "confirmed receipt available".
Runtime_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool)

// Keep this storage at a stable address until the mounted server is unused.
Runtime_Schema :: struct {
	status_fields:   [3]gql.Field_Def,
	terminal_fields: [1]gql.Field_Def,
	types:           [2]gql.Type_Def,
	queries:         [1]gql.Root,
	schema:          gql.Schema,
}

// root and run_id are immutable launch operands borrowed from argv; the caller
// keeps them alive and stable for the whole run.
Runtime_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Runtime_Schema,
	principal: u8, // its address is the one read-only principal of this host
	root:      string,
	run_id:    u64,
	read:      Runtime_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
}

// Finite request budgets of flowapi, with one root field for this mount only.
runtime_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

runtime_principal :: proc(server: ^Runtime_Server) -> rawptr {
	return rawptr(&server.principal)
}

// Production read: the confirmed receipt and its shared projection.
runtime_read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool) {
	receipt, reason := runhost.session_read(root, id)
	if reason != .None { return {}, false }
	return runhost.session_status(receipt), true
}

@(private = "file")
runtime_schema_init :: proc(s: ^Runtime_Schema) {
	s^ = {}
	s.status_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "terminal", type = gql.ty("SessionTerminal")},
	}
	s.terminal_fields = {{name = "cause", type = gql.ty_nn("String")}}
	s.types = {
		{name = "SessionStatus", kind = .Object, fields = s.status_fields[:]},
		{name = "SessionTerminal", kind = .Object, fields = s.terminal_fields[:]},
	}
	s.queries = {{name = RUNTIME_ROOT_FIELD, result = gql.ty_nn("SessionStatus"), resolve = runtime_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand; the session is
// then still New and nothing was acquired.
runtime_server_init :: proc(server: ^Runtime_Server, root: string, run_id: u64, read: Runtime_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run_id == 0 || read == nil { return false }
	server.root, server.run_id, server.read, server.read_ctx = root, run_id, read, read_ctx
	rs.rs_init(&server.session)
	runtime_schema_init(&server.schema)
	return true
}

// The mount check behind rs_prepare: the schema and limits must validate.
runtime_server_mount_ok :: proc(server: ^Runtime_Server) -> bool {
	_, err := gql.mount(server.schema.schema, runtime_authorize, rawptr(server), runtime_limits())
	return err == .None
}

// Authorization admits only this host's principal, the query kind and the one
// root. The aggregate gate is one rs_check per request; a repeat of the same
// admitted root keeps the decision and never opens a second one.
@(private = "file")
runtime_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Runtime_Server)host
	if server == nil { return .Deny }
	allowed := principal != nil && principal == runtime_principal(server) && kind == .Query && field == RUNTIME_ROOT_FIELD
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Canonical decimal text of v in the request arena. Shared with the work host.
runtime_decimal :: proc(v: u64, arena: mem.Allocator) -> (string, bool) {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	text, err := make([]u8, len(digits) - i, arena)
	if err != nil { return "", false }
	copy(text, digits[i:])
	return string(text), true
}

// Copy the three allowed values into the request arena. Nothing else of the
// receipt or the request reaches the response.
@(private = "file")
runtime_project :: proc(status: runhost.Session_Status, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := runtime_decimal(status.session_id, arena)
	revision, rev_ok := runtime_decimal(status.revision, arena)
	fields, fields_err := make([]gql.Field_Value, 3, arena)
	if !id_ok || !rev_ok || fields_err != nil { return {}, false }
	fields[0] = {name = "sessionId", value = gql.v_str(id)}
	fields[1] = {name = "revision", value = gql.v_str(revision)}
	fields[2] = {name = "terminal", value = gql.v_null()}
	if status.terminal {
		terminal, terminal_err := make([]gql.Field_Value, 1, arena)
		cause, cause_err := make([]u8, len(status.cause), arena)
		if terminal_err != nil || cause_err != nil { return {}, false }
		copy(cause, status.cause)
		terminal[0] = {name = "cause", value = gql.v_str(string(cause))}
		fields[2].value = gql.v_obj(terminal)
	}
	return gql.v_obj(fields), true
}

// Only an accepted wrapper dispatch may call the store read. Any non-success is
// resolver .Failed (GraphQL RESOLVER, null data), the equivalent of the CLI's
// unavailable-receipt exit 1; no request or store bytes enter a diagnostic.
@(private = "file")
runtime_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Runtime_Server)host
	if server == nil || principal == nil || principal != runtime_principal(server) || kind != .Query || field != RUNTIME_ROOT_FIELD {
		return {}, .Failed
	}
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	status, read_ok := server.read(server.read_ctx, server.root, server.run_id)
	value: gql.Value
	projected := false
	if read_ok { value, projected = runtime_project(status, arena) }
	if !rs.rs_settle(&server.session, read_ok && projected) || !read_ok || !projected { return {}, .Failed }
	return value, .None
}

// Production transport callback. ctx must be the Runtime_Server and principal
// its own principal; any other pair is refused before parsing. The engine
// validates the document, variables and budgets before any resolver runs.
runtime_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Runtime_Server)ctx
	if server == nil || principal == nil || principal != runtime_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, runtime_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_single_json(&mounted, principal, body, limits, allocator)
}
