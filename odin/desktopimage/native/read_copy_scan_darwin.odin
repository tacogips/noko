#+build darwin
package imagenative

import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"

@(private = "file")
source_copy_scan_ready :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner) -> Engine_Outcome {
	if c == nil || c.failure == nil || c.stopped || c.checking || engine_bad(c.failure^) {
		return read_stop(c, engine_refuse(.Authority))
	}
	if o == nil || o._self != o || o._closed || c.boundary != o._boundary {
		return read_stop(c, engine_refuse(.Authority))
	}
	return engine_ok()
}

// lifetime: the owner, all descriptors and pins, and c borrow through the
// synchronous read. The enclosing forward occurrence retains the same latch
// across calls. Close errors belong to the scan and join the latch separately.
@(private)
source_copy_list_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool) -> Engine_Outcome {
	if ready := source_copy_scan_ready(c, o); engine_bad(ready) do return ready
	if !outer {
		if parent < .Candidate || parent > .Icon || source_copy_kind(parent) != .Directory {
			return read_stop(c, engine_refuse(.Invalid))
		}
		node := &o._nodes[parent]
		if !node.owned || !node.open do return read_stop(c, source_copy_error(.Recovery_Required))
	}
	out := source_copy_list_impl(o, parent, outer, true, c)
	return read_stop(c, out) if engine_bad(out) else out
}

@(private)
source_copy_edges_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner) -> Engine_Outcome {
	if ready := source_copy_scan_ready(c, o); engine_bad(ready) do return ready
	out := source_copy_error(source_copy_edges_impl(o, true, c))
	return read_stop(c, out) if engine_bad(out) else out
}

// The existing custody callback still runs once, at its original forward
// site. It returns no clock sample, so it cannot refresh the progress budget.
@(private)
source_copy_check_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner) -> Engine_Outcome {
	if ready := source_copy_scan_ready(c, o); engine_bad(ready) do return ready
	if o._custody.current == nil do return read_stop(c, engine_refuse(.Authority))
	out := source_copy_check_impl(o, .Forward, true, c)
	return read_stop(c, out) if engine_bad(out) else out
}

@(private)
source_copy_list_impl :: proc(o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool,
                             $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	return source_copy_scan(o, parent, outer, checked, c, posix.fdopendir, posix.readdir, posix.close, posix.closedir)
}

@(private = "file")
source_copy_scan :: proc(
	o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool, $checked: bool, c: ^Read_Checks,
	$to_stream: type_of(posix.fdopendir), $read: type_of(posix.readdir),
	$close_fd: type_of(posix.close), $close_stream: type_of(posix.closedir),
) -> Engine_Outcome {
	fd := o._parent if outer else o._nodes[parent].fd
	scan, opened := held_tree_open_impl(fd, ".", true, checked, c)
	if opened != .None do return source_copy_error(opened)

	err: dd.Error
	stream: posix.DIR
	if !read_tree_progress(checked, c, 0) {
		err = .Invalid
	} else {
		when checked { interruptions: int }
		for {
			if !read_tree_progress(checked, c, 1) {
				err = .Invalid
				break
			}
			stream = to_stream(scan)
			if stream != nil do break
			why := posix.errno()
			if why != .EINTR {
				err = .IO
				break
			}
			when checked {
				if !read_file_interrupted(c, &interruptions) {
					err = .Invalid
					break
				}
			}
		}
	}
	if stream == nil do return source_copy_error(err, .IO if close_fd(scan) != .OK else .None)

	// Successful fdopendir transfers scan before the next veto. Close the
	// stream exactly once, including after any error or veto.
	err = .Invalid
	if read_tree_progress(checked, c, 0) {
		err = source_copy_scan_entries(o, parent, outer, stream, checked, c, read)
	}
	cleanup := dd.Error.IO if close_stream(stream) != .OK else dd.Error.None
	if err == .None && cleanup == .None && !read_tree_progress(checked, c, 0) do err = .Invalid
	return source_copy_error(err, cleanup)
}

@(private = "file")
source_copy_scan_entries :: proc(
	o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool, stream: posix.DIR,
	$checked: bool, c: ^Read_Checks, $read: type_of(posix.readdir),
) -> dd.Error {
	seen: [Source_Copy_Slot]bool
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		posix.set_errno(.NONE)
		entry := read(stream)
		why := posix.errno()
		if entry == nil {
			if why == .EINTR {
				when checked {
					if !read_file_interrupted(c, &interruptions) do return .Invalid
				}
				continue
			}
			if why != .NONE do return .IO
			break
		}
		when checked { interruptions = 0 }
		if err := source_copy_scan_entry(o, parent, outer, entry, &seen); err != .None do return err
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
	for slot in Source_Copy_Slot {
		child := (slot == .Candidate) if outer else (slot != .Candidate && source_copy_parent_slot(slot) == parent)
		if child && seen[slot] != o._nodes[slot].owned do return .Membership
	}
	return .None
}

@(private = "file")
source_copy_scan_entry :: proc(
	o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool, entry: ^posix.dirent, seen: ^[Source_Copy_Slot]bool,
) -> dd.Error {
	n := int(entry.d_namelen)
	if n < 1 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
	   entry.d_name[n] != 0 {
		return .Membership
	}
	// lifetime: name borrows this dirent only through its classification,
	// before a progress callback or the next readdir can run.
	name, inode := string(entry.d_name[:n]), u64(entry.d_ino)
	if name == "." || name == ".." do return .None
	if outer {
		leaf := string(source_copy_leaf(o, .Candidate))
		candidate := &o._nodes[.Candidate]
		if !strings.equal_fold(name, leaf) && (!candidate.owned || inode != candidate.creation.identity.id.inode) {
			return .None
		}
		if seen[.Candidate] || !candidate.owned || name != leaf || inode != candidate.creation.identity.id.inode {
			return .Identity
		}
		seen[.Candidate] = true
		return .None
	}
	for slot in Source_Copy_Slot {
		node := &o._nodes[slot]
		if slot == .Candidate || source_copy_parent_slot(slot) != parent || !node.owned ||
		   name != string(source_copy_leaf(o, slot)) {
			continue
		}
		if seen[slot] || inode != node.creation.identity.id.inode do break
		seen[slot] = true
		return .None
	}
	return .Membership
}

@(private)
source_copy_edges_impl :: proc(o: ^Source_Copy_Owner, $checked: bool, c: ^Read_Checks) -> dd.Error {
	root: posix.stat_t
	if err := held_tree_fd_stat_impl(o._parent, &root, checked, c); err != .None do return err
	if !held_tree_stable(root, o._parent_stat) do return .Identity
	if !read_tree_progress(checked, c, 0) do return .Invalid
	for slot in Source_Copy_Slot {
		node := &o._nodes[slot]
		if !node.owned do continue
		if !node.open do return .Recovery_Required
		held, named: posix.stat_t
		if err := held_tree_fd_stat_impl(node.fd, &held, checked, c); err != .None do return err
		if !read_tree_progress(checked, c, 0) do return .Invalid
		if err := held_tree_named_impl(source_copy_parent_fd(o, slot), source_copy_leaf(o, slot), &named, checked, c);
		   err != .None {
			return err
		}
		if held_tree_identity(held) != node.creation.identity || !held_tree_stable(node.stat, held) ||
		   !held_tree_stable(held, named) {
			return .Identity
		}
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
	return .None
}

@(private)
source_copy_check_impl :: proc(o: ^Source_Copy_Owner, purpose: Source_Copy_Purpose,
                              $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	when checked {
		if before := read_tick(c, 1); engine_bad(before) do return before
		// Detect reentry with the borrowed latch while the original current
		// callback is running, as for the local and poll adapters.
		c.checking = true
	}
	now := source_copy_current(o, purpose)
	when checked { c.checking = false }
	if engine_bad(now) do return now
	when checked {
		if after := read_tick(c, 0); engine_bad(after) do return after
	}
	if err := source_copy_edges_impl(o, checked, c); err != .None do return source_copy_error(err)
	if outer := source_copy_list_impl(o, .Candidate, true, checked, c); engine_bad(outer) do return outer
	for slot in Source_Copy_Slot {
		node := &o._nodes[slot]
		if !node.owned do continue
		scope := source_copy_scope(o, slot)
		ticket := source_copy_ticket(o, slot, scope)
		obs: Held_Metadata_Observation
		fail: Held_Metadata_Failure
		when checked {
			if !read_tree_progress(checked, c, 1) do return source_copy_error(.Invalid)
			obs, fail = held_metadata_reobserve_checked(c, node.fd, scope, ticket, nil)
		} else {
			obs, fail = held_metadata_reobserve(node.fd, scope, ticket, nil)
		}
		if fail != {} do return source_copy_error(fail.primary, fail.cleanup)
		if err := held_metadata_compare(&obs, scope, node.creation.identity.id, .Creation_Pin,
			&node.creation, ticket, {}); err != .None {
			return source_copy_error(err)
		}
		if !read_tree_progress(checked, c, 0) do return source_copy_error(.Invalid)
		if scope.kind == .Directory {
			if children := source_copy_list_impl(o, slot, false, checked, c); engine_bad(children) do return children
		}
	}
	return source_copy_error(source_copy_edges_impl(o, checked, c))
}

when ODIN_TEST {
	@(private)
	source_copy_test_scan :: proc(
		c: ^Read_Checks, o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool,
		$to_stream: type_of(posix.fdopendir), $read: type_of(posix.readdir),
		$close_fd: type_of(posix.close), $close_stream: type_of(posix.closedir),
	) -> Engine_Outcome {
		if ready := source_copy_scan_ready(c, o); engine_bad(ready) do return ready
		out := source_copy_scan(o, parent, outer, true, c, to_stream, read, close_fd, close_stream)
		return read_stop(c, out) if engine_bad(out) else out
	}
}
