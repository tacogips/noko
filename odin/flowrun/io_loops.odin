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

// The longest a write may be interrupted or refused without accepting a byte.
@(private) WRITE_IDLE_MS :: u64(30_000)

// Monotonic milliseconds; false when the clock cannot be read.
@(private)
Now_Fn :: proc(ctx: rawptr) -> (u64, bool)

// Waits at most max_ms for the sink to accept bytes. False means it never will.
@(private)
Pause_Fn :: proc(ctx: rawptr, max_ms: u64) -> bool

// All bytes or false. Continues after a short write. EINTR and EAGAIN are
// retried, with `pause` on EAGAIN, for at most idle_ms from the first refusal
// after the last accepted byte. No retry starts once that time passed. Expiry,
// a failed or backward clock, a failed pause, EPIPE, a zero write and
// everything else fail. The clock is not read before the first refusal.
@(private)
write_all_bytes :: proc(
	ctx: rawptr, wr: Write_Fn, pause: Pause_Fn, now: Now_Fn, idle_ms: u64, data: []u8,
) -> bool {
	off := 0
	stalled := false
	since: u64 // the first refusal of this stall, which fixes its deadline
	last: u64 // the newest reading of this stall
	for off < len(data) {
		// The time of the pause, or of the interrupted write, counts before the
		// next write may accept anything.
		if stalled {
			if _, within := idle_left(ctx, now, since, &last, idle_ms); !within {
				return false
			}
		}
		n, err := wr(ctx, data[off:])
		if n > 0 {
			off += n
			stalled = false
			continue
		}
		if n == 0 || (err != EINTR && err != EAGAIN) {
			return false
		}
		if !stalled {
			at, read := now(ctx)
			if !read {
				return false
			}
			stalled, since, last = true, at, at
		}
		left, within := idle_left(ctx, now, since, &last, idle_ms)
		if !within {
			return false
		}
		if err == EAGAIN && pause != nil && !pause(ctx, left) {
			return false
		}
	}
	return true
}

// What remains of the idle time, checked before the subtraction. since <= last^,
// so a reading that went back is refused even when it is still after since and
// would give spent time back.
@(private = "file")
idle_left :: proc(ctx: rawptr, now: Now_Fn, since: u64, last: ^u64, idle_ms: u64) -> (u64, bool) {
	at, read := now(ctx)
	if !read || at < last^ || at - since >= idle_ms {
		return 0, false
	}
	last^ = at
	return idle_ms - (at - since), true
}
