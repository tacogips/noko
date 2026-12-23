#+build darwin
package webhost

// The one authenticated probe. It dials only the literal loopback address with
// the recorded port, sends one POST and prints nothing it has not validated.
// There is no DNS, proxy, redirect, retry or endpoint override.

import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import wg "../webgraphql"

@(private)
PROBE_REQUEST_MAX :: 512
@(private)
AF_INET_DARWIN :: 2

// The Darwin sockaddr_in layout.
@(private)
Loopback_Address :: struct {
	length, family: u8,
	port:           u16be,
	address:        [4]u8,
	zero:           [8]u8,
}

// Connect within what is left of PROBE_LIMIT. A connection that failed after
// the wait is reported by the first send.
@(private)
dial_loopback :: proc(port: u16, started: time.Tick) -> (socket: net.TCP_Socket, err: Probe_Error) {
	fd := i32(posix.socket(.INET, .STREAM, posix.Protocol(0)))
	if fd < 0 {return {}, .Refused}
	socket = net.TCP_Socket(fd)
	ready := false
	defer if !ready {close_fd(fd)}
	if net.set_blocking(socket, false) != nil {return {}, .Refused}
	address := Loopback_Address{length = size_of(Loopback_Address), family = AF_INET_DARWIN, port = u16be(port), address = {127, 0, 0, 1}}
	if posix.connect(posix.FD(fd), (^posix.sockaddr)(&address), posix.socklen_t(size_of(address))) != .OK {
		if posix.errno() != .EINPROGRESS && posix.errno() != .EINTR {return {}, .Refused}
		for {
			left := PROBE_LIMIT - time.tick_since(started)
			if left <= 0 {return {}, .Timeout}
			fds := [1]posix.pollfd{{fd = posix.FD(fd), events = {.OUT}}}
			found := posix.poll(raw_data(fds[:]), 1, i32(left / time.Millisecond) + 1)
			if found < 0 && posix.errno() == .EINTR {continue}
			if found < 0 {return {}, .Refused}
			if found == 0 {return {}, .Timeout}
			break
		}
	}
	if net.set_blocking(socket, true) != nil {return {}, .Refused}
	ready = true
	return socket, .None
}

@(private)
graphql_request :: proc(buf: []u8, port: u16, token: string) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, "POST " + lw.GRAPHQL_TARGET + " HTTP/1.1\r\nHost: " + lw.LOOPBACK_HOST + ":")
	strings.write_int(&b, int(port))
	strings.write_string(&b, "\r\nAuthorization: Bearer ")
	strings.write_string(&b, token)
	strings.write_string(&b, "\r\nContent-Type: application/json\r\nContent-Length: ")
	strings.write_int(&b, len(wg.PROBE_REQUEST))
	strings.write_string(&b, "\r\nConnection: close\r\n\r\n" + wg.PROBE_REQUEST)
	return strings.to_string(b)
}

// Read one private record, send one request and accept only the exact reply.
@(private)
graphql_probe :: proc(home: string, allocator: mem.Allocator) -> (body: []u8, status: int, err: Probe_Error) {
	storage, alloc_err := make([]u8, PROBE_BODY_MAX, allocator)
	if alloc_err != nil || storage == nil {return nil, 0, .Out_Of_Memory}
	record: [lw.RECORD_MAX + 1]u8
	request_buf: [PROBE_REQUEST_MAX]u8
	defer {
		mem.zero_explicit(raw_data(storage), len(storage))
		delete(storage, allocator)
		mem.zero_explicit(raw_data(record[:]), len(record))
		mem.zero_explicit(raw_data(request_buf[:]), len(request_buf))
	}
	state := open_state_dir(home, false)
	if state < 0 {return nil, 0, .State}
	defer close_fd(state)
	n, found := read_private(state, STATE_NAME, record[:])
	if found != .Safe {return nil, 0, .State}
	port, token, parsed := lw.parse_probe_record(record[:n])
	attempt: lw.Graphql_Attempt
	if !lw.graphql_send(&attempt, parsed) {return nil, 0, .State}

	started := time.tick_now()
	socket, dial_err := dial_loopback(port, started)
	if dial_err != .None {return nil, 0, dial_err}
	defer net.close(socket)
	request := graphql_request(request_buf[:], port, token)
	size, code, exchange_err := exchange(socket, request, storage, true, started)
	if exchange_err != .None {return nil, code, exchange_err}
	reply := string(storage[:size])
	if !lw.graphql_reply(&attempt, wg.probe_valid(reply, port) && !strings.contains(reply, token)) {
		return nil, code, .Invalid_Response
	}
	result, copy_err := make([]u8, size, allocator)
	if copy_err != nil {return nil, code, .Out_Of_Memory}
	copy(result, storage[:size])
	return result, code, .None
}
