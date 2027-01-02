package main

// An independent consumer of the public odin/loopviews API. It imports only that
// package and the standard library. It exits 0 and prints one line on success.

import "core:fmt"
import "core:mem"
import "core:os"
import lv "../../odin/loopviews"

fail :: proc(why: string) {
	fmt.eprintln("loopviews consumer:", why)
	os.exit(1)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, mem.tracking_allocator(&track), mem.tracking_allocator(&track))
	a := mem.dynamic_arena_allocator(&arena)

	before, after: lv.Session
	if !lv.project(&before, 1, 2, {}, .Failed, false, []lv.Closed{{.Review, 2, 1, .Success, .Rejected}}) { fail("project") }
	if !lv.project(&after, 3, 4, {}, .Failed, false, nil) { fail("empty projection") }
	left, lerr := lv.gates_node(&before, a)
	right, rerr := lv.gates_node(&after, a)
	if lerr != .None || rerr != .None { fail("gate nodes") }
	changes, derr := lv.diff(left, right, a)
	if derr != .None || len(changes) != 1 || changes[0].path != "/0" || changes[0].has_after { fail("diff") }
	if changes[0].before != `{"decision":"rejected","executionId":"1","stepId":2}` { fail("canonical") }

	b: lv.Batch
	if !lv.batch_init(&b, []u64{1}, []u64{2}) || !lv.batch_open(&b) { fail("batch") }
	slot, load, ok := lv.batch_demand(&b, 1)
	if !ok || !load || !lv.batch_confirm(&b, slot, 2) { fail("demand") }
	if lv.batch_publish(&b) { fail("published before the fence") }
	if !lv.batch_fence(&b, true) || !lv.batch_settle(&b, true) || !lv.batch_publish(&b) || lv.batch_publish(&b) { fail("publication") }

	mem.dynamic_arena_destroy(&arena)
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { fail("memory") }
	mem.tracking_allocator_destroy(&track)
	fmt.println("loopviews consumer ok")
}
