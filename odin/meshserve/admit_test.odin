#+test
package meshserve

import "core:testing"

@(private = "file")
ADMITTED :: Serve_Facts {
	configured = true,
	role = .Sub,
	has_listen = true,
	listen_valid_tailnet = true,
	socket_valid = true,
	has_local_bind = true,
	local_bind_loopback = true,
}

@(test)
each_serve_fact_alone_refuses_in_the_historical_order :: proc(t: ^testing.T) {
	testing.expect_value(t, admit_serve(ADMITTED), Serve_Refusal.None)
	f := ADMITTED
	f.configured = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Not_Configured)
	f = ADMITTED
	f.role = .Main
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Role_Not_Sub)
	f = ADMITTED
	f.has_listen = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Missing_Listen)
	f = ADMITTED
	f.listen_valid_tailnet = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Invalid_Listen)
	f = ADMITTED
	f.socket_valid = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Invalid_Socket)
	f = ADMITTED
	f.local_bind_loopback = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Invalid_Local_Bind)
	f = ADMITTED
	f.has_local_bind = false
	testing.expect_value(t, admit_serve(f), Serve_Refusal.Tailscale_Unavailable)
}

@(test)
only_literal_loopback_binds_and_canonical_bounds_are_admitted :: proc(t: ^testing.T) {
	for text in ([]string{"127.0.0.1:0", "127.0.0.1:65535", "[::1]:0"}) {
		_, ok := loopback_bind(text)
		testing.expectf(t, ok, "%q refused", text)
	}
	for text in ([]string{"", "0.0.0.0:0", "127.0.0.2:0", "100.64.0.1:1", "[::]:0", "[::ffff:127.0.0.1]:0", "localhost:0", "127.0.0.1"}) {
		_, ok := loopback_bind(text)
		testing.expectf(t, !ok, "%q admitted", text)
	}
	n, ok := parse_request_bound("12")
	testing.expect(t, ok && n == 12)
	for text in ([]string{"", "0", "012", "-1", "1.5", "1000001", "99999999"}) {
		_, good := parse_request_bound(text)
		testing.expectf(t, !good, "%q admitted", text)
	}
}

@(test)
request_heads_and_sub_task_bodies_are_bounded :: proc(t: ^testing.T) {
	request := "POST /sub/task HTTP/1.1\r\nContent-Length: 4\r\n\r\nbody"
	head, state := parse_head(transmute([]u8)request)
	testing.expect_value(t, state, Head_State.Ready)
	testing.expect_value(t, head.path, "/sub/task")
	testing.expect_value(t, head.content_length, 4)
	testing.expect_value(t, head.head_len, len(request) - 4)
	states := []struct {
		text: string,
		want: Head_State,
	} {
		{"GET /health HTTP/1.1\r\n", .Incomplete},
		{"GET health HTTP/1.1\r\n\r\n", .Bad},
		{"GET /health HTTP/1.0\r\n\r\n", .Bad},
		{"POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", .Bad},
		{"POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n", .Bad},
		{"POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", .Bad},
		{"POST / HTTP/1.1\r\nContent-Length: 70000\r\n\r\n", .Too_Large},
		{"POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n", .Too_Large},
	}
	for c in states {
		_, got := parse_head(transmute([]u8)c.text)
		testing.expectf(t, got == c.want, "%q gave %v", c.text, got)
	}
	good := `{"task_id":"t-1","topic":"topic:a","payload":"do {this}"}`
	task, ok := parse_sub_task(transmute([]u8)good)
	testing.expect(t, ok && task == Sub_Task{"t-1", "topic:a", "do {this}"})
	for body in ([]string {
		"", "[]", "{}", `{"task_id":"a b","topic":"t","payload":"p"}`, `{"task_id":"a","topic":"","payload":"p"}`,
		`{"task_id":"a","topic":"t","payload":1}`, `{"task_id":"a","topic":"t","payload":"p","extra":"x"}`,
		`{"task_id":"a","topic":"t","payload":{"n":"p"}}`, `{"task_id":"a","topic":"t","payload":"p"}{}`,
	}) {
		_, admitted := parse_sub_task(transmute([]u8)body)
		testing.expectf(t, !admitted, "%q admitted", body)
	}
}
