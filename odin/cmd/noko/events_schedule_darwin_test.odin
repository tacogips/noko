#+build darwin
#+test
package main

// The slot counts by schedule, the values a routine offers a workflow and the
// overlap name map of schedules that fire.

import "core:mem/virtual"
import "core:testing"
import sch "../../eventschedules"
import fp "../../flowplan"
import oc "../../occurrence"
import ph "../../planhost"
import sf "../../schedulefire"

@(test)
slots_count_by_schedule :: proc(t: ^testing.T) {
	agents: Ees_Agents
	tags := [?]u32{0, 7, 7, 9}
	for tag, i in tags {
		agents.slots[i] = {pid = i32(100 + i), run_id = u64(i + 1), tag = tag}
	}
	testing.expect_value(t, ees_agents_tagged(&agents, 7), u32(2))
	testing.expect_value(t, ees_agents_tagged(&agents, 9), u32(1))
	testing.expect_value(t, ees_agents_tagged(&agents, 0), u32(0))
	testing.expect_value(t, ees_agents_tagged(&agents, 8), u32(0))

	failed_receipts_settle_the_occurrence(t)
}

@(private = "file")
TASK_AND_TIME :: `{"format":"noko-plan-1","id":"mail","entryStepId":"s",` +
	`"parameters":[{"name":"task","type":"text"},{"name":"scheduledAt","type":"text"}],` +
	`"nodes":[{"id":"n","kind":"literal","text":"context"},{"id":"a","kind":"agent"}],` +
	`"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"task"}}}],` +
	`"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
NEEDS_OTHER :: `{"format":"noko-plan-1","id":"mail","entryStepId":"s",` +
	`"parameters":[{"name":"task","type":"text"},{"name":"other","type":"text"}],` +
	`"nodes":[{"id":"n","kind":"literal","text":"context"},{"id":"a","kind":"agent"}],` +
	`"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"task"}}}],` +
	`"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`

@(test)
offered_values_are_the_declared_ones :: proc(t: ^testing.T) {
	offered := routine_offered_names({criteria = true, instruction = true}, context.allocator)
	defer delete(offered)
	testing.expect_value(t, len(offered), 11)
	source := TASK_AND_TIME
	plan, diagnostic := ees_open_offered(transmute([]u8)source, &offered, ph.definition_caps())
	testing.expect_value(t, diagnostic.code, fp.Code.None)
	defer fp.release(&plan)
	// The two declared names remain, in payload order: task before scheduledAt.
	testing.expect_value(t, len(offered), 2)
	if len(offered) == 2 {
		testing.expect_value(t, offered[0].name, "task")
		testing.expect_value(t, offered[1].name, "scheduledAt")
	}

	short := routine_offered_names({}, context.allocator)
	defer delete(short)
	testing.expect_value(t, len(short), 9)
	other := NEEDS_OTHER
	refused, why := ees_open_offered(transmute([]u8)other, &short, ph.definition_caps())
	testing.expect(t, refused == nil)
	testing.expect_value(t, why.code, fp.Code.Missing_Binding)
}

@(test)
overlap_names_map :: proc(t: ^testing.T) {
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Skip), oc.Policy.Skip)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Queue), oc.Policy.Queue)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Cancel_Running), oc.Policy.Cancel_Running)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Concurrent), oc.Policy.Concurrent)
}

// An occurrence whose receipt fails is settled and not offered again, and it
// does not count as fired.
@(private = "file")
failed_receipts_settle_the_occurrence :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	sources := [1]Ees_Source{{id = "hook"}}
	box.config.sources = make([dynamic]Ees_Source, context.allocator)
	box.config.rules = make([dynamic]Ees_Rule, context.allocator)
	defer delete(box.config.sources)
	defer delete(box.config.rules)
	append(&box.config.sources, sources[0])
	append(&box.config.rules, box.rules[0])

	server := new(Ees_Server)
	defer free(server)
	server.run = box.run
	server.run.mode = .Serve
	server.schedules.rows = make([dynamic]Ees_Schedule, context.allocator)
	defer delete(server.schedules.rows)
	schedule, parsed := sch.parse("0 * * * * *")
	testing.expect(t, parsed)
	spec, _ := sf.spec_make(schedule, .Skip, 0)
	append(&server.schedules.rows, Ees_Schedule{tag = 1, source = 0, spec = spec})
	row := &server.schedules.rows[0]

	request: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&request) == nil)
	defer virtual.arena_destroy(&request)

	// Cut after a short write, unsynced, cut but not synced, then damaged. The
	// injections each one must reach are counted by hand.
	Reached :: struct {
		short_writes, write_errors, cuts, failed_syncs: int,
	}
	faults := [4]Ees_Faults {
		{dispatch = true, fail_append = 1, short = 10, error = .ENOSPC},
		{dispatch = true, fail_append = 1, sync = true},
		{dispatch = true, fail_append = 1, short = 10, error = .ENOSPC, sync = true},
		{dispatch = true, fail_append = 1, short = 10, error = .ENOSPC, truncate = true},
	}
	reached := [4]Reached{{1, 1, 1, 0}, {0, 0, 0, 1}, {1, 1, 1, 1}, {1, 1, 1, 0}}
	server.tracker = {enabled = true, remaining = 5}
	for fault, i in faults {
		box.faults = fault
		row.state = {current = i64(60 * (i + 1)), has_current = true}
		ees_hand_over(server, 0, row.state.current, virtual.arena_allocator(&request))
		f := box.faults
		testing.expect_value(t, Reached{f.short_writes, f.write_errors, f.cuts, f.failed_syncs}, reached[i])
		testing.expect(t, !row.state.has_current && !row.state.blocked)
		testing.expect_value(t, row.fired, u64(0))
		testing.expect_value(t, server.tracker.remaining, 5)
		testing.expect_value(t, f.executed, 1)
	}
	// The damaged log refuses the next occurrence before it runs.
	box.faults = {dispatch = true}
	row.state = {current = 300, has_current = true}
	ees_hand_over(server, 0, 300, virtual.arena_allocator(&request))
	testing.expect(t, !row.state.has_current)
	testing.expect_value(t, box.faults.executed, 0)
}
