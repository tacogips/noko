package wrike_variable_contract

import "core:mem"
import "core:testing"
import wrike "../../../odin/connectors/wrike"

storage_identity_attempt :: proc(t: ^testing.T, row: Storage_Case, fail_at: int) -> Storage_Trace {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer {
		mem.dynamic_arena_destroy(&arena)
		testing.expectf(t, len(tracking.allocation_map) == 0, "read identity event %d: arena retained backing", fail_at)
	}

	fault := Storage_Fault{backing = mem.dynamic_arena_allocator(&arena), fail_at = fail_at}
	ambient := Direct_Allocator{backing = context.allocator, fail_at = -1}
	digest: wrike.Digest
	accepted: bool
	{
		// The explicit allocator is used by direct. Validation starts a
		// separate scratch arena from the ambient allocator. A nil Env
		// makes account inspection stop before any external operation.
		context.allocator = {direct_allocator_proc, &ambient}
		digest, accepted = wrike.read_identity(nil, "demo", "", row.request, row.fields, "", {storage_allocator, &fault})
	}
	testing.expectf(t, !accepted && digest == (wrike.Digest{}),
		"read identity event %d: refused input produced a digest or success", fail_at)
	if fail_at < 0 {
		testing.expect(t, ambient.attempts > 0 && !fault.trace.refused)
	} else {
		testing.expectf(t, fault.trace.refused && ambient.attempts == 0,
			"read identity event %d: expected a reached fault and no validation scratch activity", fail_at)
	}
	testing.expect(t, !fault.trace.overflow)
	return fault.trace
}

@(test)
rejected_direct_storage_skips_identity_validation :: proc(t: ^testing.T) {
	fixtures: mem.Dynamic_Arena
	mem.dynamic_arena_init(&fixtures)
	defer mem.dynamic_arena_destroy(&fixtures)
	a := mem.dynamic_arena_allocator(&fixtures)
	id := storage_repeat(t, a, "X", 512)
	row := storage_task_case(t, a, id, id, id, "identity with repeated ID and cursor")
	if row.label == "" do return

	baseline := storage_identity_attempt(t, row, -1)
	if !testing.expect(t, !baseline.overflow && baseline.owners == row.owner_count) do return
	for event, at in baseline.events[:baseline.count] {
		hit := storage_identity_attempt(t, row, at)
		testing.expectf(t, hit.count > at && hit.events[at] == event,
			"read identity event %d: fault did not match the baseline %v", at, event)
	}
}
