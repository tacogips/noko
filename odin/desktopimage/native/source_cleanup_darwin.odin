#+build darwin
package imagenative

import "core:sys/posix"
import dd "../../desktopdelivery"

@(private)
SOURCE_COPY_OPEN_DIR :: posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .DIRECTORY}

@(private)
source_copy_list :: proc(o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool) -> Engine_Outcome {
	return source_copy_list_impl(o, parent, outer, false, nil)
}

@(private)
source_copy_edges :: proc(o: ^Source_Copy_Owner) -> dd.Error {
	return source_copy_edges_impl(o, false, nil)
}

@(private)
source_copy_check :: proc(o: ^Source_Copy_Owner, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	return source_copy_check_impl(o, purpose, false, nil)
}

// Only the known child mutation can change its parent's size, mtime, ctime
// and link count. Creation has already checked the immediate siblings and
// link convention in held_metadata_capture_create. For removal, check the
// reverse link delta before accepting the new state.
@(private)
source_copy_parent_changed :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot, added: bool) -> dd.Error {
	baseline := &o._parent_stat if slot == .Candidate else &o._nodes[source_copy_parent_slot(slot)].stat
	after: posix.stat_t
	if err := held_tree_fd_stat(source_copy_parent_fd(o, slot), &after); err != .None do return err
	before_links, after_links := u64(baseline.st_nlink), u64(after.st_nlink)
	if !added do before_links, after_links = after_links, before_links
	if (source_copy_kind(slot) == .Directory && after_links != before_links + 1) ||
	   (source_copy_kind(slot) == .File && after_links != before_links && after_links != before_links + 1) {
		return .Identity
	}
	expected := baseline^
	expected.st_size, expected.st_mtim, expected.st_ctim, expected.st_nlink =
		after.st_size, after.st_mtim, after.st_ctim, after.st_nlink
	if !held_tree_stable(expected, after) do return .Identity
	baseline^ = after
	return .None
}

@(private)
source_copy_close_node :: proc(node: ^Source_Copy_Node) -> dd.Error {
	if !node.open do return .None
	fd := node.fd
	node.open, node.fd = false, -1
	// A close error makes the result uncertain. Retrying can close a reused fd.
	return .None if posix.close(fd) == .OK else .IO
}

@(private)
source_copy_remove :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Engine_Outcome {
	if before := source_copy_check(o, .Containment); engine_bad(before) do return before
	parent := source_copy_parent_fd(o, slot)
	node := &o._nodes[slot]
	flags := posix.AT_Flags{.REMOVEDIR} if source_copy_kind(slot) == .Directory else {}
	if posix.unlinkat(parent, source_copy_leaf(o, slot), flags) != .OK {
		return source_copy_error(.IO, unknown = true)
	}
	node.owned = false
	out := source_copy_error(source_copy_parent_changed(o, slot, false))
	if !engine_bad(out) do out = source_copy_sync(o, parent, .Containment)
	if err := source_copy_close_node(node); err != .None {
		if out.cleanup == .None do out.cleanup = err
		out.status = .Unknown
	}
	return engine_normalize(out)
}

// Close only resources owned by this cut. The release parent stays with the
// host. Surviving names and their value pins remain available for diagnosis.
// This terminates local custody and cannot be followed by deletion or adoption.
source_copy_close :: proc(o: ^Source_Copy_Owner) -> Engine_Outcome {
	if o == nil do return engine_refuse(.Invalid)
	if o._self == nil do return engine_ok()
	if o._self != o do return engine_refuse(.Invalid)
	if o._closed do return o._close_outcome
	err: dd.Error
	for i := len(o._nodes) - 1; i >= 0; i -= 1 {
		slot := Source_Copy_Slot(i)
		if source_copy_close_node(&o._nodes[slot]) != .None do err = .IO
		if destroy_held_file(&o._files[slot]) != .None do err = .IO
	}
	o._closed, o._ready, o._tree.root = true, false, -1
	o._close_outcome = source_copy_error(.None, err)
	return o._close_outcome
}

// Stop and contain the exact unchanged or partial unsigned copy. Holds the
// borrowed parent through checked syncs. Any uncertain entry fences removal.
// On every path close our descriptors and destroy retained observations.
source_copy_contain :: proc(o: ^Source_Copy_Owner) -> Engine_Outcome {
	if o == nil do return engine_refuse(.Invalid)
	if o._self == nil do return engine_ok()
	if o._self != o do return engine_refuse(.Invalid)
	if o._contain_outcome.status != .Invalid do return o._contain_outcome

	out := engine_ok()
	if o._unpinned {
		out = source_copy_error(.Recovery_Required)
	} else {
		for i := len(o._nodes) - 1; i >= 0; i -= 1 {
			slot := Source_Copy_Slot(i)
			if !o._nodes[slot].owned do continue
			if o._closed {
				out = source_copy_error(.Recovery_Required)
				break
			}
			out = source_copy_remove(o, slot)
			if engine_bad(out) do break
		}
	}
	closed := source_copy_close(o)
	if engine_bad(closed) && out.cleanup == .None do out.cleanup = closed.cleanup
	if engine_bad(out) do out.status = .Unknown
	o._contain_outcome = engine_normalize(out)
	return o._contain_outcome
}
