#+build darwin
package deliverylocal

import "core:sys/posix"
import dd ".."

@(private)
named_install :: proc(dir: posix.FD, name: cstring) -> (posix.stat_t, bool, dd.Error) {
	return named_install_attempt(dir, name, nil, false)
}

// ENOENT is an admitted observation for the optional stage metadata lookup.
@(private)
named_install_checked :: proc(dir: posix.FD, name: cstring, io: ^Read_IO_Check) -> (posix.stat_t, bool, Read_IO_Failure) {
	if !install_edge_ready(dir, name, io, true) do return {}, false, read_io_failure(io)
	st, found, err := named_install_attempt(dir, name, io, true)
	if err != .None || !read_io_tick(io, true, 0) do return {}, false, read_io_failure(io)
	return st, found, read_io_failure(io)
}

// A caller that requires presence or stat equality classifies it before the
// return tick. The optional lookup admits both presence and absence.
@(private = "file")
named_install_attempt :: proc(dir: posix.FD, name: cstring, io: ^Read_IO_Check, $checked: bool) -> (posix.stat_t, bool, dd.Error) {
	if !read_io_tick(io, checked, 1) do return {}, false, read_io_primary(io, checked)
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) == .OK do return st, true, .None
	if posix.errno() == .ENOENT do return {}, false, .None
	return {}, false, read_io_primary(io, checked, .IO)
}

@(private = "file")
install_edge_ready :: proc(dir: posix.FD, name: cstring, io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		if !read_io_ready(io, checked) do return false
		if dir < 0 || !read_io_leaf_valid(name) {
			read_io_primary(io, checked, .Invalid)
			return false
		}
	}
	return true
}

@(private)
private_install_stat :: proc(st: posix.stat_t, mode: u16, device: u64) -> bool {
	return private_install_stat_impl(st, mode, device, nil, false)
}

@(private = "file")
private_install_stat_impl :: proc(st: posix.stat_t, mode: u16, device: u64, io: ^Read_IO_Check, $checked: bool) -> bool {
	if identity(st).device != device {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 1) do return false
	if st.st_uid != posix.geteuid() || mode_of(st) != mode || st.st_flags != 0 ||
	   (mode & TYPE_MASK != DIR_MODE && (st.st_nlink != 1 || st.st_size < 0)) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return read_io_tick(io, checked, 0)
}

@(private)
verify_install_node :: proc(parent: posix.FD, name: cstring, fd: posix.FD, mode: u16, device: u64) -> (Install_Node, bool) {
	return verify_install_node_impl(parent, name, fd, mode, device, nil, nil, false)
}

@(private)
verify_install_node_checked :: proc(parent: posix.FD, name: cstring, fd: posix.FD, mode: u16, device: u64,
                                    io: ^Read_IO_Check) -> (Install_Node, Read_IO_Failure) {
	if !install_edge_ready(parent, name, io, true) do return {}, read_io_failure(io)
	if fd < 0 {
		read_io_primary(io, true, .Invalid)
		return {}, read_io_failure(io)
	}
	node, _ := verify_install_node_impl(parent, name, fd, mode, device, nil, io, true)
	return node, read_io_failure(io)
}

@(private = "file")
verify_install_node_impl :: proc(parent: posix.FD, name: cstring, fd: posix.FD, mode: u16, device: u64,
                                before: ^posix.stat_t, io: ^Read_IO_Check, $checked: bool) -> (Install_Node, bool) {
	held, last: posix.stat_t
	named, found, err := named_install_attempt(parent, name, io, checked)
	if err != .None || !found {
		read_io_primary(io, checked, .Identity)
		return {}, false
	}
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return {}, false
	if posix.fstat(fd, &held) != .OK || !stable(held, named) || identity(held).device != device {
		read_io_primary(io, checked, .Identity)
		return {}, false
	}
	if !read_io_tick(io, checked, 0) ||
	   !private_install_stat_impl(held, mode, device, io, checked) {
		return {}, false
	}
	stamp := observe_install_metadata_impl(fd, io, checked)
	if stamp == {} {
		if read_io_ready(io, checked) do read_io_primary(io, checked, .Identity)
		return {}, false
	}
	if !read_io_tick(io, checked, 1) do return {}, false
	if posix.fstat(fd, &last) != .OK || !stable(held, last) {
		read_io_primary(io, checked, .Identity)
		return {}, false
	}
	if !read_io_tick(io, checked, 0) do return {}, false
	after, still_named, named_err := named_install_attempt(parent, name, io, checked)
	if named_err != .None || !still_named || !stable(last, after) ||
	   (before != nil && !stable(held, before^)) {
		read_io_primary(io, checked, .Identity)
		return {}, false
	}
	if !read_io_tick(io, checked, 0) do return {}, false
	return {held, stamp}, true
}

@(private)
open_install_node :: proc(parent: posix.FD, name: cstring, mode: u16, device: u64, cleanup: ^dd.Error) -> (posix.FD, Install_Node, dd.Error) {
	return open_install_node_impl(parent, name, mode, device, cleanup, nil, false)
}

@(private)
open_install_node_checked :: proc(parent: posix.FD, name: cstring, mode: u16, device: u64,
                                  io: ^Read_IO_Check) -> (posix.FD, Install_Node, Read_IO_Failure) {
	fd, node, _ := open_install_node_impl(parent, name, mode, device, nil, io, true)
	return fd, node, read_io_failure(io)
}

@(private = "file")
open_install_node_impl :: proc(parent: posix.FD, name: cstring, mode: u16, device: u64, cleanup: ^dd.Error,
                               io: ^Read_IO_Check, $checked: bool) -> (posix.FD, Install_Node, dd.Error) {
	if !install_edge_ready(parent, name, io, checked) do return -1, {}, read_io_primary(io, checked)
	before, found, err := named_install_attempt(parent, name, io, checked)
	if err != .None do return -1, {}, err
	if !found || identity(before).device != device do return -1, {}, read_io_primary(io, checked, .Identity)
	if !read_io_tick(io, checked, 0) ||
	   !private_install_stat_impl(before, mode, device, io, checked) ||
	   !read_io_tick(io, checked, 1) {
		return -1, {}, read_io_primary(io, checked, .Identity)
	}
	flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if mode & TYPE_MASK == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, name, flags)
	if fd < 0 do return -1, {}, read_io_primary(io, checked, .Identity)
	if read_io_tick(io, checked, 0) {
		node, ok := verify_install_node_impl(parent, name, fd, mode, device, &before, io, checked)
		if ok do return fd, node, .None
	}
	when !checked do err = .Identity
	return -1, {}, close_install_read_impl(fd, err, cleanup, io, checked)
}

// Consumes a held descriptor even after stop. A negative fd owns nothing.
@(private)
close_install_read_checked :: proc(fd: posix.FD, io: ^Read_IO_Check) -> Read_IO_Failure {
	missing: Read_IO_Check
	active := io if io != nil else &missing
	close_install_read_impl(fd, .None, nil, active, true)
	return read_io_failure(active)
}

@(private)
close_install_read_impl :: proc(fd: posix.FD, primary: dd.Error, legacy_cleanup: ^dd.Error,
                                io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if fd >= 0 && posix.close(fd) != .OK {
		when checked {
			read_io_cleanup(io, checked, .IO)
		} else {
			legacy_cleanup^ = .IO
		}
	}
	return read_io_primary(io, checked, primary)
}
