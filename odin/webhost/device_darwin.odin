#+build darwin
package webhost

// The mounted device authorization store and its HTTP replies
// (docs/migration/noko-legacy-web-auth-device.md). localweb decides admission
// and parsing, webdevice decides state and webdevice/local stores it.

import "core:mem"
import "core:net"
import "core:strings"
import lw "../localweb"
import wd "../webdevice"
import wdl "../webdevice/local"
import wa "../webauth"
import wl "../webauth/local"

@(private)
DEVICE_REPLY_MAX :: 1024
@(private)
DEVICE_ORIGIN_MAX :: 64
@(private)
DEVICE_ORIGIN_PREFIX :: "http://127.0.0.1:"

@(private)
Device_Host :: struct {
	store:      ^wdl.Store,
	accounts:   ^wl.Service, // lifetime: serve closes it after device_close, nil without accounts
	origin_buf: [DEVICE_ORIGIN_MAX]u8,
	origin:     string,
	allocator:  mem.Allocator,
}

// Open the store below root, pinned to the bound port's origin.
@(private)
device_open :: proc(root: string, port: u16, accounts: ^wl.Service, allocator: mem.Allocator) -> (^Device_Host, bool) {
	d, err := new(Device_Host, allocator)
	if err != nil {return nil, false}
	d.allocator, d.accounts = allocator, accounts
	b := strings.builder_from_bytes(d.origin_buf[:])
	strings.write_string(&b, DEVICE_ORIGIN_PREFIX)
	strings.write_uint(&b, uint(port))
	d.origin = strings.to_string(b)
	store, opened := wdl.open(root, d.origin, wd.DEFAULT_POLICY, allocator)
	if opened != .None {
		free(d, allocator)
		return nil, false
	}
	// One thread serves every connection, so a poll never sleeps on a writer.
	wdl.refuse_contention(store)
	d.store = store
	return d, true
}

@(private)
device_close :: proc(d: ^Device_Host) {
	if d == nil {return}
	wdl.close(d.store)
	free(d, d.allocator)
}

@(private)
device_issuer :: proc(d: ^Device_Host) -> wdl.Issuer {
	if d.accounts == nil {return {}}
	return {issue = device_issue, data = d}
}

@(private)
device_issue :: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error {
	d := (^Device_Host)(data)
	if now > max(i64) / wa.NS_PER_SECOND {return .Store_Unavailable}
	#partial switch wl.issue_device_session(d.accounts, token, device_id, user, now * wa.NS_PER_SECOND, d.allocator) {
	case .None: return .None
	case .Unauthorized: return .Unauthorized
	case .Capacity: return .Capacity
	}
	return .Store_Unavailable
}

@(private)
device_check :: proc(d: ^Device_Host) -> wl.Device_Check {
	if d == nil {return {}}
	return {signed_in = device_signed_in, data = d}
}

@(private)
device_signed_in :: proc(data: rawptr, device_id: string) -> (active, ok: bool) {
	return wdl.signed_in((^Device_Host)(data).store, device_id)
}

// Send one reply through the shared hardening headers. render_response names no
// reason phrase for the two statuses only these routes use.
@(private)
device_respond :: proc(c: ^Connection, status: int, body: string) {
	out: [1536]u8
	patched: [1600]u8
	text := render_response(out[:], gate_reply(status, body), c.head_only)
	if status == 410 || status == 429 {
		line := "HTTP/1.1 410 Gone" if status == 410 else "HTTP/1.1 429 Too Many Requests"
		n := copy(patched[:], line)
		n += copy(patched[n:], text[strings.index(text, "\r\n"):])
		text = string(patched[:n])
	}
	if _, err := net.send_tcp(c.socket, transmute([]u8)text); err == nil {
		finish_send(c.socket)
	}
	mem.zero_explicit(&out, size_of(out))
	mem.zero_explicit(&patched, size_of(patched))
}

// The legacy auth error envelope.
@(private)
device_fail :: proc(c: ^Connection, status: int, code: string) {
	out: [256]u8
	b := strings.builder_from_bytes(out[:])
	strings.write_string(&b, `{"error":{"code":"`)
	strings.write_string(&b, code)
	strings.write_string(&b, `","message":"`)
	strings.write_string(&b, code)
	strings.write_string(&b, `"}}`)
	device_respond(c, status, strings.to_string(b))
}

@(private)
device_refuse :: proc(c: ^Connection, err: wd.Error) {
	switch err {
	case .Capacity: device_fail(c, 429, "capacity")
	case .Expired: device_fail(c, 410, "expired")
	case .Unauthorized: device_fail(c, 401, "unauthorized")
	case .Invalid_Request: device_fail(c, 400, "invalid_request")
	case .None, .Store_Unavailable: device_fail(c, 503, "service_unavailable")
	}
}

// The route's own gates, settled before 100 Continue. True when finished. An
// unmatched auth path keeps the unmounted reply.
@(private)
device_gate :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate) -> bool {
	route := lw.device_route(head.target)
	if route == .None {return false}
	reject := lw.device_admit(gate, head.method, route, head.headers[:head.count], host.device.origin)
	if reject != .None {
		status, code := lw.reject_status(reject)
		device_fail(c, status, code)
		return true
	}
	c.device = route
	return !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator)
}

@(private)
write_member :: proc(b: ^strings.Builder, key, value: string) {
	strings.write_byte(b, '"')
	strings.write_string(b, key)
	strings.write_string(b, `":"`)
	for i in 0 ..< len(value) {
		if value[i] == '"' || value[i] == '\\' {strings.write_byte(b, '\\')}
		strings.write_byte(b, value[i])
	}
	strings.write_byte(b, '"')
}

// Answer one completely framed device request. Members are written in key order.
@(private)
device_handle :: proc(d: ^Device_Host, c: ^Connection) {
	scratch, err := make([]u8, len(c.body), d.allocator)
	if err != nil {
		device_refuse(c, .Store_Unavailable)
		return
	}
	defer {
		mem.zero_explicit(raw_data(scratch), len(scratch))
		delete(scratch, d.allocator)
	}
	parsed, ok := lw.device_parse(c.device, c.body[:], scratch)
	if !ok {
		device_refuse(c, .Invalid_Request)
		return
	}
	now := wdl.CLOCK_NOW
	reply: [DEVICE_REPLY_MAX]u8
	defer mem.zero_explicit(&reply, size_of(reply))
	b := strings.builder_from_bytes(reply[:])
	switch c.device {
	case .None:
		device_refuse(c, .Store_Unavailable)
		return
	case .Start:
		started, refused := wdl.start(d.store, now)
		defer wdl.wipe_started(&started)
		if refused != .None {
			device_refuse(c, refused)
			return
		}
		url: [DEVICE_ORIGIN_MAX + len(wd.VERIFICATION_PATH) + wd.TOKEN_LEN]u8
		strings.write_byte(&b, '{')
		write_member(&b, "code", string(started.code[:]))
		strings.write_byte(&b, ',')
		write_member(&b, "deviceID", string(started.id[:]))
		strings.write_byte(&b, ',')
		write_member(&b, "deviceSecret", string(started.secret[:]))
		strings.write_byte(&b, ',')
		write_member(&b, "verificationURL", wd.verification_url(url[:], d.origin, string(started.id[:])))
	case .Info:
		code, refused := wdl.info(d.store, parsed.device_id, now)
		if refused != .None {
			device_refuse(c, refused)
			return
		}
		strings.write_byte(&b, '{')
		write_member(&b, "code", string(code[:]))
		strings.write_byte(&b, ',')
		write_member(&b, "origin", d.origin)
	case .Poll:
		polled, refused := wdl.poll(d.store, parsed.device_id, parsed.device_secret, now, device_issuer(d))
		defer wdl.wipe_polled(&polled)
		if refused != .None {
			device_refuse(c, refused)
			return
		}
		strings.write_byte(&b, '{')
		if polled.state == .Pending {
			write_member(&b, "status", "pending")
		} else {
			write_member(&b, "status", "authorized")
			strings.write_byte(&b, ',')
			write_member(&b, "token", string(polled.token[:]))
			strings.write_byte(&b, ',')
			write_member(&b, "user", wdl.polled_user(&polled))
		}
	case .Cancel:
		refused := wdl.cancel(d.store, parsed.device_id, parsed.device_secret, now)
		if refused != .None {
			device_refuse(c, refused)
			return
		}
		strings.write_byte(&b, '{')
		write_member(&b, "status", "cancelled")
	}
	strings.write_byte(&b, '}')
	device_respond(c, 200, strings.to_string(b))
}
