package imagenative

import dd "../../desktopdelivery"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private = "file")
HELD_SET_OPEN_FLAGS :: posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}

@(private = "file")
held_set_check_stat :: proc(plan: ^Held_Set_Plan, node: Held_Set_Node, observed: Held_File_Stamp) -> dd.Error {
	expected := plan.nodes[node].stat
	if observed.id != expected.id do return .Identity
	if err := held_set_profile(observed, plan.uid, node); err != .None do return err
	if observed != expected do return .Identity
	return .None
}

@(private = "file")
held_set_check_fd :: proc(
	plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node, observed: ^dd.Root_ID = nil,
) -> dd.Error {
	stat, err := held_file_stat(fds[node])
	if err != .None do return held_set_file_error(err)
	if checked := held_set_check_stat(plan, node, stat); checked != .None do return checked
	if observed != nil do observed^ = stat.id
	return .None
}

@(private = "file")
held_set_check_name :: proc(plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node) -> dd.Error {
	slot := &plan.nodes[node]
	stat, err := held_file_at(fds[slot.parent], cstring(raw_data(slot.name[:])))
	if err != .None do return held_set_file_error(err)
	return held_set_check_stat(plan, node, stat)
}

@(private = "file")
held_set_edge :: proc(plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node) -> dd.Error {
	parent := plan.nodes[node].parent
	if err := held_set_check_fd(plan, fds, parent); err != .None do return err
	if err := held_set_check_name(plan, fds, node); err != .None do return err
	if err := held_set_check_fd(plan, fds, node); err != .None do return err
	if err := held_set_check_name(plan, fds, node); err != .None do return err
	return held_set_check_fd(plan, fds, parent)
}

@(private)
held_set_open :: proc(plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node) -> Held_Set_Failure {
	slot := &plan.nodes[node]
	if err := held_set_check_fd(plan, fds, slot.parent); err != .None do return {primary = err}
	if err := held_set_check_name(plan, fds, node); err != .None do return {primary = err}
	flags := HELD_SET_OPEN_FLAGS
	if node == .Casks do flags += {.DIRECTORY}
	for {
		fd := posix.openat(fds[slot.parent], cstring(raw_data(slot.name[:])), flags)
		if fd >= 0 {
			fds[node] = fd
			break
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return {primary = .Identity}
		case: return {primary = .IO}
		}
	}
	return {primary = held_set_edge(plan, fds, node)}
}

@(private = "file")
Held_Set_Seen :: bit_set[Held_Set_Node]

@(private = "file")
held_set_listing :: proc(
	plan: ^Held_Set_Plan, fd: posix.FD, directory: Held_Set_Node, expected: Held_Set_Seen,
) -> Held_Set_Failure {
	listing: posix.FD
	for {
		listing = posix.openat(fd, ".", HELD_SET_OPEN_FLAGS + {.DIRECTORY})
		if listing >= 0 do break
		if posix.errno() != .EINTR do return {primary = .IO}
	}
	stamp, read := held_file_stat(listing)
	checked := held_set_file_error(read)
	if checked == .None do checked = held_set_check_stat(plan, directory, stamp)
	if checked != .None {
		cleanup := dd.Error.None if posix.close(listing) == .OK else .IO
		return {checked, cleanup}
	}
	dir: posix.DIR
	for {
		dir = posix.fdopendir(listing)
		if dir != nil do break
		if posix.errno() != .EINTR {
			cleanup := dd.Error.None if posix.close(listing) == .OK else .IO
			return {.IO, cleanup}
		}
	}
	primary := held_set_listing_read(plan, dir, expected, directory != .Parent)
	cleanup := dd.Error.None if posix.closedir(dir) == .OK else .IO
	return {primary, cleanup}
}

@(private = "file")
held_set_listing_read :: proc(
	plan: ^Held_Set_Plan, dir: posix.DIR, expected: Held_Set_Seen, closed_set: bool,
) -> dd.Error {
	seen: Held_Set_Seen
	for {
		posix.errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			why := posix.errno()
			if why == .EINTR do continue
			if why != .NONE do return .IO
			return .None if expected == seen else .Identity
		}
		n := int(entry.d_namelen)
		record := int(entry.d_reclen)
		if n <= 0 || n > 255 || n >= len(entry.d_name) ||
		   record <= int(offset_of(posix.dirent, d_name)) + n || record > size_of(posix.dirent) ||
		   entry.d_name[n] != 0 {
			return .IO
		}
		name := string(entry.d_name[:n])
		if strings.index_byte(name, 0) >= 0 || strings.index_byte(name, '/') >= 0 do return .IO
		if name == "." || name == ".." do continue

		matched := false
		for node in expected {
			slot := &plan.nodes[node]
			exact := name == held_set_leaf(slot)
			same_inode := u64(entry.d_ino) == slot.stat.id.inode
			if !exact && !same_inode do continue
			if !exact || !same_inode || node in seen do return .Identity
			seen += {node}
			matched = true
			break
		}
		if closed_set && !matched do return .Identity
	}
}

@(private)
held_set_directory :: proc(plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node) -> Held_Set_Failure {
	if err := held_set_edge(plan, fds, node); err != .None do return {primary = err}
	if node == .Root {
		err := held_set_listing(plan, fds[.Parent], .Parent, {.Root})
		if err != {} do return err
		if edge := held_set_edge(plan, fds, node); edge != .None do return {primary = edge}
	}

	if metadata := held_set_check_metadata(plan, fds[node], node); metadata != {} do return metadata
	if edge := held_set_edge(plan, fds, node); edge != .None do return {primary = edge}
	expected := Held_Set_Seen{.Cask}
	if node == .Root {
		expected = {.Image, .Checksum, .Manifest}
		if plan.with_cask do expected += {.Casks}
	}
	if listed := held_set_listing(plan, fds[node], node, expected); listed != {} do return listed
	return {primary = held_set_edge(plan, fds, node)}
}

@(private = "file")
held_set_policy :: proc(plan: ^Held_Set_Plan, node: Held_Set_Node) -> (Held_Metadata_Policy, ^Held_Metadata_Pin) {
	if node == .Image && plan.candidate do return .Absence_Only, nil
	return .Creation_Pin, &plan.nodes[node].creation
}

@(private = "file")
held_set_check_metadata :: proc(plan: ^Held_Set_Plan, fd: posix.FD, node: Held_Set_Node) -> Held_Set_Failure {
	stat := plan.nodes[node].stat
	scope := held_set_scope(plan, node)
	policy, pin := held_set_policy(plan, node)
	ticket := Held_Metadata_Ticket{mode = .No_Ticket}
	observed, err := held_metadata_reobserve(fd, scope, ticket, nil)
	if err != {} do return {err.primary, err.cleanup}
	if observed.identity != held_set_identity(stat) do return {primary = .Identity}
	return {primary = held_metadata_compare(&observed, scope, stat.id, policy, pin, ticket, {})}
}

@(private)
held_set_walk :: proc(
	plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, measured: ^Engine_Set, after_reads: bool,
) -> Held_Set_Failure {
	if err := held_set_directory(plan, fds, .Root); err != {} do return err
	if plan.with_cask {
		if err := held_set_directory(plan, fds, .Casks); err != {} do return err
	}
	for node in HELD_SET_FILES {
		if !held_set_active(plan, node) do continue
		if err := held_set_edge(plan, fds, node); err != .None do return {primary = err}
		if after_reads {
			if err := held_set_check_metadata(plan, fds[node], node); err != {} do return err
			if err := held_set_edge(plan, fds, node); err != .None do return {primary = err}
		}
	}
	// Collect the observed directory identities and end at the original parent.
	if err := held_set_edge(plan, fds, .Root); err != .None do return {primary = err}
	if err := held_set_check_fd(plan, fds, .Root, &measured.root); err != .None do return {primary = err}
	if plan.with_cask {
		if err := held_set_check_fd(plan, fds, .Casks, &measured.casks_dir); err != .None do return {primary = err}
	}
	return {primary = held_set_check_fd(plan, fds, .Parent, &measured.parent)}
}

@(private)
held_set_read_file :: proc(
	plan: ^Held_Set_Plan, fds: ^[Held_Set_Node]posix.FD, node: Held_Set_Node, retain: bool,
	allocator: mem.Allocator,
) -> (Held_File_Observation, Held_Set_Failure) {
	if edge := held_set_edge(plan, fds, node); edge != .None do return {}, {primary = edge}
	slot := &plan.nodes[node]
	scope := held_set_scope(plan, node)
	policy, creation := held_set_policy(plan, node)
	input := Held_File_Request{
		parent_id = scope.parent, leaf = held_set_leaf(slot), uid = plan.uid, mode = 0o600,
		max_length = held_set_limit(node), expected = slot.file, metadata_scope = scope,
		metadata_policy = policy, creation_pin = creation, ticket = {mode = .No_Ticket},
		retain = retain,
	}
	detail: Held_File_Failure
	out, err := observe_held_file(fds[slot.parent], fds[node], input, allocator, &detail)
	if err == .Cleanup do return {}, {held_set_file_error(detail.primary), held_set_file_error(detail.cleanup)}
	if err != .None do return {}, {primary = held_set_file_error(err)}

	primary: dd.Error
	if out.pin != slot.file || (retain && u64(len(out.bytes)) != slot.file.content.length) ||
	   (!retain && out.bytes != nil) {
		primary = .Pin
	}
	if primary != .None {
		cleanup := held_set_file_error(destroy_held_file(&out))
		return {}, {primary, cleanup}
	}
	return out, {}
}

// Match the existing file observer's private error projection.
@(private)
held_set_file_error :: proc(err: Held_File_Error) -> dd.Error {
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
