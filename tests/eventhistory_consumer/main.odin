package main

// Independent consumer of the public eventhistory API. argv[1] is a private
// base seeded by tests/event_reply_reads/check.py. It reads both sources twice
// under a tracking allocator and prints the rows.

import "core:fmt"
import "core:mem"
import "core:os"
import history "../../odin/eventhistory"
import policy "../../odin/eventhistory/policy"

run :: proc(base: string) -> bool {
	for _ in 0 ..< 2 {
		events, events_err := history.list(base, policy.Status.Any, policy.DEFAULT_LIMIT)
		defer history.destroy(&events)
		replies, replies_err := history.replies(base, policy.DEFAULT_LIMIT)
		defer history.destroy(&replies)
		if events_err != .None || replies_err != .None {
			fmt.eprintln(history.error_message(events_err), history.error_message(replies_err))
			return false
		}
		for row in events.rows {
			fmt.println(row)
		}
		for row in replies.rows {
			fmt.println(row)
		}
	}
	return true
}

main :: proc() {
	if len(os.args) != 2 {
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ok := run(os.args[1])
	clean := len(track.allocation_map) == 0 && len(track.bad_free_array) == 0
	context.allocator = track.backing
	mem.tracking_allocator_destroy(&track)
	if !ok || !clean {
		os.exit(1)
	}
}
