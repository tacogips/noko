#+build darwin
package main

// The one workflowSession(sessionId: String!): JSON! mount, shared by the
// loopback host and the three CLI actions. Admission is frozen to one local
// owner, store root, run ID, grant and runtime session. A request that fails
// admission reads nothing and an admitted request reads exactly once. The pure
// decisions live in odin/sessionsnapshot.

import "core:mem"
import "core:sys/posix"
import runhost "../../runhost"
import rs "../../runtimesession"
import ss "../../sessionsnapshot"
import gql "../../../vendor/odin-graphql/graphql"

// The injected confirmed read. Production uses snapshot_read_confirmed.
Snapshot_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read

Snapshot_Tuple :: struct {
	root:    string,
	id_text: string,
	id:      u64,
	owner:   u32,
	granted: bool,
	session: ^rs.Runtime_Session,
}

Snapshot_Schema :: struct {
	args:    [1]gql.Input_Field,
	queries: [1]gql.Root,
	schema:  gql.Schema,
}

// Initialise in place and keep at a stable address. root and id_text are
// borrowed from argv for the whole execution.
Snapshot_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Snapshot_Schema,
	principal: u8, // its address is the one principal of this launch
	root:      string,
	id_text:   string,
	id:        u64,
	owner:     u32,
	granted:   bool,
	tuple:     Snapshot_Tuple,
	read:      Snapshot_Read_Proc,
	read_ctx:  rawptr,
	reads:     int,
	observed:  bool, // outcome holds the answer of this request's read
	outcome:   ss.Outcome,
}

snapshot_principal :: proc(server: ^Snapshot_Server) -> rawptr {
	return rawptr(&server.principal)
}

snapshot_read_confirmed :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read {
	return runhost.session_snapshot_read(root, id)
}

snapshot_server_init :: proc(server: ^Snapshot_Server, root, id_text: string, read: Snapshot_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	id, id_ok := runhost.canonical_run_id(id_text)
	if !id_ok || id == 0 || !runhost.root_spelling_ok(root) || read == nil { return false }
	server.root, server.id_text, server.id, server.read, server.read_ctx = root, id_text, id, read, read_ctx
	server.owner = u32(posix.geteuid())
	server.granted = true
	server.tuple = {root = root, id_text = id_text, id = id, owner = server.owner, granted = true, session = &server.session}
	rs.rs_init(&server.session)
	s := &server.schema
	s.args = {{name = ss.ARGUMENT, type = gql.ty_nn("String")}}
	s.queries = {{name = ss.FIELD, args = s.args[:], result = gql.ty_nn("JSON"), resolve = snapshot_resolve}}
	s.schema = {queries = s.queries[:]}
	return true
}

snapshot_server_mount_ok :: proc(server: ^Snapshot_Server) -> bool {
	_, err := gql.mount(server.schema.schema, snapshot_authorize, rawptr(server), runtime_limits())
	return err == .None
}

@(private = "file")
snapshot_query_ctx :: proc(server: ^Snapshot_Server, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> ss.Query_Ctx {
	t := server.tuple
	q := ss.Query_Ctx{
		principal_ok   = principal != nil && principal == snapshot_principal(server),
		session_ok     = t.session == &server.session && server.session.base.authenticated,
		reservation_ok = server.session.base.borrow,
		owner_ok       = t.owner == server.owner && t.owner == u32(posix.geteuid()),
		root_ok        = len(t.root) != 0 && t.root == server.root && raw_data(t.root) == raw_data(server.root),
		grant_ok       = t.granted && server.granted && t.id == server.id && t.id_text == server.id_text,
		is_query       = kind == .Query,
		field          = field,
	}
	if args.kind == .Object {
		q.arg_count = len(args.fields)
		if q.arg_count == 1 {
			q.arg_name = args.fields[0].name
			q.arg_is_string = args.fields[0].value.kind == .String
			q.arg = args.fields[0].value.s
		}
	}
	return q
}

@(private = "file")
snapshot_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Snapshot_Server)host
	if server == nil { return .Deny }
	if !ss.admit(server.tuple.id_text, snapshot_query_ctx(server, principal, kind, field, args)) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// The complete object in text order. Only approved scalars enter the arena.
snapshot_project :: proc(read: runhost.Snapshot_Read, arena: mem.Allocator) -> (gql.Value, bool) {
	status, known := ss.status_name(read.cause)
	if !known { return {}, false }
	id, id_ok := runtime_decimal(read.id, arena)
	fields, err := make([]gql.Field_Value, 4, arena)
	if !id_ok || err != nil { return {}, false }
	fields[0] = {name = "parentSessionId", value = gql.v_null()}
	fields[1] = {name = "rootSessionId", value = gql.v_str(id)}
	fields[2] = {name = "sessionId", value = gql.v_str(id)}
	fields[3] = {name = "status", value = gql.v_str(status) if len(status) != 0 else gql.v_null()}
	return gql.v_obj(fields), true
}

@(private = "file")
snapshot_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Snapshot_Server)host
	if server == nil { return {}, .Failed }
	admitted := ss.admit(server.tuple.id_text, snapshot_query_ctx(server, principal, kind, field, args))
	if !ss.may_dispatch(admitted, server.reads) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	read := server.read(server.read_ctx, server.tuple.root, server.tuple.id)
	server.observed, server.outcome = true, read.outcome
	id_matches := read.id == server.tuple.id
	value: gql.Value
	projected := false
	if read.outcome == .Confirmed && id_matches {
		value, projected = snapshot_project(read, arena)
	}
	settled := rs.rs_settle(&server.session, projected)
	if !ss.publishes(settled, read.outcome, id_matches, projected, server.reads) { return {}, .Failed }
	return value, .None
}

// Transport and CLI executor.
snapshot_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Snapshot_Server)ctx
	if server == nil || principal == nil || principal != snapshot_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, snapshot_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}
