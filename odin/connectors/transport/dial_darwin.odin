#+build darwin
// The dialer given to the pinned client: resolve, check every address, connect
// to a checked address (never to a name) and hand the socket to the client's
// own guard and TLS wrapper with the original host name.
package connector_transport

import "core:c"
import "core:net"
import "core:sys/posix"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
SUPPORTED :: true
@(private)
MAX_TRIES :: 4
@(private)
SO_NOSIGPIPE :: 0x1022

@(private)
dialer_for :: proc(ctx: ^Hop_Ctx) -> http.Dialer {
	return {user = ctx, dial = dial}
}

@(private)
stopped :: proc(user: rawptr) -> bool {
	return hop_clock(user) == max(i64)
}

@(private)
refuse :: proc(ctx: ^Hop_Ctx, code: Code, e: http.Error) -> (http.Conn, http.Error, http.Phase) {
	ctx.refusal = code
	return {}, e, .Dial
}

@(private)
resolve :: proc(ctx: ^Hop_Ctx, host: string, l: ^Lookup, deadline: i64) -> Code {
	t := ctx.client.options.test
	if t != nil && t.resolve != nil {
		l.n = clamp(t.resolve(t.ctx, host, l.out[:]), 0, len(l.out))
	} else {
		Stop :: struct {
			ctx:      ^Hop_Ctx,
			deadline: i64,
		}
		stop := Stop{ctx, deadline}
		ok := native_resolve(l, host, proc(user: rawptr) -> bool {
			s := (^Stop)(user)
			return stopped(s.ctx) || now_ns() >= s.deadline
		}, &stop)
		if !ok {
			if stopped(ctx) || now_ns() >= deadline {return .Timeout}
			return .Resolution
		}
	}
	if l.n > MAX_ADDRESSES {return .Address_Refused}
	if l.n == 0 {return .Resolution}
	when MUTANT != "address_unchecked" {
		// The user typed the address of an endpoint client; private is normal there.
		for i in 0 ..< l.n {
			if ctx.client.options.endpoint == nil && !address_public(l.out[i]) {return .Address_Refused}
		}
	}
	return .None
}

// Bounded non-blocking connect; the returned socket is blocking, close-on-exec
// and does not raise SIGPIPE, and its peer is the address asked for.
@(private)
connect_to :: proc(ctx: ^Hop_Ctx, a: Address, port: u16, deadline: i64) -> (net.TCP_Socket, http.Error) {
	sa: posix.sockaddr_storage
	family: net.Address_Family
	if a.v6 {
		family = .IP6
		(^posix.sockaddr_in6)(&sa)^ = {
			sin6_len    = size_of(posix.sockaddr_in6),
			sin6_family = .INET6,
			sin6_port   = u16be(port),
			sin6_addr   = transmute(posix.in6_addr)a.b,
		}
	} else {
		family = .IP4
		(^posix.sockaddr_in)(&sa)^ = {
			sin_len    = size_of(posix.sockaddr_in),
			sin_family = .INET,
			sin_port   = u16be(port),
			sin_addr   = transmute(posix.in_addr)[4]u8{a.b[0], a.b[1], a.b[2], a.b[3]},
		}
	}
	any_sock, cerr := net.create_socket(family, .TCP)
	if cerr != nil {return {}, .Connect}
	sock := any_sock.(net.TCP_Socket)
	ok := false
	defer if !ok {net.close(sock)}
	fd := posix.FD(sock)
	one: c.int = 1
	if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 ||
	   posix.setsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(SO_NOSIGPIPE), &one, size_of(one)) != .OK ||
	   net.set_blocking(sock, false) != nil {
		return {}, .Connect
	}
	if posix.connect(fd, (^posix.sockaddr)(&sa), posix.socklen_t(sa.ss_len)) != .OK {
		e := posix.errno()
		if e != .EINPROGRESS && e != .EINTR {return {}, .Connect}
		for {
			if stopped(ctx) || now_ns() >= deadline {return {}, .Timeout}
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			n := posix.poll(&pfd, 1, c.int(min(max((deadline - now_ns()) / i64(time.Millisecond), 1), 20)))
			if n < 0 && posix.errno() != .EINTR {return {}, .Connect}
			if n > 0 {break}
		}
		so_error: c.int
		length := posix.socklen_t(size_of(so_error))
		if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &so_error, &length) != .OK || so_error != 0 {
			return {}, .Connect
		}
	}
	if net.set_blocking(sock, true) != nil {return {}, .Connect}
	peer: posix.sockaddr_storage
	length := posix.socklen_t(size_of(peer))
	if posix.getpeername(fd, (^posix.sockaddr)(&peer), &length) != .OK || peer.ss_family != sa.ss_family {
		return {}, .Connect
	}
	if a.v6 {
		p := (^posix.sockaddr_in6)(&peer)
		if transmute([16]u8)p.sin6_addr != a.b || u16(p.sin6_port) != port {return {}, .Connect}
	} else {
		p := (^posix.sockaddr_in)(&peer)
		got := transmute([4]u8)p.sin_addr
		if got != ([4]u8{a.b[0], a.b[1], a.b[2], a.b[3]}) || u16(p.sin_port) != port {return {}, .Connect}
	}
	ok = true
	return sock, .None
}

@(private)
dial :: proc(user: rawptr, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	return dial_with_socket(user, t, l, nil)
}

// The optional socket borrow is valid until the returned connection closes.
@(private)
dial_with_socket :: proc(user: rawptr, t: ^http.Target, l: http.Limits,
                         out_socket: ^net.TCP_Socket) -> (http.Conn, http.Error, http.Phase) {
	ctx := (^Hop_Ctx)(user)
	if !admission_live(ctx.admission) {return refuse(ctx, .Cancelled, .Cancelled)}
	a, aok := authority_of(t.tls, t.host, t.port)
	if !aok {return refuse(ctx, .Invalid_Request, .Invalid_Input)}
	deadline := now_ns() + i64(l.connect)
	grant := grant_match(ctx.client, &a)
	test := ctx.client.options.test

	lookup, lerr := new(Lookup, ctx.client.allocator)
	if lerr != nil {return refuse(ctx, .Memory, .Allocation)}
	defer free(lookup, ctx.client.allocator)
	port := t.port
	switch {
	case grant != nil:
		lookup.out[0] = ipv4(grant.address[0], grant.address[1], grant.address[2], grant.address[3])
		lookup.n = 1
		port = grant.port
	case ctx.client.options.endpoint != nil && t.kind != .Dns:
		lookup.out[0] = literal_address(t)
		lookup.n = 1
	case !t.tls:
		return refuse(ctx, .Host_Refused, .Policy_Denied)
	case:
		if code := resolve(ctx, t.host, lookup, deadline); code != .None {
			return refuse(ctx, code, .Resolution)
		}
	}

	sock: net.TCP_Socket
	result := http.Error.Connect
	for i in 0 ..< min(lookup.n, MAX_TRIES) {
		if stopped(ctx) || now_ns() >= deadline {return {}, .Timeout, .Dial}
		address := lookup.out[i]
		if test != nil && test.dialed != nil {test.dialed(test.ctx, address, port)}
		when MUTANT == "address_unchecked" {
			// The seeded defect is observed above. This build never connects to an
			// address without a grant, so nothing leaves the machine.
			if grant == nil {return {}, .Connect, .Dial}
		}
		sock, result = connect_to(ctx, address, port, deadline)
		if result == .None {break}
	}
	if result != .None {return {}, result, .Dial}

	tcp, terr := new(http.Tcp_Conn, context.allocator)
	if terr != nil {
		net.close(sock)
		return {}, .Allocation, .Dial
	}
	tcp.sock = sock
	tcp.allocator = context.allocator
	budget := time.Duration(max(deadline - now_ns(), i64(time.Millisecond)))
	if !http.tcp_set_timeout(tcp, budget) || !http.guard_start(&tcp.guard, sock, deadline, {now = hop_clock, user = ctx}) {
		http.tcp_close(tcp)
		return {}, .Connect, .Dial
	}

	conn: http.Conn
	phase := http.Phase.Dial
	if t.tls {
		phase = .Handshake
		roots := test != nil ? test.roots : nil
		wrapped, werr := http.tls_wrap(tcp, t, roots, deadline) // closes the socket on failure
		if werr != .None {return {}, werr, .Handshake}
		conn = wrapped
	} else {
		conn = {
			user         = tcp,
			read         = http.tcp_read,
			write        = http.tcp_write,
			set_timeout  = http.tcp_set_timeout,
			set_deadline = http.tcp_set_deadline,
			close        = http.tcp_close,
			fired        = http.tcp_fired,
			now          = proc(user: rawptr) -> i64 {
				return hop_clock((^http.Tcp_Conn)(user).guard.clock.user)
			},
		}
	}
	// The head budget runs from here.
	conn.start = now_ns()
	conn.set_deadline(conn.user, conn.start.? + i64(l.request))
	if ctx.before_send.allowed != nil {conn = gate_first_write(ctx, conn)}
	if out_socket != nil {out_socket^ = sock}
	return conn, .None, phase
}
