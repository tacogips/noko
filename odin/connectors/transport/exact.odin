// The result and the test seam of read_exact.
package connector_transport

// Replaces posix.read in tests. It returns like read: -1 with errno set.
Source :: struct {
	read: proc(data: rawptr, fd: i32, buffer: []u8) -> int,
	data: rawptr, // lifetime: the caller of read_exact
}

Exact :: enum u8 {
	Failed, // the descriptor could not be read
	Short, // end of input before the buffer was full
	Grown, // more bytes follow the full buffer
	Ok,
}
