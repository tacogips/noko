#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import oc "../../occurrence"
import routine "../../routine"
import sch "../../eventschedules"
import sf "../../schedulefire"
import gql "../../../vendor/odin-graphql/graphql"

// Grants `left` allocations and counts the refused ones.
@(private = "file")
Reply_Budget :: struct {
	backing:      mem.Allocator,
	left, refused: int,
}

@(private = "file")
reply_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := (^Reply_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 {
			budget.refused += 1
			return nil, .Out_Of_Memory
		}
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Resolves with one more granted allocation each time until a reply is whole,
// then hands that reply to the caller. Every refused attempt must be empty.
@(private = "file")
sweep_reply :: proc(t: ^testing.T, server: ^Ees_Server, field: string, arena: mem.Allocator) -> (reply: gql.Value, failures: int) {
	for granted in 0 ..< 64 {
		budget := Reply_Budget{arena, granted, 0}
		value, error := ees_resolve(server, &server.principal, .Query, field, {}, mem.Allocator{reply_budget_proc, &budget})
		if budget.refused == 0 {
			testing.expect_value(t, error, gql.Resolver_Error.None)
			return value, failures
		}
		failures += 1
		testing.expectf(t, error == .Failed, "%s: %d granted allocations gave %v", field, granted, error)
		testing.expectf(t, value.kind == (gql.Value{}).kind && len(value.items) == 0 && len(value.fields) == 0, "%s: partial value", field)
	}
	testing.expectf(t, false, "%s never completed", field)
	return
}

@(private = "file")
reply_field :: proc(value: gql.Value, name: string) -> gql.Value {
	for field in value.fields {
		if field.name == name {
			return field.value
		}
	}
	return {}
}

@(test)
events_status_replies_are_whole_or_refused :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {
		return
	}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	config: Ees_Config
	config.sources = make([dynamic]Ees_Source, a)
	append(&config.sources, Ees_Source{id = "hook", kind = "webhook"}, Ees_Source{id = "tick", kind = "cron"})
	server := new(Ees_Server, a)
	server.run.config = &config
	schedule, parsed := sch.parse("0 * * * * *")
	testing.expect(t, parsed)
	spec, _ := sf.spec_make(schedule, .Skip, 0)
	server.schedules.rows = make([dynamic]Ees_Schedule, a)
	append(&server.schedules.rows, Ees_Schedule{tag = 1, source = 1, spec = spec, state = {has_next = true, next = 60}})
	append(&server.schedules.rows, Ees_Schedule{tag = 2, source = -1, spec = spec, state = {has_next = true, next = 120}, fired = 3})
	server.schedules.rows[1].routine.record = routine.Record{id = "daily"}
	server.schedules.events_held = true

	sources, source_failures := sweep_reply(t, server, "eventSources", a)
	testing.expect(t, source_failures >= 3, "the source reply allocations were not reached")
	testing.expect_value(t, len(sources.items), 2)
	if len(sources.items) == 2 {
		testing.expect_value(t, reply_field(sources.items[0], "id").s, "hook")
		testing.expect_value(t, reply_field(sources.items[1], "id").s, "tick")
	}

	status, status_failures := sweep_reply(t, server, "eventsServeStatus", a)
	testing.expect(t, status_failures >= 1, "the status reply allocation was not reached")
	testing.expect_value(t, len(status.fields), 7)
	testing.expect_value(t, reply_field(status, "sourceCount").i, i64(2))

	rows, row_failures := sweep_reply(t, server, "eventSchedules", a)
	// The list, a field block per row, both times and the routine's suffixed ID.
	testing.expect(t, row_failures >= 6, "the schedule reply allocations were not reached")
	testing.expect_value(t, len(rows.items), 2)
	if len(rows.items) == 2 {
		buf: [20]u8
		testing.expect_value(t, reply_field(rows.items[0], "id").s, "tick")
		testing.expect_value(t, reply_field(rows.items[1], "id").s, "daily-cron")
		testing.expect_value(t, reply_field(rows.items[0], "nextFireTime").s, strings.clone(oc.format_second(60, buf[:]), a))
		testing.expect_value(t, reply_field(rows.items[0], "firing").b, true)
		testing.expect_value(t, reply_field(rows.items[1], "firing").b, false)
		testing.expect_value(t, reply_field(rows.items[1], "fired").i, i64(3))
	}
}
