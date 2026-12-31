#+build darwin
package imagenative

import "core:sys/posix"
import dd "../../desktopdelivery"

// lifetime: the owner, nodes, descriptors and checks borrow through this
// synchronous pass. The caller keeps one latch across every scan and edge pass.
@(private)
source_walk_list_checked :: proc(
	c: ^Read_Checks, o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, parent: Source_Copy_Slot,
) -> Engine_Outcome {
	if c == nil || c.failure == nil do return read_stop(c, engine_refuse(.Authority))
	return source_walk_list_impl(o, nodes, parent, true, c)
}

// lifetime: the same held nodes, named route and checks are borrowed across
// this pass. Only a clean outcome permits a further observation.
@(private)
source_walk_edges_checked :: proc(
	c: ^Read_Checks, o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes,
) -> Engine_Outcome {
	if c == nil || c.failure == nil do return read_stop(c, engine_refuse(.Authority))
	return source_walk_scan_outcome(source_walk_edges_impl(o, nodes, true, c), .None, true, c)
}

@(private = "file")
source_walk_scan_outcome :: proc(primary, cleanup: dd.Error, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	out := source_copy_error(primary, cleanup)
	when checked {
		// A veto's .Invalid placeholder cannot displace the full saved
		// outcome. read_stop also attaches the first actual release error.
		if engine_bad(out) do return read_stop(c, out)
	}
	return out
}

@(private)
source_walk_list_impl :: proc(
	o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, parent: Source_Copy_Slot,
	$checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	return source_walk_list_scan(o, nodes, parent, checked, c,
		posix.fdopendir, posix.readdir, posix.closedir, posix.close)
}

// Static syscall bindings let the tests exercise failure and release with
// real descriptor custody.
@(private)
source_walk_list_scan :: proc(
	o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, parent: Source_Copy_Slot,
	$checked: bool, c: ^Read_Checks,
	$open_stream: type_of(posix.fdopendir), $read: type_of(posix.readdir),
	$close_stream: type_of(posix.closedir), $close_scan: type_of(posix.close),
) -> Engine_Outcome {
	// Open dot for a new position on the independently held route.
	scan, err := held_tree_open_impl(nodes[parent].fd, ".", true, checked, c)
	if err != .None do return source_walk_scan_outcome(err, .None, checked, c)

	stream: posix.DIR
	when checked { interruptions: int }
	if !read_tree_progress(checked, c, 0) do err = .Invalid
	for err == .None {
		if !read_tree_progress(checked, c, 1) {
			err = .Invalid
			break
		}
		stream = open_stream(scan)
		if stream != nil do break
		if posix.errno() != .EINTR {
			err = .IO
			break
		}
		when checked {
			if !read_file_interrupted(c, &interruptions) do err = .Invalid
		}
	}
	if stream == nil {
		cleanup := dd.Error.IO if close_scan(scan) != .OK else dd.Error.None
		return source_walk_scan_outcome(err, cleanup, checked, c)
	}

	// fdopendir transferred scan before any check can veto. Close exactly
	// once and include the release outcome even if entry processing stopped.
	err = .Invalid
	if read_tree_progress(checked, c, 0) {
		err = source_walk_list_entries(o, stream, parent, checked, c, read)
	}
	cleanup := dd.Error.IO if close_stream(stream) != .OK else dd.Error.None
	if err == .None && cleanup == .None && !read_tree_progress(checked, c, 0) do err = .Invalid
	return source_walk_scan_outcome(err, cleanup, checked, c)
}

@(private = "file")
source_walk_list_entries :: proc(
	o: ^Source_Copy_Owner, stream: posix.DIR, parent: Source_Copy_Slot, $checked: bool, c: ^Read_Checks,
	$read: type_of(posix.readdir),
) -> dd.Error {
	seen: [Source_Copy_Slot]bool
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		posix.set_errno(.NONE)
		entry := read(stream)
		if entry == nil {
			why := posix.errno()
			if why == .NONE do break
			if why != .EINTR do return .IO
			when checked {
				if !read_file_interrupted(c, &interruptions) do return .Invalid
			}
			continue
		}
		n := int(entry.d_namelen)
		if n < 1 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
		   entry.d_name[n] != 0 {
			return .Membership
		}
		// lifetime: consume name and inode before the next progress callback
		// or read. The fixed slot table admits each exact child once.
		name := string(entry.d_name[:n])
		if name != "." && name != ".." {
			matched := false
			for slot in Source_Copy_Slot {
				if slot == .Candidate || source_copy_parent_slot(slot) != parent ||
				   name != string(source_copy_leaf(o, slot)) {
					continue
				}
				if seen[slot] || u64(entry.d_ino) != o._nodes[slot].creation.identity.id.inode do break
				seen[slot], matched = true, true
				break
			}
			if !matched do return .Membership
		}
		when checked { interruptions = 0 }
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
	// EOF only succeeds after all required children were observed.
	for slot in Source_Copy_Slot {
		if slot != .Candidate && source_copy_parent_slot(slot) == parent && !seen[slot] do return .Membership
	}
	return .None
}

@(private)
source_walk_edges_impl :: proc(
	o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	root: posix.stat_t
	if err := held_tree_fd_stat_impl(o._parent, &root, checked, c); err != .None do return err
	if !held_tree_stable(root, o._parent_stat) do return .Identity
	if !read_tree_progress(checked, c, 0) do return .Invalid
	for slot in Source_Copy_Slot {
		node := &nodes[slot]
		held, named: posix.stat_t
		if err := held_tree_fd_stat_impl(node.fd, &held, checked, c); err != .None do return err
		if !read_tree_progress(checked, c, 0) do return .Invalid
		if err := held_tree_named_impl(source_walk_parent(o, nodes, slot), source_copy_leaf(o, slot), &named, checked, c); err != .None {
			return err
		}
		if !held_tree_stable(node.stat, held) || !held_tree_stable(held, named) do return .Identity
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
	return .None
}
