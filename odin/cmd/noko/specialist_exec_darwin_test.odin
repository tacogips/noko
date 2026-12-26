#+test
#+build darwin
package main

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:testing"
import "../../flowrun"
import host "../../specialisthost"

@(private = "file")
QUEUED_WORKFLOW := `{"format":"noko-local-v1","id":"t","entryStepId":"only","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"only","nodeId":"n"}],"transitions":[]}`

// Compiles a real plan per call with the test's tracking allocator, so that a
// lost or twice released plan fails the run.
@(private = "file")
Queue_Fake :: struct {
	calls:   int,
	refuse:  string, // the id that is refused
	fail:    string, // the id whose preflight fails
	backing: mem.Allocator,
}

@(private = "file")
queue_preflight :: proc(ctx: rawptr, dispatch_id: string) -> (prepared: Spec_Prepared, reason: string, fatal: bool) {
	fake := (^Queue_Fake)(ctx)
	fake.calls += 1
	if dispatch_id == fake.refuse {return {}, "workflow selection failed", false}
	if dispatch_id == fake.fail {return {}, "state store failed", true}
	document := transmute([]u8)QUEUED_WORKFLOW
	plan, code := flowrun.plan_compile(document, fake.backing)
	if code != .None {return {}, "compile failed", true}
	prepared.plan = plan
	return
}

// Grants `left` allocations and refuses the rest.
@(private = "file")
Queue_Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
queue_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := (^Queue_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 {return nil, .Out_Of_Memory}
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
release_work :: proc(work: ^[dynamic]Spec_Work) {
	for &item in work {flowrun.plan_release(&item.prepared.plan)}
	delete(work^)
}

@(private = "file")
QUEUED_IDS := [?]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"}

@(test)
queued_work_storage_failures_lose_no_plan_and_run_nothing :: proc(t: ^testing.T) {
	// No storage at all: nothing is compiled.
	// One grant is the room for every plan: each compiled plan is in the list.
	for granted in 0 ..= 1 {
		budget := Queue_Budget{context.allocator, granted}
		fake := Queue_Fake{backing = context.allocator}
		work := make([dynamic]Spec_Work, mem.Allocator{queue_budget_proc, &budget})
		defer release_work(&work)
		reason, fatal := spec_collect(QUEUED_IDS[:], &work, true, &fake, queue_preflight)
		testing.expect_value(t, reason, "out of memory" if granted == 0 else "")
		testing.expect(t, fatal == (granted == 0), "an incomplete preflight looked complete")
		testing.expect_value(t, len(work), len(QUEUED_IDS) * granted)
		testing.expect_value(t, fake.calls, len(work))
		testing.expect_value(t, budget.left, 0)
	}
}

@(test)
queued_work_refusals_are_skipped_only_on_request :: proc(t: ^testing.T) {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	// Runs after the releases below.
	defer {
		testing.expect_value(t, len(tracking.allocation_map), 0)
		mem.tracking_allocator_destroy(&tracking)
	}
	fake := Queue_Fake{refuse = "b", backing = mem.tracking_allocator(&tracking)}
	work: [dynamic]Spec_Work
	defer release_work(&work)
	reason, fatal := spec_collect(QUEUED_IDS[:], &work, true, &fake, queue_preflight)
	testing.expect_value(t, reason, "workflow selection failed")
	testing.expect(t, !fatal)
	testing.expect_value(t, len(work), len(QUEUED_IDS) - 1)
	testing.expect_value(t, fake.calls, len(QUEUED_IDS))

	testing.expect(t, len(tracking.allocation_map) > 0, "the list owns no plan")
	strict := Queue_Fake{refuse = "b", backing = mem.tracking_allocator(&tracking)}
	partial: [dynamic]Spec_Work
	defer release_work(&partial)
	reason, fatal = spec_collect(QUEUED_IDS[:], &partial, false, &strict, queue_preflight)
	testing.expect_value(t, reason, "workflow selection failed")
	testing.expect(t, !fatal)
	testing.expect_value(t, len(partial), 1)
	testing.expect_value(t, strict.calls, 2)
}

// Fails exactly the allocation or growth number `at`, then grants again.
@(private = "file")
Once_Fault :: struct {
	backing:  mem.Allocator,
	at:       int,
	seen:     int,
	hits:     int,
}

@(private = "file")
once_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := (^Once_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fault.seen += 1
		if fault.seen - 1 == fault.at {
			fault.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
once_fault :: proc(fault: ^Once_Fault) -> mem.Allocator {
	return {once_fault_proc, fault}
}

// A store in memory for two mock events. Event n is "e<n+1>" with cursor
// "c<n+1>", dispatch "d<n+1>" and outbox row "o<n+1>".
@(private = "file")
Pass_World :: struct {
	queued:     [2]bool,
	executions: [2]int,
	delivered:  [2]bool,
	cursor:     int, // events the durable cursor has passed
}

@(private = "file")
EVENT_IDS := [2]string{"e1", "e2"}
@(private = "file")
DISPATCH_IDS := [2]string{"d1", "d2"}
@(private = "file")
OUTBOX_IDS := [2]string{"o1", "o2"}

@(private = "file")
world_index :: proc(names: []string, name: string) -> int {
	for candidate, index in names {
		if candidate == name {return index}
	}
	return -1
}

@(private = "file")
world_effects :: proc(world: ^Pass_World) -> Spec_Effects {
	return {
		ctx = world,
		renew = proc(ctx: rawptr) -> bool {return true},
		ingest = proc(ctx: rawptr, event: ^Spec_Event, cursor_key: string) -> (created: bool, reason: string) {
			world := (^Pass_World)(ctx)
			index := world_index(EVENT_IDS[:], event.id)
			created = !world.queued[index]
			world.queued[index] = true
			world.cursor = index + 1
			return
		},
		pick = proc(ctx: rawptr, event: ^Spec_Event) -> (dispatch_id: string, eligible: bool, reason: string) {
			world := (^Pass_World)(ctx)
			index := world_index(EVENT_IDS[:], event.id)
			if !world.queued[index] {return}
			return DISPATCH_IDS[index], world.executions[index] == 0, ""
		},
		execute = proc(ctx: rawptr, dispatch_id: string, prepared: ^Spec_Prepared) -> (reason: string) {
			world := (^Pass_World)(ctx)
			world.executions[world_index(DISPATCH_IDS[:], dispatch_id)] += 1
			return
		},
		deliver = proc(ctx: rawptr, task_id: string) -> (delivered: []string, reason: string) {
			world := (^Pass_World)(ctx)
			index := world_index(EVENT_IDS[:], task_id)
			if world.executions[index] == 0 || world.delivered[index] {return}
			world.delivered[index] = true
			return OUTBOX_IDS[index:][:1], ""
		},
	}
}

// lifetime: the event list lives in the test's temporary allocator.
@(private = "file")
world_scenario :: proc(world: ^Pass_World, limit: int) -> Spec_Scenario {
	scenario := Spec_Scenario{limit = limit, first = world.cursor, cursor_key = "k"}
	scenario.events = make([dynamic]Spec_Event, context.temp_allocator)
	append(&scenario.events, Spec_Event{id = "e1", task_id = "e1", cursor = "c1"}, Spec_Event{id = "e2", task_id = "e2", cursor = "c2"})
	if world.cursor > 0 {
		scenario.cursor, scenario.has_cursor = scenario.events[world.cursor - 1].cursor, true
	}
	scenario.count = min(limit, 2 - world.cursor)
	return scenario
}

@(private = "file")
report_in :: proc(accepted, continuations, executed, delivered: mem.Allocator) -> Spec_Report {
	return {
		accepted      = make([dynamic]string, accepted),
		continuations = make([dynamic]string, continuations),
		executed      = make([dynamic]string, executed),
		delivered     = make([dynamic]string, delivered),
	}
}

@(private = "file")
report_delete :: proc(report: ^Spec_Report) {
	delete(report.accepted)
	delete(report.continuations)
	delete(report.executed)
	delete(report.delivered)
}

@(private = "file")
expect_list :: proc(t: ^testing.T, list: []string, expected: ..string, loc := #caller_location) {
	testing.expectf(t, slice.equal(list, expected), "%v is not %v", list, expected, loc = loc)
}

@(test)
mock_pass_keeps_the_limit_when_a_report_list_cannot_grow :: proc(t: ^testing.T) {
	// e1 is queued and the cursor already passed it; e2 is new.
	healthy := Pass_World{queued = {true, false}, cursor = 1}
	{
		report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
		defer report_delete(&report)
		scenario := world_scenario(&healthy, 1)
		testing.expect_value(t, spec_mock_drive(world_effects(&healthy), &scenario, &report), "")
		expect_list(t, report.accepted[:], "e2")
		expect_list(t, report.executed[:], "d1")
		expect_list(t, report.delivered[:], "o1")
		testing.expect_value(t, healthy.executions, [2]int{1, 0})
	}
	// accepted, executed and delivered
	for faulted in 0 ..< 3 {
		world := Pass_World{queued = {true, false}, cursor = 1}
		fault := Once_Fault{backing = context.allocator, at = 0}
		lists := [3]mem.Allocator{context.allocator, context.allocator, context.allocator}
		lists[faulted] = once_fault(&fault)
		{
			report := report_in(lists[0], context.allocator, lists[1], lists[2])
			defer report_delete(&report)
			scenario := world_scenario(&world, 1)
			testing.expect_value(t, spec_mock_drive(world_effects(&world), &scenario, &report), "out of memory")
		}
		testing.expect_value(t, fault.hits, 1)
		testing.expect(t, world.executions[0] + world.executions[1] <= 1, "more than --limit executions")
		// Recovery runs what is left and nothing twice.
		for _ in 0 ..< 2 {
			report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
			defer report_delete(&report)
			scenario := world_scenario(&world, 1)
			testing.expect_value(t, spec_mock_drive(world_effects(&world), &scenario, &report), "")
		}
		testing.expect_value(t, world.executions, [2]int{1, 1})
	}
}

@(test)
queued_and_lane_lists_report_every_id_or_fail :: proc(t: ^testing.T) {
	work := [2]Spec_Work{{dispatch_id = "d1"}, {dispatch_id = "d2"}}
	{
		world: Pass_World
		fault := Once_Fault{backing = context.allocator, at = 0}
		report := report_in(context.allocator, context.allocator, once_fault(&fault), context.allocator)
		defer report_delete(&report)
		reason, stop := spec_queued_drive(world_effects(&world), work[:], &report)
		testing.expect_value(t, reason, "out of memory")
		testing.expect(t, stop, "a lost report id did not stop the pass")
		testing.expect_value(t, fault.hits, 1)
		testing.expect_value(t, world.executions, [2]int{0, 0})
		reason, stop = spec_queued_drive(world_effects(&world), work[:], &report)
		testing.expect(t, reason == "" && !stop, reason)
		expect_list(t, report.executed[:], "d1", "d2")
		testing.expect_value(t, world.executions, [2]int{1, 1})
	}
	accepted, continued, delivered := [1]string{"a"}, [1]string{"c"}, [1]string{"d"}
	// Faults 0..2 hit one list each; 3..5 hit one copied id each.
	for faulted in -1 ..< 6 {
		fault := Once_Fault{backing = context.allocator, at = 0}
		lists := [3]mem.Allocator{context.allocator, context.allocator, context.allocator}
		if faulted >= 0 && faulted < 3 {lists[faulted] = once_fault(&fault)}
		copies := Once_Fault{backing = context.temp_allocator, at = faulted - 3}
		report := report_in(lists[0], lists[1], context.allocator, lists[2])
		defer report_delete(&report)
		complete: bool
		{
			context.temp_allocator = once_fault(&copies)
			complete = spec_lane_report(accepted[:], continued[:], delivered[:], &report)
		}
		testing.expect_value(t, complete, faulted < 0)
		testing.expect_value(t, fault.hits + copies.hits, 0 if faulted < 0 else 1)
		if faulted < 0 {
			expect_list(t, report.accepted[:], "a")
			expect_list(t, report.continuations[:], "c")
			expect_list(t, report.delivered[:], "d")
		}
	}
}

// Ten events force the event list to grow; the second selects a workflow that
// does not exist, which a lost event would carry past the preflight.
@(private = "file")
SCENARIO :: `{"events":[{"id":"e1","taskId":"e1","cursor":"c1"},{"id":"e2","taskId":"e2","cursor":"c2","payload":{"workflow":"no-such"}},{"id":"e3","taskId":"e3","cursor":"c3"},{"id":"e4","taskId":"e4","cursor":"c4"},{"id":"e5","taskId":"e5","cursor":"c5"},{"id":"e6","taskId":"e6","cursor":"c6"},{"id":"e7","taskId":"e7","cursor":"c7"},{"id":"e8","taskId":"e8","cursor":"c8"},{"id":"e9","taskId":"e9","cursor":"c9"},{"id":"e10","taskId":"e10","cursor":"c10"}]}`

@(private = "file")
Decode_Run :: struct {
	at:       int,
	hits:     int,
	hosted:   int,
	decoded:  int,
	reason:   string,
}

@(private = "file")
decode_preflight :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string) {
	run := (^Decode_Run)(ctx)
	fault := Once_Fault{backing = context.temp_allocator, at = run.at}
	scenario: Spec_Scenario
	{
		context.temp_allocator = once_fault(&fault)
		reason = spec_scenario_decode(SCENARIO, "/scenario.json", &scenario)
	}
	run.hits, run.decoded, run.reason = fault.hits, len(scenario.events), reason
	return
}

@(test)
scenario_decode_refuses_every_lost_allocation_before_the_store :: proc(t: ^testing.T) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	hosted := proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> int {
		(^Decode_Run)(ctx).hosted += 1
		return 0
	}
	healthy := Decode_Run{at = -1}
	work: [dynamic]Spec_Work
	testing.expect_value(t, spec_serve_decide(true, &work, &healthy, decode_preflight, hosted), 0)
	testing.expect_value(t, healthy.decoded, 10)
	testing.expect_value(t, healthy.hosted, 1)
	faults := 0
	for at := 0; ; at += 1 {
		run := Decode_Run{at = at}
		code := spec_serve_decide(true, &work, &run, decode_preflight, hosted)
		if run.hits == 0 {break}
		faults += 1
		testing.expect_value(t, run.reason, "out of memory")
		testing.expect_value(t, code, 1)
		testing.expect_value(t, run.hosted, 0)
	}
	testing.expect(t, faults > 10, "the decode was hardly faulted")
}

@(test)
mock_pages_at_limit_one_visit_both_events_in_order :: proc(t: ^testing.T) {
	world: Pass_World
	for page in 0 ..< 2 {
		report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
		defer report_delete(&report)
		scenario := world_scenario(&world, 1)
		testing.expect_value(t, spec_mock_drive(world_effects(&world), &scenario, &report), "")
		expect_list(t, report.accepted[:], EVENT_IDS[page])
		expect_list(t, report.executed[:], DISPATCH_IDS[page])
		expect_list(t, report.delivered[:], OUTBOX_IDS[page])
	}
}

@(private = "file")
Strict_Run :: struct {
	fake:       Queue_Fake,
	budget:     Queue_Budget,
	dispatches: int,
}

@(private = "file")
strict_preflight :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string) {
	run := (^Strict_Run)(ctx)
	reason, _ = spec_collect(QUEUED_IDS[:], work, false, &run.fake, queue_preflight)
	return
}

@(private = "file")
strict_hosted :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> int {
	run := (^Strict_Run)(ctx)
	effects := Spec_Effects {
		ctx = run,
		renew = proc(ctx: rawptr) -> bool {return true},
		execute = proc(ctx: rawptr, dispatch_id: string, prepared: ^Spec_Prepared) -> (reason: string) {
			(^Strict_Run)(ctx).dispatches += 1
			return
		},
	}
	report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
	defer report_delete(&report)
	reason, _ := spec_queued_drive(effects, work[:], &report)
	return 0 if reason == "" else 1
}

@(test)
strict_serve_dispatches_nothing_after_an_incomplete_preflight :: proc(t: ^testing.T) {
	Case :: struct {
		granted: int,
		fail:    string,
		calls:   int, // preflights; the last one is the failed one
		code:    int,
	}
	// The one reservation fails, then the ninth preflight after eight plans, then nothing.
	for c in ([3]Case{{0, "", 0, 1}, {1, "i", 9, 1}, {1, "", len(QUEUED_IDS), 0}}) {
		run := Strict_Run{fake = {backing = context.allocator, fail = c.fail}, budget = {context.allocator, c.granted}}
		work := make([dynamic]Spec_Work, mem.Allocator{queue_budget_proc, &run.budget})
		defer delete(work)
		code := spec_serve_decide(true, &work, &run, strict_preflight, strict_hosted)
		// A plan released twice or never fails the tracked run.
		for item in work {testing.expect(t, item.prepared.plan == nil, "a plan was not released")}
		testing.expect_value(t, len(work), 8 if c.fail != "" else c.calls)
		testing.expect_value(t, code, c.code)
		testing.expect_value(t, run.budget.left, 0)
		testing.expect_value(t, run.fake.calls, c.calls)
		testing.expect_value(t, run.dispatches, len(QUEUED_IDS) if c.code == 0 else 0)
	}
}

@(private = "file")
Reply_Record :: struct {
	writes: int,
	text:   [256]u8,
	size:   int,
}

@(private = "file")
record_reply :: proc(text: string) -> int {
	record := (^Reply_Record)(context.user_ptr)
	record.writes += 1
	record.size = copy(record.text[:], text)
	return 0
}

@(test)
serve_reply_is_written_whole_or_not_at_all :: proc(t: ^testing.T) {
	record: Reply_Record
	context.user_ptr = &record
	empty := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
	defer report_delete(&empty)
	full := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
	defer report_delete(&full)
	append(&full.accepted, "a\"1", "b")
	append(&full.executed, "x")
	append(&full.delivered, "d\n")
	reports := [2]^Spec_Report{&empty, &full}
	expected := [2]string {
		`{"acceptedInbound":[],"continuations":[],"deliveries":[],"executed":[],"mode":"durable_supervised_lanes"}` + "\n",
		`{"acceptedInbound":["a\"1","b"],"continuations":[],"deliveries":["d\n"],"executed":["x"],"mode":"durable_supervised_lanes"}` + "\n",
	}
	for report, i in reports {
		record = {}
		testing.expect_value(t, spec_once_reply(report, context.allocator, record_reply), 0)
		testing.expect_value(t, record.writes, 1)
		testing.expect_value(t, string(record.text[:record.size]), expected[i])
		faults := 0
		for at := 0; ; at += 1 {
			fault := Once_Fault{backing = context.allocator, at = at}
			record = {}
			code := spec_once_reply(report, once_fault(&fault), record_reply)
			if fault.hits == 0 {break}
			faults += 1
			testing.expect_value(t, code, 1)
			testing.expect_value(t, record.writes, 0)
		}
		testing.expect(t, faults > i, "the builder was not faulted at a later growth")
	}
}

// Answers one growth of an existing block the way an allocator without resize
// does, once. The runtime then allocates, copies and releases the old block,
// which the arena refuses, so the append that asked drops its value.
@(private = "file")
Growth_Fault :: struct {
	backing:   mem.Allocator,
	procedure: string, // the procedure that grows; "" is any
	skip:      int,
	seen:      int,
	hits:      int,
	old:       rawptr, // lifetime: the backing arena, only compared
	asked:     int,
	stage:     int, // 1 the replacement is due, 2 the release of the old block
	fallbacks: int,
	releases:  int,
}

@(private = "file")
growth_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := (^Growth_Fault)(data)
	grows := (mode == .Resize || mode == .Resize_Non_Zeroed) && old_memory != nil && size > old_size
	if fault.hits == 0 && grows && (fault.procedure == "" || loc.procedure == fault.procedure) {
		fault.seen += 1
		if fault.seen - 1 == fault.skip {
			fault.hits = 1
			fault.old, fault.asked, fault.stage = old_memory, size, 1
			return nil, .Mode_Not_Implemented
		}
	}
	out, err := fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
	switch fault.stage {
	case 1:
		fault.stage = 0
		if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == fault.asked && err == nil {
			fault.fallbacks, fault.stage = 1, 2
		}
	case 2:
		fault.stage = 0
		if mode == .Free && old_memory == fault.old && err == .Mode_Not_Implemented {fault.releases = 1}
	}
	return out, err
}

@(private = "file")
expect_dropped_growth :: proc(t: ^testing.T, fault: Growth_Fault, loc := #caller_location) {
	testing.expect_value(t, fault.hits, 1, loc = loc)
	testing.expect_value(t, fault.fallbacks, 1, loc = loc)
	testing.expect_value(t, fault.releases, 1, loc = loc)
}

// The only workflow that does not exist is on event nine, the one the first
// growth of the item list would drop.
@(private = "file")
NINTH_INVALID :: `{"events":[{"id":"e1","taskId":"e1","cursor":"c1"},{"id":"e2","taskId":"e2","cursor":"c2"},{"id":"e3","taskId":"e3","cursor":"c3"},{"id":"e4","taskId":"e4","cursor":"c4"},{"id":"e5","taskId":"e5","cursor":"c5"},{"id":"e6","taskId":"e6","cursor":"c6"},{"id":"e7","taskId":"e7","cursor":"c7"},{"id":"e8","taskId":"e8","cursor":"c8"},{"id":"e9","taskId":"e9","cursor":"c9","payload":{"workflow":"no-such"}},{"id":"e10","taskId":"e10","cursor":"c10"}]}`

@(private = "file")
Ninth_Run :: struct {
	fault:   Growth_Fault,
	decoded: [16]string, // lifetime: the backing arena
	count:   int,
	reason:  string,
	hosted:  int,
}

// Refuses the missing workflow as the real preflight does, so a decode that
// lost event nine would reach the hosted pass.
@(private = "file")
ninth_preflight :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string) {
	run := (^Ninth_Run)(ctx)
	scenario: Spec_Scenario
	{
		context.temp_allocator = mem.Allocator{growth_fault_proc, &run.fault}
		run.reason = spec_scenario_decode(NINTH_INVALID, "/scenario.json", &scenario)
	}
	if run.reason != "" {return run.reason}
	for event in scenario.events {
		if run.count < len(run.decoded) {run.decoded[run.count] = event.id}
		run.count += 1
		if event.payload != "null" {reason = "workflow selection failed"}
	}
	return
}

@(test)
unsupported_growth_in_the_scenario_refuses_before_the_store :: proc(t: ^testing.T) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	hosted := proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> int {
		(^Ninth_Run)(ctx).hosted += 1
		return 0
	}
	// Healthy first, then the ninth item's growth.
	for faulted in ([2]bool{false, true}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		run := Ninth_Run{fault = {backing = virtual.arena_allocator(&arena), procedure = "json_elements" if faulted else "none"}}
		work: [dynamic]Spec_Work
		testing.expect_value(t, spec_serve_decide(true, &work, &run, ninth_preflight, hosted), 1)
		testing.expect_value(t, run.hosted, 0)
		if faulted {
			expect_dropped_growth(t, run.fault)
			testing.expect_value(t, run.reason, "out of memory")
			testing.expect_value(t, run.count, 0)
		} else {
			testing.expect_value(t, run.reason, "")
			expect_list(t, run.decoded[:run.count], "e1", "e2", "e3", "e4", "e5", "e6", "e7", "e8", "e9", "e10")
		}
	}
}

// Appends unchecked, as the store's listings do. Twelve ids outgrow the first block.
@(private = "file")
unchecked_ids :: proc(ctx: rawptr) -> (ids: [dynamic]string, status: host.Status) {
	ids = make([dynamic]string, context.temp_allocator)
	for id in QUEUED_IDS {append(&ids, id)}
	return ids, .Ok
}

@(private = "file")
listed_preflight :: proc(ctx: rawptr, work: ^[dynamic]Spec_Work) -> (reason: string) {
	run := (^Strict_Run)(ctx)
	latch: Typed_Latch
	ids, unlisted := spec_listed(&latch, nil, unchecked_ids)
	if unlisted != "" {return unlisted}
	reason, _ = spec_collect(ids[:], work, false, &run.fake, queue_preflight)
	return
}

@(test)
unsupported_growth_in_a_store_listing_fails_the_pass :: proc(t: ^testing.T) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)

	// The queued ids: a shortened list dispatches nothing.
	for faulted in ([2]bool{false, true}) {
		fault := Growth_Fault{backing = virtual.arena_allocator(&arena), procedure = "unchecked_ids" if faulted else "none"}
		run := Strict_Run{fake = {backing = context.allocator}}
		work := make([dynamic]Spec_Work)
		defer delete(work)
		code: int
		{
			context.temp_allocator = mem.Allocator{growth_fault_proc, &fault}
			code = spec_serve_decide(true, &work, &run, listed_preflight, strict_hosted)
		}
		testing.expect_value(t, code, 1 if faulted else 0)
		testing.expect_value(t, run.dispatches, 0 if faulted else len(QUEUED_IDS))
		testing.expect_value(t, run.fake.calls, 0 if faulted else len(QUEUED_IDS))
		if faulted {expect_dropped_growth(t, fault)}
	}

	// The delivered ids: the rows are already committed, so the pass fails and
	// nothing is replayed.
	world := Pass_World{queued = {true, false}, cursor = 1}
	effects := world_effects(&world)
	effects.deliver = proc(ctx: rawptr, task_id: string) -> (delivered: []string, reason: string) {
		world := (^Pass_World)(ctx)
		index := world_index(EVENT_IDS[:], task_id)
		if world.executions[index] == 0 || world.delivered[index] {return}
		world.delivered[index] = true
		latch: Typed_Latch
		ids, unlisted := spec_listed(&latch, nil, unchecked_ids)
		return ids[:], unlisted
	}
	fault := Growth_Fault{backing = virtual.arena_allocator(&arena), procedure = "unchecked_ids"}
	{
		report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
		defer report_delete(&report)
		scenario := world_scenario(&world, 1)
		reason: string
		{
			context.temp_allocator = mem.Allocator{growth_fault_proc, &fault}
			reason = spec_mock_drive(effects, &scenario, &report)
		}
		testing.expect_value(t, reason, "out of memory")
		testing.expect_value(t, len(report.delivered), 0)
	}
	expect_dropped_growth(t, fault)
	report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
	defer report_delete(&report)
	scenario := world_scenario(&world, 1)
	testing.expect_value(t, spec_mock_drive(effects, &scenario, &report), "")
	testing.expect_value(t, world.executions, [2]int{1, 1})
	// Only the second event's delivery, whole and in order.
	expect_list(t, report.delivered[:], ..QUEUED_IDS[:])
}

@(test)
unsupported_growth_in_the_reply_prints_nothing :: proc(t: ^testing.T) {
	record: Reply_Record
	context.user_ptr = &record
	report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
	defer report_delete(&report)
	append(&report.accepted, "a\"1", "b")
	append(&report.executed, "x")
	append(&report.delivered, "d\n")
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)

	healthy := Growth_Fault{backing = virtual.arena_allocator(&arena), procedure = "none"}
	testing.expect_value(t, spec_once_reply(&report, {growth_fault_proc, &healthy}, record_reply), 0)
	testing.expect_value(t, record.writes, 1)
	testing.expect_value(t, string(record.text[:record.size]), `{"acceptedInbound":["a\"1","b"],"continuations":[],"deliveries":["d\n"],"executed":["x"],"mode":"durable_supervised_lanes"}` + "\n")

	// Every growth of the document in turn; the writes after it succeed.
	faults := 0
	for skip := 0; ; skip += 1 {
		fault := Growth_Fault{backing = virtual.arena_allocator(&arena), skip = skip}
		record = {}
		code := spec_once_reply(&report, {growth_fault_proc, &fault}, record_reply)
		if fault.hits == 0 {break}
		faults += 1
		expect_dropped_growth(t, fault)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, record.writes, 0)
	}
	testing.expect(t, faults > 1, "no late growth was faulted")
}

// Fails one allocation, counted from one. Zero fails none.
@(private = "file")
Growth :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
growth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	g := (^Growth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		g.calls += 1
		if g.calls == g.fail_at {return nil, .Out_Of_Memory}
	}
	return g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
specialist_preflight_never_drops_a_prepared_plan :: proc(t: ^testing.T) {
	ids: [64]string
	for &id in ids {id = "a"}
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	// Room for the whole list is made once, before the first preflight, also
	// behind a prefix that is already full.
	for prefix in 0 ..= 2 {
		for skip in ([2]bool{false, true}) {
			for fails in ([2]bool{false, true}) {
				growth := Growth{backing = context.allocator}
				work := make([dynamic]Spec_Work, prefix, prefix, mem.Allocator{growth_proc, &growth})
				defer delete(work)
				before := growth.calls
				if fails {growth.fail_at = before + 1}
				fake := Queue_Fake{backing = mem.tracking_allocator(&tracking)}
				reason, fatal := spec_collect(ids[:], &work, skip, &fake, queue_preflight)
				testing.expect_value(t, growth.calls, before + 1)
				testing.expect_value(t, fatal, fails)
				testing.expect_value(t, reason, "out of memory" if fails else "")
				testing.expect_value(t, fake.calls, 0 if fails else len(ids))
				testing.expect_value(t, len(work), prefix if fails else prefix + len(ids))
				// Every collected plan is alive until its owner releases it.
				testing.expect_value(t, len(tracking.allocation_map) > 0, !fails)
				for &item in work {flowrun.plan_release(&item.prepared.plan)}
				testing.expect_value(t, len(tracking.allocation_map), 0)
			}
		}
	}
}

@(test)
specialist_preflight_skips_only_a_refused_job :: proc(t: ^testing.T) {
	ids := []string{"a", "b", "c"}
	Case :: struct {
		fake:        Queue_Fake,
		skip, fatal: bool,
		reason:      string,
		calls, kept: int,
	}
	for c in ([4]Case {
		{{refuse = "b"}, true, false, "workflow selection failed", 3, 2},
		{{refuse = "b"}, false, false, "workflow selection failed", 2, 1},
		{{fail = "b"}, true, true, "state store failed", 2, 1},
		{{}, true, false, "", 3, 3},
	}) {
		tracking: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracking, context.allocator)
		defer mem.tracking_allocator_destroy(&tracking)
		fake := c.fake
		fake.backing = mem.tracking_allocator(&tracking)
		work := make([dynamic]Spec_Work)
		reason, fatal := spec_collect(ids, &work, c.skip, &fake, queue_preflight)
		testing.expect_value(t, reason, c.reason)
		testing.expect_value(t, fatal, c.fatal)
		testing.expect_value(t, fake.calls, c.calls)
		testing.expect_value(t, len(work), c.kept)
		// A partial list still owns its plans.
		testing.expect(t, len(tracking.allocation_map) > 0, "the list owns no plan")
		release_work(&work)
		testing.expect_value(t, len(tracking.allocation_map), 0)
	}
}

@(private = "file")
Execute_Run :: struct {
	runs:   int,
	task:   string,
	end:    Spec_End,
	reason: string,
}

@(private = "file")
execute_run :: proc(ctx: rawptr) -> (task_id: string, end: Spec_End, reason: string) {
	run := (^Execute_Run)(ctx)
	run.runs += 1
	return run.task, run.end, run.reason
}

@(private = "file")
refusing_sink :: proc(text: string) -> int {
	(^Reply_Record)(context.user_ptr).writes += 1
	return 3
}

// Quotes and newlines double when escaped, so the document grows many times.
@(private = "file")
LONG_FIELD := "\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n\"\n"

@(test)
execute_reply_is_written_whole_or_not_at_all :: proc(t: ^testing.T) {
	record: Reply_Record
	context.user_ptr = &record

	healthy := Execute_Run{task = "t\n1", end = .Completed}
	testing.expect_value(t, spec_execute_once(`d"1`, `/w\x`, &healthy, execute_run, context.allocator, record_reply), 0)
	testing.expect_value(t, healthy.runs, 1)
	testing.expect_value(t, record.writes, 1)
	testing.expect_value(t, string(record.text[:record.size]), `{"dispatchId":"d\"1","state":"completed","taskId":"t\n1","workingDir":"/w\\x"}` + "\n")

	// A sink that fails keeps its status and the work is not repeated.
	sunk := Execute_Run{task = "t", end = .Completed}
	record = {}
	testing.expect_value(t, spec_execute_once("d", "/w", &sunk, execute_run, context.allocator, refusing_sink), 3)
	testing.expect_value(t, sunk.runs, 1)
	testing.expect_value(t, record.writes, 1)

	// A failed run writes nothing.
	failed := Execute_Run{end = .Failed, reason = "specialist workflow did not complete: fault"}
	record = {}
	testing.expect_value(t, spec_execute_once("d", "/w", &failed, execute_run, context.allocator, record_reply), 1)
	testing.expect_value(t, record.writes, 0)

	// An end that is not Completed writes nothing, also when it has no text, and
	// a Completed end that carries a reason is not success either.
	for row in ([5]Execute_Run {
		{task = "t", end = .Failed},
		{task = "t", end = .Broken},
		{task = "t", end = .Refused},
		{task = "t", end = .Cancelled},
		{task = "t", end = .Completed, reason = "settle failed"},
	}) {
		run := row
		record = {}
		testing.expect(t, spec_execute_once("d", "/w", &run, execute_run, context.allocator, record_reply) != 0)
		testing.expect_value(t, record.writes, 0)
		testing.expect_value(t, run.runs, 1)
	}

	// The first allocation, then every later growth.
	faults := 0
	for at := 0; ; at += 1 {
		fault := Once_Fault{backing = context.allocator, at = at}
		run := Execute_Run{task = LONG_FIELD, end = .Completed}
		record = {}
		code := spec_execute_once(LONG_FIELD, LONG_FIELD, &run, execute_run, once_fault(&fault), record_reply)
		if fault.hits == 0 {break}
		faults += 1
		testing.expect_value(t, code, 1)
		testing.expect_value(t, record.writes, 0)
		testing.expect_value(t, run.runs, 1)
	}
	testing.expect(t, faults > 1, "no late growth was faulted")

	// Growth that drops bytes while every later write succeeds.
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	dropped := 0
	for skip := 0; ; skip += 1 {
		fault := Growth_Fault{backing = virtual.arena_allocator(&arena), skip = skip}
		run := Execute_Run{task = LONG_FIELD, end = .Completed}
		record = {}
		code := spec_execute_once(LONG_FIELD, LONG_FIELD, &run, execute_run, {growth_fault_proc, &fault}, record_reply)
		if fault.hits == 0 {break}
		dropped += 1
		expect_dropped_growth(t, fault)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, record.writes, 0)
		testing.expect_value(t, run.runs, 1)
	}
	testing.expect(t, dropped > 1, "no late growth was dropped")
}

// The pin of a job is its stored payload and binding: another of either is not
// executed, and a skipping pass goes on with the rest.
@(private = "file")
Pinned_Run :: struct {
	pins:     [2][32]u8,
	admitted: int,
	ran:      [dynamic]string,
}

@(test)
queued_jobs_that_changed_are_not_executed :: proc(t: ^testing.T) {
	start := host.Dispatch_Start{task_id = "a", payload = `{"workflow":"plain"}`}
	admitted := host.Binding{workflow = "plain", sequence = 1}
	pin := spec_pin(&start, admitted)
	testing.expect(t, spec_pin(&start, admitted) == pin)
	other := start
	other.payload = `{"workflow":"plain","body":"x"}`
	testing.expect(t, spec_pin(&other, admitted) != pin)
	other = start
	other.has_binding = true
	testing.expect(t, spec_pin(&other, admitted) != pin)
	newer := admitted
	newer.sequence = 2
	testing.expect(t, spec_pin(&start, newer) != pin)

	for skip in ([2]bool{false, true}) {
		// The second job is admitted with another pin than it was collected with.
		run := Pinned_Run{ran = make([dynamic]string, context.temp_allocator)}
		run.pins = {pin, spec_pin(&start, newer)}
		effects := Spec_Effects {
			ctx = &run,
			renew = proc(ctx: rawptr) -> bool {return true},
			admit = proc(ctx: rawptr, dispatch_id: string) -> (out: Spec_Prepared, reason: string, fatal: bool) {
				run := (^Pinned_Run)(ctx)
				out.pin = run.pins[0 if dispatch_id != "b" else 1]
				run.admitted += 1
				return
			},
			execute = proc(ctx: rawptr, dispatch_id: string, prepared: ^Spec_Prepared) -> (reason: string) {
				append(&(^Pinned_Run)(ctx).ran, dispatch_id)
				return
			},
		}
		work := [3]Spec_Work{{"a", {pin = pin}}, {"b", {pin = pin}}, {"c", {pin = pin}}}
		report := report_in(context.allocator, context.allocator, context.allocator, context.allocator)
		defer report_delete(&report)
		reason, stop := spec_queued_drive(effects, work[:], &report, skip)
		testing.expect_value(t, reason, CHANGED_SINCE_PREFLIGHT)
		testing.expect(t, !stop, "a changed job stopped the pass")
		testing.expect_value(t, run.admitted, 3 if skip else 2)
		if skip {
			expect_list(t, report.executed[:], "a", "c")
		} else {
			expect_list(t, report.executed[:], "a")
		}
		testing.expect_value(t, len(run.ran), len(report.executed))
	}
}
