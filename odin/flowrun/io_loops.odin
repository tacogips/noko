package flowrun

// Platform-neutral read and write loops used by the Darwin host. The raw
// operation is injected, so short reads, short writes, EINTR and EAGAIN are
// exercised natively without a real descriptor.

@(private) EINTR  :: 4
@(private) EAGAIN :: 35

// Result of one raw read: n > 0 bytes, 0 end of input, < 0 failure with errno.
@(private)
Read_Fn :: proc(ctx: rawptr, dst: []u8) -> (int, int)

// Result of one raw write: n > 0 bytes accepted, 0 or < 0 failure with errno.
@(private)
Write_Fn :: proc(ctx: rawptr, src: []u8) -> (int, int)

// Fill `buf` until it is full or input ends. Retries EINTR, any short read
// continues, and any other failure is reported. Never reads past the buffer.
@(private)
read_fill :: proc(ctx: rawptr, rd: Read_Fn, buf: []u8) -> (total: int, ok: bool) {
	for total < len(buf) {
		n, err := rd(ctx, buf[total:])
		if n > 0 {
			total += n
			continue
		}
		if n == 0 {
			return total, true
		}
		if err == EINTR {
			continue
		}
		return total, false
	}
	return total, true
}

// All bytes or false. Retries EINTR and continues after a short write; calls
// `pause` on EAGAIN (poll); EPIPE, a zero write and everything else fail.
@(private)
write_all_bytes :: proc(ctx: rawptr, wr: Write_Fn, pause: proc(ctx: rawptr), data: []u8) -> bool {
	off := 0
	for off < len(data) {
		n, err := wr(ctx, data[off:])
		if n > 0 {
			off += n
			continue
		}
		if n == 0 {
			return false
		}
		if err == EINTR {
			continue
		}
		if err == EAGAIN {
			if pause != nil {
				pause(ctx)
			}
			continue
		}
		return false
	}
	return true
}
