#+build darwin
package providertransport

// Darwin resolution through the Libinfo asynchronous getaddrinfo API. One
// operation per family (A and AAAA), each cancellable through its mach port.
//
// Ownership, from Apple Libinfo 39b70c515baee5b609e7e91693edbd934b6845a1:
//  lookup.subproj/libinfo.c si_libinfo_addrinfo_callback (lines 2660-2726)
//   delivers ONE completed list per family, or an error status with no list,
//   and then frees its callback context. There is no second empty callback.
//   A non-null list is allocated for the caller and needs freeaddrinfo.
//  lookup.subproj/si_module.c si_async_cancel drops the user callback authority
//   and si_async_handle_reply consumes the port result on dispatch. So once a
//   callback was delivered, success or failure, the port is consumed and must
//   never be cancelled again. Only a family without a delivery is cancelled.
//
// A family is complete only by one delivered non-empty list, or an explicit
// no-data status. Any other status, an empty success, a repeat or a stale
// delivery fails closed. The native callback classifies into per family staging
// and frees the real list exactly once. The classifier is borrowed and never
// frees, so tests drive it with synthetic stack data. The final snapshot is
// built only after both families are complete and valid, in A then AAAA order
// whatever the callback order. The wait is a mach receive with a slice timeout,
// and stop and time checks run between every native call. Nothing blocks.

import "core:c"

foreign import reslibc "system:c"

@(private)
EAI_NODATA :: 7
@(private)
EAI_NONAME :: 8

@(private)
MACH_RCV_OPTIONS :: i32(0x2 | 0x4 | 0x100) // receive, large, timeout
@(private)
MACH_RCV_TIMED_OUT :: i32(0x10004003)

// Receive buffer. Larger replies fail closed as too large.
@(private)
RECV_BUF :: 65536
@(private)
RECV_LIMIT :: 61440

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
foreign reslibc {
	@(private, link_name = "getaddrinfo_async_start")
	gai_start :: proc(port: ^u32, node: cstring, serv: cstring, hints: ^Addrinfo, cb: Gai_Callback, ctx: rawptr) -> i32 ---
	@(private, link_name = "getaddrinfo_async_handle_reply")
	gai_handle_reply :: proc(msg: rawptr) -> i32 ---
	@(private, link_name = "getaddrinfo_async_cancel")
	gai_cancel :: proc(port: u32) ---
	@(private, link_name = "freeaddrinfo")
	c_freeaddrinfo :: proc(ai: ^Addrinfo) ---
	@(private, link_name = "mach_msg")
	c_mach_msg :: proc(msg: rawptr, option: i32, send_size: u32, rcv_size: u32, rcv_name: u32, timeout: u32, notify: u32) -> i32 ---
}

@(private)
Fam_State :: enum u8 {
	Idle,
	Pending,
	Done, // one non-empty valid list delivered
	No_Data, // explicit no-data status delivered
	Failed,
}

@(private)
Resolver_Ctx :: struct {
	st:  ^State,
	idx: int, // 0 is A, 1 is AAAA
}

@(private)
Resolver :: struct #align (16) {
	buf:       [RECV_BUF]u8,
	port:      [2]u32,
	fam:       [2]Fam_State,
	live:      [2]bool, // the port is open and no delivery consumed it
	ctx:       [2]Resolver_Ctx,
	stage:     [2][MAX_ANSWER_RECORDS]Addr, // per family, never the final snapshot
	staged:    [2]int,
	bad:       bool, // malformed, scoped, truncated, repeated or stale evidence
	cancel_fn: proc "c" (port: u32), // nil means the native cancel
}

// Validates one record into the family staging. Borrowed, never frees.
@(private)
absorb :: proc "contextless" (r: ^Resolver, idx: int, ai: ^Addrinfo) {
	if idx < 0 || idx > 1 || r.staged[idx] >= MAX_ANSWER_RECORDS || ai.addr == nil {
		r.bad = true
		return
	}
	raw := ([^]u8)(ai.addr)
	a: Addr
	switch idx {
	case 0:
		if ai.family != AF_INET || ai.addrlen != size_of(Sockaddr_In) || raw[0] != size_of(Sockaddr_In) || raw[1] != AF_INET {
			r.bad = true
			return
		}
		a.family = .V4
		for i in 0 ..< 4 {
			a.b[i] = raw[4 + i]
		}
	case:
		if ai.family != AF_INET6 || ai.addrlen != size_of(Sockaddr_In6) || raw[0] != size_of(Sockaddr_In6) || raw[1] != AF_INET6 {
			r.bad = true
			return
		}
		if raw[24] != 0 || raw[25] != 0 || raw[26] != 0 || raw[27] != 0 { // scope id
			r.bad = true
			return
		}
		a.family = .V6
		for i in 0 ..< 16 {
			a.b[i] = raw[8 + i]
		}
	}
	r.stage[idx][r.staged[idx]] = a
	r.staged[idx] += 1
}

// Classifies one delivered callback. Borrowed: the list is only read and is
// never freed here. A delivery always consumes the port, so live drops and the
// port is never cancelled afterwards.
@(private)
classify_delivery :: proc "contextless" (r: ^Resolver, idx: int, status: i32, res: ^Addrinfo) {
	if idx < 0 || idx > 1 {
		r.bad = true
		return
	}
	r.live[idx] = false
	if r.fam[idx] != .Pending {
		r.bad = true // stale or repeated delivery
		return
	}
	if status != 0 {
		if status == EAI_NODATA || status == EAI_NONAME {
			r.fam[idx] = res == nil ? .No_Data : .Failed
		} else {
			r.fam[idx] = .Failed
		}
		return
	}
	if res == nil {
		r.fam[idx] = .Failed // success without a list is not a completion
		return
	}
	seen := 0
	for ai := res; ai != nil; ai = ai.next {
		seen += 1
		if seen > MAX_ANSWER_RECORDS {
			r.bad = true
			r.fam[idx] = .Failed
			return
		}
		absorb(r, idx, ai)
	}
	r.fam[idx] = .Failed if r.bad || r.staged[idx] == 0 else .Done
}

// Native callback. Owns the real list: it is classified and then released
// exactly once on every path, including bad results.
@(private)
gai_callback :: proc "c" (status: i32, res: ^Addrinfo, ctx: rawptr) {
	rc := (^Resolver_Ctx)(ctx)
	classify_delivery(&rc.st.native.res, rc.idx, status, res)
	if res != nil { c_freeaddrinfo(res) }
}

// Cancels every operation that has no delivery. Idempotent.
@(private)
resolver_cancel :: proc(st: ^State) {
	r := &st.native.res
	for i in 0 ..< 2 {
		if r.live[i] {
			r.live[i] = false
			if r.cancel_fn != nil {
				r.cancel_fn(r.port[i])
			} else {
				gai_cancel(r.port[i])
			}
		}
		if r.fam[i] == .Pending { r.fam[i] = .Failed }
	}
}

// Decides the final snapshot. Both families must be complete, nothing bad, and
// the total under the bound before dedup. Stop checks come before the effect.
// Both families with explicit no-data return zero for the empty-answer decision.
@(private)
resolver_finish :: proc(st: ^State) -> (n: int, op: Op) {
	r := &st.native.res
	for i in 0 ..< 2 {
		if r.fam[i] != .Done && r.fam[i] != .No_Data { r.bad = true }
	}
	if r.bad || r.staged[0] + r.staged[1] > MAX_ANSWER_RECORDS {
		resolver_cancel(st)
		return 0, .Failed
	}
	if op = check(st); op != .Ok {
		resolver_cancel(st)
		return 0, op
	}
	for i in 0 ..< r.staged[0] {
		st.answers[n] = r.stage[0][i]
		n += 1
	}
	for i in 0 ..< r.staged[1] {
		st.answers[n] = r.stage[1][i]
		n += 1
	}
	return n, .Ok
}

// Runs both family lookups to a final snapshot in st.answers. The name is made
// absolute.
@(private)
native_resolve :: proc(st: ^State, host: string) -> (n: int, op: Op) {
	r := &st.native.res
	node: [128]u8
	if len(host) == 0 || len(host) > 100 { return 0, .Failed }
	copy(node[:], host)
	node[len(host)] = '.'

	hints := Addrinfo{socktype = SOCK_STREAM}
	for i in 0 ..< 2 {
		if op = check(st); op != .Ok {
			resolver_cancel(st)
			return 0, op
		}
		r.ctx[i] = Resolver_Ctx{st = st, idx = i}
		hints.family = AF_INET if i == 0 else AF_INET6
		r.fam[i] = .Pending
		r.live[i] = true
		if gai_start(&r.port[i], cstring(raw_data(node[:])), nil, &hints, gai_callback, &r.ctx[i]) != 0 {
			r.live[i] = false // no port exists for a failed start
			r.fam[i] = .Failed
			resolver_cancel(st)
			return 0, .Failed
		}
	}

	for {
		if op = check(st); op != .Ok {
			resolver_cancel(st)
			return 0, op
		}
		pending := 0
		for i in 0 ..< 2 {
			if r.fam[i] == .Pending { pending += 1 }
		}
		if pending == 0 { break }
		per := slice_ms(st) / u32(pending)
		for i in 0 ..< 2 {
			if r.fam[i] != .Pending { continue }
			if op = check(st); op != .Ok {
				resolver_cancel(st)
				return 0, op
			}
			rc := c_mach_msg(&r.buf[0], MACH_RCV_OPTIONS, 0, RECV_LIMIT, r.port[i], per, 0)
			switch {
			case rc == 0:
				// Dispatch may deliver and consume the port.
				if gai_handle_reply(&r.buf[0]) != 0 && r.fam[i] == .Pending {
					r.fam[i] = .Failed
				}
			case rc == MACH_RCV_TIMED_OUT:
			case:
				r.fam[i] = .Failed
			}
			// A failed family that never delivered still holds its port. The
			// final cancel below releases it. A delivered one is never cancelled.
			if r.fam[i] == .Failed { break }
		}
		if r.fam[0] == .Failed || r.fam[1] == .Failed { break }
	}
	return resolver_finish(st)
}
