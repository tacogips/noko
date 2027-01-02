#+build darwin
package recordsclient

import "core:c"
import "core:sys/posix"
import "core:time"

// poll, read, write and setsockopt are declared against libc, as the
// process backend does, because the exact core:sys/posix surface for them is
// not relied on here.

foreign import libc "system:c"

@(private)
POLLIN :: 0x0001
@(private)
POLLOUT :: 0x0004
@(private)
POLLNVAL :: 0x0020
@(private)
EINTR :: 4
@(private)
EAGAIN :: 35
@(private)
O_NONBLOCK :: 0x0004
@(private)
FD_CLOEXEC :: 1
@(private)
SOL_SOCKET :: 0xffff
@(private)
SO_NOSIGPIPE :: 0x1022
// One wait slice. Cancellation and shutdown are noticed within one slice.
@(private)
SLICE_MS :: 2
@(private)
MAX_DESCRIPTORS :: 65536

DEFAULT_TIMEOUT_MS :: 5000
MAX_TIMEOUT_MS :: 600000
MAX_LINKS :: 64

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, n: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "setsockopt")
	c_setsockopt :: proc(fd: c.int, level: c.int, name: c.int, value: rawptr, size: c.uint) -> c.int ---
	@(private, link_name = "getdtablesize")
	c_getdtablesize :: proc() -> c.int ---
}

// One adopted descriptor. The fields belong to this package and to the
// service that pumps the other end. Callers use the procedures below.
Link :: struct {
	fd:     posix.FD,
	open:   bool,
	head:   [HEADER_SIZE]u8, // a header being assembled, kept across waits
	have:   int,
	parsed: Header, // a complete header not yet consumed
	ready:  bool,
}

// Called in each wait slice while a read has no data. A status other than
// None ends the read with that status.
Idle :: struct {
	call: proc(data: rawptr) -> Status,
	data: rawptr,
}

@(private)
Deadline :: struct {
	start: time.Tick,
	ms:    int,
}

@(private)
deadline_in :: proc(ms: int) -> Deadline {
	return Deadline{start = time.tick_now(), ms = ms}
}

@(private)
left_ms :: proc(d: Deadline) -> int {
	spent := int(time.duration_milliseconds(time.tick_since(d.start)))
	return d.ms - spent
}

@(private)
sys_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

// A fresh private pair of connected local sockets. Neither end is listening
// or named. The host keeps one end, passes the other to a child and sets
// close on exec on the end the child must not inherit.
pair :: proc() -> (a, b: posix.FD, st: Status) {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) != .OK {
		return -1, -1, .Resource
	}
	return fds[0], fds[1], .None
}

set_cloexec :: proc(fd: posix.FD, on: bool) -> bool {
	flags := posix.fcntl(fd, .GETFD)
	if flags < 0 {
		return false
	}
	want := flags | FD_CLOEXEC if on else flags & ~c.int(FD_CLOEXEC)
	return posix.fcntl(fd, .SETFD, want) >= 0
}

// Adopt an inherited descriptor. The link owns it from here on, and every
// failure closes it too, so a caller never holds a half adopted descriptor.
// Standard descriptors and anything that is not a socket are refused.
link_open :: proc(fd: posix.FD) -> (l: Link, st: Status) {
	if fd < 3 {
		return {}, .Invalid
	}
	defer if st != .None {
		posix.close(fd)
	}
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || sys_mode(info) & 0o170000 != 0o140000 {
		return {}, .Invalid
	}
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | O_NONBLOCK) < 0 || !set_cloexec(fd, true) {
		return {}, .Io
	}
	on: c.int = 1
	if c_setsockopt(c.int(fd), SOL_SOCKET, SO_NOSIGPIPE, &on, size_of(on)) != 0 {
		return {}, .Io
	}
	return Link{fd = fd, open = true}, .None
}

link_close :: proc(l: ^Link) {
	if l.open {
		posix.close(l.fd)
	}
	l^ = {}
	l.fd = -1
}

// Close every descriptor from 3 up except the ones listed. A service child
// calls this before it opens the owner and before it dispatches anything, so
// no inherited descriptor outlives its purpose.
close_all_except :: proc(keep: []posix.FD) -> int {
	return close_range_except(3, min(int(c_getdtablesize()), MAX_DESCRIPTORS), keep)
}

// The same for the descriptors first up to but not including limit.
close_range_except :: proc(first, limit: int, keep: []posix.FD) -> int {
	closed := 0
	for fd in max(first, 3) ..< limit {
		kept := false
		for k in keep {
			if int(k) == fd {
				kept = true
			}
		}
		if !kept && posix.fcntl(posix.FD(fd), .GETFD) >= 0 {
			posix.close(posix.FD(fd))
			closed += 1
		}
	}
	return closed
}

@(private)
Wait :: enum u8 {
	Ready,
	Timeout,
	Failed,
}

// A hangup or error counts as ready so the next read or write reports it.
@(private)
wait_fd :: proc(fd: posix.FD, events: c.short, ms: int) -> Wait {
	p := Pollfd {
		fd     = c.int(fd),
		events = events,
	}
	n := c_poll(&p, 1, c.int(ms))
	if n < 0 {
		if c_errno()^ == EINTR {
			return .Timeout
		}
		return .Failed
	}
	if n == 0 {
		return .Timeout
	}
	if p.revents & POLLNVAL != 0 {
		return .Failed
	}
	return .Ready
}

@(private)
slice_of :: proc(d: Deadline) -> int {
	return max(1, min(SLICE_MS, left_ms(d)))
}

// Fill dst from have. A partial fill is kept in have, so a later call
// resumes. EOF before the first byte of a frame is Closed and anywhere else
// is Broken. One pass is always made, so a zero deadline is a poll.
@(private)
read_into :: proc(fd: posix.FD, dst: []u8, have: ^int, d: Deadline, idle: Idle, boundary: bool) -> Status {
	for have^ < len(dst) {
		n := c_read(c.int(fd), raw_data(dst[have^:]), uint(int(len(dst)) - have^))
		if n > 0 {
			have^ += n
			continue
		}
		if n == 0 {
			if boundary && have^ == 0 {
				return .Closed
			}
			return .Broken
		}
		e := c_errno()^
		if e == EINTR {
			continue
		}
		if e != EAGAIN {
			return .Broken
		}
		if left_ms(d) <= 0 {
			return .Timeout
		}
		if idle.call != nil {
			if s := idle.call(idle.data); s != .None {
				return s
			}
		}
		if wait_fd(fd, POLLIN, slice_of(d)) == .Failed {
			return .Broken
		}
	}
	return .None
}

// Write every byte or fail. A full socket buffer is waited on in slices.
@(private)
write_into :: proc(fd: posix.FD, data: []u8, d: Deadline) -> Status {
	off := 0
	for off < len(data) {
		n := c_write(c.int(fd), raw_data(data[off:]), uint(int(len(data)) - off))
		if n > 0 {
			off += n
			continue
		}
		e := c_errno()^
		if n < 0 && e == EINTR {
			continue
		}
		if n == 0 || e != EAGAIN {
			return .Broken
		}
		if left_ms(d) <= 0 {
			return .Timeout
		}
		if wait_fd(fd, POLLOUT, slice_of(d)) == .Failed {
			return .Broken
		}
	}
	return .None
}

// Read and check one header. A header that is only partly there stays in
// the link, so a Timeout can be retried without losing framing. A complete
// header stays until link_consume or read_frame takes it.
link_header :: proc(l: ^Link, timeout_ms: int, idle := Idle{}) -> (h: Header, st: Status) {
	if !l.open {
		return {}, .Closed
	}
	if l.ready {
		return l.parsed, .None
	}
	if s := read_into(l.fd, l.head[:], &l.have, deadline_in(timeout_ms), idle, true); s != .None {
		return {}, s
	}
	parsed, perr := parse_header(l.head[:])
	if perr != .None {
		return {}, perr
	}
	l.parsed, l.ready = parsed, true
	return parsed, .None
}

// Drop a header that has no body.
link_consume :: proc(l: ^Link) {
	l.ready = false
	l.have = 0
}

// True when bytes of a frame are already held.
link_pending :: proc(l: ^Link) -> bool {
	return l.open && (l.ready || l.have > 0)
}

// Frame is one received message. The body is allocated by the caller
// allocator, sized by the checked header, and released by destroy_frame.
Frame :: struct {
	tag:  Tag,
	id:   u32,
	body: []u8,
}

destroy_frame :: proc(f: ^Frame, allocator := context.allocator) {
	delete(f.body, allocator)
	f^ = {}
}

// Read one whole frame whose tag is accepted. After any failure other than
// a Timeout before the first byte the framing is lost and the caller closes
// the link.
read_frame :: proc(
	l: ^Link,
	accept: Tags,
	timeout_ms: int,
	idle := Idle{},
	allocator := context.allocator,
) -> (
	f: Frame,
	st: Status,
) {
	h, hst := link_header(l, timeout_ms, idle)
	if hst != .None {
		return {}, hst
	}
	if h.tag not_in accept {
		return {}, .Protocol
	}
	body: []u8
	if h.length > 0 {
		made, err := make([]u8, h.length, allocator)
		if err != nil {
			return {}, .Resource
		}
		body = made
		have := 0
		if s := read_into(l.fd, body, &have, deadline_in(timeout_ms), idle, false); s != .None {
			delete(body, allocator)
			return {}, s
		}
	}
	link_consume(l)
	return Frame{tag = h.tag, id = h.id, body = body}, .None
}

// Write whole bytes, usually a frame built by reply_frame or status_frame.
link_write :: proc(l: ^Link, data: []u8, timeout_ms: int) -> Status {
	if !l.open {
		return .Closed
	}
	return write_into(l.fd, data, deadline_in(timeout_ms))
}

// Write a frame header and body.
write_frame :: proc(l: ^Link, tag: Tag, id: u32, body: []u8, timeout_ms: int) -> Status {
	head: [HEADER_SIZE]u8
	encode_header(head[:], tag, id, len(body))
	d := deadline_in(timeout_ms)
	if !l.open {
		return .Closed
	}
	if s := write_into(l.fd, head[:], d); s != .None {
		return s
	}
	return write_into(l.fd, body, d)
}

// Wait for any of the links to have bytes. ready[i] is set for a link with
// data, a hangup, or a partly received frame that needs its bounded read.
// ready must be as long as links. Returns false on a poll failure.
poll_links :: proc(links: []Link, ready: []bool, ms: int) -> bool {
	if len(links) > MAX_LINKS || len(ready) != len(links) {
		return false
	}
	set: [MAX_LINKS]Pollfd
	for l, i in links {
		ready[i] = false
		set[i] = Pollfd {
			fd     = -1,
			events = POLLIN,
		}
		if l.open {
			set[i].fd = c.int(l.fd)
		}
	}
	n := c_poll(&set[0], c.uint(len(links)), c.int(ms))
	if n < 0 {
		return c_errno()^ == EINTR
	}
	for i in 0 ..< len(links) {
		if links[i].open && (set[i].revents != 0 || link_pending(&links[i])) {
			ready[i] = true
		}
	}
	return true
}

// A raw socket check used by tests and by the service. A clean peer close
// reads as Closed.
link_peer_ready :: proc(l: ^Link) -> bool {
	return l.open && wait_fd(l.fd, POLLIN, 0) == .Ready
}
