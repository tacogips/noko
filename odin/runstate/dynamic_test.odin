#+test
package runstate

// This package may not import the plan compiler that lowers itemsFrom, so a
// compiled static fan-out is relabelled the way flowplan/local lowers it.

import "core:crypto/sha2"
import "core:strings"
import "core:testing"
import fc "../flowcore"

@(private = "file")
Run :: struct {
	plan:          ^fc.Plan,
	header:        Header,
	head, scratch: ^Workspace,
	now:           u64,
}

// seed (literal) -> fan-out of "each" -> "end". text is the literal as written
// inside the plan's JSON string. The pointer is "": the whole result.
@(private = "file")
dynamic_plan :: proc(text: string) -> ^fc.Plan {
	source := strings.concatenate({`{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"`, text,
		`"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a","b"],"concurrency":2}}}]}`}, context.temp_allocator)
	plan, code := fc.plan_compile(transmute([]u8)source, context.allocator)
	if code != .None {return nil}
	lower_dynamic(plan, 0, 1)
	return plan
}

@(private = "file")
lower_dynamic :: proc(plan: ^fc.Plan, source, worker: int) {
	plan.steps[source].n_items = 0
	plan.steps[source].dynamic_source = true
	plan.steps[source].items_from = {}
	plan.steps[worker].dynamic_worker = true
	plan.dynamics, plan.versioned = 1, 1
}

@(private = "file")
run_open :: proc(t: ^testing.T, plan: ^fc.Plan) -> (r: Run, ok: bool) {
	if !testing.expect(t, plan != nil) {return}
	r.plan = plan
	r.head, r.scratch = new(Workspace), new(Workspace)
	r.header = Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}, limit = 32, deadline_ms = 100000,
		commands = true, dynamic_items = true}
	return r, testing.expect(t, create(r.head, plan, r.header))
}

@(private = "file")
run_close :: proc(r: ^Run) {
	free(r.head)
	free(r.scratch)
	fc.plan_release(&r.plan)
}

@(private = "file")
step :: proc(t: ^testing.T, r: ^Run, command: Command, loc := #caller_location) -> (record: Record) {
	r.now += 1
	d := prepare(r.head, r.plan, r.header.identity, r.head.revision, {now_ms = r.now}, command, r.scratch)
	testing.expect_value(t, d.status, Status.Prepared, loc = loc)
	if d.status == .Prepared {r.head, r.scratch = r.scratch, r.head}
	return d.record
}

// Reserves and dispatches the next piece of work.
@(private = "file")
start :: proc(t: ^testing.T, r: ^Run, loc := #caller_location) -> Key {
	record := step(t, r, {event = {op = .Reserve}}, loc)
	step(t, r, {event = {op = .Dispatch, key = record.issued[0]}}, loc)
	return record.issued[0]
}

@(private = "file")
succeed :: proc(t: ^testing.T, r: ^Run, key: Key, payload := "", loc := #caller_location) -> Record {
	return step(t, r, {event = {op = .Complete, key = key, outcome = .Success}, payload = transmute([]u8)payload}, loc)
}

@(private = "file")
sha_of :: proc(text: string) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	sha2.final(&ctx, out[:])
	return
}

@(test)
the_join_is_in_item_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r, ok := run_open(t, dynamic_plan(`[\"r0\",\"r1\",\"r2\"]`))
	if !ok {return}
	defer run_close(&r)
	record := succeed(t, &r, start(t, &r))
	testing.expect(t, record.has_route && record.route.n == 3 && record.route.c == 2)
	first, second := start(t, &r), start(t, &r)
	_, input, found := reservation_input(r.head, r.plan, first)
	testing.expect(t, !found && input == "") // dispatched: no reservation left
	// Item 1 first, then item 2, item 0 last.
	succeed(t, &r, second)
	third := step(t, &r, {event = {op = .Reserve}}).issued[0]
	kind, text, live := reservation_input(r.head, r.plan, third)
	testing.expect(t, live && kind == .Pass)
	testing.expect_value(t, text, "r2")
	step(t, &r, {event = {op = .Dispatch, key = third}})
	succeed(t, &r, third)
	succeed(t, &r, first)
	testing.expect_value(t, string(input_view(r.head)), `["r0","r1","r2"]`)
	join := step(t, &r, {event = {op = .Reserve}}).issued[0]
	testing.expect(t, join.ticket.step == 2 && join.ticket.wave == 0 && join.ticket.serial == 5)
}

@(test)
bad_items_fail_the_source :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r, ok := run_open(t, dynamic_plan(`{}`))
	if !ok {return}
	defer run_close(&r)
	key := start(t, &r)
	before := new(Workspace)
	defer free(before)
	before^ = r.head^
	record := succeed(t, &r, key)
	testing.expect_value(t, record.event.outcome, Outcome.Failed)
	testing.expect(t, !record.has_route && record.issued_count == 0 && record.closed_count == 1)
	testing.expect(t, record.closed[0].disposition == .Failure && record.closed[0].output == Ref{})
	testing.expect_value(t, record.terminal.cause, Cause.Failed)
	testing.expect_value(t, items_refusal(r.head), fc.Items_Refusal.Type)
	// The record replays to itself from the head before it.
	testing.expect(t, apply_record(before, r.plan, record, nil, r.scratch))

	// Proposed again as a failure, it names the reason in its evidence.
	WANT :: `{"status":"failed","op":"fanout","reason":"items_type"}`
	named := prepare(before, r.plan, r.header.identity, before.revision, {now_ms = record.now_ms},
		{event = {op = .Complete, key = key, outcome = .Failed}, payload = transmute([]u8)string(WANT)}, r.scratch)
	testing.expect_value(t, named.status, Status.Prepared)
	testing.expect_value(t, named.record.closed[0].output.size, u32(len(WANT)))
	testing.expect_value(t, named.record.closed[0].output.hash, sha_of(WANT))
	ref, needed, shaped := record_payload(r.plan, r.header, named.record)
	testing.expect(t, shaped && needed && ref == named.record.closed[0].output)
}

@(test)
the_join_limit_is_exact :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Eight results of 4096 control bytes join to 196,633 bytes: two brackets,
	// eight times 6 * 4096 + 2, and seven commas.
	big := strings.repeat("\x01", 4096, context.temp_allocator)
	for count in ([?]int{8, 9}) {
		items := `[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\"]` if count == 8 else `[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\",\"i\"]`
		plan := dynamic_plan(items)
		if plan != nil {plan.nodes[plan.steps[1].node].kind = .Agent}
		r, ok := run_open(t, plan)
		if !ok {return}
		defer run_close(&r)
		succeed(t, &r, start(t, &r))
		for _ in 0 ..< 8 {
			succeed(t, &r, start(t, &r), big)
		}
		if count == 8 {
			testing.expect_value(t, len(input_view(r.head)), 196633)
			continue
		}
		record := succeed(t, &r, start(t, &r), "x")
		testing.expect_value(t, record.event.outcome, Outcome.Failed)
		testing.expect_value(t, items_refusal(r.head), fc.Items_Refusal.Join_Size)
		testing.expect(t, record.closed[0].output == Ref{} && record.terminal.cause == .Failed)
	}
}

@(test)
a_pass_source_keeps_its_result_hash :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"[\"x\\ty\",\"z\"]"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"list","nodeId":"copy"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"list"}},{"fromStepId":"list","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a"],"concurrency":1}}}]}`
	plan, code := fc.plan_compile(transmute([]u8)string(SOURCE), context.allocator)
	if !testing.expect_value(t, code, fc.Code.None) {return}
	lower_dynamic(plan, 1, 2)
	r, ok := run_open(t, plan)
	if !ok {return}
	defer run_close(&r)
	succeed(t, &r, start(t, &r))
	source := start(t, &r)
	record := succeed(t, &r, source)
	// The pass result is the stored bytes before any item was decoded in place.
	testing.expect_value(t, record.closed[0].output.hash, sha_of(`["x\ty","z"]`))
	testing.expect_value(t, record.route.n, u32(2))
	worker := step(t, &r, {event = {op = .Reserve}}).issued[0]
	_, input, live := reservation_input(r.head, r.plan, worker)
	testing.expect(t, live)
	testing.expect_value(t, input, "x\ty")
}

@(test)
the_dynamic_flag_follows_the_plan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fixed, code := fc.plan_compile(transmute([]u8)string(`{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`), context.allocator)
	if !testing.expect_value(t, code, fc.Code.None) {return}
	defer fc.plan_release(&fixed)
	fixed.versioned = 1
	fanned := dynamic_plan(`[]`)
	if !testing.expect(t, fanned != nil) {return}
	defer fc.plan_release(&fanned)
	s := new(Workspace)
	defer free(s)
	header := Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 1000, commands = true}
	testing.expect(t, create(s, fixed, header))
	testing.expect(t, !create(s, fanned, header))
	header.dynamic_items = true
	testing.expect(t, !create(s, fixed, header))
	testing.expect(t, create(s, fanned, header))
	header.commands = false
	testing.expect(t, !header_valid(header))
}
