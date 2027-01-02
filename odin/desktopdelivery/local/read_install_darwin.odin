#+build darwin
package deliverylocal

import "core:sys/posix"
import dd ".."

// Legacy read and checked read share the consecutive interruption budget.
// Positional reads leave the caller's file position alone.
@(private)
read_install :: proc(fd: posix.FD, bytes: []u8, offset: u64) -> bool {
	return read_install_impl(fd, bytes, offset, nil, nil, false, install_pread) == .None
}

// Scratch may contain a physical prefix after failure. Use it only on success.
@(private)
read_install_checked :: proc(fd: posix.FD, bytes: []u8, offset: u64, io: ^Read_IO_Check) -> Read_IO_Failure {
	read_install_impl(fd, bytes, offset, io, nil, true, install_pread)
	return read_io_failure(io)
}

@(private)
install_pread :: proc(_: rawptr, fd: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	n := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
	return n, posix.errno() if n < 0 else .NONE
}

@(private)
read_install_impl :: proc(fd: posix.FD, bytes: []u8, offset: u64, io: ^Read_IO_Check, data: rawptr,
                          $checked: bool, $attempt: proc(rawptr, posix.FD, []u8, u64) -> (int, posix.Errno)) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		if fd < 0 do return read_io_primary(io, checked, .Invalid)
		if len(bytes) > dd.MAX_IMAGE_BYTES || offset > u64(max(i64)) ||
		   u64(len(bytes)) > u64(max(i64)) - offset {
			return read_io_primary(io, checked, .Bounds)
		}
		if len(bytes) == 0 {
			read_io_tick(io, checked, 0)
			return read_io_primary(io, checked)
		}
	}
	done, interrupts := 0, 0
	for done < len(bytes) {
		count := len(bytes) - done
		when checked do count = min(count, READ_IO_BLOCK, READ_IO_POLL_BYTES - done % READ_IO_POLL_BYTES)
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		n, why := attempt(data, fd, bytes[done:done+count], offset + u64(done))
		if n > 0 && n <= count {
			done += n
			interrupts = 0
			if !read_io_tick(io, checked, 0, done % READ_IO_POLL_BYTES == 0) do return read_io_primary(io, checked)
		} else if n == -1 && why == .EINTR && interrupts < 15 {
			interrupts += 1
			if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
		} else {
			// The sixteenth interruption is terminal. No retry or later tick.
			return read_io_primary(io, checked, .IO)
		}
	}
	return .None
}
