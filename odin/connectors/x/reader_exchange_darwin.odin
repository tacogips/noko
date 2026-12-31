package x

import "core:mem"
import "core:strconv"
import "core:time"
import sa "../socialauth"

import soc "../soceffects"
import transport "../transport"
import "spec"

Reader_Usage :: struct {
	requests: u32, // logical exchanges attempted by this lane
	response_bytes: u64, // bytes received by the checked response decoder
}

Read_Report :: struct {
	data, meta, includes: soc.JSON_Node,
	errors: []soc.JSON_Node,
	rows: []soc.JSON_Node,
	next: string,
	usage: Reader_Usage,
	partial, provider_failure: bool,
	retry_after_seconds: Maybe(u64),
	author_delta: []soc.JSON_Node, // checked public author rows from this response
}

Reader_Budget :: struct {
	requests: u32,
	bytes: u64,
}

@(private)
Reader_Exchange :: struct {
	op: ^Operation,
	purpose: Reader_Purpose,
	a: mem.Allocator,
	report: Read_Report,
	category: soc.Category,
	received_bytes: u64,
	cursor_limit: int,
	history: string,
}

@(private)
reader_exchange_live :: proc(user: rawptr) -> bool {
	return live((cast(^Reader_Exchange)user).op)
}

@(private)
reader_exchange_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	return authorize((cast(^Reader_Exchange)user).op, request)
}

@(private)
reader_exchange_wall :: proc(user: rawptr) -> i64 {
	return wall((cast(^Reader_Exchange)user).op)
}

@(private)
reader_exchange_fault :: proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
	return fault((cast(^Reader_Exchange)user).op, point, ordinal)
}

@(private)
reader_exchange_build :: proc(user: rawptr, cursor: string, _: mem.Allocator) -> (soc.Wire, bool) {
	return (cast(^Reader_Exchange)user).op.wire, cursor == ""
}

@(private)
reader_page_meta :: proc(meta: soc.JSON_Node, count, cursor_limit: int) -> bool {
	if meta.kind == .Null {return true}
	if meta.kind != .Object {return false}
	if node, present := soc.json_member(meta, "result_count"); present {
		n, ok := strconv.parse_u64(node.text, 10)
		if !ok || node.kind != .Number || n != u64(count) {return false}
	}
	for name in ([?]string{"next_token", "previous_token", "newest_id", "oldest_id"}) {
		node, present := soc.json_member(meta, name)
		if !present || node.kind == .Null {continue}
		if node.kind != .String {return false}
		if name == "newest_id" || name == "oldest_id" {
			if !spec.digits(node.text, 19) {return false}
		} else if !spec.clean(node.text, cursor_limit) {return false}
	}
	return true
}

@(private)
reader_decode_report :: proc(o: ^spec.Operands, expected_actor, body: string,
                              a: mem.Allocator, cursor_limit: int = spec.MAX_CURSOR_BYTES, history: string = "",
                              purpose: Reader_Purpose = .Ordinary) -> (Read_Report, soc.Category) {
	copy_body, err := make([]u8, len(body), a)
	// The allocator can return no storage without an error for a nonempty body.
	if err != nil || len(copy_body) != len(body) {return {}, .Unsent}
	copy(copy_body, body)
	root, parsed := soc.decode_json(string(copy_body), soc.json_bounds(spec.MAX_JSON_BYTES), a)
	if parsed != .Valid || root.kind != .Object {return {}, .Partial}
	r: Read_Report
	r.data, _ = soc.json_member(root, "data")
	r.meta, _ = soc.json_member(root, "meta")
	r.includes, _ = soc.json_member(root, "includes")
	problems, _ := soc.json_member(root, "errors")
	if problems.kind != .Null && problems.kind != .Array {return {}, .Partial}
	for problem in problems.items {
		if problem.kind != .Object {return {}, .Partial}
	}
	r.errors = problems.items
	r.partial = len(r.errors) != 0
	if r.includes.kind != .Null && r.includes.kind != .Object {return {}, .Partial}
	if o.id == .account_me {
		id, id_ok := member_kind(r.data, "id", .String)
		owner, owner_ok := member_kind(r.data, "username", .String)
		if r.data.kind == .Null && r.partial {
			r.provider_failure = true
			return r, .Partial
		}
		if !id_ok || !owner_ok || owner.text == "" || r.partial {
			return {}, .Partial
		}
		if id.text != expected_actor {
			if purpose == .Collection_Owner && spec.digits(id.text, 19) &&
			   spec.digits(expected_actor, 19) && collect_handle(owner.text) {
				return {}, .Denied
			}
			return {}, .Partial
		}
		return r, .Complete
	}
	if r.data.kind != .Array && !(r.data.kind == .Null && (r.meta.kind == .Object || r.partial)) {
		return {}, .Partial
	}
	r.rows = r.data.items
	ids, _ := spec.value(o, "ids").([]string)
	limit := len(ids) if o.id == .posts else int(param_number(o, "maxResults", 10))
	if len(r.rows) > limit || !reader_page_meta(r.meta, len(r.rows), cursor_limit) {return {}, .Partial}
	for post, i in r.rows {
		id, has_id := member_kind(post, "id", .String)
		if !has_id || !spec.digits(id.text, 19) {return {}, .Partial}
		for prior in r.rows[:i] {
			old, _ := soc.json_member(prior, "id")
			if old.text == id.text {return {}, .Partial}
		}
		if o.id == .posts {
			known := false
			for value in ids {if value == id.text {known = true; break}}
			if !known {return {}, .Partial}
		}
	}
	token, _ := soc.json_member(r.meta, "next_token")
	r.next = token.text
	if r.next != "" && (r.next == param_text(o, "nextToken") || r.next == history) {return {}, .Partial}
	r.partial = r.partial || (o.id == .posts && len(r.rows) != len(ids))
	r.provider_failure = o.id == .search_posts && r.data.kind == .Null && len(r.errors) != 0 && r.meta.kind == .Null
	if users, present := soc.json_member(r.includes, "users"); present {
		if users.kind != .Array && users.kind != .Null {return {}, .Partial}
		for row in users.items {
			id, ok := member_kind(row, "id", .String)
			if !ok || !spec.digits(id.text, 19) {return {}, .Partial}
		}
		r.author_delta = users.items
	}
	return r, (.Partial if r.partial else .Complete)
}

@(private)
reader_exchange_decode :: proc(user: rawptr, response: ^soc.Response, _: mem.Allocator) -> (soc.Page, bool) {
	state := cast(^Reader_Exchange)user
	state.received_bytes = u64(len(response.body))
	r, category := reader_decode_report(&state.op.command.operands, state.op.expected_actor,
		string(response.body), state.a, state.cursor_limit, state.history, state.purpose)
	if value, count := transport.header_counted(response, "Retry-After"); count == 1 {
		if seconds, checked := reader_decimal(value, 0, u64(max(u32))); checked {r.retry_after_seconds = seconds}
	}
	state.report, state.category = r, category
	if category != .Complete && !r.partial {return {}, false}
	count := 1 if state.op.command.id == .account_me && !r.provider_failure else len(r.rows)
	// The caller owns the continuation. The shared pager never follows it.
	return {items = u64(count), partial = r.partial}, true
}

@(private)
reader_take_lease :: proc(op: ^Operation) -> bool {
	if sa.lease_secret(&op.main_lease) != nil {return true}
	lease, status := sa.lease(op.env.account, &op.main)
	if status != .Ok {return false}
	op.main_lease = lease
	return true
}

@(private)
Reader_Purpose :: enum {Ordinary, Collection_Owner}

@(private)
reader_prepare_wire :: proc(op: ^Operation, budget: ^Reader_Budget, history: string,
                            purpose: Reader_Purpose) -> soc.Category {
	cmd := &op.command
	host := authority(op.env.origin)
	wire, built := reader_wire(cmd.operands, host, history, op.allocator)
	if !built {return .Invalid}
	if purpose == .Collection_Owner {
		right := right_of(.account_me)
		if !op.main.valid || cmd.verb != .Read || cmd.id != .account_me || cmd.operands.id != .account_me ||
		   cmd.primary != spec.operation_right(.account_me) || op.main.need.right != right || op.main.need.grant != right ||
		   spec.validate(.account_me, cmd.operands) != .Valid || cmd.operands.select_fields.count != 1 ||
		   cmd.operands.select_fields.fields[0] != "id" || history != "" || host == "" ||
		   wire.authority != host || wire.method != .GET || wire.credential != nil || wire.developer_token != nil ||
		   wire.sealed_target != nil || len(wire.body) != 0 || wire.file != nil ||
		   len(wire.prefix) != 0 || len(wire.suffix) != 0 {
			return .Invalid
		}
		// Credential attachment and sealing must see the exact collection target.
		wire.target = "/2/users/me?user.fields=id%2Cname%2Cusername"
	}
	wire.limits.body = min(budget.bytes, wire.limits.body)
	wire.limits.error_body = min(budget.bytes, wire.limits.error_body)
	if !attach_credential(op, &wire) {return .Denied}
	seal, valid := soc.wire_digest(&wire)
	if !valid {return .Invalid}
	op.wire, op.seal = wire, seal
	return .Complete
}

// Read exactly the operands of the independently bound reader operation.
// The report and its response-derived strings live in the caller arena.
read_one :: proc(op: ^Operation, budget: ^Reader_Budget, a: mem.Allocator, history: string = "", cursor_limit: int = spec.MAX_CURSOR_BYTES) -> (Read_Report, soc.Category) {
	return read_one_for(op, budget, a, history, cursor_limit, .Ordinary)
}

@(private)
read_one_for :: proc(op: ^Operation, budget: ^Reader_Budget, a: mem.Allocator, history: string,
                     cursor_limit: int, purpose: Reader_Purpose) -> (Read_Report, soc.Category) {
	if op == nil || op.env == nil || budget == nil || op.command.verb != .Read ||
	   op.command.id == .following_timeline {return {}, .Invalid}
	if budget.requests == 0 || budget.bytes == 0 {return {}, .Partial}
	ctx := effects_context(op)
	deadline := time.tick_add(time.tick_now(), time.Duration(op.command.operands.timeout_ms) * time.Millisecond)
	if time.tick_diff(deadline, ctx.deadline) > 0 {ctx.deadline = deadline}
	if !live(op) || transport.cancelled(ctx.cancel) || time.tick_diff(time.tick_now(), ctx.deadline) <= 0 ||
	   !authorize(op, {point = .Read, access = op.main_access}) || !reader_take_lease(op) {return {}, .Denied}
	if category := reader_prepare_wire(op, budget, history, purpose); category != .Complete {return {}, category}
	limits := op.wire.limits
	state := Reader_Exchange{op = op, purpose = purpose, a = a, cursor_limit = cursor_limit, history = history}
	ctx.user, ctx.live, ctx.authorize = &state, reader_exchange_live, reader_exchange_authorize
	ctx.wall_seconds, ctx.fault = reader_exchange_wall, reader_exchange_fault
	budget.requests -= 1
	outcome, _ := soc.read_pages(&ctx, op.main_access, "", {1, limits.body, 100, cursor_limit},
		reader_exchange_build, reader_exchange_decode, op.allocator)
	if state.received_bytes > budget.bytes {
		budget.bytes = 0
		return {usage = {1, state.received_bytes}}, .Partial
	}
	if state.received_bytes != 0 || outcome.confirmed == 1 {
		budget.bytes -= state.received_bytes
	} else {
		// The pager does not expose bytes for a rejected transport.
		budget.bytes -= max(limits.body, limits.error_body)
	}
	usage := Reader_Usage{1, state.received_bytes}
	if outcome.confirmed != 1 {
		// Preserve the validated owner refusal through the pager's failed decode.
		if purpose == .Collection_Owner && op.command.id == .account_me &&
		   state.category == .Denied && outcome.confirmed == 0 && outcome.category == .Partial {
			return {usage = usage}, .Denied
		}
		// A response rejected at publication cannot leak even a previously decoded row.
		category := outcome.category if state.category != .Unsent else .Unsent
		return {usage = usage}, category
	}
	state.report.usage = usage
	return state.report, state.category
}

@(private)
reader_init :: proc(op: ^Operation, env: ^Environment, command: Command, a: mem.Allocator) -> soc.Category {
	id := command.id
	if command.verb != .Read || command.primary != spec.operation_right(id) ||
	   !spec.routable(id) || spec.get(id).effect != .Read {return .Invalid}
	shape := spec.validate(id, command.operands)
	if shape != .Valid && shape != .Extended {return .Invalid}
	if shape == .Valid {return init_operation(op, env, command, a)}
	// Nested projection is checked above. The legacy binder sees its exact
	// route/operand/target coordinates with a harmless temporary flat selector.
	binding_command := command
	binding_command.operands.projection = {}
	binding_command.operands.select_fields = {fields = {0 = "id"}, count = 1}
	category := init_operation(op, env, binding_command, a)
	if category == .Complete {op.command = command}
	return category
}

// Collection supplies the exact grant and target for each request. Its own
// invocation composer owns checking all related rights before the first read.
// This entrance binds a foreground reader command with no local capabilities.
reader_read :: proc(env: ^Environment, command: Command, budget: ^Reader_Budget,
                     a: mem.Allocator) -> (Read_Report, soc.Category) {
	return reader_read_for(env, command, budget, a, .Ordinary)
}

@(private)
reader_collection_owner :: proc(env: ^Environment, command: Command, budget: ^Reader_Budget,
                                  a: mem.Allocator) -> (Read_Report, soc.Category) {
	return reader_read_for(env, command, budget, a, .Collection_Owner)
}

@(private)
reader_read_for :: proc(env: ^Environment, command: Command, budget: ^Reader_Budget,
                        a: mem.Allocator, purpose: Reader_Purpose) -> (Read_Report, soc.Category) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	if category := reader_init(&op, env, command, mem.dynamic_arena_allocator(&scratch)); category != .Complete {
		return {}, category
	}
	return read_one_for(&op, budget, a, "", spec.MAX_CURSOR_BYTES, purpose)
}

// The collection lane checks its checkpoint, owner and ordered related
// grants before calling this dedicated history route. Supplying a history
// cursor and the ordinary nextToken operand together is rejected.
reader_collection_page :: proc(env: ^Environment, command: Command, history: string,
                                budget: ^Reader_Budget, a: mem.Allocator) -> (Read_Report, soc.Category) {
	if command.id != .search_posts || (history != "" && !spec.clean(history, soc.MAX_CONTINUATION)) {
		return {}, .Invalid
	}
	o := command.operands
	if spec.value(&o, "nextToken") != nil {return {}, .Invalid}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	if category := reader_init(&op, env, command, mem.dynamic_arena_allocator(&scratch)); category != .Complete {
		return {}, category
	}
	return read_one(&op, budget, a, history, soc.MAX_CONTINUATION)
}

@(private)
reader_publish_live :: proc(op: ^Operation) -> bool {
	ctx := effects_context(op)
	return !transport.cancelled(ctx.cancel) && time.tick_diff(time.tick_now(), ctx.deadline) > 0 &&
		live(op) && authorize(op, {point = .Publish, purpose = .Read, access = op.main_access})
}

@(private)
reader_output :: proc(op: ^Operation, report: Read_Report, out: []u8, pretty: bool) -> (int, bool) {
	o := &op.command.operands
	buf := buffer_start(len(out), op.allocator)
	if len(o.projection.fields) != 0 {
		includes := Reader_Includes{raw = report.includes, memory = op.memory_users}
		if !reader_project_tree(&buf, o, report.data, report.meta, report.rows, report.errors, &includes, len(report.rows)) {
			return 0, false
		}
	} else {
		selection := o.select_fields.fields[:o.select_fields.count]
		if o.id == .account_me {
			if !project_item(&buf, report.data, report.includes, selection, true) {return 0, false}
		} else {
			put(&buf, "{\"posts\":[")
			for row, i in report.rows {
				if i > 0 {put(&buf, ",")}
				merged := Reader_Includes{raw = report.includes, memory = op.memory_users}
				if !project_item(&buf, row, report.includes, selection, false, &merged) {return 0, false}
			}
			put(&buf, "],\"pageInfo\":")
			page_info(&buf, report.meta, len(report.rows))
			put(&buf, ",\"complete\":")
			write_value(&buf, !report.partial)
			put(&buf, "}")
		}
	}
	text, rendered := reader_render(&buf, pretty, len(out), op.allocator)
	if !rendered || !reader_publish_live(op) {return 0, false}
	return copy(out, text), true
}

reader_execute :: proc(env: ^Environment, command: Command, mode: Reader_Failure_Mode,
                        out: []u8, a: mem.Allocator, pretty: bool = false) -> (int, soc.Outcome) {
	if len(out) < 512 || (mode != .Fail && mode != .Output) {return 2, {category = .Invalid}}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	if category := reader_init(&op, env, command, mem.dynamic_arena_allocator(&scratch)); category != .Complete {
		return exit_code(category), {category = category}
	}
	ctx := effects_context(&op)
	deadline := time.tick_add(time.tick_now(), time.Duration(command.operands.timeout_ms) * time.Millisecond)
	if time.tick_diff(ctx.deadline, deadline) < 0 {
		// Use a borrowed environment copy so the cap applies to every read.
		ctx.deadline = deadline
	}
	bounded := env^
	bounded.effects.deadline = ctx.deadline
	op.env = &bounded
	if command.id == .following_timeline {
		code, result := timeline_run(&op, &ctx, out, pretty)
		if !invocation_close_resources(&op) {return 1, {category = .Unsent}}
		return code, result
	}
	budget := Reader_Budget{1, u64(spec.MAX_JSON_BYTES)}
	report, category := read_one(&op, &budget, op.allocator)
	if report.provider_failure {
		if mode != .Output {
			return 1, {category = .Partial}
		}
		buf := buffer_start(len(out), op.allocator)
		put(&buf, "{\"data\":null,\"providerFailure\":{\"kind\":\"provider_error\"},\"usage\":{\"requests\":")
		write_value(&buf, u64(report.usage.requests))
		put(&buf, ",\"responseBytes\":")
		write_value(&buf, report.usage.response_bytes)
		put(&buf, "},\"retry\":{\"attempts\":1,\"retries\":0")
		if seconds, present := report.retry_after_seconds.?; present {
			put(&buf, ",\"retryAfterSeconds\":")
			write_value(&buf, seconds)
		}
		put(&buf, "}}")
		text, rendered := reader_render(&buf, pretty, len(out), op.allocator)
		if !rendered {return 1, {category = .Partial}}
		if !reader_publish_live(&op) {return 2, {category = .Denied}}
		return 0, {category = .Complete, written = copy(out, text)}
	}
	if category != .Complete && !report.partial {return exit_code(category), {category = category}}
	n, ok := reader_output(&op, report, out, pretty)
	if !ok {return 1, {category = .Partial}}
	if !invocation_close_resources(&op) {return 1, {category = .Unsent}}
	return exit_code(category), {category = category, written = n}
}
