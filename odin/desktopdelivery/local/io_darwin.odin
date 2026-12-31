#+build darwin
package deliverylocal

import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import dd ".."
import "../../renameexcl"

@(private)
Node :: struct {
	fd: posix.FD,
	stat: posix.stat_t,
}

@(private)
close_fd :: proc(fd: posix.FD) -> dd.Error {
	return .None if fd < 0 || posix.close(fd) == .OK else .Recovery_Required
}

@(private)
first_error :: proc(a, b: dd.Error) -> dd.Error {
	return a if a != .None else b
}

@(private)
hash_bytes :: proc(data: []u8) -> (digest: dd.Digest) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	sha2.final(&h, digest[:])
	return
}

@(private)
pin_name :: proc(prefix: string, id: dd.ID, output: ^[64]u8) -> cstring {
	copy(output[:], prefix)
	i := len(prefix)
	digits := "0123456789abcdef"
	for b in id {
		output[i] = digits[b >> 4]
		output[i + 1] = digits[b & 15]
		i += 2
	}
	output[i] = 0
	return cstring(raw_data(output[:]))
}

@(private)
fresh_id :: proc() -> (id: dd.ID) {
	delivery_random(raw_data(id[:]), len(id))
	return
}

@(private)
named_stat :: proc(parent: posix.FD, leaf: cstring) -> (posix.stat_t, dd.Error) {
	s: posix.stat_t
	if leaf == nil || !valid_leaf(string(leaf)) do return {}, .Invalid
	if posix.fstatat(parent, leaf, &s, {.SYMLINK_NOFOLLOW}) != .OK do return {}, .IO
	return s, .None
}

@(private)
node_still_named :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool) -> bool {
	current: posix.stat_t
	named, err := named_stat(parent, leaf)
	if err != .None || posix.fstat(node.fd, &current) != .OK || !stable(current, named) ||
		identity(current) != identity(node.stat) || !no_acl(node.fd) {return false}
	return !unchanged || stable(node.stat, current)
}

@(private)
safe_stat :: proc(s: posix.stat_t, kind, permissions: u16) -> bool {
	mode := mode_of(s)
	return mode & TYPE_MASK == kind && s.st_uid == posix.geteuid() &&
		mode & 0o7022 == 0 && (permissions == 0 || mode == kind | permissions) &&
		(kind == DIR_MODE || s.st_nlink == 1)
}

@(private)
open_node :: proc(parent: posix.FD, leaf: cstring, kind, permissions: u16) -> (Node, dd.Error) {
	named, err := named_stat(parent, leaf)
	if err != .None do return {}, err
	ancestor: posix.stat_t
	if posix.fstat(parent, &ancestor) != .OK do return {}, .IO
	// Reject devices before open, and use NONBLOCK even if the entry is raced.
	if !safe_stat(named, kind, permissions) || named.st_dev != ancestor.st_dev do return {}, .Identity
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if kind == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, leaf, flags)
	if fd < 0 do return {}, .IO
	node := Node{fd, named}
	if !node_still_named(parent, leaf, node, true) {
		return {}, first_error(close_fd(fd), .Identity)
	}
	return node, .None
}

@(private)
finish_node :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, primary: dd.Error) -> dd.Error {
	check := dd.Error.None if node_still_named(parent, leaf, node, unchanged) else .Identity
	return first_error(close_fd(node.fd), first_error(primary, check))
}

@(private)
read_exact :: proc(fd: posix.FD, bytes: []u8, offset: int) -> dd.Error {
	done := 0
	for done < len(bytes) {
		remaining := len(bytes) - done
		n := posix.pread(fd, raw_data(bytes[done:]), uint(remaining), posix.off_t(offset + done))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > len(bytes) - done do return .IO
		done += n
	}
	return .None
}

@(private)
read_node :: proc(node: Node, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	if node.stat.st_size <= 0 || node.stat.st_size > posix.off_t(limit) do return nil, .Bounds
	bytes, allocation := make([]u8, int(node.stat.st_size), allocator)
	if allocation != nil do return nil, .Allocation
	err := read_exact(node.fd, bytes, 0)
	if err != .None {
		delete(bytes, allocator)
		return nil, err
	}
	return bytes, .None
}

@(private)
read_leaf :: proc(parent: posix.FD, leaf: cstring, mode: u16, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	node, err := open_node(parent, leaf, FILE_MODE, mode)
	if err != .None do return nil, err
	bytes, primary := read_node(node, limit, allocator)
	err = finish_node(parent, leaf, node, true, primary)
	if err != .None {
		delete(bytes, allocator)
		return nil, err
	}
	return bytes, .None
}

@(private)
write_all :: proc(fd: posix.FD, bytes: []u8) -> dd.Error {
	left := bytes
	for len(left) != 0 {
		n := posix.write(fd, raw_data(left), uint(len(left)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > len(left) do return .IO
		left = left[n:]
	}
	return .None
}

@(private)
sync_fd :: proc(fd: posix.FD) -> dd.Error {
	for {
		if posix.fsync(fd) == .OK do return .None
		if posix.errno() != .EINTR do return .Recovery_Required
	}
}

// The caller owns the identities of created entries, including after an error.
@(private)
create_dir :: proc(parent: posix.FD, leaf: cstring, id: ^dd.Root_ID) -> (Node, dd.Error) {
	if posix.mkdirat(parent, leaf, file_mode(0o700)) != .OK do return {}, .IO
	created, err := open_node(parent, leaf, DIR_MODE, 0o700)
	if err != .None do return {}, .Recovery_Required
	id^ = identity(created.stat)
	return created, .None
}

@(private)
write_leaf :: proc(parent: posix.FD, leaf: cstring, mode: u16, bytes: []u8, id: ^dd.Root_ID) -> dd.Error {
	fd := posix.openat(parent, leaf, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, file_mode(0o600))
	if fd < 0 do return .IO
	s: posix.stat_t
	err: dd.Error
	if posix.fstat(fd, &s) != .OK || !safe_stat(s, FILE_MODE, 0o600) || !no_acl(fd) {
		err = .Recovery_Required
	} else {
		id^ = identity(s)
		err = write_all(fd, bytes)
		if err == .None && posix.fchmod(fd, file_mode(mode)) != .OK do err = .IO
		if err == .None do err = sync_fd(fd)
		if err == .None do err = readback(fd, bytes)
		if err == .None {
			node := Node{fd, s}
			after: posix.stat_t
			if posix.fstat(fd, &after) != .OK || after.st_size != posix.off_t(len(bytes)) ||
				!safe_stat(after, FILE_MODE, mode) || !node_still_named(parent, leaf, node, false) {
				err = .Recovery_Required
			}
		}
	}
	return first_error(close_fd(fd), err)
}

@(private)
chmod_dir_sync :: proc(node: Node, mode: u16) -> dd.Error {
	if posix.fchmod(node.fd, file_mode(mode)) != .OK do return .IO
	return sync_fd(node.fd)
}

@(private)
remove_known :: proc(parent: posix.FD, leaf: cstring, kind: u16, id: dd.Root_ID) -> dd.Error {
	if id == {} do return .None
	s, err := named_stat(parent, leaf)
	if err != .None || identity(s) != id || !safe_stat(s, kind, 0) do return .Recovery_Required
	flags := posix.AT_Flags{.REMOVEDIR} if kind == DIR_MODE else {}
	if posix.unlinkat(parent, leaf, flags) != .OK do return .Recovery_Required
	return sync_fd(parent)
}

@(private)
list_names :: proc(dir: posix.FD, limit: int, allocator: mem.Allocator) -> ([dynamic]string, dd.Error) {
	names := make([dynamic]string, allocator)
	fd := posix.openat(dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 do return {}, .IO
	stream := posix.fdopendir(fd)
	if stream == nil do return {}, first_error(close_fd(fd), .IO)
	err: dd.Error
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {
			if posix.errno() != .NONE do err = .IO
			break
		}
		end := int(item.d_namelen)
		if end <= 0 || end >= len(item.d_name) ||
			int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + end ||
			item.d_name[end] != 0 {
			err = .Membership
			break
		}
		name := string(item.d_name[:end])
		if name == "." || name == ".." do continue
		if len(names) == limit || !valid_leaf(name) {
			err = .Membership
			break
		}
		kept, allocation := strings.clone(name, allocator)
		if allocation != nil {
			err = .Allocation
			break
		}
		if _, append_error := append(&names, kept); append_error != nil {
			delete(kept, allocator)
			err = .Allocation
			break
		}
	}
	if posix.closedir(stream) != .OK do err = .Recovery_Required
	if err != .None {
		free_names(&names)
		return {}, err
	}
	slice.sort(names[:])
	return names, .None
}

@(private)
free_names :: proc(names: ^[dynamic]string) {
	for name in names^ do delete(name, names.allocator)
	delete(names^)
	names^ = {}
}

@(private)
exact_names :: proc(dir: posix.FD, expected: []string) -> dd.Error {
	names, err := list_names(dir, len(expected), context.allocator)
	if err != .None do return err
	defer free_names(&names)
	if !slice.equal(names[:], expected) do return .Membership
	return .None
}

@(private)
work_lock :: proc(workspace: ^Workspace) -> (posix.FD, dd.Error) {
	fd, id, err := workspace_descriptor(workspace)
	if err != .None do return -1, err
	// Reopen to acquire an independent file description. A dup of the launcher
	// fd would share a lock with another operation on the same open description.
	lock := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if lock < 0 do return -1, .IO
	s: posix.stat_t
	if posix.fstat(lock, &s) != .OK || identity(s) != id {
		return -1, first_error(close_fd(lock), .Identity)
	}
	for delivery_flock(i32(lock), 2 | 4) != 0 {
		why := posix.errno()
		if why == .EINTR do continue
		return -1, first_error(close_fd(lock), .Busy if why == .EWOULDBLOCK else .IO)
	}
	return lock, .None
}

@(private)
refusal :: proc(err: dd.Error) -> dd.Outcome {
	decision: dd.Decision = .Malformed
	#partial switch err {
	case .None: decision = .Allow
	case .Pin, .Image, .Identity, .Membership, .Record, .Icon: decision = .Mismatch
	case .Authority: decision = .Unauthorized
	case .Busy: decision = .Busy
	case .Stale: decision = .Stale
	case .Recovery_Required: return {decision = .Recovery_Required, primary = err, publication = .Recovery_Required}
	case: // Other failures carry the primary operation error.
	}
	return {decision = decision, primary = err, publication = .Unchanged}
}

@(private)
publish_generation :: proc(parent: posix.FD, pending, final: cstring, node: Node) -> (bool, dd.Error) {
	if !node_still_named(parent, pending, node, false) do return false, .Recovery_Required
	if !renameexcl.rename(parent, pending, parent, final) do return false, .IO
	if !node_still_named(parent, final, node, false) do return true, .Recovery_Required
	return true, sync_fd(parent)
}

@(private)
readback :: proc(fd: posix.FD, expected: []u8) -> dd.Error {
	buffer: [64 * 1024]u8
	for at := 0; at < len(expected); {
		count := min(len(buffer), len(expected) - at)
		if err := read_exact(fd, buffer[:count], at); err != .None do return err
		if !slice.equal(buffer[:count], expected[at:at+count]) do return .Identity
		at += count
	}
	return .None
}

@(private)
consume_workspace :: proc(workspace: ^Workspace, request: dd.Request) -> dd.Error {
	_, id, err := workspace_descriptor(workspace)
	if err != .None do return err
	if workspace.authority.consume == nil do return .Authority
	if cancelled(workspace) do return .Cancelled
	return workspace.authority.consume(workspace.authority.data, id, request)
}

@(private)
cancelled :: proc(workspace: ^Workspace) -> bool {
	return workspace != nil && workspace.authority.cancelled != nil &&
		workspace.authority.cancelled(workspace.authority.data)
}

@(private)
Owned_Leaf :: struct {
	leaf: string,
	kind: u16,
	id: dd.Root_ID,
}

// Immediate cleanup has no journal. Check its entire small write set before
// removing anything. A caller-added entry or changed identity fences cleanup.
@(private)
verify_owned_children :: proc(parent: posix.FD, owned: []Owned_Leaf) -> dd.Error {
	count := 0
	for item in owned {
		if item.id != {} do count += 1
	}
	names, listed := list_names(parent, count, context.allocator)
	if listed != .None do return listed
	defer free_names(&names)
	if len(names) != count do return .Membership
	for item in owned {
		if item.id == {} do continue
		found := false
		for name in names {
			if name == item.leaf {
				found = true
				break
			}
		}
		if !found do return .Membership
		buffer: [256]u8
		leaf := leaf_c(item.leaf, &buffer)
		node, opened := open_node(parent, leaf, item.kind, 0)
		if opened != .None do return opened
		check := dd.Error.None if identity(node.stat) == item.id else .Identity
		if err := finish_node(parent, leaf, node, true, check); err != .None do return err
	}
	return .None
}
