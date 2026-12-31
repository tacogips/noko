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
	for {
		if posix.fstat(fd, out) == .OK do return .None
		if posix.errno() != .EINTR do return .IO
	}
}

@(private)
held_tree_named :: proc(fd: posix.FD, leaf: cstring, out: ^posix.stat_t) -> dd.Error {
	for {
		if posix.fstatat(fd, leaf, out, {.SYMLINK_NOFOLLOW}) == .OK do return .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT: return .Membership
		case: return .IO
		}
	}
}

@(private = "file")
held_tree_open :: proc(parent: posix.FD, leaf: cstring, directory: bool) -> posix.FD {
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if directory do flags += {.DIRECTORY}
	for {
		fd := posix.openat(parent, leaf, flags)
		if fd >= 0 || posix.errno() != .EINTR do return fd
	}
}

@(private)
held_tree_open_node :: proc(node: ^Held_Tree_Node, parent: posix.FD, leaf: cstring,
                            directory: bool, mode: u16, id: dd.Root_ID, owner: posix.uid_t,
                            max_bytes: u64) -> dd.Error {
	named: posix.stat_t
	if err := held_tree_named(parent, leaf, &named); err != .None do return err
	kind: u16 = 0o040000 if directory else 0o100000
	if transmute(u16)named.st_mode != (kind | mode) || named.st_flags != 0 do return .Metadata
	if held_tree_identity(named).id != id || named.st_uid != owner || named.st_nlink == 0 do return .Identity
	if !directory {
		if named.st_nlink != 1 do return .Identity
		if named.st_size <= 0 || u64(named.st_size) > max_bytes do return .Bounds
	}
	fd := held_tree_open(parent, leaf, directory)
	if fd < 0 do return .IO
	node.fd, node.open = fd, true
	if err := held_tree_fd_stat(fd, &node.stat); err != .None do return err
	return .None if held_tree_stable(named, node.stat) else .Identity
}

@(private)
held_tree_list :: proc(walk: ^Held_Tree_Walk, fd: posix.FD, slot: Held_Tree_Slot, enclosing := false, outer := false) -> ([Held_Tree_Slot]u64, dd.Error) {
	expected: [Held_Tree_Slot]bool
	for spec, child in HELD_TREE_LAYOUT {
		expected[child] = (child == .App) if enclosing else
			(child != .App && spec.parent == slot && (child != .Ticket || walk.include_ticket))
	}

	// Opening "." gives each scan an independent directory position.
	scan := held_tree_open(fd, ".", true)
	if scan < 0 do return {}, .IO
	stream := posix.fdopendir(scan)
	if stream == nil {
		if posix.close(scan) != .OK do walk.cleanup = .IO
		return {}, .IO
	}

	inodes: [Held_Tree_Slot]u64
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
		// lifetime: this view is used before the next readdir.
		name := string(entry.d_name[:n])
		if name == "." || name == ".." do continue
		if outer {
			if name != walk.pins.enclosing do continue
			if inodes[.App] != 0 || entry.d_ino == 0 {
				err = .Membership
				break
			}
			inodes[.App] = u64(entry.d_ino)
			continue
		}
		matched := false
		for spec, child in HELD_TREE_LAYOUT {
			if !expected[child] || name != string(spec.leaf) do continue
			if inodes[child] != 0 || entry.d_ino == 0 do break
			inodes[child] = u64(entry.d_ino)
			matched = true
			break
		}
		if !matched {
			err = .Membership
			break
		}
	}
	if posix.closedir(stream) != .OK do walk.cleanup = .IO
	if err != .None do return {}, err
	for required, child in expected {
		if required && inodes[child] == 0 do return {}, .Membership
	}
	return inodes, .None
}

@(private)
held_tree_match_bytes :: proc(fd: posix.FD, expected: []u8) -> dd.Error {
	buffer: [16 * 1024]u8
	offset := 0
	for {
		count := min(len(buffer), len(expected) - offset)
		n := posix.pread(fd, raw_data(buffer[:]), uint(max(1, count)), posix.off_t(offset))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			return .IO
		}
		if count == 0 do return .None if n == 0 else .Bounds
		if n == 0 || n > count do return .Bounds
		if string(buffer[:n]) != string(expected[offset:offset+n]) do return .Pin
		offset += n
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
		allocated, err := new(Held_Metadata_Scratch, walk.result._allocator)
		if err != nil do return {}, .Allocation
		scratch = allocated
	}
	defer if scratch != nil do free(scratch, walk.result._allocator)
	got, failure := held_metadata_reobserve(fd, scope, ticket, scratch)
	if failure.cleanup != .None do walk.cleanup = failure.cleanup
	if failure != {} do return {}, failure.primary
	if got.identity != identity do return {}, .Identity
	if err := held_metadata_compare(&got, scope, identity.id, pin.policy, expected, ticket, check); err != .None {
		return {}, err
	}
	return got.value, .None
}

@(private)
held_tree_parent_edge :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	held: posix.stat_t
	if err := held_tree_fd_stat(walk.parent, &held); err != .None do return err
	if !held_tree_stable(walk.parent_stat, held) do return .Identity
	if walk.pins != nil {
		root, named: posix.stat_t
		if err := held_tree_fd_stat(walk.pins.root, &root); err != .None do return err
		if err := held_tree_named(walk.pins.root, cstring(raw_data(walk.enclosing_leaf[:])), &named); err != .None do return err
		if !held_tree_stable(walk.root_stat, root) || !held_tree_stable(held, named) do return .Identity
	}
	return .None
}

@(private)
held_tree_node_edge :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> dd.Error {
	node := &walk.nodes[slot]
	spec := held_tree_spec(slot)
	containing := walk.parent if slot == .App else walk.nodes[spec.parent].fd
	baseline := walk.parent_stat if slot == .App else walk.nodes[spec.parent].stat
	parent, held, named: posix.stat_t
	if err := held_tree_fd_stat(containing, &parent); err != .None do return err
	if err := held_tree_fd_stat(node.fd, &held); err != .None do return err
	if err := held_tree_named(containing, spec.leaf, &named); err != .None do return err
	if !held_tree_stable(baseline, parent) || !held_tree_stable(node.stat, held) ||
	   !held_tree_stable(held, named) {
		return .Identity
	}
	return .None
}

@(private)
held_tree_check_node_metadata :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> dd.Error {
	if err := held_tree_node_edge(walk, slot); err != .None do return err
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
	value, metadata := held_tree_check_metadata(walk, node.fd, held_tree_identity(node.stat), scope, pin, ticket, check)
	if metadata != .None || walk.cleanup != .None do return metadata
	if err := held_tree_node_edge(walk, slot); err != .None do return err
	if ticket.mode == .Required {
		walk.attribute = {node.row.path, walk.attribute_name, value.length, value.digest}
		walk.ticket_check = {mode = .Pinned, value = value}
	}
	return .None
}

@(private)
held_tree_check_parent :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	if err := held_tree_parent_edge(walk); err != .None do return err

	scope := Held_Metadata_Scope{
		run = walk.mount.run, attempt = walk.mount.attempt, request = walk.mount.request,
		root = walk.result.parent_id, parent = walk.result.parent_id, kind = .Directory,
	}
	pin := Held_Tree_Node_Pin{policy = .Absence_Only}
	if walk.pins != nil {
		pins := walk.pins
		scope.root, scope.parent, scope.slot = pins.root_id, pins.root_id, pins.enclosing
		pin = {policy = .Creation_Pin, identity = pins.enclosing_pin.identity, creation = pins.enclosing_pin}
		names, outer := held_tree_list(walk, pins.root, .App, enclosing = true, outer = true)
		if outer != .None || walk.cleanup != .None do return outer
		if names[.App] != walk.result.parent_id.inode do return .Identity
	} else {
		fs: posix.statvfs_t
		for {
			if posix.fstatvfs(walk.parent, &fs) == .OK do break
			if posix.errno() != .EINTR do return .IO
		}
		if .RDONLY not_in fs.f_flag do return .Metadata
	}
	inodes, scan := held_tree_list(walk, walk.parent, .App, enclosing = true)
	if scan != .None || walk.cleanup != .None do return scan
	if inodes[.App] != walk.result.app_id.inode do return .Identity

	_, metadata := held_tree_check_metadata(walk, walk.parent, held_tree_identity(walk.parent_stat),
		scope, pin, {mode = .No_Ticket}, {})
	if metadata != .None || walk.cleanup != .None do return metadata
	return held_tree_parent_edge(walk)
}

@(private)
held_tree_begin :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	if err := held_tree_fd_stat(walk.parent, &walk.parent_stat); err != .None do return err
	stat := walk.parent_stat
	if held_tree_identity(stat).id != walk.result.parent_id ||
	   (transmute(u16)stat.st_mode & 0o170000) != 0o040000 {
		return .Identity
	}
	if stat.st_flags != 0 do return .Metadata
	walk.owner = posix.geteuid()
	if walk.pins != nil {
		pins := walk.pins
		if stat.st_uid != walk.owner do return .Identity
		if transmute(u16)stat.st_mode & 0o022 != 0 do return .Metadata
		if pins.root < 0 || pins.root_id.device != walk.device || pins.root_id == walk.result.parent_id ||
		   pins.enclosing == "" || pins.enclosing == "." || pins.enclosing == ".." ||
		   strings.index_byte(pins.enclosing, '/') >= 0 || strings.index_byte(pins.enclosing, 0) >= 0 {
			return .Pin
		}
		for spec in HELD_TREE_LAYOUT {
			if len(pins.enclosing) > image.MAX_INVENTORY_PATH - 2 - len(dd.BUNDLE_NAME) - len(spec.path) do return .Pin
		}
		copy(walk.enclosing_leaf[:], pins.enclosing)
		if err := held_tree_fd_stat(pins.root, &walk.root_stat); err != .None do return err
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
	if err := held_tree_check_parent(walk); err != .None || walk.cleanup != .None do return err
	if walk.pins == nil {
		app: posix.stat_t
		if err := held_tree_named(walk.parent, dd.BUNDLE_NAME, &app); err != .None do return err
		if app.st_uid != 0 && app.st_uid != walk.owner do return .Identity
		walk.owner = app.st_uid
	}
	return .None
}

@(private)
held_tree_recheck :: proc(walk: ^Held_Tree_Walk) -> dd.Error {
	if err := held_tree_check_parent(walk); err != .None || walk.cleanup != .None do return err
	for node, slot in walk.nodes {
		if !node.open do continue
		if err := held_tree_check_node_metadata(walk, slot); err != .None || walk.cleanup != .None do return err
		if node.row.kind == .Directory {
			inodes, scan := held_tree_list(walk, node.fd, slot)
			if scan != .None || walk.cleanup != .None do return scan
			if inodes != node.inodes do return .Identity
			if err := held_tree_node_edge(walk, slot); err != .None do return err
		}
	}
	// Fence the complete set again after its last metadata read and listing.
	for node, slot in walk.nodes {
		if !node.open do continue
		if err := held_tree_node_edge(walk, slot); err != .None do return err
	}
	return held_tree_parent_edge(walk)
}
