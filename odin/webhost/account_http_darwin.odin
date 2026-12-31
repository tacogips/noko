#+build darwin
package webhost

import "core:mem"
import "core:net"
import "core:sys/posix"
import "core:time"
import lw "../localweb"

// Slice A has one serialized HTTP request slot and separate private control
// slots. The connection and staged bytes have the same owner as the guard.
@(private)
Account_Wire :: struct {
	socket: net.TCP_Socket,
	open, loopback, head_only, document, chunked: bool,
	phase: Phase,
	started, staged: time.Tick,
	used, length, sent: int,
	chunk: Chunked,
	head: [lw.HEADER_MAX]u8,
	out: [BROWSER_FRAME_MAX]u8,
}

@(private)
account_wire_close :: proc(wire: ^Account_Wire) -> bool {
	ok := !wire.open || account_close_fd(i32(wire.socket))
	mem.zero_explicit(rawptr(wire), size_of(Account_Wire))
	return ok
}

@(private)
account_accept :: proc(host: ^Account_Host, listener: net.TCP_Socket, wire: ^Account_Wire) -> (backoff, fatal: bool) {
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}
	if account_observe_cut(host, .poll, lock) != .current {return true, false}
	client, source, err := net.accept_tcp(listener)
	if err != nil {
		#partial switch posix.errno() {
		case .EMFILE, .ENFILE, .ENOBUFS, .ENOMEM: return true, false
		case .EAGAIN, .EINTR, .ECONNABORTED, .ECONNRESET: return false, false
		}
		return false, true
	}
	if net.set_blocking(client, false) != nil {return false, !account_close_fd(i32(client))}
	address, ipv4 := source.address.(net.IP4_Address)
	wire.socket, wire.open = client, true
	wire.loopback = ipv4 && address[0] == 127
	wire.started = deadline_now()
	return false, false
}

@(private)
account_serve_loop :: proc(host: ^Account_Host, listener: net.TCP_Socket) -> Serve_Error {
	wire: Account_Wire
	result := Serve_Error.None
	paused := false
	pause_started: time.Tick
	for host.guard.phase == .live && !serve_stopping() {
		fds: [1 + CONTROL_SLOTS + 1]posix.pollfd
		if wire.open {
			fds[0] = {fd = posix.FD(wire.socket), events = {.OUT} if wire.phase == .Reply else {.IN}}
		} else {
			if paused && time.tick_since(pause_started) >= BACKOFF {paused = false}
			fds[0] = {fd = -1 if paused else posix.FD(listener), events = {.IN}}
		}
		count := 1 + control_poll_set(&host.control, fds[1:])
		ready := posix.poll(raw_data(fds[:]), auto_cast count, 50)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			result = .Listener
			break
		}
		lock := account_try_lock(host)
		_ = account_observe_cut(host, .poll, lock)
		if lock == .checked {account_unlock(host)}
		if host.guard.phase != .live {break}
		control_service(&host.control, fds[1:count], host)
		if host.guard.phase != .live {break}
		if wire.open {
			if account_advance(host, &wire, fds[0].revents != {}) && !account_wire_close(&wire) {
				result = .Cleanup
				break
			}
		} else if fds[0].revents != {} {
			backoff, fatal := account_accept(host, listener, &wire)
			if fatal {
				result = .Listener
				break
			}
			if backoff {
				paused = true
				pause_started = time.tick_now()
			}
		}
	}
	_ = lw.account_stop(&host.guard)
	if !account_wire_close(&wire) && result == .None {result = .Cleanup}
	return result
}

@(private)
account_head_error :: proc(result: lw.Account_Result) -> lw.Reply {
	#partial switch result {
	case .invalid_head: return gate_reply(400, `{"error":"invalid_request"}`)
	case .too_many_headers: return gate_reply(431, `{"error":"headers_too_large"}`)
	case .invalid_host: return refusal_reply(.Invalid_Host)
	case .invalid_path: return refusal_reply(.Invalid_Path)
	case .invalid_origin: return refusal_reply(.Invalid_Origin)
	case .invalid_csrf: return refusal_reply(.Invalid_Csrf)
	case .invalid_profile: return refusal_reply(.Invalid_Profile)
	case .invalid_bearer: return refusal_reply(.Invalid_Bearer)
	case .media_type: return refusal_reply(.Media_Type)
	case .body_too_large: return refusal_reply(.Body_Too_Large)
	case .method_not_allowed: return refusal_reply(.Method_Not_Allowed)
	case .route_refused: return refusal_reply(.Not_Found)
	}
	return gate_reply(503, UNAVAILABLE)
}

@(private)
account_read_expired :: proc(wire: ^Account_Wire) -> bool {
	return lw.read_expired(i64(time.tick_diff(wire.started, deadline_now()) / time.Millisecond))
}

// Error replies have no successful slot. They still need fresh host authority
// under the lock at the write itself. A partial error is dropped.
@(private)
account_error_reply :: proc(host: ^Account_Host, wire: ^Account_Wire, reply: lw.Reply) {
	if account_observe_cut(host, .poll, .checked) != .current {return}
	buffer: [1536]u8
	response := render_response(buffer[:], reply, wire.head_only)
	if send_reply_bytes(wire.socket, transmute([]u8)response) == len(response) {finish_send(wire.socket)}
}

// Exactly one interim write can be attempted, under the live frame cut.
// Short writes or an interrupted syscall abandon the request.
@(private)
account_continue :: proc(host: ^Account_Host, wire: ^Account_Wire, head: ^Head) -> bool {
	for h in head.headers[:head.count] {
		if !lw.eq_fold(h.name, "expect") || !lw.eq_fold(h.value, "100-continue") {continue}
		if account_observe_cut(host, .frame_lock, .checked) != .current {return false}
		if account_read_expired(wire) {
			_ = lw.account_frame(&host.guard, .timeout)
			account_error_reply(host, wire, gate_reply(408, `{"error":"read_timeout"}`))
			return false
		}
		interim := "HTTP/1.1 100 Continue\r\n\r\n"
		if send_reply_bytes(wire.socket, transmute([]u8)interim) != len(interim) {
			_ = lw.account_frame(&host.guard, .interrupted)
			return false
		}
		break
	}
	return true
}

// Both modes use parse_head. This branch owns every outcome of that parser
// for account mode. It cannot call the ordinary admission or dispatch code.
@(private)
account_admit_head :: proc(host: ^Account_Host, wire: ^Account_Wire, end: int, forced: lw.Account_Head_Status) -> bool {
	head: Head
	status := forced
	if forced == .parsed {
		switch parse_head(string(wire.head[:end]), false, &head) {
		case .None:
		case .Invalid: status = .invalid_head
		case .Too_Many: status = .too_many_headers
		}
	}
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}
	if account_observe_cut(host, .route_lock, lock) != .current {return true}
	if account_read_expired(wire) {
		account_error_reply(host, wire, gate_reply(408, `{"error":"read_timeout"}`))
		return true
	}
	wire.head_only = status == .parsed && head.method == "HEAD"
	scratch: [lw.HEADER_MAX]u8
	result := lw.account_route(&host.guard, {
		status = status, method = head.method, target = head.target, headers = head.headers[:head.count],
		announced = head.length, peer_loopback = wire.loopback,
	}, host.document.body != "", scratch[:])
	if result == .selected_health || result == .selected_numeric_document {
		wire.document = result == .selected_numeric_document
		wire.chunked, wire.phase = head.chunked, .Body
		if head.chunked && wire.used == end && !account_continue(host, wire, &head) {return true}
		return account_feed_frame(host, wire, wire.head[end:wire.used])
	}
	if result != .disabled && result != .authority_lost {
		account_error_reply(host, wire, account_head_error(result))
	}
	return true
}

// Invoked under the lock. Retains only the chunk parser's bounded framing
// state. Neither public route accepts any entity bytes.
@(private)
account_feed_frame :: proc(host: ^Account_Host, wire: ^Account_Wire, data: []u8) -> bool {
	if account_observe_cut(host, .frame_lock, .checked) != .current {return true}
	if account_read_expired(wire) {return account_finish_frame(host, wire, .timeout)}
	if wire.chunked {
		switch chunk_feed(&wire.chunk, data, 0, nil) {
		case .More: return false
		case .Done: return account_finish_frame(host, wire, .surplus if wire.chunk.surplus else .complete_empty_chunked)
		case .Invalid: return account_finish_frame(host, wire, .invalid_frame)
		case .Too_Large: return account_finish_frame(host, wire, .body_too_large)
		}
	}
	return account_finish_frame(host, wire, .surplus if len(data) != 0 else .complete_zero)
}

@(private)
account_finish_frame :: proc(host: ^Account_Host, wire: ^Account_Wire, frame: lw.Account_Frame) -> bool {
	if serve_stopping() {
		_ = lw.account_stop(&host.guard)
		return true
	}
	result := lw.account_frame(&host.guard, frame)
	#partial switch result {
	case .queued:
		ok := true
		if wire.document {
			wire.length, ok = encode_browser(wire.out[:], host.document)
		} else {
			wire.length = len(render_response(wire.out[:], lw.reply_for(.Health, .Unreadable), false))
		}
		if !ok {
			_ = lw.account_send(&host.guard, .send_error)
			account_error_reply(host, wire, gate_reply(503, UNAVAILABLE))
			return true
		}
		wire.phase, wire.staged = .Reply, deadline_now()
		return false
	case .invalid_frame, .surplus: account_error_reply(host, wire, gate_reply(400, INVALID_BODY))
	case .body_too_large: account_error_reply(host, wire, refusal_reply(.Body_Too_Large))
	case .timeout: account_error_reply(host, wire, gate_reply(408, `{"error":"read_timeout"}`))
	}
	return true
}

// Each syscall gets a fresh lock and permission, even after a short write,
// EAGAIN or EINTR. Publish a guard transition only for a completed attempt.
@(private)
account_flush :: proc(host: ^Account_Host, wire: ^Account_Wire) -> bool {
	lock := account_try_lock(host)
	defer if lock == .checked {account_unlock(host)}
	if account_observe_cut(host, .send_lock, lock) != .current {return true}
	if time.tick_diff(wire.staged, deadline_now()) >= STAGED_SEND_LIMIT {
		_ = lw.account_send(&host.guard, .timeout)
		return true
	}
	permission := lw.account_send_permission(host.guard)
	required := lw.Account_Effect.numeric_document_bytes if wire.document else .health_bytes
	if permission != required || serve_stopping() {
		if serve_stopping() {_ = lw.account_stop(&host.guard)}
		else {_ = lw.account_send(&host.guard, .send_error)}
		return true
	}

	left := wire.out[wire.sent:wire.length]
	n := send_reply_bytes(wire.socket, left)
	if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {return false}
	if n <= 0 || n > len(left) {
		_ = lw.account_send(&host.guard, .send_error)
		return true
	}
	wire.sent += n
	if n < len(left) {
		_ = lw.account_send(&host.guard, .partial)
		return false
	}
	if lw.account_send(&host.guard, .complete) == .complete {finish_send(wire.socket)}
	return true
}

@(private)
account_advance :: proc(host: ^Account_Host, wire: ^Account_Wire, ready: bool) -> bool {
	switch wire.phase {
	case .Head:
		if account_read_expired(wire) {
			lock := account_try_lock(host)
			defer if lock == .checked {account_unlock(host)}
			if account_observe_cut(host, .route_lock, lock) == .current {
				account_error_reply(host, wire, gate_reply(408, `{"error":"read_timeout"}`))
			}
			return true
		}
		if !ready {return false}
		n, err := net.recv_tcp(wire.socket, wire.head[wire.used:])
		if err == .Interrupted || (err != nil && posix.errno() == .EAGAIN) {return false}
		if err != nil || n <= 0 {
			return wire.used == 0 || account_admit_head(host, wire, 0, .invalid_head)
		}
		wire.used += n
		end := head_end(wire.head[:wire.used])
		if end >= 0 {return account_admit_head(host, wire, end, .parsed)}
		if wire.used == len(wire.head) {return account_admit_head(host, wire, 0, .too_many_headers)}
	case .Body:
		if !ready && !account_read_expired(wire) {return false}
		lock := account_try_lock(host)
		defer if lock == .checked {account_unlock(host)}
		if account_observe_cut(host, .frame_lock, lock) != .current {return true}
		if account_read_expired(wire) {return account_finish_frame(host, wire, .timeout)}
		buffer: [16 * 1024]u8
		n, err := net.recv_tcp(wire.socket, buffer[:])
		if err == .Interrupted || (err != nil && posix.errno() == .EAGAIN) {return false}
		if err != nil || n <= 0 {return account_finish_frame(host, wire, .invalid_frame)}
		return account_feed_frame(host, wire, buffer[:n])
	case .Reply:
		if ready || time.tick_diff(wire.staged, deadline_now()) >= STAGED_SEND_LIMIT {return account_flush(host, wire)}
	case .Waiting:
		return true
	}
	return false
}
