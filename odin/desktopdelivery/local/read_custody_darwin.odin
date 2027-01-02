#+build darwin
package deliverylocal

import "core:sys/posix"
import dd ".."

@(private)
custody_flock_attempt :: proc(_: rawptr, fd: posix.FD) -> (bool, posix.Errno) {
	if delivery_flock(i32(fd), 2 | 4) == 0 do return true, .NONE
	return false, posix.errno()
}

@(private)
custody_probe_close :: proc(fd: posix.FD) -> dd.Error {
	return .None if posix.close(fd) == .OK else .IO
}

// The caller owns the independent descriptor through the return check and
// any unwind. The static attempt parameter permits deterministic EINTR tests.
@(private)
custody_flock :: proc(fd: posix.FD, io: ^Read_IO_Check, data: rawptr, $checked, $probe: bool,
                      $attempt: proc(rawptr, posix.FD) -> (bool, posix.Errno)) -> dd.Error {
	when checked {
		interruptions := 0
	}
	for {
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		acquired, why := attempt(data, fd)
		if acquired {
			when probe do return read_io_primary(io, checked, .Authority)
			break
		}
		if why == .EINTR {
			when checked {
				interruptions += 1
				force := interruptions == 16
				if force do interruptions = 0
				if !read_io_tick(io, checked, 0, force) do return read_io_primary(io, checked)
			}
			continue
		}
		if why != .EWOULDBLOCK do return read_io_primary(io, checked, .IO)
		when !probe do return read_io_primary(io, checked, .Busy)
		break
	}
	if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	return .None
}

@(private)
work_lock_stat :: proc(lock: posix.FD, id: dd.Root_ID, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	s: posix.stat_t
	if posix.fstat(lock, &s) != .OK || identity(s) != id do return read_io_primary(io, checked, .Identity)
	if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	return .None
}

@(private)
release_root_current_impl :: proc(d: ^Directory, expected: Release_Source_Root, io: ^Read_IO_Check, $checked: bool) -> bool {
	if !directory_current_impl(d, io, checked) do return false
	if d.id != expected.id || string(d.path[:d.length]) != expected.path {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return true
}

// lifetime: each call borrows the same operation check through its final
// observation and any teardown. Consult both failure fields before reuse.
@(private)
fd_path_checked :: proc(fd: posix.FD, io: ^Read_IO_Check) -> ([PATH_CAP]u8, int, Read_IO_Failure) {
	path: [PATH_CAP]u8
	length := fd_path_impl(fd, &path, io, true)
	if length == 0 do return {}, 0, read_io_failure(io)
	return path, length, read_io_failure(io)
}

@(private)
pin_named_path_checked :: proc(path: string, id: dd.Root_ID, io: ^Read_IO_Check) -> (bool, Read_IO_Failure) {
	ok := pin_named_path_impl(path, id, io, true)
	return ok, read_io_failure(io)
}

@(private)
directory_current_checked :: proc(d: ^Directory, io: ^Read_IO_Check) -> (bool, Read_IO_Failure) {
	ok := directory_current_impl(d, io, true)
	return ok, read_io_failure(io)
}

// Returned workspace and root descriptors borrow their respective owners.
@(private)
workspace_descriptor_checked :: proc(workspace: ^Workspace, io: ^Read_IO_Check) -> (posix.FD, dd.Root_ID, Read_IO_Failure) {
	fd, id, _ := workspace_descriptor_impl(workspace, io, true)
	return fd, id, read_io_failure(io)
}

@(private)
root_descriptor_checked :: proc(root: ^Root, io: ^Read_IO_Check) -> (posix.FD, dd.Root_ID, Read_IO_Failure) {
	fd, id, _ := root_descriptor_impl(root, io, true)
	return fd, id, read_io_failure(io)
}

// On success the caller owns the work lock and releases it with close_fd.
@(private)
work_lock_checked :: proc(workspace: ^Workspace, io: ^Read_IO_Check) -> (posix.FD, Read_IO_Failure) {
	fd, _ := work_lock_impl(workspace, io, nil, true, custody_flock_attempt, close_fd)
	return fd, read_io_failure(io)
}

// The workspace work lock remains held by the caller. This probe releases
// only its independent metadata-owner descriptor.
@(private)
release_custody_checked :: proc(workspace: ^Workspace, store: ^Directory, e: ^Release_Source_Expected,
                                io: ^Read_IO_Check) -> Read_IO_Failure {
	release_custody_impl(workspace, store, e, nil, io, nil, true, custody_flock_attempt, custody_probe_close)
	return read_io_failure(io)
}
