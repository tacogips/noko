package serviceclient

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lw "../localweb"

@(private)
no_sigpipe :: proc(fd: posix.FD) -> bool {
	// Darwin sys/socket.h, SO_NOSIGPIPE.
	on: i32 = 1
	return posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC) == 0 &&
	       posix.setsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &on, size_of(on)) == .OK
}

@(private)
Account_Route :: enum {Status, Start, Poll, Cancel, Options, Finish, Logout}

@(private)
account_path :: proc(route: Account_Route) -> string {
	switch route {
	case .Status: return "/api/v1/auth/status"
	case .Start: return "/api/v1/auth/device/start"
	case .Poll: return "/api/v1/auth/device/poll"
	case .Cancel: return "/api/v1/auth/device/cancel"
	case .Options: return "/api/v1/auth/login/options"
	case .Finish: return "/api/v1/auth/login/finish"
	case .Logout: return "/api/v1/auth/logout"
	}
	return ""
}

@(private)
Account_Reply :: struct {
	status: int,
	body, cookie: string, // borrowed until the next exchange
	cookies: int,
	attempted: bool,
}

@(private)
account_header :: proc(buf: []u8, route: Account_Route, port: u16, origin, token: string, body_n: int) -> (int, bool) {
	post := route != .Status
	account := route == .Options || route == .Finish || route == .Logout
	wants_token := route == .Logout || (route == .Status && token != "")
	if (account && !canonical_origin(origin)) || (!account && origin != "") ||
	   (wants_token && !token_valid(token)) || (!wants_token && token != "") ||
	   (post && (body_n < 2 || body_n > lw.AUTH_BODY_MAX)) || (!post && body_n != 0) {return 0, false}
	port_buf, size_buf: [20]u8
	p := strings.builder_from_bytes(port_buf[:])
	size := strings.builder_from_bytes(size_buf[:])
	strings.write_uint(&p, uint(port))
	strings.write_int(&size, body_n)
	parts := [?]string {
		"POST " if post else "GET ", account_path(route), " HTTP/1.1\r\nHost: 127.0.0.1:", strings.to_string(p),
		"\r\nOrigin: " if account else "", origin,
		"\r\nCookie: noko_session=" if wants_token else "", token,
		"\r\nContent-Type: application/json\r\nContent-Length: " if post else "",
		strings.to_string(size) if post else "", "\r\nConnection: close\r\n\r\n",
	}
	n := 0
	for part in parts {
		if len(part) > len(buf) - n {return 0, false}
		n += len(part)
	}
	if route != .Finish && body_n > len(buf) - n {return 0, false}
	n = 0
	for part in parts {n += copy(buf[n:], part)}
	return n, true
}

@(private)
account_cookies :: proc(head: string, reply: ^Account_Reply) {
	fields := head
	_, _ = strings.split_iterator(&fields, "\r\n")
	for len(fields) != 0 {
		field, _ := strings.split_iterator(&fields, "\r\n")
		colon := strings.index(field, ":")
		if colon < 0 {return}
		if strings.equal_fold(field[:colon], "Set-Cookie") {
			reply.cookies += 1
			reply.cookie = strings.trim(field[colon+1:], " \t")
		}
	}
}

// The complete request must fit before connecting. Attribute the socket and
// refresh the profile ticket before the first write, then again after EOF.
@(private)
account_exchange :: proc(w: ^Wire, g: ^Read_Guard, route: Account_Route, origin, token, body: string, expires: time.Tick = {}) -> (Account_Reply, Error) {
	defer mem.zero_explicit(&w.request, size_of(w.request))
	mem.zero_explicit(&w.reply, size_of(w.reply))
	b := &g.ticket.binding
	n, fits := account_header(w.request[:], route, b.auth_port, origin, token, len(body))
	if !fits {return {}, .Usage}
	if route != .Finish {n += copy(w.request[n:], body)}
	deadline := time.tick_add(time.tick_now(), LIMIT)
	if expires != {} && time.tick_diff(expires, deadline) < 0 {deadline = expires}
	if !live_ok(g.live) || time.tick_diff(time.tick_now(), deadline) >= 0 {return {}, .Stale}
	fd := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if fd < 0 {return {}, .Unavailable}
	reply: Account_Reply
	err: Error = .Unavailable
	if no_sigpipe(fd) && connect_peer(fd, b.auth_port, b.auth, deadline, live = g.live) {
		err = guarded_write(fd, w.request[:n], deadline, b.auth, g, &reply.attempted)
		if err == .None && route == .Finish {
			err = guarded_write(fd, transmute([]u8)body, deadline, b.auth, g, &reply.attempted)
		}
		if err == .None {
			head_end: int
			after := g^
			if route == .Start || route == .Poll {after.live.cancelled = nil}
			reply.body, err = receive_response(fd, w, deadline, nil, &reply.status, &head_end, after.live)
			if err == .None && reply.status < 200 {err = .Denied}
			if err == .None {err = check_guard(&after, deadline)}
			if err == .None && time.tick_diff(time.tick_now(), deadline) >= 0 {err = .Unavailable}
			if err == .None {account_cookies(string(w.reply[:head_end]), &reply)}
		}
	}
	if posix.close(fd) != .OK {err = .Unavailable}
	if err != .None {return {attempted = reply.attempted}, err}
	return reply, .None
}
