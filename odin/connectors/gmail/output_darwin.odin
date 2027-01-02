#+build darwin
package gmail

import "core:sys/posix"

// A descriptor as a Sink. The caller keeps it open while the sink is used. A
// host that wants a broken pipe reported must ignore SIGPIPE.
fd_sink :: proc(fd: posix.FD) -> Sink {
	return {write = fd_write, ctx = rawptr(uintptr(fd))}
}

@(private)
fd_write :: proc(ctx: rawptr, data: []u8) -> (int, Write_Result) {
	n := posix.write(posix.FD(uintptr(ctx)), raw_data(data), uint(len(data)))
	if n < 0 {return 0, posix.errno() == .EINTR ? .Interrupted : .Failed}
	return int(n), .Wrote
}
