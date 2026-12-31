#+build darwin
package imagenative

import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"

@(private)
SOURCE_COPY_OPEN_DIR :: posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .DIRECTORY}

// Scan a private directory from a fresh position. For the borrowed release
// parent only the attempt's name and possible aliases are in scope.
@(private)
source_copy_list :: proc(o: ^Source_Copy_Owner, parent: Source_Copy_Slot, outer: bool) -> Engine_Outcome {
	fd := o._parent if outer else o._nodes[parent].fd
	scan: posix.FD
	for {
		scan = posix.openat(fd, ".", SOURCE_COPY_OPEN_DIR)
		if scan >= 0 do break
		if posix.errno() != .EINTR do return source_copy_error(.IO)
	}
	stream: posix.DIR
	for {
		stream = posix.fdopendir(scan)
		if stream != nil do break
		if posix.errno() == .EINTR do continue
		return source_copy_error(.IO, .IO if posix.close(scan) != .OK else .None)
	}
	seen: [Source_Copy_Slot]bool
	err: dd.Error
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.errno() == .EINTR do continue
			if posix.errno() != .NONE do err = .IO
			break
		}
		n := int(entry.d_namelen)
		if n < 1 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
		   entry.d_name[n] != 0 {
			err = .Membership
			break
		}
		// lifetime: name borrows the current dirent until the next read.
		name, inode := string(entry.d_name[:n]), u64(entry.d_ino)
		if name == "." || name == ".." do continue
		if outer {
			leaf := string(source_copy_leaf(o, .Candidate))
			candidate := &o._nodes[.Candidate]
			if !strings.equal_fold(name, leaf) && (!candidate.owned || inode != candidate.creation.identity.id.inode) {
				continue
			}
			if seen[.Candidate] || !candidate.owned || name != leaf || inode != candidate.creation.identity.id.inode {
				err = .Identity
				break
			}
			seen[.Candidate] = true
			continue
		}
		matched := false
		for slot in Source_Copy_Slot {
			node := &o._nodes[slot]
			if slot == .Candidate || source_copy_parent_slot(slot) != parent || !node.owned ||
			   name != string(source_copy_leaf(o, slot)) {
				continue
			}
			if seen[slot] || inode != node.creation.identity.id.inode do break
			seen[slot], matched = true, true
			break
		}
		if !matched {
			err = .Membership
			break
		}
	}
	if err == .None {
		for slot in Source_Copy_Slot {
			child := (slot == .Candidate) if outer else (slot != .Candidate && source_copy_parent_slot(slot) == parent)
			if child && seen[slot] != o._nodes[slot].owned {
				err = .Membership
				break
			}
		}
	}
	return source_copy_error(err, .IO if posix.closedir(stream) != .OK else .None)
}

@(private)
source_copy_edges :: proc(o: ^Source_Copy_Owner) -> dd.Error {
	root: posix.stat_t
	if err := held_tree_fd_stat(o._parent, &root); err != .None do return err
	if !held_tree_stable(root, o._parent_stat) do return .Identity
	for slot in Source_Copy_Slot {
		node := &o._nodes[slot]
		if !node.owned do continue
		if !node.open do return .Recovery_Required
		held, named: posix.stat_t
		if err := held_tree_fd_stat(node.fd, &held); err != .None do return err
		if err := held_tree_named(source_copy_parent_fd(o, slot), source_copy_leaf(o, slot), &named); err != .None {
			return err
		}
		if held_tree_identity(held) != node.creation.identity || !held_tree_stable(node.stat, held) ||
		   !held_tree_stable(held, named) {
			return .Identity
		}
	}
	return .None
}

@(private)
source_copy_check :: proc(o: ^Source_Copy_Owner, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	if now := source_copy_current(o, purpose); engine_bad(now) do return now
	if err := source_copy_edges(o); err != .None do return source_copy_error(err)
	if outer := source_copy_list(o, .Candidate, true); engine_bad(outer) do return outer
	for slot in Source_Copy_Slot {
		node := &o._nodes[slot]
		if !node.owned do continue
		scope := source_copy_scope(o, slot)
		ticket := source_copy_ticket(o, slot, scope)
		obs, fail := held_metadata_reobserve(node.fd, scope, ticket, nil)
		if fail != {} do return source_copy_error(fail.primary, fail.cleanup)
		if fail := held_metadata_compare(&obs, scope, node.creation.identity.id, .Creation_Pin,
			&node.creation, ticket, {}); fail != .None {
			return source_copy_error(fail)
		}
		if scope.kind == .Directory {
			if children := source_copy_list(o, slot, false); engine_bad(children) do return children
		}
	}
	return source_copy_error(source_copy_edges(o))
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
