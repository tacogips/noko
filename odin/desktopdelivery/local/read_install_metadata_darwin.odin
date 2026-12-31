#+build darwin
package deliverylocal

import "core:sys/posix"

// Existing provenance validation owns the result classification and canonical
// stamp. Delay each successful return tick until it accepts the result and
// asks for the next observation, or returns a complete stamp. Each observation
// handles at most PROVENANCE_LIMIT bytes and the terminal comparison and hash
// are bounded by the same constant.
@(private = "file")
Install_Metadata_Check :: struct {
	reader: Metadata_Reader,
	io: ^Read_IO_Check,
	pending: bool,
}

@(private = "file")
install_metadata_attempt :: proc(check: ^Install_Metadata_Check) -> bool {
	if check.pending && !read_io_tick(check.io, true, 0) do return false
	check.pending = read_io_tick(check.io, true, 1)
	return check.pending
}

@(private = "file")
install_metadata_list :: proc(data: rawptr, fd: posix.FD, bytes: []u8) -> int {
	check := cast(^Install_Metadata_Check)data
	if !install_metadata_attempt(check) do return -1
	return check.reader.list(check.reader.user, fd, bytes)
}

@(private = "file")
install_metadata_get :: proc(data: rawptr, fd: posix.FD, bytes: []u8) -> (int, i32) {
	check := cast(^Install_Metadata_Check)data
	if !install_metadata_attempt(check) do return -1, 0
	return check.reader.get(check.reader.user, fd, bytes)
}

@(private)
observe_install_provenance_checked :: proc(reader: Metadata_Reader, fd: posix.FD, io: ^Read_IO_Check) -> Metadata_Stamp {
	// lifetime: the shared observer's callbacks borrow this stack record only
	// for the duration of the synchronous call.
	check := Install_Metadata_Check{reader = reader, io = io}
	stamp := observe_provenance({&check, install_metadata_list, install_metadata_get}, fd, true)
	if stamp == {} {
		read_io_primary(io, true, .Identity)
		return {}
	}
	if !read_io_tick(io, true, 0) do return {}
	return stamp
}

@(private)
observe_install_metadata_impl :: proc(fd: posix.FD, io: ^Read_IO_Check, $checked: bool) -> Metadata_Stamp {
	when checked {
		if !read_io_no_acl(fd, io) do return {}
		return observe_install_provenance_checked({list = list_provenance, get = get_provenance}, fd, io)
	} else {
		return observe_metadata(fd)
	}
}
