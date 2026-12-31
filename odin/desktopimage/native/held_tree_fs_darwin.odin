#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

@(private)
held_tree_hash :: proc(bytes: []u8) -> (digest: dd.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}

@(private)
held_tree_identity :: proc(s: posix.stat_t) -> Held_Metadata_Identity {
	return {{u64(u32(s.st_dev)), u64(s.st_ino)}, s.st_gen, s.st_birthtimespec}
}

@(private)
held_tree_stable :: proc(a, b: posix.stat_t) -> bool {
	return held_tree_identity(a) == held_tree_identity(b) && a.st_mode == b.st_mode &&
	       a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_size == b.st_size &&
	       a.st_nlink == b.st_nlink && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim &&
	       a.st_flags == b.st_flags
}

@(private)
held_tree_fd_stat :: proc(fd: posix.FD, out: ^posix.stat_t) -> dd.Error {
	return held_tree_fd_stat_impl(fd, out, false, nil)
}

// A stat used for a comparison returns to the caller before the success
// sample, so a mismatch already visible in that stat keeps precedence.
@(private)
held_tree_fd_stat_impl :: proc(fd: posix.FD, out: ^posix.stat_t, $checked: bool, c: ^Read_Checks) -> dd.Error {
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		if posix.fstat(fd, out) == .OK do return .None
		if posix.errno() != .EINTR do return .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return .Invalid
		}
	}
}

@(private)
held_tree_named :: proc(fd: posix.FD, leaf: cstring, out: ^posix.stat_t) -> dd.Error {
	return held_tree_named_impl(fd, leaf, out, false, nil)
}

@(private)
held_tree_named_impl :: proc(fd: posix.FD, leaf: cstring, out: ^posix.stat_t, $checked: bool, c: ^Read_Checks) -> dd.Error {
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		if posix.fstatat(fd, leaf, out, {.SYMLINK_NOFOLLOW}) == .OK do return .None
		#partial switch posix.errno() {
		case .EINTR:
			when checked {
				if !read_file_interrupted(c, &interruptions) do return .Invalid
			}
		case .ENOENT: return .Membership
		case: return .IO
		}
	}
}

@(private)
held_tree_open_impl :: proc(parent: posix.FD, leaf: cstring, directory: bool,
                            $checked: bool, c: ^Read_Checks) -> (posix.FD, dd.Error) {
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if directory do flags += {.DIRECTORY}
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return -1, .Invalid
		fd := posix.openat(parent, leaf, flags)
		if fd >= 0 do return fd, .None
		if posix.errno() != .EINTR do return fd, .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return -1, .Invalid
		}
	}
}

@(private = "file")
held_tree_open :: proc(parent: posix.FD, leaf: cstring, directory: bool) -> posix.FD {
	fd, _ := held_tree_open_impl(parent, leaf, directory, false, nil)
	return fd
}

@(private)
held_tree_open_node :: proc(node: ^Held_Tree_Node, parent: posix.FD, leaf: cstring,
                            directory: bool, mode: u16, id: dd.Root_ID, owner: posix.uid_t,
                            max_bytes: u64) -> dd.Error {
	return held_tree_open_node_impl(node, parent, leaf, directory, mode, id, owner, max_bytes, false, nil)
}

@(private)
held_tree_open_node_impl :: proc(node: ^Held_Tree_Node, parent: posix.FD, leaf: cstring,
                                 directory: bool, mode: u16, id: dd.Root_ID, owner: posix.uid_t,
                                 max_bytes: u64, $checked: bool, c: ^Read_Checks) -> dd.Error {
	named: posix.stat_t
	if err := held_tree_named_impl(parent, leaf, &named, checked, c); err != .None do return err
	kind: u16 = 0o040000 if directory else 0o100000
	if transmute(u16)named.st_mode != (kind | mode) || named.st_flags != 0 do return .Metadata
	if held_tree_identity(named).id != id || named.st_uid != owner || named.st_nlink == 0 do return .Identity
	if !directory {
		if named.st_nlink != 1 do return .Identity
		if named.st_size <= 0 || u64(named.st_size) > max_bytes do return .Bounds
	}
	if !read_tree_progress(checked, c, 0) do return .Invalid
	fd, opened := held_tree_open_impl(parent, leaf, directory, checked, c)
	if opened != .None do return opened
	node.fd, node.open = fd, true
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if err := held_tree_fd_stat_impl(fd, &node.stat, checked, c); err != .None do return err
	if !held_tree_stable(named, node.stat) do return .Identity
	return .None if read_tree_progress(checked, c, 0) else .Invalid
}

@(private)
held_tree_list :: proc(walk: ^Held_Tree_Walk, fd: posix.FD, slot: Held_Tree_Slot, enclosing := false, outer := false) -> ([Held_Tree_Slot]u64, dd.Error) {
	return held_tree_list_impl(walk, fd, slot, enclosing, outer, false, nil, posix.readdir, posix.closedir)
}

@(private)
held_tree_list_impl :: proc(
	walk: ^Held_Tree_Walk, fd: posix.FD, slot: Held_Tree_Slot, enclosing, outer: bool,
	$checked: bool, c: ^Read_Checks, $read: type_of(posix.readdir), $close: type_of(posix.closedir),
) -> ([Held_Tree_Slot]u64, dd.Error) {
	expected: [Held_Tree_Slot]bool
	for spec, child in HELD_TREE_LAYOUT {
		expected[child] = (child == .App) if enclosing else
			(child != .App && spec.parent == slot && (child != .Ticket || walk.include_ticket))
	}

	// Opening "." gives each scan an independent directory position.
	scan, opened := held_tree_open_impl(fd, ".", true, checked, c)
	if opened != .None do return {}, opened
	if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) {
		if posix.close(scan) != .OK && walk.cleanup == .None do walk.cleanup = .IO
		return {}, .Invalid
	}
	// fdopendir has no retry in this reader.
	stream := posix.fdopendir(scan)
	if stream == nil {
		if posix.close(scan) != .OK && walk.cleanup == .None do walk.cleanup = .IO
		return {}, .IO
	}

	inodes: [Held_Tree_Slot]u64
	err := dd.Error.Invalid
	if read_tree_progress(checked, c, 0) {
		err = held_tree_list_entries(walk, stream, expected, &inodes, outer, checked, c, read)
	}
	// fdopendir transferred ownership. Close exactly once even after veto.
	if close(stream) != .OK && walk.cleanup == .None do walk.cleanup = .IO
	if err != .None do return {}, err
	for required, child in expected {
		if required && inodes[child] == 0 do return {}, .Membership
	}
	when checked {
		if walk.cleanup != .None do return {}, .None
	}
	if !read_tree_progress(checked, c, 0) do return {}, .Invalid
	return inodes, .None
}

@(private = "file")
held_tree_list_entries :: proc(
	walk: ^Held_Tree_Walk, stream: posix.DIR, expected: [Held_Tree_Slot]bool,
	inodes: ^[Held_Tree_Slot]u64, outer: bool, $checked: bool, c: ^Read_Checks,
	$read: type_of(posix.readdir),
) -> dd.Error {
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		posix.set_errno(.NONE)
		entry := read(stream)
		if entry == nil {
			why := posix.errno()
			if why != .EINTR do return .None if why == .NONE else .IO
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
		// lifetime: consume spelling and copy the inode before another
		// readdir or progress callback can invalidate the borrowed entry.
		name := string(entry.d_name[:n])
		inode := u64(entry.d_ino)
		if name != "." && name != ".." {
			if outer {
				if name == walk.pins.enclosing {
					if inodes[.App] != 0 || inode == 0 do return .Membership
					inodes[.App] = inode
				}
			} else {
				matched := false
				for spec, child in HELD_TREE_LAYOUT {
					if !expected[child] || name != string(spec.leaf) do continue
					if inodes[child] != 0 || inode == 0 do break
					inodes[child] = inode
					matched = true
					break
				}
				if !matched do return .Membership
			}
		}
		when checked { interruptions = 0 }
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
}

@(private)
held_tree_match_bytes :: proc(fd: posix.FD, expected: []u8) -> dd.Error {
	return held_tree_match_bytes_impl(fd, expected, false, nil, held_file_system_pread)
}

@(private)
held_tree_match_bytes_impl :: proc(
	fd: posix.FD, expected: []u8, $checked: bool, c: ^Read_Checks,
	$pread: type_of(held_file_system_pread), pread_data: rawptr = nil,
) -> dd.Error {
	buffer: [16 * 1024]u8
	offset := 0
	when checked { interruptions: int }
	for {
		count := min(len(buffer), len(expected) - offset)
		when checked {
			count = int(min(u64(count), READ_FILE_BYTE_LIMIT - u64(offset) % READ_FILE_BYTE_LIMIT))
		}
		if !read_tree_progress(checked, c, 1) do return .Invalid
		n, why := pread(pread_data, fd, buffer[:max(1, count)], u64(offset))
		if n < 0 {
			if why != .EINTR do return .IO
			when checked {
				if !read_file_interrupted(c, &interruptions) do return .Invalid
			}
			continue
		}
		if count == 0 {
			if n != 0 do return .Bounds
			return .None if read_tree_progress(checked, c, 0) else .Invalid
		}
		if n == 0 || n > count do return .Bounds
		if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) do return .Invalid
		if string(buffer[:n]) != string(expected[offset:offset+n]) do return .Pin
		offset += n
		when checked {
			interruptions = 0
			if !read_file_progress(c, 0, offset < len(expected) && u64(offset) % READ_FILE_BYTE_LIMIT == 0) {
				return .Invalid
			}
		}
	}
}

@(private)
held_tree_scope :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, path: ^[image.MAX_INVENTORY_PATH]u8) -> Held_Metadata_Scope {
	spec := held_tree_spec(slot)
	containing := walk.parent_stat if slot == .App else walk.nodes[spec.parent].stat
	root := walk.result.parent_id
	n := 0
	if walk.pins != nil {
		root = walk.pins.root_id
		n = copy(path[:], walk.pins.enclosing)
		path[n] = '/'
		n += 1
	}
	n += copy(path[n:], dd.BUNDLE_NAME)
	if spec.path != "" {
		path[n] = '/'
		n += 1
		n += copy(path[n:], spec.path)
	}
	return {
		run = walk.mount.run, attempt = walk.mount.attempt, request = walk.mount.request,
		root = root, parent = held_tree_identity(containing).id, slot = string(path[:n]),
		kind = .Directory if spec.kind == .Directory else .File,
	}
}

@(private)
held_tree_ticket :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, scope: Held_Metadata_Scope) -> (Held_Metadata_Ticket, Held_Metadata_Ticket_Check) {
	if walk.attribute_name == "" || slot != walk.attribute_slot do return {mode = .No_Ticket}, {}
	if !walk.has_attribute do return {mode = .Forbidden, host = scope.slot, name = walk.attribute_name}, {}
	return {mode = .Required, host = scope.slot, name = walk.attribute_name}, walk.ticket_check
}

@(private)
held_tree_node_pin :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> Held_Tree_Node_Pin {
	if walk.pins == nil do return {policy = .Absence_Only}
	return walk.pins.members[slot]
}

@(private)
held_tree_check_metadata :: proc(walk: ^Held_Tree_Walk, fd: posix.FD, identity: Held_Metadata_Identity,
                                 scope: Held_Metadata_Scope, pin: Held_Tree_Node_Pin,
                                 ticket: Held_Metadata_Ticket, check: Held_Metadata_Ticket_Check) -> (Held_Metadata_Ticket_Value, dd.Error) {
	return held_tree_check_metadata_impl(walk, fd, identity, scope, pin, ticket, check, false, nil)
}

@(private)
held_tree_check_metadata_impl :: proc(walk: ^Held_Tree_Walk, fd: posix.FD, identity: Held_Metadata_Identity,
                                 scope: Held_Metadata_Scope, pin: Held_Tree_Node_Pin,
                                 ticket: Held_Metadata_Ticket, check: Held_Metadata_Ticket_Check, $checked: bool, c: ^Read_Checks) -> (Held_Metadata_Ticket_Value, dd.Error) {
	entry := pin.creation
	expected: ^Held_Metadata_Pin
	switch pin.policy {
	case .Invalid: return {}, .Pin
	case .Creation_Pin: expected = &entry
	case .Absence_Only:
		if entry != {} do return {}, .Pin
	}
	if (walk.pins != nil && pin.identity != identity) do return {}, .Pin

	scratch: ^Held_Metadata_Scratch
	if ticket.mode == .Required {
		if !read_tree_progress(checked, c, 1) do return {}, .Invalid
		allocated, err := new(Held_Metadata_Scratch, walk.result._allocator)
		if err != nil do return {}, .Allocation
		scratch = allocated
	}

	got: Held_Metadata_Observation
	failure: Held_Metadata_Failure
	when checked {
		if scratch != nil && !read_file_progress(c, 0) {
			failure.primary = .Invalid
		} else {
			got, failure = held_metadata_reobserve_checked(c, fd, scope, ticket, scratch)
		}
	} else {
		got, failure = held_metadata_reobserve(fd, scope, ticket, scratch)
	}
	if failure.cleanup != .None && walk.cleanup == .None do walk.cleanup = failure.cleanup

	primary := failure.primary
	if failure == {} {
		if got.identity != identity {
			primary = .Identity
		} else {
			primary = held_metadata_compare(&got, scope, identity.id, pin.policy, expected, ticket, check)
		}
	}
	if scratch != nil {
		when checked {
			if released := free(scratch, walk.result._allocator); released != nil && walk.cleanup == .None {
				walk.cleanup = .IO
			}
		} else {
			free(scratch, walk.result._allocator)
		}
	}
	if primary != .None || walk.cleanup != .None do return {}, primary
	if !read_tree_progress(checked, c, 0) do return {}, .Invalid
	return got.value, .None
}

@(private)
held_tree_parent_edge :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	return held_tree_parent_edge_impl(walk, false, nil)
}

@(private)
held_tree_parent_edge_impl :: proc(walk: ^Held_Tree_Walk, $checked: bool, c: ^Read_Checks) -> dd.Error {
	held: posix.stat_t
	if err := held_tree_fd_stat_impl(walk.parent, &held, checked, c); err != .None do return err
	if !held_tree_stable(walk.parent_stat, held) do return .Identity
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if walk.pins != nil {
		root, named: posix.stat_t
		if err := held_tree_fd_stat_impl(walk.pins.root, &root, checked, c); err != .None do return err
		if !read_tree_progress(checked, c, 0) do return .Invalid
		if err := held_tree_named_impl(walk.pins.root, cstring(raw_data(walk.enclosing_leaf[:])), &named, checked, c); err != .None do return err
		if !held_tree_stable(walk.root_stat, root) || !held_tree_stable(held, named) do return .Identity
		if !read_tree_progress(checked, c, 0) do return .Invalid
	}
	return .None
}

@(private)
held_tree_node_edge :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> dd.Error {
	return held_tree_node_edge_impl(walk, slot, false, nil)
}

@(private)
held_tree_node_edge_impl :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, $checked: bool, c: ^Read_Checks) -> dd.Error {
	node := &walk.nodes[slot]
	spec := held_tree_spec(slot)
	containing := walk.parent if slot == .App else walk.nodes[spec.parent].fd
	baseline := walk.parent_stat if slot == .App else walk.nodes[spec.parent].stat
	parent, held, named: posix.stat_t
	if err := held_tree_fd_stat_impl(containing, &parent, checked, c); err != .None do return err
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if err := held_tree_fd_stat_impl(node.fd, &held, checked, c); err != .None do return err
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if err := held_tree_named_impl(containing, spec.leaf, &named, checked, c); err != .None do return err
	if !held_tree_stable(baseline, parent) || !held_tree_stable(node.stat, held) ||
	   !held_tree_stable(held, named) {
		return .Identity
	}
	return .None if read_tree_progress(checked, c, 0) else .Invalid
}

@(private)
held_tree_check_node_metadata :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> dd.Error {
	return held_tree_check_node_metadata_impl(walk, slot, false, nil)
}

@(private)
held_tree_check_node_metadata_impl :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if err := held_tree_node_edge_impl(walk, slot, checked, c); err != .None do return err
	node := &walk.nodes[slot]
	path: [image.MAX_INVENTORY_PATH]u8
	scope := held_tree_scope(walk, slot, &path)
	ticket, check := held_tree_ticket(walk, slot, scope)
	pin := held_tree_node_pin(walk, slot)
	if walk.pins != nil {
		if node.row.kind == .Directory {
			if pin.content != {} do return .Pin
		} else if pin.content.length == 0 || pin.content.length > held_tree_limit(node.row.kind) ||
		          pin.content.digest == {} {
			return .Pin
		}
	}
	if walk.pins != nil && pin.policy == .Absence_Only {
		switch node.row.kind {
		case .Executable, .Seal, .Ticket:
		case .Directory: if slot != .Signature do return .Pin
		case .Invalid, .Plist, .Icon: return .Pin
		}
	}
	value, metadata := held_tree_check_metadata_impl(walk, node.fd, held_tree_identity(node.stat), scope, pin, ticket, check, checked, c)
	if metadata != .None || walk.cleanup != .None do return metadata
	if err := held_tree_node_edge_impl(walk, slot, checked, c); err != .None do return err
	if ticket.mode == .Required {
		walk.attribute = {node.row.path, walk.attribute_name, value.length, value.digest}
		walk.ticket_check = {mode = .Pinned, value = value}
	}
	return .None
}

@(private)
held_tree_readonly_impl :: proc(
	fd: posix.FD, $checked: bool, c: ^Read_Checks, $statvfs: type_of(posix.fstatvfs),
) -> dd.Error {
	fs: posix.statvfs_t
	when checked { interruptions: int }
	for {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		if statvfs(fd, &fs) == .OK do break
		if posix.errno() != .EINTR do return .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return .Invalid
		}
	}
	if .RDONLY not_in fs.f_flag do return .Metadata
	return .None if read_tree_progress(checked, c, 0) else .Invalid
}

@(private)
held_tree_check_parent :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	return held_tree_check_parent_impl(walk, false, nil)
}

@(private)
held_tree_check_parent_impl :: proc(walk: ^Held_Tree_Walk, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if err := held_tree_parent_edge_impl(walk, checked, c); err != .None do return err

	scope := Held_Metadata_Scope{
		run = walk.mount.run, attempt = walk.mount.attempt, request = walk.mount.request,
		root = walk.result.parent_id, parent = walk.result.parent_id, kind = .Directory,
	}
	pin := Held_Tree_Node_Pin{policy = .Absence_Only}
	if walk.pins != nil {
		pins := walk.pins
		scope.root, scope.parent, scope.slot = pins.root_id, pins.root_id, pins.enclosing
		pin = {policy = .Creation_Pin, identity = pins.enclosing_pin.identity, creation = pins.enclosing_pin}
		names, outer := held_tree_list_impl(walk, pins.root, .App, true, true, checked, c, posix.readdir, posix.closedir)
		if outer != .None || walk.cleanup != .None do return outer
		if names[.App] != walk.result.parent_id.inode do return .Identity
	} else {
		if err := held_tree_readonly_impl(walk.parent, checked, c, posix.fstatvfs); err != .None do return err
	}
	inodes, scan := held_tree_list_impl(walk, walk.parent, .App, true, false, checked, c, posix.readdir, posix.closedir)
	if scan != .None || walk.cleanup != .None do return scan
	if inodes[.App] != walk.result.app_id.inode do return .Identity

	_, metadata := held_tree_check_metadata_impl(walk, walk.parent, held_tree_identity(walk.parent_stat),
		scope, pin, {mode = .No_Ticket}, {}, checked, c)
	if metadata != .None || walk.cleanup != .None do return metadata
	return held_tree_parent_edge_impl(walk, checked, c)
}

@(private)
held_tree_begin :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	return held_tree_begin_impl(walk, false, nil)
}

@(private)
held_tree_begin_impl :: proc(walk: ^Held_Tree_Walk, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if err := held_tree_fd_stat_impl(walk.parent, &walk.parent_stat, checked, c); err != .None do return err
	stat := walk.parent_stat
	if held_tree_identity(stat).id != walk.result.parent_id ||
	   (transmute(u16)stat.st_mode & 0o170000) != 0o040000 {
		return .Identity
	}
	if stat.st_flags != 0 do return .Metadata
	if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) do return .Invalid
	walk.owner = posix.geteuid()
	if walk.pins != nil {
		pins := walk.pins
		if stat.st_uid != walk.owner do return .Identity
		if transmute(u16)stat.st_mode & 0o022 != 0 do return .Metadata
		if pins.root < 0 || pins.root_id.device != walk.device || pins.root_id == walk.result.parent_id ||
		   pins.enclosing == "" || len(pins.enclosing) > image.MAX_INVENTORY_PATH ||
		   pins.enclosing == "." || pins.enclosing == ".." ||
		   strings.index_byte(pins.enclosing, '/') >= 0 || strings.index_byte(pins.enclosing, 0) >= 0 {
			return .Pin
		}
		for spec in HELD_TREE_LAYOUT {
			if len(pins.enclosing) > image.MAX_INVENTORY_PATH - 2 - len(dd.BUNDLE_NAME) - len(spec.path) do return .Pin
		}
		copy(walk.enclosing_leaf[:], pins.enclosing)
		if !read_tree_progress(checked, c, 0) do return .Invalid
		if err := held_tree_fd_stat_impl(pins.root, &walk.root_stat, checked, c); err != .None do return err
		if held_tree_identity(walk.root_stat).id != pins.root_id || walk.root_stat.st_uid != walk.owner ||
		   transmute(u16)walk.root_stat.st_mode != 0o040700 || walk.root_stat.st_flags != 0 {
			return .Identity
		}
		if !walk.include_ticket && pins.members[.Ticket] != {} do return .Pin
		walk.ticket_check = pins.ticket
	} else {
		if stat.st_uid != 0 && stat.st_uid != walk.owner do return .Identity
		if walk.mount.prior != nil && !held_tree_stable(walk.mount.prior.root, stat) do return .Identity
		if walk.has_attribute do walk.ticket_check = {mode = .Measure}
	}
	if !walk.has_attribute && walk.ticket_check != {} do return .Pin
	if walk.has_attribute && walk.ticket_check.mode == .No_Value do return .Pin
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if err := held_tree_check_parent_impl(walk, checked, c); err != .None || walk.cleanup != .None do return err
	if walk.pins == nil {
		app: posix.stat_t
		if err := held_tree_named_impl(walk.parent, dd.BUNDLE_NAME, &app, checked, c); err != .None do return err
		if app.st_uid != 0 && app.st_uid != walk.owner do return .Identity
		if !read_tree_progress(checked, c, 0) do return .Invalid
		walk.owner = app.st_uid
	}
	return .None
}

@(private)
held_tree_recheck :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	return held_tree_recheck_impl(walk, false, nil)
}

@(private)
held_tree_recheck_impl :: proc(walk: ^Held_Tree_Walk, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if err := held_tree_check_parent_impl(walk, checked, c); err != .None || walk.cleanup != .None do return err
	for node, slot in walk.nodes {
		if !node.open do continue
		if err := held_tree_check_node_metadata_impl(walk, slot, checked, c); err != .None || walk.cleanup != .None do return err
		if node.row.kind == .Directory {
			inodes, scan := held_tree_list_impl(walk, node.fd, slot, false, false, checked, c, posix.readdir, posix.closedir)
			if scan != .None || walk.cleanup != .None do return scan
			if inodes != node.inodes do return .Identity
			if err := held_tree_node_edge_impl(walk, slot, checked, c); err != .None do return err
		}
	}
	// Fence the complete set again after its last metadata read and listing.
	for node, slot in walk.nodes {
		if !node.open do continue
		if err := held_tree_node_edge_impl(walk, slot, checked, c); err != .None do return err
	}
	return held_tree_parent_edge_impl(walk, checked, c)
}
