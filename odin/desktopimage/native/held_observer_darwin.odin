#+build darwin
#+vet explicit-allocators

package imagenative

import "core:mem"
import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

// The caller keeps the borrowed descriptors, trusted stage and revision pins
// live under its custody lease. Destroy a successful result with
// held_tree_destroy before releasing the allocator. Either failure field
// denies the walk. Cleanup uncertainty is reported alongside the primary error.
observe_native_held_app_tree :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, pins: ^Held_Tree_Pins,
	allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	working := Held_Observer{allocator = allocator}
	// lifetime: the synchronous walker borrows working through its last callback.
	tree, failure := observe_held_app_tree(parent, parent_id, app_id, stage, layout, phase,
		pins, {&working, held_observer_file}, allocator)
	return held_observer_finish(&working, &tree, failure)
}

// The mount and any prior pins borrow for the call. The walker checks the live
// read-only root and the independent frozen subject. Attachment custody,
// backing-image association and detach belong to the caller.
observe_native_held_mount_tree :: proc(
	mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest, request: Held_Tree_Mount_Request,
	allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	working := Held_Observer{allocator = allocator, mounted = true}
	// lifetime: the synchronous walker borrows working through its last callback.
	tree, failure := observe_held_mount_tree(mount, mount_id, app_id, stage, layout, frozen_digest,
		request, {&working, held_observer_file}, allocator)
	return held_observer_finish(&working, &tree, failure)
}

@(private)
Held_Observer :: struct {
	allocator: mem.Allocator,
	mounted: bool,
	retained: Held_File_Observation,
	// lifetime: checked workers borrow the caller's stationary latch until released.
	checks: ^Read_Checks,
}

@(private = "file")
held_observer_finish :: proc(working: ^Held_Observer, tree: ^Held_Tree, failure: Held_Tree_Failure) -> (Held_Tree, Held_Tree_Failure) {
	result := held_observer_release(working, failure)
	if result != {} {
		held_tree_destroy(tree)
		return {}, result
	}
	owned := tree^
	tree^ = {}
	return owned, {}
}

@(private)
held_observer_release :: proc(working: ^Held_Observer, failure: Held_Tree_Failure) -> Held_Tree_Failure {
	result := failure
	if destroy_held_file(&working.retained) != .None && result.cleanup == .None do result.cleanup = .IO
	return result
}

@(private = "file")
held_observer_error :: proc(err: Held_File_Error) -> dd.Error {
	switch err {
	case .None: return .None
	case .Invalid: return .Invalid
	case .Bounds: return .Bounds
	case .Identity, .Volume: return .Identity
	case .Metadata: return .Metadata
	case .Mismatch: return .Pin
	case .Allocation: return .Allocation
	case .IO, .Cleanup: return .IO
	}
	return .Invalid
}

@(private = "file")
held_observer_read :: proc(
	fd: posix.FD, parent: posix.FD, request: Held_File_Request, allocator: mem.Allocator,
	out: ^Held_File_Observation, $checked: bool, c: ^Read_Checks,
) -> (failure: Held_Tree_Failure) {
	input := request
	if input.ticket.mode == .Required {
		if !read_tree_progress(checked, c, 1) do return {primary = .Invalid}
		scratch, allocation := new(Held_Metadata_Scratch, allocator)
		if allocation != nil do return {primary = .Allocation}
		input.ticket_scratch = scratch
	}
	status: Held_File_Error
	detail: Held_File_Failure
	if input.ticket.mode == .Required {
		if !read_tree_progress(checked, c, 0) {
			status = .Invalid
		} else {
			when checked {
				out^, status = read_ticket_file(c, parent, fd, input, input.ticket.name, allocator, &detail)
			} else {
				out^, status = observe_held_file_with_ticket(parent, fd, input, input.ticket.name, allocator, &detail)
			}
		}
	} else {
		when checked {
			out^, status = read_file(c, parent, fd, input, allocator, &detail)
		} else {
			out^, status = observe_held_file(parent, fd, input, allocator, &detail)
		}
	}
	if status == .Cleanup {
		failure = {held_observer_error(detail.primary), .IO}
	} else {
		failure.primary = held_observer_error(status)
	}
	if scratch := input.ticket_scratch; scratch != nil {
		if mem.free_with_size(scratch, size_of(Held_Metadata_Scratch), allocator) != .None && failure.cleanup == .None {
			failure.cleanup = .IO
		}
	}
	return
}

@(private)
held_observer_file :: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, Held_Tree_Failure) {
	working := (^Held_Observer)(data)
	if working == nil do return {}, {primary = .Invalid}
	return held_observer_file_impl(working, request, false, nil)
}

@(private)
held_observer_file_impl :: proc(
	working: ^Held_Observer, request: Held_Tree_File_Request, $checked: bool, c: ^Read_Checks,
) -> (Held_Tree_File_Observation, Held_Tree_Failure) {
	if released := held_observer_release(working, {}); released != {} do return {}, released

	if request.parent < 0 || request.leaf == nil || request.scope.kind != .File ||
	   request.max_bytes == 0 || request.max_bytes != held_tree_limit(request.kind) ||
	   request.mode > 0o777 {
		return {}, {primary = .Invalid}
	}
	// Inspect at most one name's worth of bytes, even on invalid input.
	name := ([^]u8)(request.leaf)
	length := 0
	for length <= 255 && name[length] != 0 do length += 1
	if length == 0 || length > 255 do return {}, {primary = .Invalid}
	leaf := string(name[:length])
	slot := request.scope.slot
	start := len(slot) - length
	if leaf == "." || leaf == ".." || strings.index_byte(leaf, '/') >= 0 ||
	   start < 0 || (start > 0 && slot[start - 1] != '/') || slot[start:] != leaf {
		return {}, {primary = .Invalid}
	}
	if request.id != request.identity.id || request.id.device != request.scope.parent.device {
		return {}, {primary = .Identity}
	}

	input := Held_File_Request{
		parent_id = request.scope.parent, leaf = leaf, mode = request.mode, max_length = request.max_bytes,
		metadata_scope = request.scope, metadata_policy = request.policy,
		ticket = request.ticket, ticket_check = request.ticket_check, retain = true,
	}
	creation := request.creation
	switch request.policy {
	case .Creation_Pin:
		if working.mounted || creation == {} || creation.identity != request.identity do return {}, {primary = .Pin}
		input.creation_pin = &creation
	case .Absence_Only:
		if creation != {} do return {}, {primary = .Pin}
	case .Invalid:
		return {}, {primary = .Pin}
	}
	if working.mounted {
		// The read-only mount has no local content or creation pin. The
		// independently frozen subject is checked by the walker before return.
		if request.content != {} do return {}, {primary = .Pin}
	} else {
		content := request.content
		if content.length == 0 || content.length > input.max_length || content.digest == {} do return {}, {primary = .Pin}
		input.expected = Held_File_Content{content.length, content.digest}
	}
	// The walker has already checked the selected ticket on its descriptor.
	// Require that same value here, including on the first final walk.
	if input.ticket.mode == .Required && input.ticket_check.mode != .Pinned do return {}, {primary = .Pin}

	parent_stat: posix.stat_t
	if err := held_tree_fd_stat_impl(request.parent, &parent_stat, checked, c); err != .None do return {}, {primary = err}
	if !posix.S_ISDIR(parent_stat.st_mode) || held_tree_identity(parent_stat).id != input.parent_id {
		return {}, {primary = .Identity}
	}
	// The walker enforces one owner throughout the app. A mount app can
	// belong to root or euid regardless of the mounted root's owner.
	if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) do return {}, {primary = .Invalid}
	input.uid = parent_stat.st_uid
	if input.uid != posix.geteuid() && (!working.mounted || input.uid != 0) do return {}, {primary = .Identity}
	if !read_tree_progress(checked, c, 0) do return {}, {primary = .Invalid}

	node: Held_Tree_Node
	failure: Held_Tree_Failure
	when checked {
		node, failure = read_tree_open_node(c, request.parent, request.leaf, false,
			input.mode, request.id, input.uid, input.max_length)
	} else {
		failure.primary = held_tree_open_node(&node, request.parent, request.leaf, false,
			input.mode, request.id, input.uid, input.max_length)
	}
	if failure == {} {
		if held_tree_identity(node.stat) != request.identity {
			failure.primary = .Identity
		} else {
			failure = held_observer_read(node.fd, request.parent, input, working.allocator, &working.retained, checked, c)
		}
	}
	// Close even on veto or cleanup-only failure. A failed close is final.
	if node.open && posix.close(node.fd) != .OK && failure.cleanup == .None do failure.cleanup = .IO

	if failure == {} {
		pin := working.retained.pin
		if pin.id != request.id || pin.parent != input.parent_id || pin.stamp != held_file_stamp(node.stat) {
			failure.primary = .Identity
		} else if !read_tree_progress(checked, c, 0) {
			failure.primary = .Invalid
		} else {
			// lifetime: the walker consumes this borrow before the next callback or return.
			return {pin.id, pin.content.length, pin.content.digest, working.retained.bytes}, {}
		}
	}
	return {}, held_observer_release(working, failure)
}
