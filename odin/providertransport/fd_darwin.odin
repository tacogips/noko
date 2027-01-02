#+build darwin
package providertransport

// Darwin descriptor layer. One numeric nonblocking connect to the pinned
// tuple, SIGPIPE suppressed, completion read from SO_ERROR and the actual peer
// read back with getpeername. No name ever reaches a connecting call. Every
// wait is a poll of at most 20 ms followed by a full stop check.

import "core:c"

foreign import fdlibc "system:c"

NATIVE_SUPPORTED :: true

@(private)
AF_INET :: 2
@(private)
AF_INET6 :: 30
@(private)
SOCK_STREAM :: 1
@(private)
SOL_SOCKET :: 0xffff
@(private)
SO_ERROR :: 0x1007
@(private)
SO_NOSIGPIPE :: 0x1022
@(private)
F_GETFL :: 3
@(private)
F_SETFD :: 2
@(private)
F_SETFL :: 4
@(private)
FD_CLOEXEC :: 1
@(private)
O_NONBLOCK :: 4
@(private)
EINTR :: 4
@(private)
EAGAIN :: 35
@(private)
EINPROGRESS :: 36
@(private)
POLLIN :: 0x0001
@(private)
POLLOUT :: 0x0004

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(private)
Sockaddr_In :: struct {
	len:    u8,
	family: u8,
	port:   u16be,
	addr:   [4]u8,
	zero:   [8]u8,
}

@(private)
Sockaddr_In6 :: struct {
	len:    u8,
	family: u8,
	port:   u16be,
	flow:   u32be,
	addr:   [16]u8,
	scope:  u32,
}

@(private)
Sockaddr_Storage :: struct #align (8) {
	raw: [128]u8,
}

@(default_calling_convention = "c")
foreign fdlibc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "socket")
	c_socket :: proc(domain, kind, protocol: c.int) -> c.int ---
	@(private, link_name = "connect")
	c_connect :: proc(fd: c.int, addr: rawptr, len: c.uint) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "fcntl")
	c_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..c.int) -> c.int ---
	@(private, link_name = "setsockopt")
	c_setsockopt :: proc(fd: c.int, level, name: c.int, value: rawptr, len: c.uint) -> c.int ---
	@(private, link_name = "getsockopt")
	c_getsockopt :: proc(fd: c.int, level, name: c.int, value: rawptr, len: ^c.uint) -> c.int ---
	@(private, link_name = "getpeername")
	c_getpeername :: proc(fd: c.int, addr: rawptr, len: ^c.uint) -> c.int ---
	@(private, link_name = "recv")
	c_recv :: proc(fd: c.int, buf: rawptr, n: uint, flags: c.int) -> int ---
	@(private, link_name = "send")
	c_send :: proc(fd: c.int, buf: rawptr, n: uint, flags: c.int) -> int ---
}

// All Darwin native handles of one session. The descriptor is negative when
// absent or closed.
@(private)
Native :: struct {
	fd:          c.int,
	res:         Resolver,
	tls:         Tls,
	trust:       Trust_Child,
	slot:        ^Trust_Slot,
	reservation: Reservation, // the launch claimed by the one dial
	launch:      Spawn_Proc, // package tests only, never set in production
	launch_ctx:  rawptr,
}

@(private)
native_init :: proc(st: ^State) {
	st.native.fd = -1
	st.native.slot = &trust_global_slot
	trust_child_init(&st.native.trust)
}

// Waits for the descriptor in slices. Returns Ok only when the descriptor is
// ready and a fresh stop check has passed.
@(private)
fd_wait :: proc(st: ^State, events: c.short) -> Op {
	fd := st.native.fd
	for {
		if op := check(st); op != .Ok { return op }
		pfd := Pollfd{fd = fd, events = events}
		r := c_poll(&pfd, 1, c.int(slice_ms(st)))
		if r < 0 {
			if c_errno_loc()^ == EINTR { continue }
			return .Failed
		}
		if r > 0 {
			return check(st)
		}
	}
}

@(private)
sockaddr_of :: proc(a: Addr, port: u16) -> (ss: Sockaddr_Storage, n: c.uint) {
	switch a.family {
	case .V4:
		sa := (^Sockaddr_In)(&ss)
		sa^ = Sockaddr_In{len = size_of(Sockaddr_In), family = AF_INET, port = u16be(port)}
		for i in 0 ..< 4 {
			sa.addr[i] = a.b[i]
		}
		return ss, size_of(Sockaddr_In)
	case .V6:
		sa := (^Sockaddr_In6)(&ss)
		sa^ = Sockaddr_In6{len = size_of(Sockaddr_In6), family = AF_INET6, port = u16be(port)}
		for i in 0 ..< 16 {
			sa.addr[i] = a.b[i]
		}
		return ss, size_of(Sockaddr_In6)
	}
	return ss, 0
}

// One nonblocking connect to the pinned numeric tuple.
@(private)
native_connect :: proc(st: ^State) -> Op {
	n := &st.native
	if n.fd >= 0 || !st.sess.pin_set { return .Failed }
	pin := st.sess.pin
	family: c.int = AF_INET if pin.family == .V4 else AF_INET6
	fd := c_socket(family, SOCK_STREAM, 0)
	if fd < 0 { return .Failed }
	n.fd = fd
	one: c.int = 1
	if c_fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 { return .Failed }
	if c_setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, size_of(one)) < 0 { return .Failed }
	flags := c_fcntl(fd, F_GETFL, 0)
	if flags < 0 || c_fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 { return .Failed }
	if op := check(st); op != .Ok { return op }

	ss, sl := sockaddr_of(pin, PUBLIC_PORT)
	if sl == 0 { return .Failed }
	if c_connect(fd, &ss, sl) < 0 {
		e := c_errno_loc()^
		if e != EINPROGRESS && e != EINTR { return .Failed }
		if op := fd_wait(st, POLLOUT); op != .Ok { return op }
		soerr: c.int
		slen: c.uint = size_of(soerr)
		if c_getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) < 0 || soerr != 0 { return .Failed }
	}
	return check(st)
}

// Reads the actual peer tuple of the connected descriptor. Scoped, truncated
// and unknown forms are refused.
@(private)
native_peer :: proc(st: ^State) -> (a: Addr, port: u16, ok: bool) {
	if st.native.fd < 0 { return {}, 0, false }
	ss: Sockaddr_Storage
	l: c.uint = size_of(ss)
	if c_getpeername(st.native.fd, &ss, &l) < 0 { return {}, 0, false }
	switch ss.raw[1] {
	case AF_INET:
		if l != size_of(Sockaddr_In) || ss.raw[0] != size_of(Sockaddr_In) { return {}, 0, false }
		sa := (^Sockaddr_In)(&ss)
		a.family = .V4
		for i in 0 ..< 4 {
			a.b[i] = sa.addr[i]
		}
		return a, u16(sa.port), true
	case AF_INET6:
		if l != size_of(Sockaddr_In6) || ss.raw[0] != size_of(Sockaddr_In6) { return {}, 0, false }
		sa := (^Sockaddr_In6)(&ss)
		if sa.scope != 0 { return {}, 0, false }
		a.family = .V6
		for i in 0 ..< 16 {
			a.b[i] = sa.addr[i]
		}
		return a, u16(sa.port), true
	}
	return {}, 0, false
}

// Idempotent. Cancels pending resolution, releases TLS handles and closes the
// descriptor once. A failed close is recorded and never hides success.
@(private)
native_close :: proc(st: ^State) {
	n := &st.native
	resolver_cancel(st)
	tls_teardown(st)
	if !reservation_drop(st) { st.facts.cleanup_failed = true } // an unused reservation
	if !trust_teardown(n.slot, &n.trust) { st.facts.cleanup_failed = true }
	if n.fd >= 0 {
		fd := n.fd
		n.fd = -1
		if c_close(fd) < 0 && c_errno_loc()^ != EINTR { st.facts.cleanup_failed = true }
	}
}
