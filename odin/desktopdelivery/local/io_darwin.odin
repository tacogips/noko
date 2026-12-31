#+build darwin
package deliverylocal

import "core:crypto/sha2"
import "core:mem"
import "core:slice"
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
	return hash_bytes_impl(data, nil, false)
}

@(private)
hash_bytes_impl :: proc(data: []u8, io: ^Read_IO_Check, $checked: bool) -> dd.Digest {
	h: sha2.Context_256
	when checked {
		if !read_io_ready(io, checked) do return {}
		if u64(len(data)) > (u64(1) << 61) - 1 {
			read_io_primary(io, checked, .Bounds)
			return {}
		}
	}
	sha2.init_256(&h)
	when checked {
		at := 0
		for at < len(data) {
			if !read_io_tick(io, checked, 1) do return {}
			count := min(len(data) - at, 1024 * 1024, READ_IO_POLL_BYTES - at % READ_IO_POLL_BYTES)
			sha2.update(&h, data[at:at+count])
			at += count
			if !read_io_tick(io, checked, 0, at % READ_IO_POLL_BYTES == 0) do return {}
		}
	} else {
		sha2.update(&h, data)
	}
	if !read_io_tick(io, checked, 1) do return {}
	digest: dd.Digest
	sha2.final(&h, digest[:])
	if !read_io_tick(io, checked, 0) do return {}
	return digest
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
	return named_stat_impl(parent, leaf, nil, false)
}

@(private)
node_still_named :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool) -> bool {
	return node_still_named_impl(parent, leaf, node, unchanged, nil, false)
}

@(private)
safe_stat :: proc(s: posix.stat_t, kind, permissions: u16) -> bool {
	return safe_stat_impl(s, kind, permissions, nil, false)
}

@(private)
open_node :: proc(parent: posix.FD, leaf: cstring, kind, permissions: u16) -> (Node, dd.Error) {
	return open_node_impl(parent, leaf, kind, permissions, nil, false)
}

@(private)
finish_node :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, primary: dd.Error) -> dd.Error {
	return finish_node_impl(parent, leaf, node, unchanged, primary, nil, false)
}

@(private)
read_exact :: proc(fd: posix.FD, bytes: []u8, offset: int) -> dd.Error {
	return read_exact_impl(fd, bytes, offset, nil, false)
}

@(private)
read_node :: proc(node: Node, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	return read_node_impl(node, limit, allocator, nil, false)
}

@(private)
read_leaf :: proc(parent: posix.FD, leaf: cstring, mode: u16, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	return read_leaf_impl(parent, leaf, mode, limit, allocator, nil, false)
}

@(private)
named_stat_impl :: proc(parent: posix.FD, leaf: cstring, io: ^Read_IO_Check, $checked: bool) -> (posix.stat_t, dd.Error) {
	if !read_io_ready(io, checked) do return {}, read_io_primary(io, checked)
	when checked {
		if parent < 0 || !read_io_leaf_valid(leaf) do return {}, read_io_primary(io, checked, .Invalid)
	} else {
		if leaf == nil || !valid_leaf(string(leaf)) do return {}, .Invalid
	}
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	s: posix.stat_t
	if posix.fstatat(parent, leaf, &s, {.SYMLINK_NOFOLLOW}) != .OK do return {}, read_io_primary(io, checked, .IO)
	if !read_io_tick(io, checked, 0) do return {}, read_io_primary(io, checked)
	return s, .None
}

@(private)
node_still_named_impl :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		if !read_io_ready(io, checked) do return false
		if node.fd < 0 {
			read_io_primary(io, checked, .Invalid)
			return false
		}
	}
	named, err := named_stat_impl(parent, leaf, io, checked)
	if err != .None || !read_io_tick(io, checked, 1) do return false
	current: posix.stat_t
	status := posix.fstat(node.fd, &current)
	when checked {
		if status != .OK {
			read_io_primary(io, checked, .IO)
			return false
		}
	}
	if status != .OK || !stable(current, named) || identity(current) != identity(node.stat) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 0) do return false
	when checked {
		if !read_io_no_acl(node.fd, io) do return false
	} else {
		if !no_acl(node.fd) do return false
	}
	if unchanged && !stable(node.stat, current) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return true
}

@(private)
safe_stat_impl :: proc(s: posix.stat_t, kind, permissions: u16, io: ^Read_IO_Check, $checked: bool) -> bool {
	mode := mode_of(s)
	if mode & TYPE_MASK != kind {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 1) do return false
	if s.st_uid != posix.geteuid() || mode & 0o7022 != 0 ||
		(permissions != 0 && mode != kind | permissions) ||
		(kind != DIR_MODE && s.st_nlink != 1) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return read_io_tick(io, checked, 0)
}

@(private)
open_node_impl :: proc(parent: posix.FD, leaf: cstring, kind, permissions: u16, io: ^Read_IO_Check, $checked: bool) -> (Node, dd.Error) {
	when checked {
		if !read_io_ready(io, checked) do return {}, read_io_primary(io, checked)
		if (kind != DIR_MODE && kind != FILE_MODE) || permissions & ~u16(0o755) != 0 {
			return {}, read_io_primary(io, checked, .Invalid)
		}
	}
	named, err := named_stat_impl(parent, leaf, io, checked)
	if err != .None do return {}, err
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	ancestor: posix.stat_t
	if posix.fstat(parent, &ancestor) != .OK do return {}, read_io_primary(io, checked, .IO)
	if !read_io_tick(io, checked, 0) do return {}, read_io_primary(io, checked)
	// Reject devices before open, and use NONBLOCK even if the entry is raced.
	if !safe_stat_impl(named, kind, permissions, io, checked) || named.st_dev != ancestor.st_dev {
		return {}, read_io_primary(io, checked, .Identity)
	}
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if kind == DIR_MODE do flags += {.DIRECTORY}
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	fd := posix.openat(parent, leaf, flags)
	if fd < 0 do return {}, read_io_primary(io, checked, .IO)
	node := Node{fd, named}
	if !read_io_tick(io, checked, 0) {
		return {}, read_io_close(fd, read_io_primary(io, checked), io, checked)
	}
	if !node_still_named_impl(parent, leaf, node, true, io, checked) {
		primary := dd.Error.Identity
		when checked do primary = read_io_primary(io, checked)
		return {}, read_io_close(fd, primary, io, checked)
	}
	return node, .None
}

@(private)
finish_node_impl :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, primary: dd.Error, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	err := primary
	when checked {
		err = read_io_primary(io, checked, err)
		if read_io_ready(io, checked) {
			node_still_named_impl(parent, leaf, node, unchanged, io, checked)
			err = read_io_primary(io, checked)
		}
	} else {
		check := dd.Error.None if node_still_named_impl(parent, leaf, node, unchanged, nil, false) else .Identity
		err = first_error(err, check)
	}
	return read_io_close(node.fd, err, io, checked)
}

@(private)
READ_IO_BLOCK :: 64 * 1024
@(private)
READ_IO_POLL_BYTES :: 16 * 1024 * 1024

@(private)
Read_IO_Pass :: struct {
	bytes, interruptions: int,
}

@(private)
read_io_pread :: proc(_: rawptr, fd: posix.FD, out: []u8, offset: int) -> (int, posix.Errno) {
	n := posix.pread(fd, raw_data(out), uint(len(out)), posix.off_t(offset))
	return n, posix.errno() if n < 0 else .NONE
}

// The attempt is a static parameter so tests can drive the same retry loop
// without a selectable syscall backend in the checked entry points.
@(private)
read_exact_pass :: proc(fd: posix.FD, bytes: []u8, offset: int, pass: ^Read_IO_Pass, io: ^Read_IO_Check,
                        data: rawptr, $checked: bool, $attempt: proc(rawptr, posix.FD, []u8, int) -> (int, posix.Errno)) -> dd.Error {
	done := 0
	for done < len(bytes) {
		count := len(bytes) - done
		when checked do count = min(count, READ_IO_BLOCK, READ_IO_POLL_BYTES - pass.bytes)
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		n, why := attempt(data, fd, bytes[done:done+count], offset + done)
		when checked {
			if n < -1 do return read_io_primary(io, checked, .IO)
		}
		if n < 0 && why == .EINTR {
			when checked {
				pass.interruptions += 1
				force := pass.interruptions == 16
				if force do pass.interruptions = 0
				if !read_io_tick(io, checked, 0, force) do return read_io_primary(io, checked)
			}
			continue
		}
		if n <= 0 || n > count do return read_io_primary(io, checked, .IO)
		done += n
		when checked {
			pass.interruptions = 0
			pass.bytes += n
			force := pass.bytes == READ_IO_POLL_BYTES
			if force do pass.bytes = 0
			if !read_io_tick(io, checked, 0, force) do return read_io_primary(io, checked)
		}
	}
	return .None
}

@(private)
read_exact_impl :: proc(fd: posix.FD, bytes: []u8, offset: int, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		if fd < 0 || offset < 0 do return read_io_primary(io, checked, .Invalid)
		if len(bytes) > max(int) - offset do return read_io_primary(io, checked, .Bounds)
		if len(bytes) == 0 {
			read_io_tick(io, checked, 0)
			return read_io_primary(io, checked)
		}
	}
	pass: Read_IO_Pass
	return read_exact_pass(fd, bytes, offset, &pass, io, nil, checked, read_io_pread)
}

@(private)
read_node_impl :: proc(node: Node, limit: int, allocator: mem.Allocator, io: ^Read_IO_Check, $checked: bool) -> ([]u8, dd.Error) {
	if !read_io_ready(io, checked) do return nil, read_io_primary(io, checked)
	when checked {
		if node.fd < 0 || allocator.procedure == nil do return nil, read_io_primary(io, checked, .Invalid)
	}
	if node.stat.st_size <= 0 || node.stat.st_size > posix.off_t(limit) do return nil, read_io_primary(io, checked, .Bounds)
	if !read_io_tick(io, checked, 1) do return nil, read_io_primary(io, checked)
	bytes: []u8
	allocation: mem.Allocator_Error
	when checked {
		// pread fills the entire allocation before publication.
		bytes, allocation = non_zero_make([]u8, int(node.stat.st_size), allocator)
	} else {
		bytes, allocation = make([]u8, int(node.stat.st_size), allocator)
	}
	if allocation != nil do return nil, read_io_primary(io, checked, .Allocation)
	err: dd.Error
	if read_io_tick(io, checked, 0) {
		err = read_exact_impl(node.fd, bytes, 0, io, checked)
	} else {
		err = read_io_primary(io, checked)
	}
	if err != .None {
		read_io_cleanup(io, checked, read_io_free_error(delete(bytes, allocator)))
		return nil, err
	}
	return bytes, .None
}

@(private)
read_leaf_impl :: proc(parent: posix.FD, leaf: cstring, mode: u16, limit: int, allocator: mem.Allocator,
                       io: ^Read_IO_Check, $checked: bool) -> ([]u8, dd.Error) {
	when checked {
		if !read_io_ready(io, checked) do return nil, read_io_primary(io, checked)
		if allocator.procedure == nil do return nil, read_io_primary(io, checked, .Invalid)
		if limit <= 0 do return nil, read_io_primary(io, checked, .Bounds)
	}
	node, err := open_node_impl(parent, leaf, FILE_MODE, mode, io, checked)
	if err != .None || !read_io_ready(io, checked) do return nil, err
	bytes, primary := read_node_impl(node, limit, allocator, io, checked)
	err = finish_node_impl(parent, leaf, node, true, primary, io, checked)
	if err != .None || !read_io_ready(io, checked) {
		if bytes != nil do read_io_cleanup(io, checked, read_io_free_error(delete(bytes, allocator)))
		return nil, err
	}
	return bytes, .None
}

@(private)
readback_impl :: proc(fd: posix.FD, expected: []u8, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		if fd < 0 do return read_io_primary(io, checked, .Invalid)
		if len(expected) == 0 {
			read_io_tick(io, checked, 0)
			return read_io_primary(io, checked)
		}
	}
	buffer: [READ_IO_BLOCK]u8
	pass: Read_IO_Pass
	for at := 0; at < len(expected); {
		count := min(len(buffer), len(expected) - at)
		err := read_exact_pass(fd, buffer[:count], at, &pass, io, nil, checked, read_io_pread)
		if err != .None do return err
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		if !slice.equal(buffer[:count], expected[at:at+count]) do return read_io_primary(io, checked, .Identity)
		at += count
		if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	}
	return .None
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
	return list_names_impl(dir, limit, allocator, nil, false)
}

@(private)
free_names :: proc(names: ^[dynamic]string) {
	free_names_impl(names, nil, false)
}

@(private)
exact_names :: proc(dir: posix.FD, expected: []string) -> dd.Error {
	return exact_names_impl(dir, expected, nil, false)
}

@(private)
list_names_impl :: proc(dir: posix.FD, limit: int, allocator: mem.Allocator,
                        io: ^Read_IO_Check, $checked: bool) -> ([dynamic]string, dd.Error) {
	if !read_io_ready(io, checked) do return {}, read_io_primary(io, checked)
	when checked {
		if dir < 0 || limit < 0 || allocator.procedure == nil do return {}, read_io_primary(io, checked, .Invalid)
		if limit > max(int) / size_of(string) do return {}, read_io_primary(io, checked, .Bounds)
	}
	names := make([dynamic]string, allocator)
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	fd := posix.openat(dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 do return {}, read_io_primary(io, checked, .IO)
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) {
		return {}, read_io_close(fd, read_io_primary(io, checked), io, checked)
	}
	stream := posix.fdopendir(fd)
	if stream == nil {
		err := read_io_primary(io, checked, .IO)
		return {}, read_io_close(fd, err, io, checked)
	}
	// fdopendir has transferred the descriptor before its return check.
	err := dd.Error.None
	if read_io_tick(io, checked, 0) {
		err = read_io_collect_names(stream, &names, limit, allocator, io, checked)
	} else {
		err = read_io_primary(io, checked)
	}
	if posix.closedir(stream) != .OK {
		when checked do read_io_cleanup(io, checked, .Recovery_Required)
		else do err = .Recovery_Required
	}
	if err == .None && read_io_ready(io, checked) {
		when checked {
			if read_io_sort_names(names[:], io) do return names, .None
			err = read_io_primary(io, checked)
		} else {
			slice.sort(names[:])
			return names, .None
		}
	}
	free_names_impl(&names, io, checked)
	return {}, err
}

@(private)
exact_names_impl :: proc(dir: posix.FD, expected: []string, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked {
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if dir < 0 do return read_io_primary(io, checked, .Invalid)
		// Validate the borrowed spelling in bounded rows before any IO.
		for at := 0; at < len(expected); {
			if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
			end := at + min(READ_IO_NAME_ROWS, len(expected) - at)
			for name in expected[at:end] {
				if !valid_leaf(name) do return read_io_primary(io, checked, .Invalid)
			}
			at = end
			if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
		}
	}
	names, err := list_names_impl(dir, len(expected), context.allocator, io, checked)
	if err != .None || !read_io_ready(io, checked) do return err
	when checked {
		if len(names) != len(expected) {
			err = read_io_primary(io, checked, .Membership)
		}
		for at := 0; err == .None && at < len(expected); {
			if !read_io_tick(io, checked, 1) {
				err = read_io_primary(io, checked)
				break
			}
			end := at + min(READ_IO_NAME_ROWS, len(expected) - at)
			if !slice.equal(names[at:end], expected[at:end]) {
				err = read_io_primary(io, checked, .Membership)
				break
			}
			at = end
			if !read_io_tick(io, checked, 0) do err = read_io_primary(io, checked)
		}
	} else {
		if !slice.equal(names[:], expected) do err = .Membership
	}
	free_names_impl(&names, io, checked)
	return err
}

@(private)
work_lock :: proc(workspace: ^Workspace) -> (posix.FD, dd.Error) {
	return work_lock_impl(workspace, nil, nil, false, custody_flock_attempt, close_fd)
}

@(private)
work_lock_impl :: proc(workspace: ^Workspace, io: ^Read_IO_Check, data: rawptr, $checked: bool,
                       $attempt: proc(rawptr, posix.FD) -> (bool, posix.Errno),
                       $release: proc(posix.FD) -> dd.Error) -> (posix.FD, dd.Error) {
	fd, id, err := workspace_descriptor_impl(workspace, io, checked)
	if fd < 0 || err != .None do return -1, err
	// Reopen to acquire an independent file description. A dup of the launcher
	// fd would share a lock with another operation on the same open description.
	if !read_io_tick(io, checked, 1) do return -1, read_io_primary(io, checked)
	lock := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if lock < 0 do return -1, read_io_primary(io, checked, .IO)
	err = work_lock_stat(lock, id, io, checked)
	if err == .None && read_io_ready(io, checked) {
		// On success the return tick runs while the independent lock is held.
		err = custody_flock(lock, io, data, checked, false, attempt)
	}
	if err == .None && read_io_ready(io, checked) do return lock, .None
	cleanup := release(lock)
	when checked {
		read_io_cleanup(io, checked, cleanup)
		return -1, read_io_primary(io, checked, err)
	}
	return -1, first_error(cleanup, err)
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
	return readback_impl(fd, expected, nil, false)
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
