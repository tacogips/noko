#+build darwin
package deliverylocal

import "core:sys/posix"
import dd ".."

// Names borrow only during this call. A new open description gives each
// enumeration an independent directory offset.
@(private)
list_install :: proc(fd: posix.FD, permitted: []cstring, cleanup: ^dd.Error) -> (u16, dd.Error) {
	return list_install_impl(fd, permitted, cleanup, nil, false)
}

// The mask represents the permitted indices, including sparse layouts.
// Fixed mask storage and a bounded stack name avoid allocation and growth.
@(private)
list_install_checked :: proc(fd: posix.FD, permitted: []cstring, io: ^Read_IO_Check) -> (u16, Read_IO_Failure) {
	mask, _ := list_install_impl(fd, permitted, nil, io, true)
	return mask, read_io_failure(io)
}

@(private = "file")
list_install_impl :: proc(fd: posix.FD, permitted: []cstring, cleanup: ^dd.Error,
                          io: ^Read_IO_Check, $checked: bool) -> (u16, dd.Error) {
	if !read_io_ready(io, checked) do return 0, read_io_primary(io, checked)
	when checked {
		if fd < 0 do return 0, read_io_primary(io, checked, .Invalid)
		if len(permitted) > 16 do return 0, read_io_primary(io, checked, .Bounds)
		if !read_io_tick(io, checked, 1) do return 0, read_io_primary(io, checked)
		for name in permitted {
			if name != nil && !read_io_leaf_valid(name) do return 0, read_io_primary(io, checked, .Invalid)
		}
		if !read_io_tick(io, checked, 0) do return 0, read_io_primary(io, checked)
	}
	if !read_io_tick(io, checked, 1) do return 0, read_io_primary(io, checked)
	list_fd := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if list_fd < 0 do return 0, read_io_primary(io, checked, .IO)
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) {
		return 0, close_install_read_impl(list_fd, .None, cleanup, io, checked)
	}
	handle := posix.fdopendir(list_fd)
	if handle == nil {
		err := read_io_primary(io, checked, .IO)
		return 0, close_install_read_impl(list_fd, err, cleanup, io, checked)
	}
	// fdopendir transferred ownership. From here only closedir may release it.
	mask: u16
	err: dd.Error
	if read_io_tick(io, checked, 0) {
		mask, err = collect_install_names(handle, permitted, io, nil, checked, install_readdir)
	}
	if posix.closedir(handle) != .OK {
		when checked {
			read_io_cleanup(io, checked, .IO)
		} else {
			cleanup^ = .IO
			err = first_error(err, .IO)
		}
	}
	when checked {
		if !read_io_ready(io, checked) do return 0, read_io_primary(io, checked, err)
	}
	return mask, err
}

@(private)
install_readdir :: proc(_: rawptr, handle: posix.DIR) -> (^posix.dirent, posix.Errno) {
	posix.set_errno(.NONE)
	entry := posix.readdir(handle)
	return entry, posix.errno() if entry == nil else .NONE
}

@(private)
collect_install_names :: proc(handle: posix.DIR, permitted: []cstring, io: ^Read_IO_Check, data: rawptr,
                              $checked: bool, $next: proc(rawptr, posix.DIR) -> (^posix.dirent, posix.Errno)) -> (u16, dd.Error) {
	mask: u16
	when checked do dots: bit_set[0..=1]
	for {
		if !read_io_tick(io, checked, 1) do return 0, read_io_primary(io, checked)
		entry, why := next(data, handle)
		if entry == nil {
			// The legacy reader treats every readdir error, including EINTR, as terminal.
			if why != .NONE do return mask, read_io_primary(io, checked, .IO)
			if !read_io_tick(io, checked, 0) do return 0, read_io_primary(io, checked)
			return mask, .None
		}
		name: string
		when checked {
			end := int(entry.d_namelen)
			if end <= 0 || end > 255 || end >= len(entry.d_name) ||
			   int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + end ||
			   entry.d_name[end] != 0 {
				return 0, read_io_primary(io, checked, .Membership)
			}
			name = string(entry.d_name[:end])
		} else {
			name = string(cstring(raw_data(entry.d_name[:])))
		}
		if name == "." || name == ".." {
			when checked {
				dot := len(name) - 1
				if dot in dots do return 0, read_io_primary(io, checked, .Membership)
				dots += {dot}
			}
		} else {
			when checked {
				if !valid_leaf(name) do return 0, read_io_primary(io, checked, .Membership)
			}
			i := -1
			for want, j in permitted {
				if want != nil && string(want) == name {
					i = j
					break
				}
			}
			if i < 0 || mask & member_bit(i) != 0 do return mask, read_io_primary(io, checked, .Membership)
			mask |= member_bit(i)
		}
		// All borrowed fields are consumed before a callback or another read.
		if !read_io_tick(io, checked, 0) do return 0, read_io_primary(io, checked)
	}
}
