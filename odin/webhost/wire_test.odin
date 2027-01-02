#+test
#+build darwin
package webhost

import "core:mem"
import "core:strings"
import "core:testing"
import lw "../localweb"
import wl "../webauth/local"

@(test)
head_parsing_rejects_ambiguous_framing :: proc(t: ^testing.T) {
	head: Head
	good := "GET /x HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\ncontent-length: 3\r\n\r\n"
	testing.expect_value(t, parse_head(good, false, &head), Head_Error.None)
	testing.expect(t, head.method == "GET" && head.target == "/x" && head.length == 3 && head.count == 3)
	bad := []string {
		"GET /x\r\n\r\n",
		"GET  /x HTTP/1.1\r\n\r\n",
		"GET /x HTTP/2\r\n\r\n",
		"GET /x HTTP/1.1\r\nHost : a\r\n\r\n",
		"GET /x HTTP/1.1\r\n folded\r\n\r\n",
		"GET /x HTTP/1.1\r\nHost: a\nX: b\r\n\r\n",
		"GET /x HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
		"GET /x HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
		"GET /x HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
		"GET /x HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n",
	}
	for block in bad {
		testing.expectf(t, parse_head(block, false, &head) == .Invalid, "accepted %q", block)
	}
	huge := "GET /x HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n"
	testing.expect_value(t, parse_head(huge, false, &head), Head_Error.None)
	testing.expect_value(t, head.length, max(u64))
}

@(private = "file")
feed :: proc(text: string, cap: u64, sink: []u8, step: int) -> (Body_Status, u64) {
	c: Chunked
	data := transmute([]u8)text
	state := Body_Status.More
	at := 0
	for at < len(data) && state == .More {
		end := min(at + step, len(data))
		state = chunk_feed(&c, data[at:end], cap, sink)
		at = end
	}
	return state, c.total
}

@(test)
chunked_bodies_are_capped_before_addition :: proc(t: ^testing.T) {
	body := "3\r\nabc\r\n2;x=y\r\nde\r\n0\r\nT: 1\r\n\r\n"
	for step in 1 ..= 7 {
		sink: [5]u8
		state, total := feed(body, 5, sink[:], step)
		testing.expect(t, state == .Done && total == 5 && string(sink[:]) == "abcde")
	}
	over, _ := feed(body, 4, nil, 64)
	testing.expect_value(t, over, Body_Status.Too_Large)
	wrap, _ := feed("1\r\na\r\nffffffffffffffff\r\n", 10, nil, 64)
	testing.expect_value(t, wrap, Body_Status.Too_Large)
	wide, _ := feed("1ffffffffffffffff\r\n", 10, nil, 64)
	testing.expect_value(t, wide, Body_Status.Too_Large)
	for text in ([]string{"x\r\n", "\r\n", "1\r\nab\r\n", "1\na\r\n"}) {
		state, _ := feed(text, 10, nil, 64)
		testing.expectf(t, state == .Invalid, "accepted %q", text)
	}
	cut, _ := feed("3\r\nab", 10, nil, 64)
	testing.expect_value(t, cut, Body_Status.More)
}

@(test)
responses_carry_exact_hardening_headers :: proc(t: ^testing.T) {
	out: [1024]u8
	plain := render_response(out[:], lw.reply_for(.Health, .Unreadable), false)
	testing.expect_value(t, plain, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 22\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n\r\n{\"serviceName\":\"noko\"}")
	other: [1024]u8
	headed := render_response(other[:], lw.reply_for(.Unknown_Auth, .Unreadable), true)
	testing.expect(t, strings.has_suffix(headed, "Cache-Control: no-store\r\n\r\n"))
	cookie: [1024]u8
	set := render_response(cookie[:], {410, "{}", true}, false, "noko_session=; Max-Age=0")
	testing.expect(t, strings.has_prefix(set, "HTTP/1.1 410 Gone\r\n"))
	testing.expect(t, strings.has_suffix(set, "Set-Cookie: noko_session=; Max-Age=0\r\n\r\n{}"))
	testing.expect_value(t, status_text(429), "Too Many Requests")
	check_auth_and_device_mounts_compose(t)
	check_auth_scratch(t)
}

// Only the presence of a mount matters here, so the sentinels are never opened.
@(private = "file")
check_auth_and_device_mounts_compose :: proc(t: ^testing.T) {
	accounts: wl.Service
	devices: Device_Host
	account_targets := []string {
		"/api/v1/auth/status",
		"/api/v1/auth/login/options",
		"/api/v1/auth/logout",
		"/api/v1/auth/device/start?x=1",
		"/api/v1/auth/device/start/",
		"/api/v1/auth/unknown",
	}
	device_targets := []string {
		"/api/v1/auth/device/start",
		"/api/v1/auth/device/info",
		"/api/v1/auth/device/poll",
		"/api/v1/auth/device/cancel",
	}
	for mounted in 0 ..< 4 {
		host: Host
		if mounted & 1 != 0 {host.auth = &accounts}
		if mounted & 2 != 0 {host.device = &devices}
		for target in account_targets {
			testing.expectf(t, auth_path_claimed(&host, target) == (host.auth != nil), "mounts %d: %s", mounted, target)
		}
		for target in device_targets {
			want := host.auth != nil && host.device == nil
			testing.expectf(t, auth_path_claimed(&host, target) == want, "mounts %d: %s", mounted, target)
		}
	}
}

@(private = "file")
Auth_Scratch_Audit :: struct {
	backing: mem.Allocator,
	limit: int,
	mode: mem.Allocator_Mode,
	requested, attempts, allocations, frees: int,
	live: []byte,
	bad_operation, wiped: bool,
}

@(private = "file")
auth_scratch_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	audit := (^Auth_Scratch_Audit)(data)
	backing := audit.backing
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			audit.mode, audit.requested = mode, size
			audit.attempts += 1
		}
		if mode == .Resize || mode == .Resize_Non_Zeroed || audit.attempts > 1 {
			audit.bad_operation = true
			return nil, .Mode_Not_Implemented
		}
		if size <= 0 {return nil, .None}
		if size > audit.limit {return nil, .Out_Of_Memory}
		block, err := backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil {return nil, err}
		audit.live = block
		audit.allocations += 1
		return block, .None
	case .Free:
		if old_memory == nil {return nil, .None}
		audit.frees += 1
		if audit.live == nil || old_memory != raw_data(audit.live) || old_size != len(audit.live) || old_size != audit.requested {
			audit.bad_operation = true
			return nil, .Mode_Not_Implemented
		}
		audit.wiped = true
		for byte_value in audit.live {
			if byte_value != 0 {audit.wiped = false; break}
		}
		audit.live = nil
		out, err := backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil {audit.bad_operation = true}
		return out, err
	case .Free_All:
		audit.bad_operation = true
		return nil, .Mode_Not_Implemented
	}
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
expect_auth_scratch :: proc(t: ^testing.T, route: lw.Auth_Route, service: ^wl.Service, expected_size: int, refuse: bool) {
	// lifetime: auth_handle uses this allocator and the stack buffers only during the call.
	audit := Auth_Scratch_Audit{backing = context.allocator, limit = 0 if refuse else expected_size}
	defer if audit.live != nil {
		testing.expect(t, mem.free_with_size(raw_data(audit.live), len(audit.live), audit.backing) == nil)
		audit.live = nil
	}
	reply_bytes: [512]u8
	reply := strings.builder_from_bytes(reply_bytes[:])
	cookie: [AUTH_COOKIE_BYTES]u8
	allocator := mem.Allocator{auth_scratch_allocator, &audit}
	status, set_cookie := auth_handle(service, {}, route, "", nil, &reply, cookie[:], allocator)
	testing.expectf(t, audit.requested == expected_size, "%v requested %d bytes, expected %d", route, audit.requested, expected_size)
	testing.expect(t, audit.attempts == 1 && audit.mode == .Alloc && !audit.bad_operation && audit.live == nil)
	testing.expect_value(t, set_cookie, "")
	if refuse {
		testing.expect(t, audit.allocations == 0 && audit.frees == 0)
		testing.expect_value(t, status, 503)
		testing.expect_value(t, strings.to_string(reply), `{"error":{"code":"service_unavailable","message":"service_unavailable"}}`)
	} else {
		testing.expect(t, audit.allocations == 1 && audit.frees == 1 && audit.wiped)
		testing.expect_value(t, status, 200)
		testing.expect_value(t, strings.to_string(reply), `{"method":"passkey","origin":"http://localhost:8787","status":"signed-out","user":null}`)
	}
}

@(private = "file")
check_auth_scratch :: proc(t: ^testing.T) {
	testing.expect_value(t, int(AUTH_SCRATCH_BYTES), 16_777_216)
	sizes := [lw.Auth_Route]int{
		.None = AUTH_SCRATCH_BYTES,
		.Status = 4096,
		.Register_Options = AUTH_SCRATCH_BYTES,
		.Register_Finish = AUTH_SCRATCH_BYTES,
		.Login_Options = AUTH_SCRATCH_BYTES,
		.Login_Finish = AUTH_SCRATCH_BYTES,
		.Logout = AUTH_SCRATCH_BYTES,
	}
	// Refusal must return before dispatch, so these calls need no service.
	for size, route in sizes {
		expect_auth_scratch(t, route, nil, size, true)
	}

	dir: Private_Scratch_Dir
	if !private_scratch_open(t, &dir) {return}
	defer private_scratch_close(t, &dir)
	service, open_err := wl.open(dir.root, "http://localhost:8787")
	if !testing.expect(t, open_err == .None && service != nil) {return}
	defer wl.close(service)
	for _ in 0 ..< 2 {
		expect_auth_scratch(t, .Status, service, sizes[.Status], false)
	}
}

@(test)
probe_reports_allocation_failure_without_io :: proc(t: ^testing.T) {
	body, status, err := probe("/nonexistent-noko-home", .Health, mem.nil_allocator())
	testing.expect(t, body == nil && status == 0 && err == .Out_Of_Memory)
}

@(test)
probe_releases_its_buffer_without_state :: proc(t: ^testing.T) {
	body, status, err := probe("/nonexistent-noko-home", .Overview)
	testing.expect(t, body == nil && status == 0 && err == .State)
}
