#+build darwin
package deliverylocal

import "core:mem"
import "core:sys/posix"
import dd ".."

// The owner closes fd once. The parent descriptor and leaf arguments borrow
// their owners through the last synchronous observation of this node.
@(private)
Release_Source_Node :: struct {
	held: bool,
	parent, fd: posix.FD,
	leaf: [64]u8,
	mode: u16,
	node: Install_Node,
}

@(private)
release_node_leaf :: proc(node: ^Release_Source_Node) -> cstring {
	return cstring(raw_data(node.leaf[:]))
}

@(private)
release_open_node :: proc(out: ^Release_Source_Node, parent: posix.FD, leaf: cstring, mode: u16,
                          device: u64, cleanup: ^dd.Error) -> dd.Error {
	return release_open_node_impl(out, parent, leaf, mode, device, cleanup, nil, nil, false)
}

// lifetime: the caller lends one Read_IO_Check to the entire synchronous
// read, including nested helpers and teardown. Never replace its latch.
@(private)
release_open_node_checked :: proc(out: ^Release_Source_Node, parent: posix.FD, leaf: cstring, mode: u16,
                                  device: u64, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_open_node_impl(out, parent, leaf, mode, device, nil, nil, io, true)
	return read_io_failure(io)
}

@(private = "file")
release_open_node_impl :: proc(out: ^Release_Source_Node, parent: posix.FD, leaf: cstring, mode: u16,
                               device: u64, cleanup: ^dd.Error, expected: ^Install_Node,
                               io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	name: string
	when checked {
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if out == nil || out.held do return read_io_primary(io, checked, .Invalid)
		if leaf == nil do return read_io_primary(io, checked, .Bounds)
		raw := cast([^]u8)leaf
		for end in 0..<len(out.leaf) {
			if raw[end] == 0 {
				name = string(raw[:end])
				break
			}
		}
	} else {
		name = string(leaf)
	}
	if len(name) == 0 || len(name) >= len(out.leaf) do return read_io_primary(io, checked, .Bounds)
	when checked {
		if parent < 0 || !valid_leaf(name) do return read_io_primary(io, checked, .Invalid)
	}
	if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	before, found, err := named_install(parent, leaf)
	if err != .None do return read_io_primary(io, checked, err)
	if !found || identity(before).device != device do return read_io_primary(io, checked, .Identity)
	// private_install_stat includes geteuid. Reject the named result and
	// its device before allowing the next attempt.
	if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	if !release_private_stat(before, mode, device, io, checked) {
		return read_io_primary(io, checked, .Identity)
	}
	if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if mode & TYPE_MASK == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, leaf, flags)
	if fd < 0 {
		why := posix.errno()
		return read_io_primary(io, checked, .Identity if why == .ENOENT || why == .ELOOP || why == .ENOTDIR else .IO)
	}
	pending := Release_Source_Node{held = true, parent = parent, fd = fd, mode = mode}
	if read_io_tick(io, checked, 0) {
		node, ok := release_verify_node(parent, leaf, fd, mode, device, &before, expected, io, checked)
		if ok {
			pending.node = node
			copy(pending.leaf[:], name)
			out^ = pending
			return .None
		}
	}
	release_close_node_impl(&pending, cleanup, io, checked)
	when checked do return read_io_primary(io, checked)
	return .Identity
}

@(private = "file")
release_private_stat :: proc(st: posix.stat_t, mode: u16, device: u64, io: ^Read_IO_Check, $checked: bool) -> bool {
	if !read_io_tick(io, checked, 1) do return false
	if !private_install_stat(st, mode, device) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return read_io_tick(io, checked, 0)
}

// The legacy verifier has no release snapshot argument. On a checked edge
// admit the final named observation only after comparing the original stat
// (on open) and any full node (on revalidation or reopen), before its return tick.
@(private = "file")
release_verify_node :: proc(parent: posix.FD, leaf: cstring, fd: posix.FD, mode: u16, device: u64,
                             before: ^posix.stat_t, expected: ^Install_Node, io: ^Read_IO_Check,
                             $checked: bool) -> (Install_Node, bool) {
	when !checked {
		node, ok := verify_install_node(parent, leaf, fd, mode, device)
		return node, ok && (before == nil || stable(before^, node.stat)) &&
		       (expected == nil || same_node(node, expected^))
	} else {
		if !read_io_tick(io, checked, 1) do return {}, false
		named, found, err := named_install(parent, leaf)
		if err != .None || !found {
			read_io_primary(io, checked, first_error(err, .Identity))
			return {}, false
		}
		if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return {}, false
		held: posix.stat_t
		if posix.fstat(fd, &held) != .OK || !stable(held, named) || identity(held).device != device {
			read_io_primary(io, checked, .Identity)
			return {}, false
		}
		if !read_io_tick(io, checked, 0) || !release_private_stat(held, mode, device, io, checked) do return {}, false
		stamp := observe_install_metadata_impl(fd, io, checked)
		if stamp == {} || !read_io_tick(io, checked, 1) do return {}, false
		last: posix.stat_t
		if posix.fstat(fd, &last) != .OK || !stable(held, last) {
			read_io_primary(io, checked, .Identity)
			return {}, false
		}
		if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return {}, false
		after, still_named, named_err := named_install(parent, leaf)
		node := Install_Node{held, stamp}
		if named_err != .None || !still_named || !stable(last, after) ||
		   (before != nil && !stable(before^, held)) || (expected != nil && !same_node(node, expected^)) {
			read_io_primary(io, checked, first_error(named_err, .Identity))
			return {}, false
		}
		if !read_io_tick(io, checked, 0) do return {}, false
		return node, true
	}
}

@(private)
release_node_current :: proc(n: ^Release_Source_Node) -> bool {
	return release_node_current_impl(n, nil, false)
}

@(private)
release_node_current_checked :: proc(n: ^Release_Source_Node, io: ^Read_IO_Check) -> (bool, Read_IO_Failure) {
	ok := release_node_current_impl(n, io, true)
	return ok, read_io_failure(io)
}

@(private = "file")
release_node_ready :: proc(n: ^Release_Source_Node, io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		if !read_io_ready(io, checked) do return false
		// The fixed array bounds even an invalid node's leaf scan.
		if n == nil || !n.held || n.fd < 0 || n.parent < 0 || n.leaf[len(n.leaf)-1] != 0 ||
		   !valid_leaf(string(release_node_leaf(n))) {
			read_io_primary(io, checked, .Invalid)
			return false
		}
	}
	return true
}

@(private = "file")
release_node_current_impl :: proc(n: ^Release_Source_Node, io: ^Read_IO_Check, $checked: bool) -> bool {
	if !release_node_ready(n, io, checked) do return false
	_, ok := release_verify_node(n.parent, release_node_leaf(n), n.fd, n.mode,
	                             identity(n.node.stat).device, nil, &n.node, io, checked)
	return ok
}

@(private)
release_close_node :: proc(n: ^Release_Source_Node, cleanup: ^dd.Error) {
	release_close_node_impl(n, cleanup, nil, false)
}

// Consumes ownership after veto, primary failure, cleanup failure or a nil
// latch. No forward callbacks run while unwinding.
@(private)
release_close_node_checked :: proc(n: ^Release_Source_Node, io: ^Read_IO_Check) -> Read_IO_Failure {
	missing: Read_IO_Check
	active := io if io != nil else &missing
	release_close_node_impl(n, nil, active, true)
	return read_io_failure(active)
}

@(private = "file")
release_close_node_impl :: proc(n: ^Release_Source_Node, cleanup: ^dd.Error, io: ^Read_IO_Check, $checked: bool) {
	when checked {
		if n == nil {
			read_io_primary(io, checked, .Invalid)
			return
		}
	}
	if !n.held do return
	if posix.close(n.fd) != .OK {
		when checked do read_io_cleanup(io, checked, .IO)
		else do cleanup^ = .IO
	}
	n^ = {}
}

@(private)
release_read :: proc(n: ^Release_Source_Node, cap: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	return release_read_impl(n, cap, allocator, nil, false)
}

// On success the caller owns the exact-size slice in allocator. The held
// node remains the caller's on every path.
@(private)
release_read_checked :: proc(n: ^Release_Source_Node, cap: int, allocator: mem.Allocator,
                             io: ^Read_IO_Check) -> ([]u8, Read_IO_Failure) {
	bytes, _ := release_read_impl(n, cap, allocator, io, true)
	return bytes, read_io_failure(io)
}

@(private = "file")
release_read_impl :: proc(n: ^Release_Source_Node, cap: int, allocator: mem.Allocator,
                          io: ^Read_IO_Check, $checked: bool) -> ([]u8, dd.Error) {
	if !release_node_ready(n, io, checked) do return nil, read_io_primary(io, checked)
	bytes, err := read_node_impl({n.fd, n.node.stat}, cap, allocator, io, checked)
	if err != .None do return nil, err
	if len(bytes) != int(n.node.stat.st_size) {
		err = read_io_primary(io, checked, .Allocation)
	} else if !release_node_current_impl(n, io, checked) {
		when checked do err = read_io_primary(io, checked)
		else do err = .Identity
	}
	if err != .None || !read_io_ready(io, checked) {
		if bytes != nil do read_io_cleanup(io, checked, read_io_free_error(delete(bytes, allocator)))
		return nil, err
	}
	return bytes, .None
}

@(private)
release_readback :: proc(node: ^Release_Source_Node, bytes: []u8) -> dd.Error {
	return release_readback_impl(node, bytes, nil, false)
}

@(private)
release_readback_checked :: proc(node: ^Release_Source_Node, bytes: []u8, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_readback_impl(node, bytes, io, true)
	return read_io_failure(io)
}

@(private = "file")
release_readback_impl :: proc(node: ^Release_Source_Node, bytes: []u8, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !release_node_ready(node, io, checked) do return read_io_primary(io, checked)
	if node.node.stat.st_size != posix.off_t(len(bytes)) do return read_io_primary(io, checked, .Pin)
	if err := readback_impl(node.fd, bytes, io, checked); err != .None do return err
	if !release_node_current_impl(node, io, checked) {
		when checked do return read_io_primary(io, checked)
		return .Identity
	}
	return .None
}

@(private)
release_reopen :: proc(original: ^Release_Source_Node, bytes: []u8, cleanup: ^dd.Error) -> dd.Error {
	return release_reopen_impl(original, bytes, cleanup, nil, false)
}

@(private)
release_reopen_checked :: proc(original: ^Release_Source_Node, bytes: []u8, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_reopen_impl(original, bytes, nil, io, true)
	return read_io_failure(io)
}

@(private = "file")
release_reopen_impl :: proc(original: ^Release_Source_Node, bytes: []u8, cleanup: ^dd.Error,
                            io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !release_node_ready(original, io, checked) do return read_io_primary(io, checked)
	reopened: Release_Source_Node
	expected: ^Install_Node
	when checked do expected = &original.node
	err := release_open_node_impl(&reopened, original.parent, release_node_leaf(original), original.mode,
	                              identity(original.node.stat).device, cleanup, expected, io, checked)
	if err != .None || !read_io_ready(io, checked) do return err
	when !checked {
		if !same_node(original.node, reopened.node) {
			release_close_node_impl(&reopened, cleanup, io, checked)
			return .Identity
		}
	}
	if !release_node_current_impl(original, io, checked) {
		when checked do err = read_io_primary(io, checked)
		else do err = .Identity
	} else {
		err = release_readback_impl(&reopened, bytes, io, checked)
	}
	release_close_node_impl(&reopened, cleanup, io, checked)
	return err
}

@(private)
Release_Source_Read :: struct {
	build_box, stage_box, build_record, bundle_record, evidence: Release_Source_Node,
	images: [dd.Role]Release_Source_Node,
	app: [dd.BUNDLE_MEMBER_COUNT+1]Release_Source_Node,
	cleanup: dd.Error,
}

@(private)
release_close_read :: proc(r: ^Release_Source_Read) {
	release_close_read_impl(r, nil, false)
}

@(private)
release_close_read_checked :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check) -> Read_IO_Failure {
	missing: Read_IO_Check
	active := io if io != nil else &missing
	release_close_read_impl(r, active, true)
	return read_io_failure(active)
}

@(private = "file")
release_close_read_impl :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check, $checked: bool) {
	when checked {
		if r == nil {
			read_io_primary(io, checked, .Invalid)
			return
		}
		read_io_cleanup(io, checked, r.cleanup)
	}
	#reverse for &node in r.app do release_close_node_impl(&node, &r.cleanup, io, checked)
	when checked {
		// Reverse the acquisition order used by both source readers.
		release_close_node_impl(&r.bundle_record, &r.cleanup, io, checked)
		release_close_node_impl(&r.stage_box, &r.cleanup, io, checked)
		release_close_node_impl(&r.evidence, &r.cleanup, io, checked)
		#reverse for part in install_layout {
			if part.kind == .Executable do release_close_node_impl(&r.images[part.role], &r.cleanup, io, checked)
		}
		release_close_node_impl(&r.build_record, &r.cleanup, io, checked)
	} else {
		for &node in r.images do release_close_node_impl(&node, &r.cleanup, io, checked)
		release_close_node_impl(&r.evidence, &r.cleanup, io, checked)
		release_close_node_impl(&r.bundle_record, &r.cleanup, io, checked)
		release_close_node_impl(&r.build_record, &r.cleanup, io, checked)
		release_close_node_impl(&r.stage_box, &r.cleanup, io, checked)
	}
	release_close_node_impl(&r.build_box, &r.cleanup, io, checked)
}

@(private)
release_exact_names :: proc(fd: posix.FD, names: []cstring, cleanup: ^dd.Error) -> dd.Error {
	return release_exact_names_impl(fd, names, cleanup, nil, false)
}

@(private)
release_exact_names_checked :: proc(fd: posix.FD, names: []cstring, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_exact_names_impl(fd, names, nil, io, true)
	return read_io_failure(io)
}

@(private = "file")
release_exact_names_impl :: proc(fd: posix.FD, names: []cstring, cleanup: ^dd.Error,
                                 io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked {
		return release_list_exact(fd, names, io)
	} else {
		mask, err := list_install(fd, names, cleanup)
		if err != .None do return err
		return .None if mask == member_bit(len(names)) - 1 else .Membership
	}
}

@(private = "file")
Release_Names_Check :: struct {
	io: ^Read_IO_Check,
	required, seen: int,
}

@(private = "file")
release_exact_readdir :: proc(data: rawptr, handle: posix.DIR) -> (^posix.dirent, posix.Errno) {
	check := cast(^Release_Names_Check)data
	entry, why := install_readdir(nil, handle)
	if entry == nil {
		// Every preceding ordinary entry has been accepted by the shared
		// collector before it asks for another. Classify missing names on
		// clean EOF, before its zero-unit return check.
		if why == .NONE && check.seen != check.required do read_io_primary(check.io, true, .Membership)
	} else if !(entry.d_name[0] == '.' &&
	           (entry.d_namelen == 1 || (entry.d_namelen == 2 && entry.d_name[1] == '.'))) {
		check.seen += 1
	}
	return entry, why
}

@(private = "file")
release_list_exact :: proc(fd: posix.FD, names: []cstring, io: ^Read_IO_Check) -> dd.Error {
	if !read_io_ready(io, true) do return read_io_primary(io, true)
	if fd < 0 do return read_io_primary(io, true, .Invalid)
	if len(names) > 16 do return read_io_primary(io, true, .Bounds)
	if !read_io_tick(io, true, 1) do return read_io_primary(io, true)
	for name in names {
		if name != nil && !read_io_leaf_valid(name) do return read_io_primary(io, true, .Invalid)
	}
	if !read_io_tick(io, true, 0) || !read_io_tick(io, true, 1) do return read_io_primary(io, true)
	list_fd := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if list_fd < 0 do return read_io_primary(io, true, .IO)
	if !read_io_tick(io, true, 0) || !read_io_tick(io, true, 1) {
		return close_install_read_impl(list_fd, .None, nil, io, true)
	}
	handle := posix.fdopendir(list_fd)
	if handle == nil {
		err := read_io_primary(io, true, .IO)
		return close_install_read_impl(list_fd, err, nil, io, true)
	}
	// lifetime: the static readdir adapter borrows this stack record only
	// during enumeration. fdopendir has consumed list_fd.
	if read_io_tick(io, true, 0) {
		check := Release_Names_Check{io = io, required = len(names)}
		collect_install_names(handle, names, io, &check, true, release_exact_readdir)
	}
	if posix.closedir(handle) != .OK do read_io_cleanup(io, true, .IO)
	return read_io_primary(io, true)
}

@(private)
RELEASE_BUILD_NAMES :: [?]cstring{BUILD_RECORD, "noko", "noko-app", "noko-storage"}
@(private)
RELEASE_STAGE_NAMES :: [?]cstring{dd.BUNDLE_NAME, BUNDLE_RECORD}

@(private)
release_box_names :: proc(r: ^Release_Source_Read) -> dd.Error {
	return release_box_names_impl(r, nil, false)
}

@(private)
release_box_names_checked :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_box_names_impl(r, io, true)
	return read_io_failure(io)
}

@(private = "file")
release_box_names_impl :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked {
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if r == nil do return read_io_primary(io, checked, .Invalid)
		read_io_cleanup(io, checked, r.cleanup)
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if !r.build_box.held do return read_io_primary(io, checked, .Invalid)
	}
	build_names, stage_names := RELEASE_BUILD_NAMES, RELEASE_STAGE_NAMES
	err := release_exact_names_impl(r.build_box.fd, build_names[:], &r.cleanup, io, checked)
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
	when checked {
		if !r.stage_box.held do return read_io_primary(io, checked, .Invalid)
	}
	return release_exact_names_impl(r.stage_box.fd, stage_names[:], &r.cleanup, io, checked)
}
