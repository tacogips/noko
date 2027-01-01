#+build darwin
package connector_transport

import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import http "../../../vendor/odin-http-client/odin/http"

UPGRADE_HEAD_MAX :: 16 * 1024
UPGRADE_MESSAGE_MAX :: 8 * 1024 * 1024
UPGRADE_STARTUP :: 30 * time.Second
UPGRADE_RUN :: 24 * time.Hour

// Keep at a stable address from open through close. Only the exchange owner
// mutates stream state. The TLS guard borrows hop and calls the synchronized
// admission bridge until close joins it.
Upgrade :: struct {
	conn: http.Conn,
	socket: net.TCP_Socket, // Borrowed for shutdown while conn owns it.
	hop: Hop_Ctx,
	gate: sync.Mutex,
	admission: Live_Admission,
	buffer: [UPGRADE_HEAD_MAX]u8,
	first, end: int,
}

Upgrade_Result :: enum u8 { None, Message, Clean_Close, Policy_Close, Lost, Deadline, Cancelled, Invalid, Memory }

Upgrade_Failure :: struct {
	code: Code,
	status: int,
	delivery: Delivery,
}

// Replace the live admission only between I/O units. Passing {} releases
// the old callback's user data after the guard has stopped using it.
upgrade_admission :: proc(s: ^Upgrade, admission: Live_Admission) {
	sync.mutex_lock(&s.gate)
	s.admission = admission
	sync.mutex_unlock(&s.gate)
}

@(private = "file")
upgrade_live :: proc(user: rawptr) -> bool {
	s := (^Upgrade)(user)
	sync.mutex_lock(&s.gate)
	defer sync.mutex_unlock(&s.gate)
	return admission_live(s.admission)
}

upgrade_close :: proc(s: ^Upgrade) {
	if s.conn.close != nil {
		// This stream always owns the dialer's TLS connection. Wake its
		// socket before close joins TLS workers, including after cancellation.
		_ = net.shutdown(s.socket, .Both)
		s.conn.close(s.conn.user)
	}
	mem.zero_explicit(&s.buffer[0], len(s.buffer))
	s.conn = {}
	s.socket = {}
	s.hop = {}
	s.first, s.end = 0, 0
	upgrade_admission(s, {})
}

@(private = "file")
upgrade_budget :: proc(s: ^Upgrade, deadline: i64) -> bool {
	left := deadline - now_ns()
	if left <= 0 || !upgrade_live(s) || s.conn.fired(s.conn.user) do return false
	s.conn.set_deadline(s.conn.user, deadline)
	return s.conn.set_timeout(s.conn.user, time.Duration(max(left, i64(time.Microsecond))))
}

@(private = "file")
upgrade_write :: proc(s: ^Upgrade, buf: []u8, deadline: i64, issued: ^bool) -> bool {
	left := buf
	for len(left) > 0 {
		if !upgrade_budget(s, deadline) || !upgrade_live(s) do return false
		issued^ = true
		n, st := s.conn.write(s.conn.user, left)
		if st != .Ok || n <= 0 || n > len(left) do return false
		left = left[n:]
	}
	return true
}

@(private = "file")
upgrade_io_code :: proc(s: ^Upgrade, deadline: i64) -> Code {
	if !upgrade_live(s) do return .Cancelled
	if now_ns() >= deadline || s.conn.fired(s.conn.user) do return .Timeout
	return .Io
}

@(private = "file")
upgrade_tokens :: proc(value, wanted: string) -> (found, valid: bool) {
	rest := value
	for part in strings.split_iterator(&rest, ",") {
		token := strings.trim(part, " \t")
		if !http.is_token(token) do return false, false
		found |= fold_equal(token, wanted)
	}
	return found, value != "" && value[len(value)-1] != ','
}

@(private = "file")
upgrade_response :: proc(head, accept: string) -> (int, bool) {
	eol := strings.index(head, "\r\n")
	line, rest := head, ""
	if eol >= 0 do line, rest = head[:eol], head[eol+2:]
	if !strings.has_prefix(line, "HTTP/1.1 ") || len(line) < 12 ||
	   (len(line) > 12 && line[12] != ' ') || !valid_value(line) {return 0, false}
	status := 0
	for i in 9..<12 {
		if line[i] < '0' || line[i] > '9' do return 0, false
		status = status*10 + int(line[i]-'0')
	}
	if status != 101 do return status, true
	got_upgrade, got_connection, got_accept := false, false, false
	for field in strings.split_iterator(&rest, "\r\n") {
		colon := strings.index_byte(field, ':')
		if colon < 0 do return status, false
		name, value := field[:colon], strings.trim(field[colon+1:], " \t")
		if !http.is_token(name) || !valid_value(value) do return status, false
		switch {
		case fold_equal(name, "upgrade"):
			if got_upgrade || !fold_equal(value, "websocket") do return status, false
			got_upgrade = true
		case fold_equal(name, "connection"):
			has_upgrade, valid := upgrade_tokens(value, "upgrade")
			if !valid do return status, false
			got_connection |= has_upgrade
		case fold_equal(name, "sec-websocket-accept"):
			if got_accept || value != accept do return status, false
			got_accept = true
		case fold_equal(name, "sec-websocket-extensions"),
		     fold_equal(name, "sec-websocket-protocol"),
		     fold_equal(name, "content-length"),
		     fold_equal(name, "transfer-encoding"):
			return status, false
		}
	}
	return status, got_upgrade && got_connection && got_accept
}

// Returns the DNS name of an exact HTTPS origin, borrowing origin.
upgrade_host :: proc(origin: string) -> (string, bool) {
	if !strings.has_prefix(origin, "https://") || len(origin) > len("https://")+253 do return "", false
	authority := origin[len("https://"):]
	if !http.valid_dns_name(authority) || http.is_numeric_label(http.last_label(authority)) do return "", false
	for i in 0..<len(authority) {
		if authority[i] >= 'A' && authority[i] <= 'Z' do return "", false
	}
	return authority, true
}

// Opens a single TLS upgrade through the connector dialer. URL is already
// bound by the caller. The authorization value is used only in the header.
// On success the caller owns s until close. No redirect or retry occurs here.
upgrade_open :: proc(s: ^Upgrade, c: ^Client, url, authorization: string, admission: Live_Admission,
                     run_end: i64) -> (failure: Upgrade_Failure) {
	if s.conn.close != nil || !c.ready || c.options.any_host || c.options.endpoint != nil || len(url) > MAX_LOCATION ||
	   !strings.has_prefix(authorization, "Bearer ") || len(authorization) > 8192 ||
	   !valid_value(authorization) {return {code = .Invalid_Request}}
	target, err := http.parse_uri(url, false)
	if err != .None || !target.tls || target.kind != .Dns ||
	   strings.index_byte(target.origin, '?') >= 0 {return {code = .Invalid_Request}}
	authority, admitted := authority_of(true, target.host, target.port)
	if !admitted || !host_allowed(c, &authority, target.kind) do return {code = .Host_Refused}
	if !admission_live(admission) do return {code = .Cancelled}

	start := now_ns()
	if run_end <= start do return {code = .Timeout}
	deadline := start + min(run_end-start, i64(UPGRADE_STARTUP))
	left := deadline - start
	upgrade_admission(s, admission)
	s.hop = {client = c, total_end = run_end, admission = {allowed = upgrade_live, ctx = s}}
	opened := false
	defer if !opened {upgrade_close(s)}
	// lifetime: the stable Upgrade owns hop until its connection's guard joins.
	context.allocator = c.allocator
	conn, dial_err, _ := dial_with_socket(&s.hop, &target,
		{connect = time.Duration(left), request = time.Duration(left)}, &s.socket)
	if dial_err != .None {
		code := s.hop.refusal
		if !upgrade_live(s) do code = .Cancelled
		if code == .None do code = map_error(dial_err)
		return {code = code}
	}
	s.conn = conn
	nonce: [16]u8
	crypto.rand_bytes(nonce[:])
	key_buf: [24]u8
	key, key_err := base64.encode_into_buf(key_buf[:], nonce[:])
	if key_err != nil do return {code = .Protocol}
	material: [60]u8
	n := copy(material[:], key)
	n += copy(material[n:], "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
	hash: [sha1.DIGEST_SIZE]u8
	hasher: sha1.Context
	sha1.init(&hasher)
	sha1.update(&hasher, material[:n])
	sha1.final(&hasher, hash[:])
	accept_buf: [28]u8
	accept, accept_err := base64.encode_into_buf(accept_buf[:], hash[:])
	if accept_err != nil do return {code = .Protocol}

	request, make_err := strings.concatenate({"GET ", target.origin, " HTTP/1.1\r\nHost: ", target.authority,
		"\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ",
		string(key), "\r\nAuthorization: ", authorization, "\r\n\r\n"}, c.allocator)
	if make_err != nil do return {code = .Memory}
	defer delete(request, c.allocator)
	issued := false
	if !upgrade_write(s, transmute([]u8)request, deadline, &issued) {
		return {code = upgrade_io_code(s, deadline), delivery = .Unknown if issued else .Not_Sent}
	}
	for s.end < len(s.buffer) {
		if !upgrade_budget(s, deadline) do return {code = upgrade_io_code(s, deadline), delivery = .Unknown}
		nread, st := s.conn.read(s.conn.user, s.buffer[s.end:])
		if st != .Ok || nread <= 0 || nread > len(s.buffer)-s.end {
			return {code = upgrade_io_code(s, deadline), delivery = .Unknown}
		}
		search := max(0, s.end-3)
		s.end += nread
		offset := strings.index(string(s.buffer[search:s.end]), "\r\n\r\n")
		if offset < 0 do continue
		at := search + offset
		status, valid := upgrade_response(string(s.buffer[:at]), string(accept))
		if !valid || status != 101 {
			return {code = .Protocol, status = status, delivery = .Answered if valid else .Unknown}
		}
		if !upgrade_live(s) || now_ns() >= deadline do return {code = upgrade_io_code(s, deadline), delivery = .Unknown}
		s.first = at+4
		mem.zero_explicit(&s.buffer[0], s.first)
		s.conn.set_deadline(s.conn.user, run_end)
		opened = true
		return {status = 101, delivery = .Answered}
	}
	return {code = .Too_Large, delivery = .Unknown}
}

@(private = "file")
upgrade_interrupted :: proc(s: ^Upgrade) -> Upgrade_Result {
	if !upgrade_live(s) do return .Cancelled
	if now_ns() >= s.hop.total_end do return .Deadline
	return .Lost
}

@(private = "file")
upgrade_read_exact :: proc(s: ^Upgrade, dst: []u8) -> bool {
	n := 0
	if s.first < s.end {
		n = copy(dst, s.buffer[s.first:s.end])
		mem.zero_explicit(&s.buffer[s.first], n)
		s.first += n
	}
	for n < len(dst) {
		if !upgrade_budget(s, s.hop.total_end) do return false
		got, st := s.conn.read(s.conn.user, dst[n:])
		if st != .Ok || got <= 0 || got > len(dst)-n do return false
		n += got
	}
	return upgrade_live(s) && now_ns() < s.hop.total_end
}

@(private = "file")
upgrade_control :: proc(s: ^Upgrade, opcode: u8, payload: []u8) -> bool {
	frame: [131]u8
	defer mem.zero_explicit(&frame[0], len(frame))
	frame[0], frame[1] = 0x80 | opcode, 0x80 | u8(len(payload))
	mask := frame[2:6]
	crypto.rand_bytes(mask)
	for byte, i in payload do frame[i+6] = byte ~ mask[i%4]
	issued := false
	return upgrade_write(s, frame[:len(payload)+6], min(s.hop.total_end, now_ns() + i64(UPGRADE_STARTUP)), &issued)
}

@(private = "file")
upgrade_close_code :: proc(body: []u8) -> (u16, bool) {
	if len(body) == 0 do return 1005, true
	if len(body) < 2 || !utf8.valid_string(string(body[2:])) do return 0, false
	code := u16(body[0]) << 8 | u16(body[1])
	valid := (code >= 1000 && code <= 1014 && code != 1004 && code != 1005 && code != 1006 && code != 1010) ||
	         (code >= 3000 && code <= 4999)
	return code, valid
}

// Returns one complete message, owned as a dynamic array by the caller.
// Fragments are private until complete. Use a wiping allocator for input.
upgrade_next :: proc(s: ^Upgrade, a: mem.Allocator) -> ([dynamic]u8, Upgrade_Result) {
	if s.conn.read == nil do return nil, .Invalid
	data := make([dynamic]u8, a)
	published := false
	defer if !published {delete(data)}
	kind: u8
	for {
		header: [2]u8
		if !upgrade_read_exact(s, header[:]) do return nil, upgrade_interrupted(s)
		fin := header[0]&0x80 != 0
		opcode := header[0]&0x0f
		n := u64(header[1]&0x7f)
		if header[0]&0x70 != 0 || header[1]&0x80 != 0 do return nil, .Invalid
		if opcode >= 8 {
			if !fin || n > 125 || opcode > 10 do return nil, .Invalid
			control: [125]u8
			defer mem.zero_explicit(&control[0], len(control))
			body := control[:int(n)]
			if !upgrade_read_exact(s, body) do return nil, upgrade_interrupted(s)
			switch opcode {
			case 8:
				code, valid := upgrade_close_code(body)
				if !valid do return nil, .Invalid
				replied := upgrade_control(s, 8, body)
				if !upgrade_live(s) do return nil, .Cancelled
				if code == 1008 do return nil, .Policy_Close
				if !replied do return nil, upgrade_interrupted(s)
				return nil, .Clean_Close if code == 1000 || code == 1001 || code == 1005 else .Lost
			case 9:
				if !upgrade_control(s, 10, body) do return nil, upgrade_interrupted(s)
			}
			continue
		}
		if opcode > 2 || (opcode == 0) != (kind != 0) do return nil, .Invalid
		if kind == 0 do kind = opcode
		if n >= 126 {
			count := 2 if n == 126 else 8
			extended: [8]u8
			if !upgrade_read_exact(s, extended[:count]) do return nil, upgrade_interrupted(s)
			if count == 8 && extended[0]&0x80 != 0 do return nil, .Invalid
			n = 0
			for b in extended[:count] do n = n<<8 | u64(b)
			if n < (126 if count == 2 else 65536) do return nil, .Invalid
		}
		start := len(data)
		if n > u64(UPGRADE_MESSAGE_MAX-start) do return nil, .Invalid
		needed := start+int(n)
		if needed > cap(data) {
			credit := min(UPGRADE_MESSAGE_MAX, max(needed, max(256, 2*cap(data))))
			if reserve(&data, credit) != nil do return nil, .Memory
		}
		if resize(&data, needed) != nil do return nil, .Memory
		if !upgrade_read_exact(s, data[start:]) do return nil, upgrade_interrupted(s)
		if fin {
			if kind == 1 && !utf8.valid_string(string(data[:])) do return nil, .Invalid
			published = true
			return data, .Message
		}
	}
}
