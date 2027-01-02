#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

// lifetime: c, pins, stage, descriptors and the prepared observer are
// borrowed for this synchronous walk. An observer that checks progress
// borrows the same c. The caller consumes its latched outcome on stop,
// and merges failure.cleanup before projecting to an engine result.
@(private)
read_tree_observe_app :: proc(
	c: ^Read_Checks, parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, pins: ^Held_Tree_Pins,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	return held_tree_observe_app(parent, parent_id, app_id, stage, layout, phase, pins, observer, allocator, true, c)
}

// lifetime: c, request.prior, stage, mount and the prepared observer are
// borrowed for this synchronous walk under the caller's existing lease.
@(private)
read_tree_observe_mount :: proc(
	c: ^Read_Checks, mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest, request: Held_Tree_Mount_Request,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	return held_tree_observe_mount(mount, mount_id, app_id, stage, layout, frozen_digest, request, observer, allocator, true, c)
}

@(private)
held_tree_walk_recheck :: #force_inline proc(walk: ^Held_Tree_Walk, $checked: bool, c: ^Read_Checks) -> dd.Error {
	when checked {
		return read_tree_recheck(c, walk).primary
	} else {
		return held_tree_recheck(walk)
	}
}

@(private)
held_tree_walk_edge :: #force_inline proc(
	walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	when checked {
		return read_tree_node_edge(c, walk, slot).primary
	} else {
		return held_tree_node_edge(walk, slot)
	}
}

// lifetime: bytes borrow the observer's storage. The walk owns the exact
// allocation immediately and releases it even if the first copy is vetoed.
@(private)
read_tree_walk_clone :: proc(c: ^Read_Checks, tree: ^Held_Tree, role: dd.Role, bytes: []u8) -> dd.Error {
	if !read_file_progress(c, 1) do return .Invalid
	retained, allocation := mem.alloc_bytes_non_zeroed(len(bytes), align_of(u8), tree._allocator)
	if allocation != nil do return .Allocation
	tree.executables[role] = retained
	if len(retained) != len(bytes) do return .Allocation
	if !read_file_progress(c, 0) do return .Invalid

	block :: 1024 * 1024
	interval :: int(READ_FILE_BYTE_LIMIT)
	for offset := 0; offset < len(bytes); {
		if !read_file_progress(c, 1) do return .Invalid
		end := offset + min(block, interval - offset % interval, len(bytes) - offset)
		copy(retained[offset:end], bytes[offset:end])
		offset = end
		if !read_file_progress(c, 0, offset < len(bytes) && offset % interval == 0) do return .Invalid
	}
	return .None
}
