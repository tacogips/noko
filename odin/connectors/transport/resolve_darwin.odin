#+build darwin
// Name resolution through the Libinfo asynchronous getaddrinfo, so a slow
// lookup can be cancelled. One operation covers both families.
//
// Ownership: a delivered callback consumes the mach port, which must then never
// be cancelled. Without a delivery the port is cancelled. A delivered list is
// copied and released inside the callback.
package connector_transport

import "core:c"

foreign import reslib "system:c"

@(private)
Addrinfo :: struct {
	flags:     c.int,
	family:    c.int,
	socktype:  c.int,
	protocol:  c.int,
	addrlen:   u32,
	canonname: cstring,
	addr:      rawptr,
	next:      ^Addrinfo,
}

@(private)
Gai_Callback :: #type proc "c" (status: i32, res: ^Addrinfo, ctx: rawptr)

@(default_calling_convention = "c")
foreign reslib {
	@(private, link_name = "getaddrinfo_async_start")
	gai_start :: proc(port: ^u32, node: cstring, serv: cstring, hints: ^Addrinfo, cb: Gai_Callback, ctx: rawptr) -> i32 ---
	@(private, link_name = "getaddrinfo_async_handle_reply")
	gai_handle_reply :: proc(msg: rawptr) -> i32 ---
	@(private, link_name = "getaddrinfo_async_cancel")
	gai_cancel :: proc(port: u32) ---
	@(private, link_name = "freeaddrinfo")
	gai_free :: proc(ai: ^Addrinfo) ---
	@(private, link_name = "mach_msg")
	gai_mach_msg :: proc(msg: rawptr, option: i32, send_size: u32, rcv_size: u32, rcv_name: u32, timeout: u32, notify: u32) -> i32 ---
}

@(private)
MACH_RCV_OPTIONS :: i32(0x2 | 0x4 | 0x100) // receive, large, timeout
@(private)
MACH_RCV_TIMED_OUT :: i32(0x10004003)
@(private)
EAI_NODATA :: 7
@(private)
EAI_NONAME :: 8
@(private)
RECEIVE_BYTES :: 64 * 1024

@(private)
Lookup :: struct {
	delivered, bad: bool,
	status:         i32,
	n:              int,
	out:            [MAX_ADDRESSES + 1]Address,
	buf:            [RECEIVE_BYTES]u8 `fmt:"-"`,
}

@(private)
absorb :: proc "contextless" (l: ^Lookup, ai: ^Addrinfo) {
	if ai.addr == nil {
		l.bad = true
		return
	}
	raw := ([^]u8)(ai.addr)
	a: Address
	switch ai.family {
	case 2: // AF_INET
		if ai.addrlen != 16 {l.bad = true; return}
		for i in 0 ..< 4 {a.b[i] = raw[4 + i]}
	case 30: // AF_INET6
		if ai.addrlen != 28 || raw[24] | raw[25] | raw[26] | raw[27] != 0 {l.bad = true; return} // scope id
		a.v6 = true
		for i in 0 ..< 16 {a.b[i] = raw[8 + i]}
	case:
		l.bad = true
		return
	}
	for i in 0 ..< l.n {
		if l.out[i] == a {return}
	}
	if l.n < len(l.out) {
		l.out[l.n] = a
		l.n += 1
	}
}

@(private)
delivered :: proc "c" (status: i32, res: ^Addrinfo, ctx: rawptr) {
	l := (^Lookup)(ctx)
	l.delivered = true
	l.status = status
	if status == 0 {
		seen := 0
		for ai := res; ai != nil && seen <= 2 * MAX_ADDRESSES; ai = ai.next {
			seen += 1
			absorb(l, ai)
		}
	}
	if res != nil {gai_free(res)}
}

// Resolves host into l. stop is polled between slices of at most 20 ms.
// False when stopped or when the lookup itself failed.
@(private)
native_resolve :: proc(l: ^Lookup, host: string, stop: proc(user: rawptr) -> bool, user: rawptr) -> bool {
	node: [MAX_HOST + 2]u8
	if len(host) == 0 || len(host) > MAX_HOST {return false}
	copy(node[:], host)
	if host[len(host) - 1] != '.' {node[len(host)] = '.'} // no search domains
	hints := Addrinfo{socktype = 1} // SOCK_STREAM, any family
	port: u32
	if gai_start(&port, cstring(&node[0]), nil, &hints, delivered, l) != 0 {return false}
	defer if !l.delivered {gai_cancel(port)}
	for !l.delivered {
		if stop(user) {return false}
		rc := gai_mach_msg(&l.buf[0], MACH_RCV_OPTIONS, 0, len(l.buf) - 4096, port, 20, 0)
		switch rc {
		case 0:
			// Dispatch may deliver and consume the port.
			if gai_handle_reply(&l.buf[0]) != 0 && !l.delivered {return false}
		case MACH_RCV_TIMED_OUT:
		case:
			return false
		}
	}
	if l.status != 0 {return l.status == EAI_NODATA || l.status == EAI_NONAME} // empty answer
	return !l.bad
}
