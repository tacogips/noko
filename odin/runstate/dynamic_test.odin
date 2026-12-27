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

@(private = "file")
dependency_plan :: proc(text: string, policy := fc.Failure_Policy.Fail_Fast, concurrency := u32(2), retry := false, id_from := "/id", parents_from := "/deps") -> ^fc.Plan {
	p := dynamic_plan(text)
	if p == nil {return nil}
	// Point at the already owned strings in the local plan's pool.
	for pointer, i in ([2]string{id_from, parents_from}) {
		at := p.pool_len
		if len(pointer) > len(p.pool) - at {fc.plan_release(&p); return nil}
		copy(p.pool[at:], pointer)
		p.pool_len += len(pointer)
		if i == 0 {p.steps[0].branch_id_from = {u32(at), u32(len(pointer))}}
		else {p.steps[0].depends_on_from = {u32(at), u32(len(pointer))}}
	}
	p.steps[0].dependencies, p.steps[0].failure_policy, p.steps[0].conc = true, policy, concurrency
	if retry {
		p.steps[0].retry_failed = true
		p.nodes[p.steps[1].node].kind, p.nodes[p.steps[1].node].repeatable = .Command, true
		// Preserve the join as a pass; the test plan shared the worker node.
		p.nodes[p.n_nodes] = {kind = .Pass}
		p.steps[2].node = u32(p.n_nodes)
		p.n_nodes += 1
	}
	return p
}

@(test)
dependency_ready_order_requires_accepted_parents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `[{\"id\":\"d\",\"deps\":[\"b\",\"c\"]},{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"c\",\"deps\":[]},{\"id\":\"a\",\"deps\":[]}]`
	r, ok := run_open(t, dependency_plan(SOURCE))
	if !ok {return}
	defer run_close(&r)
	src := start(t, &r)
	succeed(t, &r, src)
	r.scratch.scheduler = r.head.scheduler
	probe, issued := fc.sched_issue(&r.scratch.scheduler)
	if !testing.expect(t, issued && probe.item == 2, "dependency early issue") {return}
	c := start(t, &r)
	if !testing.expect(t, c.ticket.item == 2, "dependency early issue") {return}
	a := start(t, &r)
	if !testing.expect(t, a.ticket.item == 3, "dependency early issue") {return}
	succeed(t, &r, a)
	b := step(t, &r, {event = {op = .Reserve}}).issued[0]
	testing.expect_value(t, b.ticket.item, u32(1))
	raw := Command{event = {op = .Complete, key = b, outcome = .Success}}
	testing.expect_value(t, prepare(r.head, r.plan, r.header.identity, r.head.revision, {now_ms = r.now}, raw, r.scratch).status, Status.Stale)
	step(t, &r, {event = {op = .Dispatch, key = b}})
	succeed(t, &r, b)
	idle := prepare(r.head, r.plan, r.header.identity, r.head.revision, {now_ms = r.now}, {event = {op = .Reserve}}, r.scratch)
	testing.expect_value(t, idle.status, Status.Idle)
	succeed(t, &r, c)
	d := start(t, &r)
	testing.expect_value(t, d.ticket.item, u32(0))
	succeed(t, &r, d)
	refs := [4]string{`{"id":"d","deps":["b","c"]}`, `{"id":"b","deps":["a"]}`, `{"id":"c","deps":[]}`, `{"id":"a","deps":[]}`}
	testing.expect_value(t, string(input_view(r.head)), `["{\"id\":\"d\",\"deps\":[\"b\",\"c\"]}","{\"id\":\"b\",\"deps\":[\"a\"]}","{\"id\":\"c\",\"deps\":[]}","{\"id\":\"a\",\"deps\":[]}"]`)
	testing.expect_value(t, r.head.scheduler.joins, u32(1))
	succeed(t, &r, start(t, &r))
	for _, i in refs {
		out, found := branch_outcome(r.head, src.ticket, u32(i))
		testing.expect(t, found && out.status == .Completed)
	}
}

@(test)
dependency_failure_policies_settle_only_eligible_branches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `[{\"id\":\"a\",\"deps\":[]},{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"c\",\"deps\":[]}]`
	for policy in fc.Failure_Policy {
		r, ok := run_open(t, dependency_plan(SOURCE, policy, 1))
		if !ok {return}
		defer run_close(&r)
		src := start(t, &r)
		succeed(t, &r, src)
		a := start(t, &r)
		step(t, &r, {event = {op = .Complete, key = a, outcome = .Failed}})
		if policy != .Fail_Fast {
			c := start(t, &r)
			testing.expect_value(t, c.ticket.item, u32(2))
			succeed(t, &r, c)
		}
		if policy == .Collect_Partial {
			testing.expect_value(t, string(input_view(r.head)),
				`{"branches":[{"index":2,"branchId":"c","result":"{\"id\":\"c\",\"deps\":[]}"}],"failedBranches":[{"index":0,"branchId":"a","status":"failed","blockedBy":[]},{"index":1,"branchId":"b","status":"skipped","blockedBy":["a"]}]}`)
			testing.expect_value(t, r.head.scheduler.joins, u32(1))
			succeed(t, &r, start(t, &r))
		} else {
			testing.expect_value(t, r.head.terminal.cause, Cause.Failed)
			testing.expect_value(t, r.head.scheduler.joins, u32(0))
		}
		b, found := branch_outcome(r.head, src.ticket, 1)
		testing.expect(t, found && b.status == .Skipped && b.blocked_count == 1 && b.blocked_by[0] == "a")
		c, known := branch_outcome(r.head, src.ticket, 2)
		testing.expect(t, known && c.status == (.Cancelled if policy == .Fail_Fast else .Completed))
		losses: [fc.MAX_DYNAMIC_ITEMS]string
		n, projected := failed_branches(r.head, src.ticket, &losses)
		testing.expect(t, projected && n == 2 && losses[0] == "a" && losses[1] == "b")
	}
}

@(test)
dependency_retry_requires_committed_normal_exit_and_fresh_ticket :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `[{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"a\",\"deps\":[]}]`
	REPORT :: `{"status":"exited","code":7,"stdoutBytes":0,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":""}`
	for scenario in 0 ..< 7 {
		r, ok := run_open(t, dependency_plan(SOURCE, .Collect_All, 2, true))
		if !ok {return}
		defer run_close(&r)
		if scenario == 1 {
			r.header.limit = 4
			if !testing.expect(t, create(r.head, r.plan, r.header)) {return}
		}
		src := start(t, &r)
		succeed(t, &r, src)
		a := start(t, &r)
		succeed(t, &r, a, "a")
		b := start(t, &r)
		old := Command{event = {op = .Complete, key = b, outcome = .Success}, payload = transmute([]u8)string("old")}
		if scenario == 3 {
			testing.expect(t, !can_repeat(r.head, r.plan))
			record := step(t, &r, {event = {op = .Recover}})
			testing.expect_value(t, record.terminal.cause, Cause.Ambiguous)
			testing.expect(t, record.terminal.uncertain_count == 1 && record.terminal.uncertain[0] == b)
			continue
		}
		payload := REPORT
		switch scenario {
		case 2: payload = ""
		case 5: payload = `{"status":"exited","code":0,"stdoutBytes":30,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"\"status\":\"exited\",\"code\":7"}`
		case 6: payload = `{"status":"timed_out","timeoutMs":1,"stdoutBytes":0,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":""}`
		}
		failure := Command{event = {op = .Complete, key = b, outcome = .Failed}, payload = transmute([]u8)payload}
		before := r.head
		record := step(t, &r, failure)
		testing.expect(t, apply_record(before, r.plan, record, failure.payload, r.head))
		if scenario == 0 || scenario == 4 {
			retry := start(t, &r)
			testing.expect(t, retry.ticket.item == b.ticket.item && retry.ticket.wave == b.ticket.wave &&
				retry.ticket.serial == b.ticket.serial + 1 && retry.attempt > b.attempt)
			testing.expect_value(t, prepare(r.head, r.plan, r.header.identity, r.head.revision, {now_ms = r.now}, old, r.scratch).status, Status.Stale)
			if scenario == 0 {
				accepted_record := succeed(t, &r, retry, "b")
				for orphan in ([2]bool{false, true}) {
					forged := accepted_record
					forged.expected, forged.revision = r.head.revision, r.head.revision+1
					if orphan {
						forged.event.key.ticket.serial += 1
						forged.event.key.attempt += 1
						forged.closed[0].ticket = forged.event.key.ticket
						forged.closed[0].attempt = forged.event.key.attempt
					}
					forged.closed[0].revision = forged.revision
					revision := head_revision(r.head)
					testing.expect(t, !apply_record(r.head, r.plan, forged, transmute([]u8)string("b"), r.scratch))
					testing.expect(t, head_revision(r.head) == revision && r.scratch.revision == 0)
				}
				testing.expect_value(t, string(input_view(r.head)), `["b","a"]`)
				accepted, found := branch_outcome(r.head, src.ticket, 0)
				testing.expect(t, found && accepted.status == .Completed)
				prior, closed := receipt(r.head, b.ticket)
				testing.expect(t, closed && prior.disposition == .Failure && prior.output.hash == sha_of(REPORT))
				continue
			}
			failure.event.key = retry
			step(t, &r, failure)
		}
		testing.expect_value(t, r.head.terminal.cause, Cause.Timeout if scenario == 6 else Cause.Failed)
	}
}

@(test)
dependency_invalid_sources_issue_no_workers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]struct{source: string, refusal: fc.Items_Refusal}{
		{`[{\"id\":\"ok\",\"deps\":[]},{\"id\":\"last\",\"deps\":[\"missing\"]}]`, .Dependency_Parents},
		{`[{\"id\":\"ok\",\"deps\":[]},{\"id\":\"last\",\"deps\":[\"last\"]}]`, .Dependency_Parents},
		{`[{\"id\":\"ok\",\"deps\":[]},{\"id\":\"a\",\"deps\":[\"b\"]},{\"id\":\"b\",\"deps\":[\"a\"]}]`, .Dependency_Cycle},
	}
	for row in cases {
		r, ok := run_open(t, dependency_plan(row.source))
		if !ok {return}
		defer run_close(&r)
		src := start(t, &r)
		record := succeed(t, &r, src)
		testing.expect(t, record.terminal.cause == .Failed && record.issued_count == 0 &&
			r.head.scheduler.used == 1 && len(active_view(r.head)) == 0)
		testing.expect_value(t, items_refusal(r.head), row.refusal)
	}
}

@(test)
dependency_budget_reserves_every_item_and_the_empty_join :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for count in ([?]int{0, 1, 254, 255}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for i in 0 ..< count {
			if i != 0 {strings.write_byte(&b, ',')}
			strings.write_string(&b, `[\"`)
			strings.write_u64(&b, u64(i))
			strings.write_string(&b, `\",[]]`)
		}
		strings.write_byte(&b, ']')
		for short in ([2]bool{false, true}) {
			r, ok := run_open(t, dependency_plan(strings.to_string(b), id_from = "/0", parents_from = "/1"))
			if !ok {return}
			defer run_close(&r)
			r.header.limit = u32(min(fc.MAX_BUDGET, count + 2 - int(short)))
			if !testing.expect(t, create(r.head, r.plan, r.header)) {return}
			src := start(t, &r)
			record := succeed(t, &r, src)
			if count == 255 {
				testing.expect(t, record.terminal.cause == .Failed && items_refusal(r.head) == .Count)
			} else if short {
				testing.expect_value(t, record.terminal.cause, Cause.Step_Limit)
			} else {
				opened, present := dependency_count(r.head, src.ticket)
				testing.expect(t, present && opened == count)
				for i in 0 ..< count {
					worker := start(t, &r)
					testing.expect_value(t, worker.ticket.item, u32(i))
					succeed(t, &r, worker)
				}
				succeed(t, &r, start(t, &r))
				testing.expect_value(t, r.head.terminal.cause, Cause.Succeeded)
			}
		}
	}
}

@(test)
dependency_failure_with_a_live_sibling_retains_its_dispatch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `[{\"id\":\"a\",\"deps\":[]},{\"id\":\"b\",\"deps\":[\"a\"]},{\"id\":\"c\",\"deps\":[]},{\"id\":\"d\",\"deps\":[\"b\"]}]`
	r, ok := run_open(t, dependency_plan(SOURCE))
	if !ok {return}
	defer run_close(&r)
	src := start(t, &r)
	succeed(t, &r, src)
	a, c := start(t, &r), start(t, &r)
	record := step(t, &r, {event = {op = .Complete, key = a, outcome = .Failed}})
	testing.expect(t, record.terminal.uncertain_count == 1 && record.terminal.uncertain[0] == c)
	sibling, found := receipt(r.head, c.ticket)
	testing.expect(t, found && sibling.disposition == .Uncertain)
	row, known := branch_outcome(r.head, src.ticket, 2)
	testing.expect(t, known && row.status == .Cancelled)
	row, known = branch_outcome(r.head, src.ticket, 3)
	testing.expect(t, known && row.status == .Skipped && row.blocked_count == 1 && row.blocked_by[0] == "b")
}

@(test)
partial_dependency_join_keeps_every_blocked_parent_with_no_successes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SOURCE :: `[{\"id\":\"a\",\"deps\":[]},{\"id\":\"b\",\"deps\":[]},{\"id\":\"c\",\"deps\":[\"b\",\"a\"]}]`
	r, ok := run_open(t, dependency_plan(SOURCE, .Collect_Partial))
	if !ok {return}
	defer run_close(&r)
	src := start(t, &r)
	succeed(t, &r, src)
	a, b := start(t, &r), start(t, &r)
	step(t, &r, {event = {op = .Complete, key = b, outcome = .Failed}})
	skipped, known := branch_outcome(r.head, src.ticket, 2)
	testing.expect(t, known && skipped.status == .Skipped && skipped.blocked_count == 1 && skipped.blocked_by[0] == "b")
	step(t, &r, {event = {op = .Complete, key = a, outcome = .Failed}})
	skipped, known = branch_outcome(r.head, src.ticket, 2)
	testing.expect(t, known && skipped.status == .Skipped && skipped.blocked_count == 2 &&
		skipped.blocked_by[0] == "a" && skipped.blocked_by[1] == "b")
	testing.expect_value(t, string(input_view(r.head)),
		`{"branches":[],"failedBranches":[{"index":0,"branchId":"a","status":"failed","blockedBy":[]},{"index":1,"branchId":"b","status":"failed","blockedBy":[]},{"index":2,"branchId":"c","status":"skipped","blockedBy":["a","b"]}]}`)
	succeed(t, &r, start(t, &r))
	testing.expect_value(t, r.head.terminal.cause, Cause.Succeeded)
	testing.expect_value(t, r.head.scheduler.joins, u32(1))
}
