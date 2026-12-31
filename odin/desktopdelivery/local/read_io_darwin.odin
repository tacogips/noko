#+build darwin
package deliverylocal

import "core:mem"
import "core:sys/posix"
import dd ".."

@(private)
Read_IO_Failure :: struct {
	primary, cleanup: dd.Error,
}

// lifetime: one synchronous operation owns this record and borrows its
// existing progress latch through the last nested operation and cleanup.
// Keep the same record across primitives. Join both fields before a caller
// projects the failure or uses another forward helper.
@(private)
Read_IO_Check :: struct {
	progress: ^Read_Progress_Check,
	cleanup: dd.Error,
}

@(private)
read_io_failure :: proc(io: ^Read_IO_Check) -> Read_IO_Failure {
	if io == nil do return {primary = .Invalid}
	if io.progress == nil do return {primary = .Invalid, cleanup = io.cleanup}
	return {io.progress.primary, io.cleanup}
}

@(private)
read_io_ready :: #force_inline proc(io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		return io != nil && io.cleanup == .None && read_progress_ready(io.progress)
	}
	return true
}

@(private)
read_io_tick :: #force_inline proc(io: ^Read_IO_Check, $checked: bool, units: u64, force := false) -> bool {
	when checked {
		return read_io_ready(io, checked) && read_progress_tick(io.progress, units, force)
	}
	return true
}

@(private)
read_io_primary :: #force_inline proc(io: ^Read_IO_Check, $checked: bool, err := dd.Error.None) -> dd.Error {
	when checked {
		if io == nil || io.progress == nil do return first_error(err, .Invalid)
		read_progress_fail(io.progress, err)
		return io.progress.primary
	}
	return err
}

@(private)
read_io_cleanup :: #force_inline proc(io: ^Read_IO_Check, $checked: bool, err: dd.Error) {
	when checked {
		if io != nil && io.cleanup == .None do io.cleanup = err
	}
}

@(private)
read_io_free_error :: proc(err: mem.Allocator_Error) -> dd.Error {
	return .None if err == nil else .Recovery_Required
}

@(private)
read_io_close :: proc(fd: posix.FD, primary: dd.Error, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	cleanup := close_fd(fd)
	when checked {
		read_io_cleanup(io, checked, cleanup)
		return read_io_primary(io, checked, primary)
	}
	return first_error(cleanup, primary)
}

@(private)
read_io_leaf_valid :: proc(leaf: cstring) -> bool {
	if leaf == nil do return false
	// Bound the C string scan even on an overlong input. The caller borrows
	// a readable NUL-terminated string for the duration of the operation.
	bytes := cast([^]u8)leaf
	for n in 0..=255 {
		if bytes[n] == 0 do return valid_leaf(string(bytes[:n]))
	}
	return false
}

@(private)
read_io_no_acl :: proc(fd: posix.FD, io: ^Read_IO_Check) -> bool {
	if !read_io_tick(io, true, 1) do return false
	acl := delivery_acl_get(i32(fd), 0x100)
	if acl == nil {
		if posix.errno() != .ENOENT {
			read_io_primary(io, true, .Identity)
			return false
		}
		return read_io_tick(io, true, 0)
	}
	ok := false
	if read_io_tick(io, true, 0) && read_io_tick(io, true, 1) {
		entry: rawptr
		status := delivery_acl_entry(acl, 0, &entry)
		why := posix.errno()
		if status == -1 && why == .EINVAL && entry == nil {
			ok = read_io_tick(io, true, 0)
		} else {
			read_io_primary(io, true, .Identity)
		}
	}
	if delivery_acl_free(acl) != 0 {
		read_io_cleanup(io, true, .Recovery_Required)
		return false
	}
	return ok
}

@(private)
named_stat_checked :: proc(parent: posix.FD, leaf: cstring, io: ^Read_IO_Check) -> (posix.stat_t, Read_IO_Failure) {
	stat, _ := named_stat_impl(parent, leaf, io, true)
	return stat, read_io_failure(io)
}

@(private)
node_still_named_checked :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, io: ^Read_IO_Check) -> (bool, Read_IO_Failure) {
	ok := node_still_named_impl(parent, leaf, node, unchanged, io, true)
	return ok, read_io_failure(io)
}

@(private)
open_node_checked :: proc(parent: posix.FD, leaf: cstring, kind, permissions: u16, io: ^Read_IO_Check) -> (Node, Read_IO_Failure) {
	node, _ := open_node_impl(parent, leaf, kind, permissions, io, true)
	return node, read_io_failure(io)
}

// Consumes the descriptor even when the incoming check or primary is failed.
@(private)
finish_node_checked :: proc(parent: posix.FD, leaf: cstring, node: Node, unchanged: bool, primary: dd.Error,
                            io: ^Read_IO_Check) -> Read_IO_Failure {
	missing: Read_IO_Check
	active := io if io != nil else &missing
	err := finish_node_impl(parent, leaf, node, unchanged, primary, active, true)
	return {err, active.cleanup}
}

// Scratch may hold a physical prefix on failure. Only success admits its use.
@(private)
read_exact_checked :: proc(fd: posix.FD, bytes: []u8, offset: int, io: ^Read_IO_Check) -> Read_IO_Failure {
	read_exact_impl(fd, bytes, offset, io, true)
	return read_io_failure(io)
}

@(private)
read_node_checked :: proc(node: Node, limit: int, allocator: mem.Allocator, io: ^Read_IO_Check) -> ([]u8, Read_IO_Failure) {
	bytes, _ := read_node_impl(node, limit, allocator, io, true)
	return bytes, read_io_failure(io)
}

@(private)
read_leaf_checked :: proc(parent: posix.FD, leaf: cstring, mode: u16, limit: int, allocator: mem.Allocator,
                          io: ^Read_IO_Check) -> ([]u8, Read_IO_Failure) {
	bytes, _ := read_leaf_impl(parent, leaf, mode, limit, allocator, io, true)
	return bytes, read_io_failure(io)
}

@(private)
readback_checked :: proc(fd: posix.FD, expected: []u8, io: ^Read_IO_Check) -> Read_IO_Failure {
	readback_impl(fd, expected, io, true)
	return read_io_failure(io)
}

@(private)
hash_bytes_checked :: proc(data: []u8, io: ^Read_IO_Check) -> (dd.Digest, Read_IO_Failure) {
	digest := hash_bytes_impl(data, io, true)
	return digest, read_io_failure(io)
}
