#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

// lifetime: the owner lends c, the descriptors, stage and pins for one
// synchronous read under its existing custody lease. The walker and the
// independent observer borrow the same c. Release a successful tree with
// held_tree_release using its original allocator. On stop c.failure retains
// the full Engine_Outcome for the owner, including cleanup uncertainty.
@(private)
read_native_app_tree :: proc(
	c: ^Read_Checks, parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, pins: ^Held_Tree_Pins,
	allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	working: Held_Observer
	observer := read_observer_init(&working, c, allocator, false)
	tree, failure := read_tree_observe_app(c, parent, parent_id, app_id, stage, layout, phase, pins, observer, allocator)
	return read_native_tree_finish(&working, &tree, failure)
}

// lifetime: mount, stage and request.prior borrow under the same lease for
// this read. The owner supplies the independent frozen subject and retains
// attachment custody. Tree ownership and the stop latch follow the app read.
@(private)
read_native_mount_tree :: proc(
	c: ^Read_Checks, mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest, request: Held_Tree_Mount_Request,
	allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	working: Held_Observer
	observer := read_observer_init(&working, c, allocator, true)
	tree, failure := read_tree_observe_mount(c, mount, mount_id, app_id, stage, layout, frozen_digest, request, observer, allocator)
	return read_native_tree_finish(&working, &tree, failure)
}

@(private = "file")
read_native_tree_finish :: proc(
	working: ^Held_Observer, tree: ^Held_Tree, failure: Held_Tree_Failure,
) -> (Held_Tree, Held_Tree_Failure) {
	c := working.checks
	result := read_observer_release(working, failure)
	// The final borrow has expired. Only a clean prefix can sample again
	// before publishing the independent tree.
	if result == {} && !read_file_progress(c, 0) do result.primary = .Invalid
	if result != {} {
		released := held_tree_release(tree)
		if result.cleanup == .None do result.cleanup = released
		result = read_tree_failure(c, result.primary, result.cleanup)
		if c != nil && c.stopped && c.failure != nil {
			if result.primary == .Invalid && c.failure.primary != .None do result.primary = c.failure.primary
			if c.failure.cleanup != .None do result.cleanup = c.failure.cleanup
		}
		return {}, result
	}
	owned := tree^
	tree^ = {}
	return owned, {}
}
