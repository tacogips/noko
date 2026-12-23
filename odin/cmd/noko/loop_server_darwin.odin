#+build darwin
package main

// The GraphQL side of `noko workflow serve --loop-views`: four query roots over
// the launch-granted review runs. See docs/migration/noko-graphql-loop-evidence.md.
//
// Authorization is pure and runs for every root before any resolver. The first
// resolver entry takes the one runtime dispatch and opens the shared read
// interval. The engine encodes into a private response, which is returned only
// after the final fence, a clean close and an accepted settlement. Every other
// ending discards it. Projection, paging, diff and publication decisions are in
// odin/loopviews.

import "core:mem"
import "core:sys/posix"
import flowapi "../../flowapi"
import lv "../../loopviews"
import runhost "../../runhost"
import rst "../../runstate"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// The one body of every unavailable read. It carries no request or store bytes.
LOOP_UNAVAILABLE :: `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}`

// The one body of a malformed argument. The pinned engine has no such code.
LOOP_INVALID_INPUT :: `{"data":null,"errors":[{"message":"Invalid loop view argument","extensions":{"code":"INVALID_INPUT"}}]}`

// The answer of one root's operands. Invalid is a shape refusal, Ungranted a
// well formed operand outside the launch grant.
Loop_Operands :: enum u8 {Granted, Invalid, Ungranted}

// The store boundary, injected so tests can count and fail it. Production uses
// loop_store_source. close must release the handle whatever it returns.
Loop_Source :: struct {
	ctx:     rawptr,
	open:    proc(ctx: rawptr, root: string, allocator: mem.Allocator) -> (handle: rawptr, ok: bool),
	load:    proc(ctx, handle: rawptr, id, revision: u64, definition: [32]u8, out: ^runhost.Loop_Facts) -> runhost.Loop_Reason,
	confirm: proc(ctx, handle: rawptr) -> runhost.Loop_Reason,
	close:   proc(ctx, handle: rawptr) -> bool,
}

// Keep this storage at a stable address until the mounted server is unused.
Loop_Schema :: struct {
	step_fields:     [3]gql.Field_Def,
	gate_fields:     [3]gql.Field_Def,
	evidence_fields: [6]gql.Field_Def,
	session_fields:  [5]gql.Field_Def,
	stats_fields:    [2]gql.Field_Def,
	change_fields:   [3]gql.Field_Def,
	types:           [6]gql.Type_Def,
	id_args:         [1]gql.Input_Field,
	filter_args:     [4]gql.Input_Field,
	diff_args:       [2]gql.Input_Field,
	queries:         [4]gql.Root,
	schema:          gql.Schema,
}

// root and definition_hex borrow argv and stay stable for the whole run.
Loop_Server :: struct {
	session:        rs.Runtime_Session,
	schema:         Loop_Schema,
	principal:      u8, // its address is the one read-only principal
	uid:            u32, // the launching local owner
	root:           string,
	definition_hex: string,
	definition:     [32]u8,
	batch:          lv.Batch, // the immutable grant map and publication state
	source:         Loop_Source,
	handle:         rawptr, // live read interval, nil otherwise
	allocator:      mem.Allocator,
	runs:           [lv.MAX_RUNS]lv.Session, // confirmed values of this interval
	cause:          runhost.Loop_Reason, // internal typed cause, never published
	loads:          int,
	// Refusals seen while authorizing every expanded root of this request.
	invalid:        bool,
	ungranted:      bool,
}

loop_principal :: proc(server: ^Loop_Server) -> rawptr {
	return rawptr(&server.principal)
}

// The 64 lowercase hex characters of a definition digest.
loop_parse_definition :: proc(text: string) -> (out: [32]u8, ok: bool) {
	if len(text) != 64 { return {}, false }
	for i in 0 ..< 64 {
		c := text[i]
		v: u8
		switch c {
		case '0' ..= '9': v = c - '0'
		case 'a' ..= 'f': v = c - 'a' + 10
		case: return {}, false
		}
		out[i / 2] = out[i / 2] << 4 | v
	}
	return out, true
}

@(private = "file")
loop_store_open :: proc(ctx: rawptr, root: string, allocator: mem.Allocator) -> (rawptr, bool) {
	reader, reason := runhost.loop_reader_open(root, allocator)
	if reason != .None { return nil, false }
	return rawptr(reader), true
}

@(private = "file")
loop_store_load :: proc(ctx, handle: rawptr, id, revision: u64, definition: [32]u8, out: ^runhost.Loop_Facts) -> runhost.Loop_Reason {
	return runhost.loop_reader_load(cast(^runhost.Loop_Reader)handle, id, revision, definition, out)
}

@(private = "file")
loop_store_confirm :: proc(ctx, handle: rawptr) -> runhost.Loop_Reason {
	return runhost.loop_reader_confirm(cast(^runhost.Loop_Reader)handle)
}

@(private = "file")
loop_store_close :: proc(ctx, handle: rawptr) -> bool {
	return runhost.loop_reader_close(cast(^runhost.Loop_Reader)handle)
}

loop_store_source :: proc() -> Loop_Source {
	return {open = loop_store_open, load = loop_store_load, confirm = loop_store_confirm, close = loop_store_close}
}

@(private = "file")
loop_schema_init :: proc(s: ^Loop_Schema) {
	s^ = {}
	s.step_fields = {
		{name = "stepId", type = gql.ty_nn("Int")},
		{name = "executionId", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
	}
	s.gate_fields = {
		{name = "decision", type = gql.ty_nn("String")},
		{name = "stepId", type = gql.ty_nn("Int")},
		{name = "executionId", type = gql.ty_nn("String")},
	}
	s.evidence_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "revision", type = gql.ty_nn("String")},
		{name = "workflow", type = gql.ty_nn("String")},
		{name = "status", type = gql.ty_nn("String")},
		{name = "gates", type = gql.ty_nn_list_nn_items("LoopGate")},
		{name = "steps", type = gql.ty_nn_list_nn_items("LoopStep")},
	}
	copy(s.session_fields[:], s.evidence_fields[:5])
	s.stats_fields = {{name = "sessions", type = gql.ty_nn("Int")}, {name = "gates", type = gql.ty_nn("Int")}}
	s.change_fields = {
		{name = "path", type = gql.ty_nn("String")},
		{name = "before", type = gql.ty("String")},
		{name = "after", type = gql.ty("String")},
	}
	s.types = {
		{name = "LoopStep", kind = .Object, fields = s.step_fields[:]},
		{name = "LoopGate", kind = .Object, fields = s.gate_fields[:]},
		{name = "LoopEvidence", kind = .Object, fields = s.evidence_fields[:]},
		{name = "LoopSession", kind = .Object, fields = s.session_fields[:]},
		{name = "LoopWorkflowStats", kind = .Object, fields = s.stats_fields[:]},
		{name = "LoopChange", kind = .Object, fields = s.change_fields[:]},
	}
	s.id_args = {{name = "sessionId", type = gql.ty_nn("String")}}
	s.filter_args = {
		{name = "workflow", type = gql.ty("String")},
		{name = "status", type = gql.ty("String")},
		{name = "gateDecision", type = gql.ty("String")},
		{name = "limit", type = gql.ty("Int")},
	}
	s.diff_args = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "baselineSessionId", type = gql.ty_nn("String")},
	}
	s.queries = {
		{name = "loopEvidence", args = s.id_args[:], result = gql.ty_nn("LoopEvidence"), resolve = loop_resolve},
		{name = "loopSessions", args = s.filter_args[:], result = gql.ty_nn_list_nn_items("LoopSession"), resolve = loop_resolve},
		{name = "loopWorkflowStats", args = s.filter_args[:], result = gql.ty_nn("LoopWorkflowStats"), resolve = loop_resolve},
		{name = "loopEvidenceDiff", args = s.diff_args[:], result = gql.ty_nn_list_nn_items("LoopChange"), resolve = loop_resolve},
	}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand. Nothing is read.
loop_server_init :: proc(
	server: ^Loop_Server, root, definition: string, ids, revisions: []u64, source: Loop_Source, allocator: mem.Allocator,
) -> bool {
	if server == nil { return false }
	server^ = {}
	digest, ok := loop_parse_definition(definition)
	if !ok || len(root) == 0 || source.open == nil || source.load == nil || source.confirm == nil || source.close == nil ||
	   !lv.batch_init(&server.batch, ids, revisions) { return false }
	server.root, server.definition_hex, server.definition = root, definition, digest
	server.source, server.allocator = source, allocator
	server.uid = u32(posix.geteuid())
	rs.rs_init(&server.session)
	loop_schema_init(&server.schema)
	return true
}

loop_server_mount_ok :: proc(server: ^Loop_Server) -> bool {
	_, err := gql.mount(server.schema.schema, loop_authorize, rawptr(server), flowapi.service_limits())
	return err == .None
}

@(private = "file")
loop_identity :: proc(server: ^Loop_Server, principal: rawptr, kind: gql.Op_Kind) -> bool {
	return server != nil && principal != nil && principal == loop_principal(server) &&
		server.uid == u32(posix.geteuid()) && kind == .Query
}

@(private = "file")
loop_granted :: proc(server: ^Loop_Server, args: gql.Value, name: string) -> (u64, bool) {
	value, has := gql.value_get(args, name)
	if !has || value.kind != .String { return 0, false }
	id, ok := runhost.canonical_run_id(value.s)
	if !ok { return 0, false }
	for granted in server.batch.ids[:server.batch.n] {
		if granted == id { return id, true }
	}
	return 0, false
}

// Coerced filter arguments. Null and absent mean omitted. A workflow must be a
// digest, every label must be known and the limit in range. A well formed
// digest other than the granted definition is outside the grant.
@(private = "file")
loop_filter :: proc(server: ^Loop_Server, args: gql.Value) -> (filter: lv.Filter, verdict: Loop_Operands) {
	filter.limit = lv.PAGE_DEFAULT
	for field in args.fields {
		value := field.value
		if value.kind == .Null || value.kind == .Absent { continue }
		switch field.name {
		case "workflow":
			_, digest := loop_parse_definition(value.s)
			if value.kind != .String || !digest { return {}, .Invalid }
			if value.s != server.definition_hex {
				verdict = .Ungranted
				continue
			}
			filter.workflow = server.definition
		case "status":
			status, known := lv.status_parse(value.s)
			if value.kind != .String || !known { return {}, .Invalid }
			filter.status = status
		case "gateDecision":
			decision, known := lv.decision_parse(value.s)
			if value.kind != .String || !known { return {}, .Invalid }
			filter.decision = decision
		case "limit":
			if value.kind != .Int || value.i < 1 || value.i > lv.PAGE_MAX { return {}, .Invalid }
			filter.limit = int(value.i)
		case: return {}, .Invalid
		}
	}
	return filter, verdict
}

@(private = "file")
loop_id_operand :: proc(server: ^Loop_Server, args: gql.Value, name: string) -> Loop_Operands {
	value, has := gql.value_get(args, name)
	if !has || value.kind != .String { return .Invalid }
	if _, canonical := runhost.canonical_run_id(value.s); !canonical { return .Invalid }
	_, granted := loop_granted(server, args, name)
	return .Granted if granted else .Ungranted
}

// Every operand of the root must be well formed and granted. No effect.
@(private = "file")
loop_operands :: proc(server: ^Loop_Server, field: string, args: gql.Value) -> Loop_Operands {
	switch field {
	case "loopEvidence":
		return loop_id_operand(server, args, "sessionId")
	case "loopEvidenceDiff":
		candidate := loop_id_operand(server, args, "sessionId")
		baseline := loop_id_operand(server, args, "baselineSessionId")
		if candidate == .Invalid || baseline == .Invalid { return .Invalid }
		return .Ungranted if candidate == .Ungranted || baseline == .Ungranted else .Granted
	case "loopSessions", "loopWorkflowStats":
		_, verdict := loop_filter(server, args)
		return verdict
	}
	return .Ungranted
}

@(private = "file")
loop_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Loop_Server)host
	if !loop_identity(server, principal, kind) { return .Deny }
	// The engine stops at its first denial. Operand refusals are recorded and
	// allowed through so that every root is classified. No resolver opens a
	// store while either is set, and the execution replaces the whole reply.
	switch loop_operands(server, field, args) {
	case .Granted:
	case .Invalid: server.invalid = true
	case .Ungranted: server.ungranted = true
	}
	return .Allow
}

// The first resolver entry takes the single dispatch and opens the interval.
@(private = "file")
loop_enter :: proc(server: ^Loop_Server) -> bool {
	if server.batch.poisoned || server.batch.published { return false }
	if server.handle != nil { return true }
	if !rs.rs_check(&server.session, true) || !rs.rs_dispatch(&server.session) {
		lv.batch_poison(&server.batch)
		return false
	}
	handle, ok := server.source.open(server.source.ctx, server.root, server.allocator)
	if !ok || handle == nil || !lv.batch_open(&server.batch) {
		if ok && handle != nil { _ = server.source.close(server.source.ctx, handle) }
		_ = rs.rs_settle(&server.session, false)
		lv.batch_poison(&server.batch)
		return false
	}
	server.handle = handle
	return true
}

@(private = "file")
loop_status :: proc(cause: rst.Cause) -> (lv.Status, bool) {
	switch cause {
	case .None: return .Incomplete, true
	case .Succeeded: return .Succeeded, true
	case .Failed: return .Failed, true
	case .Step_Limit: return .Step_Limit, true
	case .Timeout: return .Timeout, true
	case .Cancelled: return .Cancelled, true
	case .Stalled: return .Stalled, true
	case .Ambiguous: return .Ambiguous, true
	case .Exhausted: return .Exhausted, true
	case .Internal: return .Internal, true
	case .Out_Of_Memory: return .Out_Of_Memory, true
	}
	return .Incomplete, false
}

// Convert replayed facts into the pure value. Unknown values fail closed.
@(private = "file")
loop_convert :: proc(facts: ^runhost.Loop_Facts, out: ^lv.Session) -> bool {
	status, known := loop_status(facts.cause)
	if !known || facts.n < 0 || facts.n > len(facts.rows) { return false }
	rows: [lv.MAX_ROWS]lv.Closed
	if facts.n > len(rows) { return false }
	for row, i in facts.rows[:facts.n] {
		disposition: lv.Disposition
		switch row.disposition {
		case .Success: disposition = .Success
		case .Failure: disposition = .Failure
		case .Unlaunched: disposition = .Unlaunched
		case .Uncertain: disposition = .Uncertain
		case .Absent: return false
		}
		role: lv.Role
		switch row.role {
		case .Verify: role = .Verify
		case .Review: role = .Review
		case .Repair: role = .Repair
		case .Accept: role = .Accept
		}
		verdict: lv.Verdict
		switch row.verdict {
		case .Invalid: verdict = .None
		case .Passed: verdict = .Passed
		case .Rejected: verdict = .Rejected
		case .Repaired: verdict = .Repaired
		case .Accepted: verdict = .Accepted
		}
		rows[i] = {role = role, step = row.step, execution = row.serial, disposition = disposition, verdict = verdict}
	}
	contract := lv.Contract{
		definition = facts.definition, steps = facts.steps, verifier = facts.verifier,
		max_visits = facts.max_visits, max_equal = facts.max_equal,
	}
	return lv.project(out, facts.run_id, facts.revision, contract, status, facts.accepted, rows[:facts.n])
}

// One confirmed run of this interval. Repeated uses share the first load.
@(private = "file")
loop_demand :: proc(server: ^Loop_Server, id: u64) -> (^lv.Session, bool) {
	slot, load, ok := lv.batch_demand(&server.batch, id)
	if !ok { return nil, false }
	if !load { return &server.runs[slot], true }
	context.allocator = server.allocator
	facts := new(runhost.Loop_Facts, server.allocator)
	if facts == nil {
		lv.batch_poison(&server.batch)
		return nil, false
	}
	defer free(facts, server.allocator)
	server.loads += 1
	server.cause = server.source.load(server.source.ctx, server.handle, id, server.batch.revisions[slot], server.definition, facts)
	if server.cause != .None || facts.run_id != id || facts.definition != server.definition ||
	   !loop_convert(facts, &server.runs[slot]) {
		lv.batch_poison(&server.batch)
		return nil, false
	}
	if !lv.batch_confirm(&server.batch, slot, facts.revision) { return nil, false }
	return &server.runs[slot], true
}

// Every granted run in ascending ID order.
@(private = "file")
loop_demand_all :: proc(server: ^Loop_Server, out: ^[lv.MAX_RUNS]^lv.Session) -> (int, bool) {
	n := server.batch.n
	ids := server.batch.ids
	for i in 1 ..< n {
		for j := i; j > 0 && ids[j - 1] > ids[j]; j -= 1 {
			ids[j - 1], ids[j] = ids[j], ids[j - 1]
		}
	}
	for id, i in ids[:n] {
		session, ok := loop_demand(server, id)
		if !ok { return 0, false }
		out[i] = session
	}
	return n, true
}

@(private = "file")
loop_text :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	buf, err := make([]u8, len(text), arena)
	if err != nil { return {}, false }
	copy(buf, text)
	return gql.v_str(string(buf)), true
}

@(private = "file")
loop_number :: proc(v: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	text, ok := runtime_decimal(v, arena)
	return gql.v_str(text), ok
}

@(private = "file")
loop_gate_list :: proc(s: ^lv.Session, arena: mem.Allocator) -> (gql.Value, bool) {
	items, err := make([]gql.Value, s.n_gates, arena)
	if err != nil { return {}, false }
	for g, i in s.gates[:s.n_gates] {
		fields, ferr := make([]gql.Field_Value, 3, arena)
		decision, dok := loop_text(lv.decision_label(g.decision), arena)
		execution, eok := loop_number(u64(g.execution), arena)
		if ferr != nil || !dok || !eok { return {}, false }
		fields[0] = {name = "decision", value = decision}
		fields[1] = {name = "stepId", value = gql.v_int(i64(g.step))}
		fields[2] = {name = "executionId", value = execution}
		items[i] = gql.v_obj(fields)
	}
	return gql.v_list(items), true
}

@(private = "file")
loop_step_list :: proc(s: ^lv.Session, arena: mem.Allocator) -> (gql.Value, bool) {
	items, err := make([]gql.Value, s.n_rows, arena)
	if err != nil { return {}, false }
	for row, i in s.rows[:s.n_rows] {
		fields, ferr := make([]gql.Field_Value, 3, arena)
		status, sok := loop_text(lv.disposition_label(row.disposition), arena)
		execution, eok := loop_number(u64(row.execution), arena)
		if ferr != nil || !sok || !eok { return {}, false }
		fields[0] = {name = "stepId", value = gql.v_int(i64(row.step))}
		fields[1] = {name = "executionId", value = execution}
		fields[2] = {name = "status", value = status}
		items[i] = gql.v_obj(fields)
	}
	return gql.v_list(items), true
}

@(private = "file")
loop_session_value :: proc(server: ^Loop_Server, s: ^lv.Session, with_steps: bool, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, err := make([]gql.Field_Value, 6 if with_steps else 5, arena)
	id, iok := loop_number(s.id, arena)
	revision, rok := loop_number(s.revision, arena)
	workflow, wok := loop_text(server.definition_hex, arena)
	status, sok := loop_text(lv.status_label(s.status), arena)
	gates, gok := loop_gate_list(s, arena)
	if err != nil || !iok || !rok || !wok || !sok || !gok { return {}, false }
	fields[0] = {name = "sessionId", value = id}
	fields[1] = {name = "revision", value = revision}
	fields[2] = {name = "workflow", value = workflow}
	fields[3] = {name = "status", value = status}
	fields[4] = {name = "gates", value = gates}
	if with_steps {
		steps, ok := loop_step_list(s, arena)
		if !ok { return {}, false }
		fields[5] = {name = "steps", value = steps}
	}
	return gql.v_obj(fields), true
}

@(private = "file")
loop_page_value :: proc(server: ^Loop_Server, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	filter, verdict := loop_filter(server, args)
	if verdict != .Granted { return {}, false }
	all: [lv.MAX_RUNS]^lv.Session
	n, ok := loop_demand_all(server, &all)
	if !ok { return {}, false }
	selected: [lv.MAX_RUNS]int
	count, paged := lv.page(all[:n], filter, &selected)
	if !paged { return {}, false }
	if field == "loopWorkflowStats" {
		sessions, gates, counted := lv.totals(all[:n], selected[:count])
		fields, err := make([]gql.Field_Value, 2, arena)
		if !counted || err != nil { return {}, false }
		fields[0] = {name = "sessions", value = gql.v_int(i64(sessions))}
		fields[1] = {name = "gates", value = gql.v_int(i64(gates))}
		return gql.v_obj(fields), true
	}
	items, err := make([]gql.Value, count, arena)
	if err != nil { return {}, false }
	for index, i in selected[:count] {
		value, built := loop_session_value(server, all[index], false, arena)
		if !built { return {}, false }
		items[i] = value
	}
	return gql.v_list(items), true
}

@(private = "file")
loop_diff_value :: proc(server: ^Loop_Server, args: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	// Both operands are validated before either is loaded.
	candidate_id, cok := loop_granted(server, args, "sessionId")
	baseline_id, bok := loop_granted(server, args, "baselineSessionId")
	if !cok || !bok { return {}, false }
	baseline, lok := loop_demand(server, baseline_id)
	if !lok { return {}, false }
	candidate, rok := loop_demand(server, candidate_id)
	if !rok || baseline.contract != candidate.contract { return {}, false }
	before, berr := lv.gates_node(baseline, arena)
	after, aerr := lv.gates_node(candidate, arena)
	if berr != .None || aerr != .None { return {}, false }
	changes, derr := lv.diff(before, after, arena)
	if derr != .None { return {}, false }
	items, err := make([]gql.Value, len(changes), arena)
	if err != nil { return {}, false }
	for change, i in changes {
		fields, ferr := make([]gql.Field_Value, 3, arena)
		if ferr != nil { return {}, false }
		fields[0] = {name = "path", value = gql.v_str(change.path)}
		fields[1] = {name = "before", value = gql.v_str(change.before) if change.has_before else gql.v_null()}
		fields[2] = {name = "after", value = gql.v_str(change.after) if change.has_after else gql.v_null()}
		items[i] = gql.v_obj(fields)
	}
	return gql.v_list(items), true
}

// Each resolver rechecks its own principal and operands. Any failure poisons
// the batch, so later roots and aliases read nothing more.
@(private = "file")
loop_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Loop_Server)host
	if server == nil { return {}, .Failed }
	if server.invalid || server.ungranted || !loop_identity(server, principal, kind) ||
	   loop_operands(server, field, args) != .Granted || !loop_enter(server) {
		lv.batch_poison(&server.batch)
		return {}, .Failed
	}
	value: gql.Value
	ok := false
	switch field {
	case "loopEvidence":
		id, granted := loop_granted(server, args, "sessionId")
		if granted {
			if session, loaded := loop_demand(server, id); loaded {
				value, ok = loop_session_value(server, session, true, arena)
			}
		}
	case "loopSessions", "loopWorkflowStats":
		value, ok = loop_page_value(server, field, args, arena)
	case "loopEvidenceDiff":
		value, ok = loop_diff_value(server, args, arena)
	}
	if !ok {
		lv.batch_poison(&server.batch)
		return {}, .Failed
	}
	return value, .None
}

// Settle the real lease and ownership. Returns after the handle is released.
@(private = "file")
loop_settle :: proc(server: ^Loop_Server, clean: bool) {
	if server.handle == nil { return }
	ok := clean && !server.batch.poisoned
	if ok {
		server.cause = server.source.confirm(server.source.ctx, server.handle)
		ok = server.cause == .None
	}
	fenced := lv.batch_fence(&server.batch, ok)
	closed := server.source.close(server.source.ctx, server.handle)
	server.handle = nil
	accepted := rs.rs_settle(&server.session, fenced && closed)
	_ = lv.batch_settle(&server.batch, accepted && fenced && closed)
}

// Production transport callback. ctx must be the Loop_Server and principal its
// own principal. The response is private until the batch publishes it.
loop_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Loop_Server)ctx
	if server == nil || principal == nil || principal != loop_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, loop_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.invalid, server.ungranted = false, false
	response, exec_err := gql.execute_json(&mounted, principal, body, limits, allocator)
	// Shape refusals win over grant refusals. Neither opened a store.
	if exec_err == .None && (server.invalid || server.ungranted) {
		gql.destroy_response(&response, allocator)
		if !server.invalid { return gql.error_response(.Forbidden, allocator = allocator), .None }
		fixed, fixed_err := make([]u8, len(LOOP_INVALID_INPUT), allocator)
		if fixed_err != nil { return {}, .Out_Of_Memory }
		copy(fixed, LOOP_INVALID_INPUT)
		return gql.Response{body = fixed, outcome = .Rejected, code = .Resolver}, .None
	}
	loop_settle(server, exec_err == .None && response.outcome == .Data)
	published := lv.batch_publish(&server.batch)
	mem.zero_explicit(&server.runs, size_of(server.runs))
	if exec_err != .None || published { return response, exec_err }
	// A budget answer holds errors and null data only, so it may pass.
	if response.code == .Resource_Limit { return response, .None }
	if response.body != nil {
		mem.zero_explicit(raw_data(response.body), len(response.body))
		gql.destroy_response(&response, allocator)
	}
	fixed, aerr := make([]u8, len(LOOP_UNAVAILABLE), allocator)
	if aerr != nil { return {}, .Out_Of_Memory }
	copy(fixed, LOOP_UNAVAILABLE)
	return gql.Response{body = fixed, outcome = .Failed, code = .Resolver}, .None
}
