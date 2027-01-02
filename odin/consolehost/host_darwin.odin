#+build darwin
package consolehost

// The controller binding of one actual admission state and the private
// inventory pipe. Nothing here locks, launches or writes a file.

import "core:c"
import "core:sys/posix"
import cv "../consoleview"
import sa "../servingadmission"

// The fixed inherited descriptor of the console launch contract.
INVENTORY_FD :: c.int(3)

// One read grant sample of the actual admission state. The caller holds the
// lock that guards both values.
sample :: proc(st: ^sa.State, owner: cv.Controller, now: u64) -> cv.Sample {
	sa.expire(st, now)
	return {
		known = sa.invariant(st),
		attached = owner.attached && !st.retired && owner.generation == st.generation,
		admission_open = !st.lease_live,
		generation = st.generation,
		running = int(st.running),
		queued = int(st.queued),
	}
}

// A read end of a pipe that is not one of the two control streams.
inventory_pipe_ok :: proc(fd, control_in, control_out: c.int) -> bool {
	if fd == control_in || fd == control_out || bool(posix.isatty(posix.FD(fd))) { return false }
	if posix.lseek(posix.FD(fd), 0, .CUR) != -1 || posix.errno() != .ESPIPE { return false }
	// The two access mode bits are zero for a read only end.
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	if flags < 0 || flags & 3 != 0 { return false }
	mine, theirs: posix.stat_t
	if posix.fstat(posix.FD(fd), &mine) != .OK || !posix.S_ISFIFO(mine.st_mode) { return false }
	for other in ([2]c.int{control_in, control_out}) {
		if posix.fstat(posix.FD(other), &theirs) != .OK { return false }
		if mine.st_dev == theirs.st_dev && mine.st_ino == theirs.st_ino && u64(mine.st_ino) != 0 { return false }
	}
	return true
}

// A desynchronized channel is fenced for the rest of the process.
Channel :: struct {
	fd:     c.int,
	fenced: bool,
}

// Bytes or end of input are waiting.
@(private)
pending :: proc(fd: c.int) -> bool {
	pfd := [1]posix.pollfd{{fd = posix.FD(fd), events = {.IN}}}
	return posix.poll(raw_data(pfd[:]), 1, 0) != 0
}

// Call before a request is announced. Early bytes are a stale or surplus reply.
channel_ready :: proc(ch: ^Channel) -> bool {
	if ch.fenced { return false }
	if pending(ch.fd) { ch.fenced = true }
	return !ch.fenced
}

// alive is polled between short waits. It reports retirement and the deadline.
Alive_Proc :: #type proc(ctx: rawptr) -> bool

@(private)
read_exact :: proc(fd: c.int, dst: []u8, alive: Alive_Proc, ctx: rawptr) -> bool {
	total := 0
	for total < len(dst) {
		if !alive(ctx) { return false }
		pfd := [1]posix.pollfd{{fd = posix.FD(fd), events = {.IN}}}
		ready := posix.poll(raw_data(pfd[:]), 1, 5)
		if ready < 0 {
			if posix.errno() == .EINTR { continue }
			return false
		}
		if ready == 0 { continue }
		rest := dst[total:]
		got := int(posix.read(posix.FD(fd), raw_data(rest), uint(len(rest))))
		if got < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN { continue }
			return false
		}
		if got == 0 { return false }
		total += got
	}
	return true
}

// Read one frame header and payload into dst. It reads no further.
frame_read :: proc(fd: c.int, dst: []u8, alive: Alive_Proc, ctx: rawptr) -> (string, bool) {
	head: [4]u8
	if !read_exact(fd, head[:], alive, ctx) { return "", false }
	length := int(head[0]) << 24 | int(head[1]) << 16 | int(head[2]) << 8 | int(head[3])
	if length <= 0 || length > MAX_FRAME || length > len(dst) { return "", false }
	if !read_exact(fd, dst[:length], alive, ctx) { return "", false }
	return string(dst[:length]), true
}

// The version two reply of one announced request. A desynchronized or
// mismatched frame fences the channel. The caller decides admissibility.
channel_reply_v2 :: proc(ch: ^Channel, dst: []u8, out: ^Reply_V2, profile, partition: string, generation, ordinal: u64, operation: Operation, alive: Alive_Proc, ctx: rawptr) -> bool {
	if ch.fenced { return false }
	payload, read := frame_read(ch.fd, dst, alive, ctx)
	surplus := false
	if read && pending(ch.fd) {
		extra: [1]u8
		surplus = posix.read(posix.FD(ch.fd), raw_data(extra[:]), 1) != 0
	}
	if !read || surplus || !inventory_v2_decode(payload, out) || out.profile != profile || out.partition != partition ||
	   out.generation != generation || out.ordinal != ordinal || out.operation != operation {
		ch.fenced = true
		return false
	}
	return true
}

// Exactly one reply for the announced request. Any fault fences the channel.
channel_reply :: proc(ch: ^Channel, dst: []u8, out: ^Projection, want: cv.Correlation, receipt: cv.Receipt, alive: Alive_Proc, ctx: rawptr) -> cv.Reply {
	if ch.fenced { return .Failed }
	payload, read := frame_read(ch.fd, dst, alive, ctx)
	// End of input after a complete reply is not surplus data.
	surplus := false
	if read && pending(ch.fd) {
		extra: [1]u8
		surplus = posix.read(posix.FD(ch.fd), raw_data(extra[:]), 1) != 0
	}
	if !read || surplus || !inventory_decode(payload, out) || !cv.inventory_valid(out.inventory, want, receipt) {
		ch.fenced = true
		return .Failed
	}
	return .Run if out.inventory.has_run else .Empty
}
