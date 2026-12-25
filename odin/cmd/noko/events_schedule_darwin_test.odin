#+build darwin
#+test
package main

// The slot counts by schedule, the values a routine offers a workflow and the
// overlap name map of schedules that fire.

import "core:testing"
import sch "../../eventschedules"
import fp "../../flowplan"
import oc "../../occurrence"
import ph "../../planhost"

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
