#+build darwin
// The loopback listener of one sign-in: 127.0.0.1 only, a bounded number of
// connections and bytes, and closed as soon as one valid answer arrived.
package connector_google

import "core:mem"
import "core:net"
import "core:sys/posix"
import "core:time"

@(private)
CALLBACK_SUPPORTED :: true

@(private)
MAX_CONNECTIONS :: 16
@(private)
MAX_HEAD :: 16 * 1024
@(private)
MAX_BAD_ANSWERS :: 32

@(private)
ANSWER_PAGE :: `<!doctype html><meta charset="utf-8"><title>noko</title><p>noko received the answer. Return to the terminal for the result.</p><script>history.replaceState(null,"","/")</script>`

@(private)
ANSWER_HEAD ::
	"HTTP/1.1 200 OK\r\n" +
	"Content-Type: text/html; charset=utf-8\r\n" +
	"Connection: close\r\n" +
	"Cache-Control: no-store\r\n" +
	"Referrer-Policy: no-referrer\r\n" +
	"Content-Security-Policy: default-src 'none'; script-src 'sha256-4yQlCA6sut83myo/n+J0YG9sdFWm5qA32W2S+0f011U='\r\n"

@(private)
Connection :: struct {
	fd:    i32,
	order: u64,
	head:  []u8, // MAX_HEAD bytes, zeroed before release
	n:     int,
}

@(private)
Listener :: struct {
	fd:    i32,
	open:  bool,
	order: u64,
	conns: [MAX_CONNECTIONS]Connection,
	bad:   int,
}

@(private)
set_descriptor :: proc(fd: i32) -> bool {
	if posix.fcntl(posix.FD(fd), .SETFD, i32(posix.FD_CLOEXEC)) == -1 {return false}
	return net.set_blocking(net.TCP_Socket(fd), false) == nil
}

// port 0 selects a free port. Returns the bound port.
@(private)
listener_open :: proc(l: ^Listener, port: u16) -> (bound: u16, ok: bool) {
	l^ = {fd = -1}
	for &c in l.conns {c.fd = -1}
	socket, err := net.listen_tcp({address = net.IP4_Loopback, port = int(port)}, 64)
	if err != nil {return 0, false}
	l.fd, l.open = i32(socket), true
	endpoint, berr := net.bound_endpoint(socket)
	if berr != nil || !set_descriptor(l.fd) {
		listener_close(l)
		return 0, false
	}
	return u16(endpoint.port), true
}

@(private)
connection_close :: proc(c: ^Connection) {
	if c.fd >= 0 {posix.close(posix.FD(c.fd))}
	if c.head != nil {
		mem.zero_explicit(raw_data(c.head), len(c.head))
		delete(c.head)
	}
	c^ = {fd = -1}
}

@(private)
listener_close :: proc(l: ^Listener) {
	if !l.open {return}
	for &c in l.conns {connection_close(&c)}
	posix.close(posix.FD(l.fd))
	l.fd, l.open = -1, false
}

// Writes all of data, waiting at most one second for the peer to take it.
@(private)
send_bounded :: proc(fd: i32, data: string) {
	sent := 0
	start := time.tick_now()
	for sent < len(data) && time.tick_since(start) < time.Second {
		left: int = len(data) - sent
		n := posix.send(posix.FD(fd), raw_data(data[sent:]), uint(left), {.NOSIGNAL})
		if n > 0 {
			sent += int(n)
			continue
		}
		e := posix.errno()
		if e != .EAGAIN && e != .EINTR {return}
		p := [1]posix.pollfd{{fd = posix.FD(fd), events = {.OUT}}}
		posix.poll(raw_data(p[:]), 1, 50)
	}
}

@(private)
answer_page :: proc(fd: i32) {
	length: [16]u8
	at := len(length)
	for n := len(ANSWER_PAGE); n > 0; n /= 10 {
		at -= 1
		length[at] = u8('0' + n % 10)
	}
	send_bounded(fd, ANSWER_HEAD)
	send_bounded(fd, "Content-Length: ")
	send_bounded(fd, string(length[at:]))
	send_bounded(fd, "\r\n\r\n")
	send_bounded(fd, ANSWER_PAGE)
}

@(private)
answer_status :: proc(fd: i32, line: string) {
	send_bounded(fd, "HTTP/1.1 ")
	send_bounded(fd, line)
	send_bounded(fd, "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
}

// A full set replaces its oldest connection.
@(private)
listener_accept :: proc(l: ^Listener) {
	for {
		socket, _, err := net.accept_tcp(net.TCP_Socket(l.fd))
		if err != nil {return}
		fd := i32(socket)
		slot := &l.conns[0]
		for &c in l.conns {
			if c.fd < 0 {
				slot = &c
				break
			}
			if c.order < slot.order {slot = &c}
		}
		connection_close(slot)
		head, merr := make([]u8, MAX_HEAD)
		if merr != nil || !set_descriptor(fd) {
			delete(head)
			posix.close(posix.FD(fd))
			continue
		}
		l.order += 1
		slot^ = {fd = fd, order = l.order, head = head}
	}
}

@(private)
Heard :: enum u8 {
	Nothing,
	Code,
	Refused,
	Too_Many,
}

// Waits up to wait for one valid answer. take receives the value while the
// head still holds it; false from take means out of memory.
@(private)
listener_step :: proc(l: ^Listener, wait: time.Duration, path, state: string, ctx: rawptr, take: proc(ctx: rawptr, kind: Callback_Kind, value: string)) -> Heard {
	if !l.open {return .Nothing}
	polled: [MAX_CONNECTIONS + 1]posix.pollfd
	owners: [MAX_CONNECTIONS + 1]int
	polled[0] = {fd = posix.FD(l.fd), events = {.IN}}
	n := 1
	for &c, i in l.conns {
		if c.fd < 0 {continue}
		polled[n] = {fd = posix.FD(c.fd), events = {.IN}}
		owners[n] = i
		n += 1
	}
	ms := i32(max(wait, 0) / time.Millisecond)
	if posix.poll(raw_data(polled[:]), posix.nfds_t(n), ms) <= 0 {return .Nothing}
	for k in 1 ..< n {
		if polled[k].revents == {} {continue}
		c := &l.conns[owners[k]]
		room: int = MAX_HEAD - c.n
		got := posix.recv(posix.FD(c.fd), raw_data(c.head[c.n:]), uint(room), {})
		if got <= 0 {
			if got < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {continue}
			connection_close(c)
			continue
		}
		c.n += int(got)
		complete := false
		for i in max(c.n - int(got) - 3, 0) ..= c.n - 4 {
			if string(c.head[i:i + 4]) == "\r\n\r\n" {
				complete = true
				break
			}
		}
		answer := Callback{kind = .Invalid}
		if complete {
			answer = callback_parse(c.head[:c.n], path, state)
		} else if c.n < MAX_HEAD {
			continue
		}
		switch answer.kind {
		case .Not_Ours:
			answer_status(c.fd, "404 Not Found")
			connection_close(c)
		case .Invalid:
			answer_status(c.fd, "400 Bad Request")
			connection_close(c)
			l.bad += 1
			if l.bad >= MAX_BAD_ANSWERS {
				listener_close(l)
				return .Too_Many
			}
		case .Code, .Refused:
			take(ctx, answer.kind, answer.value)
			answer_page(c.fd)
			heard: Heard = answer.kind == .Code ? .Code : .Refused
			listener_close(l)
			return heard
		}
	}
	if polled[0].revents != {} {listener_accept(l)}
	return .Nothing
}
