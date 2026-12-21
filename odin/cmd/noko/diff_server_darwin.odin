#+build darwin
package main

// The GraphQL side of `noko workflow serve --session-diff`: one query root,
// `sessionDiff`, resolved from one confirmed comparison of the two launch-bound
// runs.
//
// The mounted schema, principal, launch operands and the runtime session wrapper
// live in one stable Diff_Server for the whole run. Every transition goes
// through odin/runtimesession, and only an accepted rs_dispatch that also
// satisfies diffgraph.grant reaches the store read. A request that fails
// admission performs no read and a request that passes performs at most one.
// The production read is runhost.session_diff, the same operation as
// `noko session diff`. Nothing here parses CLI output, spawns a command or
// reaches a writer. The pure grant, confirmation and publication decisions are
// in odin/diffgraph so replay can exercise them without a listener.

import "core:mem"
import diffgraph "../../diffgraph"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import rst "../../runstate"
import sd "../../sessiondiff"
import gql "../../../vendor/odin-graphql/graphql"

// The result of one store read at the resolver boundary. ok is a successful
// owner. The IDs and revisions are the ones the read returned, so the resolver
// checks them against the bound pair itself. complete means the whole
// projection was copied. value is only meaningful when ok and complete hold.
Diff_Read_Result :: struct {
	ok:          bool,
	left_id:     u64,
	right_id:    u64,
	left_rev:    u64,
	right_rev:   u64,
	complete:    bool,
	value:       gql.Value,
}

// The confirmed comparison, injected so tests can count and fail it. Production
// uses diff_read_confirmed. Copies are made in the request arena.
Diff_Read_Proc :: #type proc(ctx: rawptr, root: string, left, right: u64, arena: mem.Allocator) -> Diff_Read_Result

// Keep this storage at a stable address until the mounted server is unused.
Diff_Schema :: struct {
	diff_fields:  [12]gql.Field_Def,
	side_fields:  [4]gql.Field_Def,
	entry_fields: [14]gql.Field_Def,
	types:        [3]gql.Type_Def,
	queries:      [1]gql.Root,
	schema:       gql.Schema,
}

// root, left and right are immutable launch operands. The root is borrowed from
// argv and must stay stable for the whole run.
Diff_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Diff_Schema,
	principal: u8, // its address is the one read-only principal of this host
	root:      string,
	left:      u64,
	right:     u64,
	read:      Diff_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
	published: bool, // the one value was handed to the engine
}

// Finite request budgets of flowapi with one root field and the larger result
// budgets of this mount alone. Container entries cover two sets of 256 rows.
diff_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	limits.container_entries = diffgraph.MAX_ENTRIES
	limits.result_nodes = diffgraph.NODE_CAP
	limits.projected_nodes = diffgraph.NODE_CAP
	limits.response_bytes = diffgraph.RESPONSE_CAP
	return limits
}

diff_principal :: proc(server: ^Diff_Server) -> rawptr {
	return rawptr(&server.principal)
}

@(private = "file")
diff_schema_init :: proc(s: ^Diff_Schema) {
	s^ = {}
	s.diff_fields = {
		{name = "left", type = gql.ty_nn("SessionSide")},
		{name = "right", type = gql.ty_nn("SessionSide")},
		{name = "compatible", type = gql.ty_nn("Boolean")},
		{name = "equal", type = gql.ty_nn("Boolean")},
		{name = "definitionChanged", type = gql.ty_nn("Boolean")},
		{name = "policyChanged", type = gql.ty_nn("Boolean")},
		{name = "terminalChanged", type = gql.ty_nn("Boolean")},
		{name = "added", type = gql.ty("Int")},
		{name = "removed", type = gql.ty("Int")},
		{name = "changed", type = gql.ty("Int")},
		{name = "unchanged", type = gql.ty("Int")},
		{name = "entries", type = gql.ty_nn_list_nn_items("DiffEntry")},
	}
	s.side_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "terminal", type = gql.ty_nn("String")},
		{name = "rows", type = gql.ty_nn("Int")},
	}
	s.entry_fields = {
		{name = "kind", type = gql.ty_nn("String")},
		{name = "step", type = gql.ty_nn("Int")},
		{name = "wave", type = gql.ty_nn("Int")},
		{name = "item", type = gql.ty_nn("Int")},
		{name = "occurrence", type = gql.ty_nn("Int")},
		{name = "left", type = gql.ty_nn("String")},
		{name = "right", type = gql.ty_nn("String")},
		{name = "leftFailure", type = gql.ty_nn("String")},
		{name = "rightFailure", type = gql.ty_nn("String")},
		{name = "leftAttempt", type = gql.ty_nn("String")},
		{name = "rightAttempt", type = gql.ty_nn("String")},
		{name = "leftIssuances", type = gql.ty_nn("Int")},
		{name = "rightIssuances", type = gql.ty_nn("Int")},
		{name = "resultChanged", type = gql.ty_nn("Boolean")},
	}
	s.types = {
		{name = "SessionDiff", kind = .Object, fields = s.diff_fields[:]},
		{name = "SessionSide", kind = .Object, fields = s.side_fields[:]},
		{name = "DiffEntry", kind = .Object, fields = s.entry_fields[:]},
	}
	s.queries = {{name = diffgraph.ROOT_FIELD, result = gql.ty_nn("SessionDiff"), resolve = diff_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand. The session is
// then still New and nothing was acquired.
diff_server_init :: proc(server: ^Diff_Server, root: string, left, right: u64, read: Diff_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if !diffgraph.scope_valid(left, right, len(root) > 0) || read == nil { return false }
	server.root, server.left, server.right, server.read, server.read_ctx = root, left, right, read, read_ctx
	rs.rs_init(&server.session)
	diff_schema_init(&server.schema)
	return true
}

// The mount check behind rs_prepare: the schema and limits must validate.
diff_server_mount_ok :: proc(server: ^Diff_Server) -> bool {
	_, err := gql.mount(server.schema.schema, diff_authorize, rawptr(server), diff_limits())
	return err == .None
}

@(private = "file")
diff_scope_valid :: proc(server: ^Diff_Server) -> bool {
	return diffgraph.scope_valid(server.left, server.right, len(server.root) > 0)
}

// Authorization admits only this host's principal, the query kind and the one
// root. The aggregate gate is one rs_check per request. A repeat of the same
// admitted root keeps the decision and never opens a second one.
@(private = "file")
diff_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Diff_Server)host
	if server == nil { return .Deny }
	allowed := diffgraph.admit(principal != nil && principal == diff_principal(server), kind == .Query, field == diffgraph.ROOT_FIELD)
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// The CLI spelling of a cause. An unknown value is refused, never guessed.
diff_cause_name :: proc(c: rst.Cause) -> (name: string, ok: bool) {
	switch c {
	case .None: return "none", true
	case .Succeeded: return "succeeded", true
	case .Failed: return "failed", true
	case .Step_Limit: return "step_limit", true
	case .Timeout: return "timeout", true
	case .Cancelled: return "cancelled", true
	case .Stalled: return "stalled", true
	case .Ambiguous: return "ambiguous", true
	case .Exhausted: return "exhausted", true
	case .Internal: return "internal", true
	case .Out_Of_Memory: return "out_of_memory", true
	}
	return "", false
}

@(private = "file")
diff_state_name :: proc(s: sd.State) -> (string, bool) {
	if s > .Uncertain { return "", false }
	return sd.state_name(s), true
}

@(private = "file")
diff_int :: proc(v: u32) -> (gql.Value, bool) {
	if !diffgraph.int_ok(u64(v)) { return {}, false }
	return gql.v_int(i64(v)), true
}

@(private = "file")
diff_project_side :: proc(side: sd.Side, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := runtime_decimal(side.run_id, arena)
	revision, rev_ok := runtime_decimal(side.revision, arena)
	terminal, terminal_ok := diff_cause_name(side.cause)
	rows, rows_ok := diff_int(side.rows)
	fields, fields_err := make([]gql.Field_Value, 4, arena)
	if !id_ok || !rev_ok || !terminal_ok || !rows_ok || fields_err != nil { return {}, false }
	fields[0] = {name = "sessionId", value = gql.v_str(id)}
	fields[1] = {name = "revision", value = gql.v_str(revision)}
	fields[2] = {name = "terminal", value = gql.v_str(terminal)}
	fields[3] = {name = "rows", value = rows}
	return gql.v_obj(fields), true
}

@(private = "file")
diff_project_entry :: proc(e: sd.Entry, arena: mem.Allocator) -> (gql.Value, bool) {
	if e.kind > .Right_Row { return {}, false }
	step, step_ok := diff_int(e.step)
	wave, wave_ok := diff_int(e.wave)
	item, item_ok := diff_int(e.item)
	occurrence, occ_ok := diff_int(e.occurrence)
	left, left_ok := diff_state_name(e.left)
	right, right_ok := diff_state_name(e.right)
	left_failure, lf_ok := diff_cause_name(e.left_failure)
	right_failure, rf_ok := diff_cause_name(e.right_failure)
	left_attempt, la_ok := runtime_decimal(e.left_attempt, arena)
	right_attempt, ra_ok := runtime_decimal(e.right_attempt, arena)
	left_issuances, li_ok := diff_int(e.left_issuances)
	right_issuances, ri_ok := diff_int(e.right_issuances)
	fields, fields_err := make([]gql.Field_Value, 14, arena)
	if !step_ok || !wave_ok || !item_ok || !occ_ok || !left_ok || !right_ok || !lf_ok || !rf_ok || !la_ok || !ra_ok ||
	   !li_ok || !ri_ok || fields_err != nil { return {}, false }
	fields[0] = {name = "kind", value = gql.v_str(sd.kind_name(e.kind))}
	fields[1] = {name = "step", value = step}
	fields[2] = {name = "wave", value = wave}
	fields[3] = {name = "item", value = item}
	fields[4] = {name = "occurrence", value = occurrence}
	fields[5] = {name = "left", value = gql.v_str(left)}
	fields[6] = {name = "right", value = gql.v_str(right)}
	fields[7] = {name = "leftFailure", value = gql.v_str(left_failure)}
	fields[8] = {name = "rightFailure", value = gql.v_str(right_failure)}
	fields[9] = {name = "leftAttempt", value = gql.v_str(left_attempt)}
	fields[10] = {name = "rightAttempt", value = gql.v_str(right_attempt)}
	fields[11] = {name = "leftIssuances", value = left_issuances}
	fields[12] = {name = "rightIssuances", value = right_issuances}
	fields[13] = {name = "resultChanged", value = gql.v_bool(e.result_changed)}
	return gql.v_obj(fields), true
}

// Copy the listed fields of a report into the request arena, in report order.
// The report is borrowed, so nothing here keeps a slice of it. Any failed
// allocation, unknown label, unrepresentable count or exhausted budget fails the
// whole copy and never yields a partial answer.
diff_project :: proc(report: ^sd.Report, arena: mem.Allocator) -> (gql.Value, bool) {
	if report == nil || !diffgraph.budget_ok(len(report.entries)) { return {}, false }
	left, left_ok := diff_project_side(report.left, arena)
	right, right_ok := diff_project_side(report.right, arena)
	entries, entries_err := make([]gql.Value, len(report.entries), arena)
	top, top_err := make([]gql.Field_Value, 12, arena)
	if !left_ok || !right_ok || entries_err != nil || top_err != nil { return {}, false }
	for e, i in report.entries {
		value, ok := diff_project_entry(e, arena)
		if !ok { return {}, false }
		entries[i] = value
	}
	counts := [4]gql.Value{}
	raw := [4]u32{report.added, report.removed, report.changed, report.unchanged}
	for v, i in raw {
		if !report.compatible {
			counts[i] = gql.v_null()
			continue
		}
		count, count_ok := diff_int(v)
		if !count_ok { return {}, false }
		counts[i] = count
	}
	top[0] = {name = "left", value = left}
	top[1] = {name = "right", value = right}
	top[2] = {name = "compatible", value = gql.v_bool(report.compatible)}
	top[3] = {name = "equal", value = gql.v_bool(report.equal)}
	top[4] = {name = "definitionChanged", value = gql.v_bool(report.definition_changed)}
	top[5] = {name = "policyChanged", value = gql.v_bool(report.policy_changed)}
	top[6] = {name = "terminalChanged", value = gql.v_bool(report.terminal_changed)}
	top[7] = {name = "added", value = counts[0]}
	top[8] = {name = "removed", value = counts[1]}
	top[9] = {name = "changed", value = counts[2]}
	top[10] = {name = "unchanged", value = counts[3]}
	top[11] = {name = "entries", value = gql.v_list(entries)}
	return gql.v_obj(top), true
}

// Production read: the public confirmed comparison, called once, then released
// on every path. Only the allowed fields are copied into the request arena.
diff_read_confirmed :: proc(ctx: rawptr, root: string, left, right: u64, arena: mem.Allocator) -> Diff_Read_Result {
	owner, reason := runhost.session_diff(root, left, right, context.allocator)
	if reason != .None { return {} }
	defer runhost.session_diff_release(&owner)
	result := Diff_Read_Result {
		ok        = true,
		left_id   = owner.report.left.run_id,
		right_id  = owner.report.right.run_id,
		left_rev  = owner.report.left.revision,
		right_rev = owner.report.right.revision,
	}
	result.value, result.complete = diff_project(&owner.report, arena)
	return result
}

// Only a granted, accepted wrapper dispatch may call the store read. The result
// is trusted only when the ordered IDs and revisions confirm the bound pair and
// the whole projection is complete. Any non-success is resolver .Failed
// (GraphQL RESOLVER, null data). No request or store bytes enter a diagnostic.
@(private = "file")
diff_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Diff_Server)host
	if server == nil { return {}, .Failed }
	b := &server.session.base
	identity := principal != nil && principal == diff_principal(server)
	query_root := kind == .Query && field == diffgraph.ROOT_FIELD
	if !diffgraph.grant(diff_scope_valid(server), identity, query_root, b.admitted, b.borrow, b.dispatches) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	result := server.read(server.read_ctx, server.root, server.left, server.right, arena)
	confirmed := diffgraph.confirmed(result.ok, server.left, server.right, result.left_id, result.right_id, result.left_rev, result.right_rev)
	settled := rs.rs_settle(&server.session, diffgraph.settles(confirmed, result.complete))
	if !diffgraph.publish(settled, confirmed, result.complete, server.reads, server.published) { return {}, .Failed }
	server.published = true
	return result.value, .None
}

// Production transport callback. ctx must be the Diff_Server and principal its
// own principal. Any other pair is refused before parsing. The engine validates
// the document, variables and budgets before any resolver runs.
diff_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Diff_Server)ctx
	if server == nil || principal == nil || principal != diff_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, diff_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_single_json(&mounted, principal, body, limits, allocator)
}
