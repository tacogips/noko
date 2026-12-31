package serviceclient

import "core:encoding/json"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private)
BODY_MAX :: 64 * 1024
@(private)
HEADER_MAX :: 4096
@(private)
LIMIT :: 5 * time.Second

@(private)
Wire :: struct {
	request: [512]u8,
	reply: [HEADER_MAX + BODY_MAX + 1]u8,
}

@(private)
Exchange :: enum { Managed, Poll, Auth }

@(private)
pause_io :: proc(fd: posix.FD, events: posix.Poll_Event, deadline: time.Tick, stop: proc() -> bool = nil, live: Live = {}) -> bool {
	for {
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 || (stop != nil && stop()) || cancelled(live) {return false}
		wait := posix.pollfd{fd = fd, events = events}
		ms := i32(left / time.Millisecond) + 1
		cancellable := stop != nil || live.cancelled != nil
		if cancellable {ms = min(ms, 20)}
		n := posix.poll(&wait, 1, ms)
		if n == 0 && cancellable {continue}
		if n < 0 && posix.errno() == .EINTR {continue}
		return n == 1 && (.ERR not_in wait.revents) && (.NVAL not_in wait.revents)
	}
}

@(private)
connect_peer :: proc(fd: posix.FD, port: u16, pin: Pin, deadline: time.Tick, stop: proc() -> bool = nil, live: Live = {}) -> bool {
	if cancelled(live) || (stop != nil && stop()) || !pin_live(pin) || net.set_blocking(net.TCP_Socket(fd), false) != nil {return false}
	address := loopback(port)
	if posix.connect(fd, (^posix.sockaddr)(&address), size_of(address)) != .OK {
		err := posix.errno()
		if err != .EINPROGRESS && err != .EINTR {return false}
		if !pause_io(fd, {.OUT}, deadline, stop, live) {return false}
		error: i32
		length := posix.socklen_t(size_of(error))
		if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &error, &length) != .OK ||
		   length != size_of(error) || error != 0 {return false}
	}
	return owns_peer(fd, port, pin, deadline, stop, live)
}

@(private)
write_deadline :: proc(fd: posix.FD, data: []u8, deadline: time.Tick, stop: proc() -> bool = nil) -> bool {
	nwritten := 0
	for nwritten < len(data) {
		if !pause_io(fd, {.OUT}, deadline, stop) ||
		   (stop != nil && (stop() || time.tick_diff(time.tick_now(), deadline) <= 0)) {return false}
		n := posix.write(fd, raw_data(data[nwritten:]), uint(len(data)) - uint(nwritten))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		if n <= 0 {return false}
		nwritten += int(n)
	}
	return true
}

// The generation guard covers each nonblocking write, never polling. The
// controller can invalidate an in-flight exchange before its next write.
@(private)
guarded_write :: proc(fd: posix.FD, data: []u8, deadline: time.Tick, pin: Pin, guard: ^Read_Guard, attempted: ^bool) -> Error {
	at := 0
	for at < len(data) {
		if !live_ok(guard.live) {return .Stale}
		if !pause_io(fd, {.OUT}, deadline, live = guard.live) {return .Unavailable}
		p: Profile
		err := guard_profile(&p, guard, deadline)
		if err == .None && !live_enter(guard.live) {err = .Stale}
		n: int
		retry := false
		if err == .None {
			if pin_live(pin) && time.tick_diff(time.tick_now(), deadline) < 0 {
				n = int(posix.write(fd, raw_data(data[at:]), uint(len(data)) - uint(at)))
				if n < 0 {retry = posix.errno() == .EINTR || posix.errno() == .EAGAIN}
				if n > 0 {attempted^ = true}
			}
			live_leave(guard.live)
		}
		err = close_profile(&p, err)
		if err != .None {return err}
		if retry {continue}
		if n <= 0 {return .Unavailable}
		at += n
	}
	return .None
}

@(private)
header_name :: proc(s: string) -> bool {
	if len(s) == 0 {return false}
	for c in transmute([]u8)s {
		if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9') && c != '-' {return false}
	}
	return true
}

@(private)
parse_head :: proc(head: string, status_out: ^int = nil) -> (int, Error) {
	fields := head
	line, _ := strings.split_iterator(&fields, "\r\n")
	if !strings.has_prefix(line, "HTTP/1.1 ") || len(line) < 13 || line[12] != ' ' {
		return 0, .Denied
	}
	status, good := decimal(line[9:12], 599)
	if !good || (status_out == nil && status != 200) {return 0, .Denied}
	for c in transmute([]u8)line {
		if c < 32 || c > 126 {return 0, .Denied}
	}
	length := -1
	saw_type := false
	for len(fields) != 0 {
		field, _ := strings.split_iterator(&fields, "\r\n")
		colon := strings.index(field, ":")
		if colon < 0 {return 0, .Denied}
		name, value := field[:colon], field[colon+1:]
		if !header_name(name) {return 0, .Denied}
		for c in transmute([]u8)value {
			if (c < 32 && c != '\t') || c > 126 {return 0, .Denied}
		}
		value = strings.trim(value, " \t")
		if strings.equal_fold(name, "Transfer-Encoding") || strings.equal_fold(name, "Content-Encoding") {
			return 0, .Denied
		}
		if strings.equal_fold(name, "Content-Length") {
			n, ok := decimal(value, BODY_MAX)
			if length != -1 || !ok {return 0, .Denied}
			length = int(n)
		}
		if strings.equal_fold(name, "Content-Type") {
			if saw_type || value != "application/json" {return 0, .Denied}
			saw_type = true
		}
	}
	if length == -1 || !saw_type {return 0, .Denied}
	if status_out != nil {status_out^ = int(status)}
	return length, .None
}

// The output borrows wire.reply until the owner's next exchange or reset.
@(private)
receive_response :: proc(fd: posix.FD, wire: ^Wire, deadline: time.Tick, stop: proc() -> bool = nil, status: ^int = nil, head_end: ^int = nil, live: Live = {}) -> (string, Error) {
	end, start, used := 0, 0, 0
	for {
		if used == len(wire.reply) {return "", .Denied}
		if !pause_io(fd, {.IN}, deadline, stop, live) {return "", .Unavailable}
		n := posix.read(fd, &wire.reply[used], uint(len(wire.reply)) - uint(used))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		if n < 0 {return "", .Unavailable}
		if n == 0 {
			if start == 0 || used != end {return "", .Denied}
			raw := string(wire.reply[start:end])
			if head_end != nil {head_end^ = start - 4}
			return raw, .None
		}
		previous := used
		used += int(n)
		if start == 0 {
			scan := max(0, previous - 3)
			separator := strings.index(string(wire.reply[scan:used]), "\r\n\r\n")
			if separator >= 0 {
				start = scan + separator + 4
				if start > HEADER_MAX {return "", .Denied}
				length, reason := parse_head(string(wire.reply[:start-4]), status)
				if reason != .None {return "", reason}
				end = start + length
			} else if used >= HEADER_MAX {
				return "", .Denied
			}
		}
		if start != 0 && used > end {return "", .Denied}
	}
}

@(private)
build_request :: proc(w: ^Wire, kind: Exchange, port: u16, generation: u64, secret: string) -> []u8 {
	b := strings.builder_from_bytes(w.request[:])
	body := ""
	poll_body: [128]u8
	defer mem.zero_explicit(&poll_body, size_of(poll_body))
	switch kind {
	case .Managed:
		strings.write_string(&b, "POST /graphql")
		body = `{"query":"{ sessionStatus { sessionId revision terminal { cause } } }"}`
	case .Poll:
		strings.write_string(&b, "POST /api/v1/auth/device/poll")
		p := strings.builder_from_bytes(poll_body[:])
		strings.write_string(&p, `{"deviceID":"`)
		strings.write_string(&p, secret[:43])
		strings.write_string(&p, `","deviceSecret":"`)
		strings.write_string(&p, secret[44:87])
		strings.write_string(&p, `"}`)
		body = strings.to_string(p)
	case .Auth:
		strings.write_string(&b, "GET /api/v1/auth/status")
	}
	strings.write_string(&b, " HTTP/1.1\r\nHost: 127.0.0.1:")
	strings.write_uint(&b, uint(port))
	if kind == .Managed {
		strings.write_string(&b, "\r\nAuthorization: Bearer ")
		strings.write_string(&b, secret)
		strings.write_string(&b, "\r\nX-Noko-Generation: ")
		strings.write_uint(&b, uint(generation))
	}
	if kind == .Auth {
		strings.write_string(&b, "\r\nCookie: noko_session=")
		strings.write_string(&b, secret)
	} else {
		strings.write_string(&b, "\r\nContent-Type: application/json\r\nContent-Length: ")
		strings.write_int(&b, len(body))
	}
	strings.write_string(&b, "\r\nConnection: close\r\n\r\n")
	strings.write_string(&b, body)
	return w.request[:len(strings.to_string(b))]
}

// Guard reopens the profile after the connection has been attributed and
// before any credential bytes are written. The caller owns the guard.
@(private)
exchange :: proc(w: ^Wire, kind: Exchange, port: u16, pin: Pin, generation: u64, secret: string, guard: ^Read_Guard = nil, budget: ^Submit_Budget = nil) -> (string, Error) {
	mem.zero_explicit(&w.reply, size_of(w.reply))
	fd := posix.socket(.INET, .STREAM, posix.Protocol(0))
	if fd < 0 {return "", .Unavailable}
	if !no_sigpipe(fd) {
		_ = posix.close(fd)
		return "", .Unavailable
	}
	reply: string
	err: Error = .Unavailable
	deadline := time.tick_add(time.tick_now(), LIMIT)
	stop: proc() -> bool
	if budget != nil {deadline, stop = budget.deadline, budget.stop}
	live := guard.live if guard != nil else Live{}
	if connect_peer(fd, port, pin, deadline, stop, live) {
		err = .None
		if guard != nil {
			if budget == nil {
				err = check_guard(guard, deadline)
			} else {
				p: Profile
				err = close_profile(&p, submit_guard(&p, guard, budget^))
			}
		}
		if err == .None {
			request := build_request(w, kind, port, generation, secret)
			sent: bool
			if guard != nil && guard.live.current != nil {
				attempted: bool
				err = guarded_write(fd, request, deadline, pin, guard, &attempted)
				sent = err == .None
			} else {
				sent = pin_live(pin) && write_deadline(fd, request, deadline, stop)
			}
			if sent {
				reply, err = receive_response(fd, w, deadline, stop, live = live)
				if err == .None && guard != nil && guard.live.current != nil {err = check_guard(guard, deadline)}
			} else if err == .None {
				err = .Unavailable
			}
			mem.zero_explicit(&w.request, size_of(w.request))
		}
	}
	closed := posix.close(fd) == .OK
	if !closed || err != .None {return "", err if closed else .Unavailable}
	return reply, .None
}

Cause :: enum {
	Running, Succeeded, Failed, Step_Limit, Timeout, Cancelled, Stalled,
	Ambiguous, Exhausted, Internal, Out_Of_Memory,
}

Facts :: struct {
	run, revision: u64,
	cause: Cause,
}

cause_name :: proc(c: Cause) -> string {
	switch c {
	case .Running: return ""
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Step_Limit: return "step_limit"
	case .Timeout: return "timeout"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	case .Exhausted: return "exhausted"
	case .Out_Of_Memory: return "out_of_memory"
	case .Cancelled: return "cancelled"
	case .Internal: return "internal"
	}
	return ""
}

@(private)
expect_token :: proc(t: ^json.Tokenizer, kind: json.Token_Kind) -> bool {
	token, err := json.get_token(t)
	if kind == .EOF {return err == .EOF && token.kind == .EOF && token.offset == len(t.data)}
	return err == nil && token.kind == kind
}

// Bounded object decoding. Each expected member must appear once, and
// values must match the caller's fixed grammar.
@(private)
member :: proc(t: ^json.Tokenizer, keys: []string, remaining: ^u32) -> int {
	if remaining^ != (u32(1) << uint(len(keys))) - 1 && !expect_token(t, .Comma) {return -1}
	k, err := json.get_token(t)
	if err != nil || k.kind != .String || len(k.text) < 2 {return -1}
	for key, i in keys {
		mask := u32(1) << uint(i)
		if k.text[1:len(k.text)-1] == key && (remaining^ & mask) != 0 && expect_token(t, .Colon) {
			remaining^ &= ~mask
			return i
		}
	}
	return -1
}

@(private)
plain_token :: proc(t: ^json.Tokenizer) -> string {
	token, err := json.get_token(t)
	if err != nil || token.kind != .String || len(token.text) < 2 {return ""}
	value := token.text[1:len(token.text)-1]
	return value if !strings.contains(value, "\\") else ""
}

@(private)
parse_terminal :: proc(t: ^json.Tokenizer) -> (Cause, bool) {
	token, err := json.get_token(t)
	if err != nil {return {}, false}
	if token.kind == .Null {return .Running, true}
	if token.kind != .Open_Brace {return {}, false}
	remaining: u32 = 1
	if member(t, {"cause"}, &remaining) != 0 {return {}, false}
	text := plain_token(t)
	if !expect_token(t, .Close_Brace) {return {}, false}
	for cause in Cause {
		if cause != .Running && text == cause_name(cause) {return cause, true}
	}
	return {}, false
}

@(private)
decode_status :: proc(raw: string, run: u64) -> (Facts, Error) {
	if !utf8.valid_string(raw) {return {}, .Denied}
	t := json.make_tokenizer(raw, .JSON)
	root, data, fields: u32 = 1, 1, 7
	if !expect_token(&t, .Open_Brace) || member(&t, {"data"}, &root) != 0 ||
	   !expect_token(&t, .Open_Brace) || member(&t, {"sessionStatus"}, &data) != 0 ||
	   !expect_token(&t, .Open_Brace) {return {}, .Denied}
	facts: Facts
	for fields != 0 {
		switch member(&t, {"sessionId", "revision", "terminal"}, &fields) {
		case 0:
			id, ok := decimal(plain_token(&t), max(u64))
			if !ok || id != run {return {}, .Denied}
			facts.run = id
		case 1:
			rev, ok := decimal(plain_token(&t), max(u64), true)
			if !ok {return {}, .Denied}
			facts.revision = rev
		case 2:
			cause, ok := parse_terminal(&t)
			if !ok {return {}, .Denied}
			facts.cause = cause
		case: return {}, .Denied
		}
	}
	if !expect_token(&t, .Close_Brace) || !expect_token(&t, .Close_Brace) ||
	   !expect_token(&t, .Close_Brace) || !expect_token(&t, .EOF) {return {}, .Denied}
	return facts, .None
}

@(private)
token_valid :: proc(token: string) -> bool {
	if len(token) != 43 {return false}
	for c in transmute([]u8)token {
		switch c {
		case 'A'..='Z', 'a'..='z', '0'..='9', '-', '_':
		case: return false
		}
	}
	return true
}

@(private)
Human :: struct #packed {
	token: [43]u8,
	user: [USER_MAX + 1]u8,
}

@(private)
human_user :: proc(h: ^Human) -> string {
	for c, i in h.user {
		if c == 0 {return string(h.user[:i])}
	}
	return ""
}

@(private)
decode_auth :: proc(raw, user: string, collected: ^Human = nil) -> bool {
	if !utf8.valid_string(raw) {return false}
	t := json.make_tokenizer(raw, .JSON)
	if !expect_token(&t, .Open_Brace) {return false}
	keys: []string = {"status", "user", "method", "origin"}
	remaining: u32 = 15
	state := "signed-in"
	if collected != nil {
		keys = {"status", "user", "token"}
		remaining, state = 7, "authorized"
	}
	scratch: [USER_MAX * 6 + 16]u8
	defer mem.zero_explicit(&scratch, size_of(scratch))
	arena: mem.Arena
	mem.arena_init(&arena, scratch[:])
	token: string
	for remaining != 0 {
		switch member(&t, keys, &remaining) {
		case 0:
			if plain_token(&t) != state {return false}
		case 1:
			u, err := json.get_token(&t)
			if err != nil || u.kind != .String || !json.is_valid_string_literal(u.text, .JSON) {return false}
			decoded, decode_err := json.unquote_string(u, .JSON, mem.arena_allocator(&arena))
			if decode_err != nil || decoded != user {return false}
		case 2:
			token = plain_token(&t)
			if collected != nil {
				if !token_valid(token) {return false}
			} else if token != "passkey" {return false}
		case 3:
			origin := plain_token(&t)
			if !strings.has_prefix(origin, "https://") && !strings.has_prefix(origin, "http://") {return false}
		case: return false
		}
	}
	if !expect_token(&t, .Close_Brace) || !expect_token(&t, .EOF) {return false}
	if collected != nil {
		copy(collected.token[:], token)
		copy(collected.user[:], user)
	}
	return true
}
