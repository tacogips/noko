#+build darwin
package imagenative

import "core:mem"

// Initialize a fresh worker in caller-owned storage. lifetime: the stationary
// worker, checks and allocator borrow through the synchronous callback and
// release. The caller owns the walk and releases the worker even on failure.
// Release any existing borrow before reinitializing the storage.
@(private)
read_observer_init :: proc(
	working: ^Held_Observer, c: ^Read_Checks, allocator: mem.Allocator, mounted: bool,
) -> Held_Tree_Observer {
	if working == nil do return {}
	working^ = {allocator = allocator, mounted = mounted, checks = c}
	return {working, read_observer_file}
}

// A stopped check returns Invalid to stop the walk. At the outer join the
// caller uses checks.stopped and restores the full outcome from checks.failure
// before mapping the primary. Local errors keep their own site-specific map.
@(private = "file")
read_observer_file :: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, Held_Tree_Failure) {
	working := (^Held_Observer)(data)
	if working == nil do return {}, {primary = .Invalid}
	c := working.checks
	out, failure := held_observer_file_impl(working, request, true, c)
	return out, read_tree_failure(c, failure.primary, failure.cleanup)
}

// End the last byte borrow without polling. Merge cleanup with any earlier
// failure from the walk, including a veto recorded in the same latch.
@(private)
read_observer_release :: proc(working: ^Held_Observer, failure: Held_Tree_Failure) -> Held_Tree_Failure {
	result := held_observer_release(working, failure)
	return read_tree_failure(working.checks, result.primary, result.cleanup)
}
