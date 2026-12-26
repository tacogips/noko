#+build darwin
package webhost

// One-shot probes of the published listener. Direct HTTP/1.1 with no proxy and
// no redirects. The stored PID is never signalled. GET probes never send the
// probe token. The GraphQL probe in graphql_probe_darwin.odin sends it only to
// the recorded loopback port.

import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lw "../localweb"

Probe_Target :: enum u8 {
	Health,
	Overview,
	Graphql,
}

Probe_Error :: enum u8 {
	None,
	State, // missing, unsafe or invalid discovery state
	Out_Of_Memory,
	Refused,
	Timeout,
	Invalid_Response, // framing, truncation, size or encoding
	Status, // a non-2xx status
}

@(private)
PROBE_BODY_MAX :: 1024 * 1024
@(private)
PROBE_LIMIT :: 5 * time.Second

@(private)
read_port :: proc(home: string) -> (port: u16, ok: bool) {
	state := open_state_dir(home, false)
	if state < 0 {return 0, false}
	defer close_fd(state)
	buf: [lw.RECORD_MAX + 1]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	n, found := read_private(state, STATE_NAME, buf[:])
	if found != .Safe {return 0, false}
	return lw.parse_record(buf[:n])
}

when ODIN_TEST {
	// A test sees and shapes every write and read below the exchange, and runs
	// between a readiness and its call. No product build has these.
	@(private, thread_local)
	test_probe_write: proc(fd: i32, data: []u8) -> int
	@(private, thread_local)
	test_probe_read: proc(fd: i32, buf: []u8) -> int
	@(private, thread_local)
	test_probe_ready: proc(events: posix.Poll_Event)
}

@(private = "file")
probe_write :: proc(fd: i32, data: []u8) -> int {
	when ODIN_TEST {if test_probe_write != nil {return test_probe_write(fd, data)}}
	return int(posix.send(posix.FD(fd), raw_data(data), uint(len(data)), {.NOSIGNAL}))
}

@(private = "file")
probe_read :: proc(fd: i32, buf: []u8) -> int {
	when ODIN_TEST {if test_probe_read != nil {return test_probe_read(fd, buf)}}
	return int(posix.recv(posix.FD(fd), raw_data(buf), uint(len(buf)), {}))
}

// The limit itself counts as past.
@(private = "file")
expired :: proc(started: time.Tick) -> bool {
	return time.tick_diff(started, deadline_now()) >= PROBE_LIMIT
}

// Waits until the descriptor is ready or PROBE_LIMIT from started has passed.
@(private = "file")
wait_ready :: proc(fd: i32, events: posix.Poll_Event, started: time.Tick) -> Probe_Error {
	for {
		left := PROBE_LIMIT - time.tick_diff(started, deadline_now())
		if left <= 0 {return .Timeout}
		fds := [1]posix.pollfd{{fd = posix.FD(fd), events = events}}
		ready := posix.poll(raw_data(fds[:]), 1, i32(left / time.Millisecond) + 1)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return .Invalid_Response
		}
		if ready == 0 {return .Timeout}
		when ODIN_TEST {if test_probe_ready != nil {test_probe_ready(events)}}
		// Readiness says nothing about time: it may come at or past the limit.
		return .Timeout if expired(started) else .None
	}
}

// Writes all of data to a nonblocking socket before the deadline. A short write
// resumes at its suffix, so no byte goes twice. .Refused means that nothing was
// written. A later failure is .Invalid_Response: the peer may hold a part.
@(private)
send_within :: proc(fd: i32, data: []u8, started: time.Tick) -> Probe_Error {
	done := 0
	for done < len(data) {
		failed := Probe_Error.Refused if done == 0 else .Invalid_Response
		if waited := wait_ready(fd, {.OUT}, started); waited != .None {
			return waited if waited == .Timeout else failed
		}
		sent := probe_write(fd, data[done:])
		if sent > 0 {
			done += sent
			continue
		}
		if sent == 0 {return failed}
		if code := posix.errno(); code != .EINTR && code != .EAGAIN {return failed}
	}
	return .None
}

// Receive once before the deadline. n == 0 is an orderly end of stream.
@(private)
receive :: proc(socket: net.TCP_Socket, buf: []u8, started: time.Tick) -> (n: int, err: Probe_Error) {
	for {
		if waited := wait_ready(i32(socket), {.IN}, started); waited != .None {return 0, waited}
		got := probe_read(i32(socket), buf)
		if got >= 0 {
			// Bytes or an end of stream that come late do not count.
			if expired(started) {return 0, .Timeout}
			return got, .None
		}
		if code := posix.errno(); code != .EINTR && code != .EAGAIN {return 0, .Invalid_Response}
	}
}

// Only an orderly end of stream, before the deadline, ends a pending reply.
@(private = "file")
stream_ended :: proc(socket: net.TCP_Socket, started: time.Tick) -> Probe_Error {
	more: [1]u8
	n, err := receive(socket, more[:], started)
	if err != .None {return err}
	return .None if n == 0 else .Invalid_Response
}

// Exactly one JSON content type.
@(private)
json_reply :: proc(head: ^Head) -> bool {
	seen := false
	for h in head.headers[:head.count] {
		if !lw.eq_fold(h.name, "content-type") {continue}
		if seen || !lw.eq_fold(h.value, "application/json") {return false}
		seen = true
	}
	return seen
}

// Fill body with the complete decoded response body and return its length.
// strict demands status 200, one JSON content type, explicit framing without
// surplus, and one deadline counted from since for request, head and body
// together. pending also admits status 202 under the same demands, and then the
// peer must end the stream right after the framed body.
@(private)
exchange :: proc(socket: net.TCP_Socket, request: string, body: []u8, strict := false, since := time.Tick{}, pending := false) -> (size: int, status: int, err: Probe_Error) {
	started := since if strict else deadline_now()
	if !set_nonblocking(i32(socket)) {return 0, 0, .Refused}
	if sent := send_within(i32(socket), transmute([]u8)request, started); sent != .None {
		return 0, 0, sent
	}
	buf: [lw.HEADER_MAX]u8
	used := 0
	end := -1
	for end < 0 {
		if used == len(buf) {return 0, 0, .Invalid_Response}
		n, receive_err := receive(socket, buf[used:], started)
		if receive_err != .None {return 0, 0, receive_err}
		if n == 0 {return 0, 0, .Invalid_Response}
		used += n
		end = head_end(buf[:used])
	}
	head: Head
	if parse_head(string(buf[:end]), true, &head) != .None {return 0, 0, .Invalid_Response}
	status = head.status
	if status < 200 || status > 299 {return 0, status, .Status}
	if head.has_length && head.length > u64(len(body)) {return 0, status, .Invalid_Response}
	admitted := status == 200 || (pending && status == 202)
	if strict && (!admitted || !(head.has_length || head.chunked) || !json_reply(&head)) {
		return 0, status, .Invalid_Response
	}

	body_started := started if strict else deadline_now()
	// A command is not acknowledged while bytes may still follow its reply.
	accepted := strict && status == 202
	chunk: Chunked
	total := 0
	piece := buf[end:used]
	incoming: [16 * 1024]u8
	for {
		if head.chunked {
			switch chunk_feed(&chunk, piece, u64(len(body)), body) {
			case .More:
			case .Done:
				if strict && chunk.surplus {return 0, status, .Invalid_Response}
				if accepted {
					if ended := stream_ended(socket, body_started); ended != .None {return 0, status, ended}
				}
				return int(chunk.total), status, .None
			case .Invalid, .Too_Large: return 0, status, .Invalid_Response
			}
		} else {
			if !lw.append_fits(u64(total), u64(len(piece)), u64(len(body))) {return 0, status, .Invalid_Response}
			total += copy(body[total:], piece)
			if strict && u64(total) > head.length {return 0, status, .Invalid_Response}
			if head.has_length && u64(total) >= head.length {
				if accepted {
					if ended := stream_ended(socket, body_started); ended != .None {return 0, status, ended}
				}
				return int(head.length), status, .None
			}
		}
		n, receive_err := receive(socket, incoming[:], body_started)
		if receive_err != .None {return 0, status, receive_err}
		if n == 0 {
			// Only a close-delimited body may end at end of stream.
			if head.chunked || head.has_length {return 0, status, .Invalid_Response}
			return total, status, .None
		}
		piece = incoming[:n]
	}
}

// Read the published record anew, issue one request and return the complete
// accepted UTF-8 body. The caller owns body through allocator. status is set for
// a non-2xx reply and no error body is returned.
probe :: proc(home: string, target: Probe_Target, allocator := context.allocator) -> (body: []u8, status: int, err: Probe_Error) {
	if target == .Graphql {return graphql_probe(home, allocator)}
	storage, alloc_err := make([]u8, PROBE_BODY_MAX, allocator)
	if alloc_err != nil || storage == nil {return nil, 0, .Out_Of_Memory}
	defer delete(storage, allocator)
	port, found := read_port(home)
	if !found {return nil, 0, .State}
	socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = int(port)})
	if dial_err != nil {return nil, 0, .Refused}
	defer net.close(socket)

	request_buf: [128]u8
	request := probe_request(request_buf[:], target, port)
	size, code, exchange_err := exchange(socket, request, storage)
	if exchange_err != .None {return nil, code, exchange_err}
	if !lw.valid_utf8(string(storage[:size])) {return nil, code, .Invalid_Response}
	result, copy_err := make([]u8, size, allocator)
	if copy_err != nil {return nil, code, .Out_Of_Memory}
	copy(result, storage[:size])
	return result, code, .None
}

@(private)
probe_request :: proc(buf: []u8, target: Probe_Target, port: u16) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, "GET ")
	strings.write_string(&b, "/healthz" if target == .Health else "/overview")
	strings.write_string(&b, " HTTP/1.1\r\nHost: 127.0.0.1:")
	strings.write_int(&b, int(port))
	strings.write_string(&b, "\r\nConnection: close\r\n\r\n")
	return strings.to_string(b)
}
