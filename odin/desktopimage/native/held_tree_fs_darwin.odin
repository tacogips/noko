#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

foreign import held_tree_libc "system:c"
@(default_calling_convention = "c")
foreign held_tree_libc {
	@(private = "file", link_name = "acl_get_fd_np")
	held_tree_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	held_tree_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_free")
	held_tree_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private = "file", link_name = "flistxattr")
	held_tree_xattr_list :: proc(fd: i32, buffer: rawptr, size: uint, options: i32) -> int ---
	@(private = "file", link_name = "fgetxattr")
	held_tree_xattr_get :: proc(fd: i32, name: cstring, buffer: rawptr, size: uint, position: u32, options: i32) -> int ---
}

@(private)
held_tree_hash :: proc(bytes: []u8) -> (digest: dd.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}

@(private)
held_tree_identity :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private)
held_tree_stable :: proc(a, b: posix.stat_t) -> bool {
	return held_tree_identity(a) == held_tree_identity(b) && a.st_mode == b.st_mode &&
	       a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_size == b.st_size &&
	       a.st_nlink == b.st_nlink && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim &&
	       a.st_birthtimespec == b.st_birthtimespec && a.st_flags == b.st_flags && a.st_gen == b.st_gen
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
	if transmute(u16)named.st_mode != (kind | mode) do return .Metadata
	if held_tree_identity(named) != id || named.st_uid != owner do return .Identity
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
held_tree_list :: proc(fd: posix.FD, slot: Held_Tree_Slot, include_ticket, enclosing: bool) -> ([Held_Tree_Slot]u64, dd.Error) {
	expected: [Held_Tree_Slot]bool
	for spec, child in HELD_TREE_LAYOUT {
		expected[child] = (child == .App) if enclosing else
			(child != .App && spec.parent == slot && (child != .Ticket || include_ticket))
	}

	// Opening "." gives each scan an independent directory position.
	scan := held_tree_open(fd, ".", true)
	if scan < 0 do return {}, .IO
	stream := posix.fdopendir(scan)
	if stream == nil {
		if posix.close(scan) != .OK do return {}, .Recovery_Required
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
	if posix.closedir(stream) != .OK do return {}, .Recovery_Required
	if err != .None do return {}, err
	for required, child in expected {
		if required && inodes[child] == 0 do return {}, .Membership
	}
	return inodes, .None
}

@(private = "file")
held_tree_no_acl :: proc(fd: posix.FD) -> dd.Error {
	acl: rawptr
	for {
		acl = held_tree_acl_get(i32(fd), 0x100) // ACL_TYPE_EXTENDED
		if acl != nil do break
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT: return .None
		case: return .IO
		}
	}
	entry: rawptr
	status := held_tree_acl_entry(acl, 0, &entry) // ACL_FIRST_ENTRY
	why := posix.errno()
	if held_tree_acl_free(acl) != 0 do return .Recovery_Required
	if status == -1 && why == .EINVAL && entry == nil do return .None
	return .Metadata
}

@(private)
held_tree_attribute_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > image.MAX_TICKET_ATTRIBUTE_NAME do return false
	for c in transmute([]u8)name {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
		   c != '.' && c != '-' && c != '_' {
			return false
		}
	}
	return name[0] != '.' && name[0] != '-' && name[0] != '_' && name[len(name)-1] != '.'
}

@(private = "file")
held_tree_list_attributes :: proc(fd: posix.FD, out: []u8) -> (int, dd.Error) {
	for {
		n := held_tree_xattr_list(i32(fd), raw_data(out), uint(len(out)), 0x0020) // XATTR_SHOWCOMPRESSION
		if n >= 0 do return n, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ERANGE: return 0, .Metadata
		case: return 0, .IO
		}
	}
}

@(private = "file")
held_tree_read_attribute :: proc(fd: posix.FD, name: cstring, out: []u8) -> (int, dd.Error) {
	for {
		n := held_tree_xattr_get(i32(fd), name, raw_data(out), uint(len(out)), 0, 0)
		if n >= 0 do return n, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ERANGE: return 0, .Metadata
		case: // Darwin ENOATTR is 93 and is missing from core:sys/posix.
			return 0, .Metadata if i32(posix.errno()) == 93 else .IO
		}
	}
}

@(private)
held_tree_metadata :: proc(fd: posix.FD, path, name: string, allocator: mem.Allocator) -> (image.Inventory_Attribute, dd.Error) {
	if err := held_tree_no_acl(fd); err != .None do return {}, err
	listed: [image.MAX_TICKET_ATTRIBUTE_NAME + 1]u8
	count, list_err := held_tree_list_attributes(fd, listed[:])
	if list_err != .None do return {}, list_err
	if name == "" {
		return {}, .None if count == 0 else .Metadata
	}
	if count != len(name) + 1 || listed[count-1] != 0 || string(listed[:count-1]) != name {
		return {}, .Metadata
	}

	z := cstring(raw_data(listed[:]))
	size, size_err := held_tree_read_attribute(fd, z, nil)
	if size_err != .None do return {}, size_err
	if size <= 0 || size > dd.MAX_RECORD_BYTES do return {}, .Metadata
	bytes, allocation := make([]u8, size, allocator)
	if allocation != nil do return {}, .Allocation
	defer delete(bytes, allocator) // Scratch only. The result retains a value digest.
	n, read_err := held_tree_read_attribute(fd, z, bytes)
	if read_err != .None do return {}, read_err
	if n != size do return {}, .Metadata
	return {path, name, u64(n), held_tree_hash(bytes)}, .None
}

@(private)
held_tree_check_parent :: proc(parent: posix.FD, id, app_id: dd.Root_ID,
                               mounted: bool, allocator: mem.Allocator) -> (posix.stat_t, dd.Error) {
	stat: posix.stat_t
	if err := held_tree_fd_stat(parent, &stat); err != .None do return {}, err
	if held_tree_identity(stat) != id || (transmute(u16)stat.st_mode & 0o170000) != 0o040000 do return {}, .Identity
	if !mounted {
		if stat.st_uid != posix.geteuid() do return {}, .Identity
		if (transmute(u16)stat.st_mode & 0o022) != 0 do return {}, .Metadata
		if err := held_tree_no_acl(parent); err != .None do return {}, err
	} else {
		fs: posix.statvfs_t
		for {
			if posix.fstatvfs(parent, &fs) == .OK do break
			if posix.errno() != .EINTR do return {}, .IO
		}
		if .RDONLY not_in fs.f_flag do return {}, .Metadata
		if _, err := held_tree_metadata(parent, "", "", allocator); err != .None do return {}, err
	}
	inodes, err := held_tree_list(parent, .App, false, true)
	if err != .None do return {}, err
	return stat, .None if inodes[.App] == app_id.inode else .Identity
}

@(private)
held_tree_recheck :: proc(walk: ^Held_Tree_Walk, parent: posix.FD) -> dd.Error {
	for node, slot in walk.nodes {
		if !node.open do continue
		spec := held_tree_spec(slot)
		containing := parent if slot == .App else walk.nodes[spec.parent].fd
		if spec.kind == .Directory {
			inodes, err := held_tree_list(node.fd, slot, walk.include_ticket, false)
			if err != .None do return err
			for inode, child in inodes {
				if inode != 0 && inode != held_tree_identity(walk.nodes[child].stat).inode do return .Identity
			}
		}

		name := held_tree_expected_attribute(walk, slot)
		attribute, metadata := held_tree_metadata(node.fd, spec.path, name, walk.result._allocator)
		if metadata != .None do return metadata
		if name != "" && attribute != walk.attribute do return .Metadata
		held, named: posix.stat_t
		if err := held_tree_fd_stat(node.fd, &held); err != .None do return err
		if err := held_tree_named(containing, spec.leaf, &named); err != .None do return err
		if !held_tree_stable(node.stat, held) || !held_tree_stable(held, named) do return .Identity
	}
	return .None
}
