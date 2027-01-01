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

@(test)
account_dest_wire :: proc(t: ^testing.T) {
	PREFIX :: "GET /api/v1/auth/status HTTP/1.1\r\n" +
	          "Host: localhost:17879\r\n" +
	          "Sec-Fetch-Site: same-origin\r\n" +
	          "Sec-Fetch-Mode: same-origin\r\n"
	prefix_headers := [?]lw.Header {
		{"Host", "localhost:17879"},
		{"Sec-Fetch-Site", "same-origin"},
		{"Sec-Fetch-Mode", "same-origin"},
	}
	probes := []struct {
		id, lines:    string,
		dest_headers: []lw.Header,
		dest:         lw.Account_Field,
		parse_error:  Head_Error,
	} {
		{"absent", "", nil, .absent, .None},
		{"colon-only", "Sec-Fetch-Dest:\r\n",
			{{"Sec-Fetch-Dest", ""}}, .wrong, .None},
		{"ows-only", "Sec-Fetch-Dest: \t \r\n",
			{{"Sec-Fetch-Dest", ""}}, .wrong, .None},
		{"no-space", "Sec-Fetch-Dest:empty\r\n",
			{{"Sec-Fetch-Dest", "empty"}}, .exact, .None},
		{"space", "Sec-Fetch-Dest: empty\r\n",
			{{"Sec-Fetch-Dest", "empty"}}, .exact, .None},
		{"outer-ows", "Sec-Fetch-Dest: \tempty\t \r\n",
			{{"Sec-Fetch-Dest", "empty"}}, .exact, .None},
		{"mixed-name", "sEc-FeTcH-dEsT: empty\r\n",
			{{"sEc-FeTcH-dEsT", "empty"}}, .exact, .None},
		{"value-case", "Sec-Fetch-Dest: Empty\r\n",
			{{"Sec-Fetch-Dest", "Empty"}}, .wrong, .None},
		{"interior-space", "Sec-Fetch-Dest: em pty\r\n",
			{{"Sec-Fetch-Dest", "em pty"}}, .wrong, .None},
		{"comma-list", "Sec-Fetch-Dest: empty, empty\r\n",
			{{"Sec-Fetch-Dest", "empty, empty"}}, .wrong, .None},
		{"token-pair", "Sec-Fetch-Dest: empty\r\nsec-fetch-dest: empty\r\n",
			{{"Sec-Fetch-Dest", "empty"}, {"sec-fetch-dest", "empty"}}, .duplicate, .None},
		{"zero-pair", "Sec-Fetch-Dest:\r\nSec-Fetch-Dest:\r\n",
			{{"Sec-Fetch-Dest", ""}, {"Sec-Fetch-Dest", ""}}, .duplicate, .None},
		{"zero-first", "Sec-Fetch-Dest:\r\nSec-Fetch-Dest: empty\r\n",
			{{"Sec-Fetch-Dest", ""}, {"Sec-Fetch-Dest", "empty"}}, .duplicate, .None},
		{"zero-last", "Sec-Fetch-Dest: empty\r\nSec-Fetch-Dest:\r\n",
			{{"Sec-Fetch-Dest", "empty"}, {"Sec-Fetch-Dest", ""}}, .duplicate, .None},
		{"name-space", "Sec-Fetch-Dest : empty\r\n", nil, .unobserved, .Invalid},
	}

	for probe in probes {
		storage: [256]u8
		used := copy(storage[:], PREFIX)
		used += copy(storage[used:], probe.lines)
		used += copy(storage[used:], "\r\n")
		wire := storage[:used]
		before := storage

		end := head_end(wire)
		testing.expectf(t, end == used, "%s: head end = %d, want %d", probe.id, end, used)
		if end != used {continue}
		head: Head
		err := parse_head(string(wire[:end]), false, &head)
		testing.expectf(t, err == probe.parse_error, "%s: parse = %v, want %v", probe.id, err, probe.parse_error)
		testing.expectf(t, string(wire) == string(before[:used]), "%s: parser changed input", probe.id)
		if err != .None || probe.parse_error != .None {continue}

		want_count := len(prefix_headers) + len(probe.dest_headers)
		testing.expectf(t, head.count == want_count, "%s: count = %d, want %d", probe.id, head.count, want_count)
		if head.count != want_count {continue}
		headers := head.headers[:head.count]
		for got, i in headers {
			want: lw.Header
			if i < len(prefix_headers) {
				want = prefix_headers[i]
			} else {
				want = probe.dest_headers[i - len(prefix_headers)]
			}
			testing.expectf(t, len(got.name) == len(want.name) && got.name == want.name,
				"%s: header %d name = %q (%d bytes), want %q (%d bytes)",
				probe.id, i, got.name, len(got.name), want.name, len(want.name))
			testing.expectf(t, len(got.value) == len(want.value) && got.value == want.value,
				"%s: header %d value = %q (%d bytes), want %q (%d bytes)",
				probe.id, i, got.value, len(got.value), want.value, len(want.value))
		}

		before_headers := head.headers
		fields := lw.account_fetch_fields(headers)
		testing.expectf(t, fields.site == .exact, "%s: site = %v, want exact", probe.id, fields.site)
		testing.expectf(t, fields.mode == .exact, "%s: mode = %v, want exact", probe.id, fields.mode)
		testing.expectf(t, fields.dest == probe.dest, "%s: dest = %v, want %v", probe.id, fields.dest, probe.dest)
		testing.expectf(t, !fields.authorization, "%s: authorization present", probe.id)
		testing.expectf(t, !fields.riela, "%s: riela present", probe.id)
		testing.expectf(t, string(wire) == string(before[:used]), "%s: observer changed input", probe.id)
		for got, i in headers {
			before_header := before_headers[i]
			testing.expectf(t, len(got.name) == len(before_header.name) &&
				len(got.value) == len(before_header.value) &&
				raw_data(got.name) == raw_data(before_header.name) &&
				raw_data(got.value) == raw_data(before_header.value),
				"%s: observer changed header %d", probe.id, i)
		}
	}
}
