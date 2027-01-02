#+test
package providertransport

import "core:testing"
import "../../vendor/odin-http-client/odin/http"

@(private = "file")
tgt :: proc(host, origin: string) -> http.Target {
	return http.Target{tls = true, authority = host, host = host, port = 443, kind = .Dns, origin = origin}
}

@(private = "file")
v4 :: proc(a, b, c, d: u8) -> Addr {
	r := Addr{family = .V4}
	r.b[0], r.b[1], r.b[2], r.b[3] = a, b, c, d
	return r
}

@(private = "file")
v6 :: proc(prefix: []u8) -> Addr {
	r := Addr{family = .V6}
	for p, i in prefix { r.b[i] = p }
	return r
}

@(test)
all_five_rows_accept :: proc(t: ^testing.T) {
	rows := [?]struct{ d: Destination, origin: string }{
		{.OpenAi, "/v1/responses"},
		{.Anthropic, "/v1/messages"},
		{.OpenRouter, "/api/v1/chat/completions"},
		{.Cursor_Api, "/v0/agents"},
		{.Gemini, "/v1beta/models/synthetic-segment:streamGenerateContent?alt=sse"},
	}
	for r in rows {
		x := tgt(host_of(r.d), r.origin)
		testing.expect_value(t, target_check(r.d, &x, "synthetic-segment"), Denial.None)
	}
}

@(test)
cross_row_substitution_rejected :: proc(t: ^testing.T) {
	for d in Destination.OpenAi ..= Destination.Cursor_Api {
		for e in Destination.OpenAi ..= Destination.Cursor_Api {
			if d == e { continue }
			x := tgt(host_of(e), "/v1/responses")
			testing.expect(t, target_check(d, &x, "m") != .None)
		}
	}
	x := tgt("api.openai.com", "/v1/messages")
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Origin)
}

@(test)
hostile_targets_rejected :: proc(t: ^testing.T) {
	x := tgt("api.openai.com", "/v1/responses")
	x.authority = "api.openai.com:443"
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Authority)
	x = tgt("API.openai.com", "/v1/responses")
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Host)
	x = tgt("api.openai.com.", "/v1/responses")
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Host)
	x = tgt("api.openai.com", "/v1/responses")
	x.authority = "@api.openai.com"
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Authority)
	x = tgt("api.openai.com", "/v1/responses?x=1")
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Origin)
	x = tgt("api.openai.com", "/v1/responses\x00")
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Origin)
	x = tgt("api.openai.com", "/v1/responses")
	x.port = 8443 // the historical custom public base case
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Port)
	x = tgt("api.openai.com", "/v1/responses")
	x.tls = false
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Not_Tls)
	x = tgt("api.openai.com", "/v1/responses")
	x.kind = .Ip4
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Not_Dns)
	x = tgt("api.openai.com", "/v1/responses")
	x.loopback = true
	testing.expect_value(t, target_check(.OpenAi, &x, ""), Denial.Loopback)
	testing.expect_value(t, target_check(.None, &x, ""), Denial.Unknown_Destination)
}

@(test)
gemini_model_rules :: proc(t: ^testing.T) {
	x := tgt(host_of(.Gemini), "/v1beta/models/a/b:streamGenerateContent?alt=sse")
	testing.expect_value(t, target_check(.Gemini, &x, "a/b"), Denial.Origin) // raw, not encoded
	testing.expect_value(t, target_check(.Gemini, &x, ".."), Denial.Model)
	x = tgt(host_of(.Gemini), "/v1beta/models/a%2Fb:streamGenerateContent?alt=sse")
	testing.expect_value(t, target_check(.Gemini, &x, "a/b"), Denial.None)
	x = tgt(host_of(.Gemini), "/v1beta/models/a:streamGenerateContent?alt=sse")
	testing.expect_value(t, target_check(.Gemini, &x, "b"), Denial.Origin)
	testing.expect(t, !model_valid(""))
	testing.expect(t, !model_valid("a b"))
	testing.expect(t, model_valid("a?b"))
}

// The expected segments are written out by hand, not produced by segment_is.
@(test)
a_gemini_segment_is_admitted_only_in_its_exact_encoding :: proc(t: ^testing.T) {
	Row :: struct {
		origin: string,
		want:   Denial,
	}
	rows := [?]Row{
		{"/v1beta/models/synthetic%2Fsegment%3A1:streamGenerateContent?alt=sse", .None},
		{"/v1beta/models/synthetic%2Fsegment%3A2:streamGenerateContent?alt=sse", .Origin}, // another segment
		{"/v1beta/models/synthetic%2fsegment%3a1:streamGenerateContent?alt=sse", .Origin}, // lower case escapes
		{"/v1beta/models/synthetic%2Fsegment%3B1:streamGenerateContent?alt=sse", .Origin}, // wrong escape
		{"/v1beta/models/synthetic/segment:1:streamGenerateContent?alt=sse", .Origin}, // not encoded
	}
	for row in rows {
		x := tgt(host_of(.Gemini), row.origin)
		testing.expect_value(t, target_check(.Gemini, &x, "synthetic/segment:1"), row.want)
	}
}

@(test)
v4_prefix_boundaries :: proc(t: ^testing.T) {
	deny := [?]Addr{
		v4(0, 0, 0, 0), v4(10, 1, 2, 3), v4(100, 64, 0, 1), v4(100, 127, 255, 255), v4(127, 0, 0, 1),
		v4(169, 254, 169, 254), v4(172, 16, 0, 1), v4(172, 31, 255, 255), v4(192, 0, 0, 1), v4(192, 0, 2, 9),
		v4(192, 88, 99, 1), v4(192, 168, 1, 1), v4(198, 18, 0, 1), v4(198, 19, 255, 255), v4(198, 51, 100, 1),
		v4(203, 0, 113, 1), v4(224, 0, 0, 1), v4(240, 0, 0, 1), v4(255, 255, 255, 255),
	}
	for a in deny { testing.expect(t, !addr_public(a)) }
	allow := [?]Addr{
		v4(1, 1, 1, 1), v4(9, 255, 255, 255), v4(11, 0, 0, 0), v4(100, 63, 255, 255), v4(100, 128, 0, 0),
		v4(126, 255, 255, 255), v4(128, 0, 0, 0), v4(169, 253, 0, 1), v4(169, 255, 0, 1), v4(172, 15, 255, 255),
		v4(172, 32, 0, 0), v4(192, 0, 1, 1), v4(192, 169, 0, 1), v4(198, 17, 255, 255), v4(198, 20, 0, 0),
		v4(223, 255, 255, 255),
	}
	for a in allow { testing.expect(t, addr_public(a)) }
}

@(test)
v6_prefix_boundaries :: proc(t: ^testing.T) {
	deny := [?]Addr{
		v6({}), v6({0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1}), // mapped loopback
		v6({0xfe, 0x80}), v6({0xfc, 0}), v6({0xff, 0x02}), v6({0x1f, 0xff}), v6({0x40, 0}),
		v6({0x20, 0x01, 0x00, 0x00}), v6({0x20, 0x01, 0x01, 0xff}), v6({0x20, 0x01, 0x0d, 0xb8}),
		v6({0x20, 0x02, 0x12, 0x34}), v6({0x3f, 0xff, 0x0f, 0xff}),
	}
	for a in deny { testing.expect(t, !addr_public(a)) }
	allow := [?]Addr{
		v6({0x20, 0x01, 0x02, 0x00}), v6({0x20, 0x01, 0x0d, 0xb9}), v6({0x20, 0x01, 0x48, 0x60}),
		v6({0x20, 0x03, 0}), v6({0x26, 0x07, 0xf8, 0xb0}), v6({0x3f, 0xfe, 0}), v6({0x3f, 0xff, 0x10, 0}),
	}
	for a in allow { testing.expect(t, addr_public(a)) }
}

@(test)
answer_sets :: proc(t: ^testing.T) {
	_, d := answer_select({})
	testing.expect_value(t, d, Denial.Empty_Answer)
	good := v4(1, 1, 1, 1)
	bad := v4(10, 0, 0, 1)
	_, d = answer_select({good, bad})
	testing.expect_value(t, d, Denial.Mixed_Answer)
	_, d = answer_select({bad, good})
	testing.expect_value(t, d, Denial.Mixed_Answer)
	pin: Addr
	pin, d = answer_select({v4(8, 8, 8, 8), good})
	testing.expect_value(t, d, Denial.None)
	testing.expect(t, addr_equal(pin, v4(8, 8, 8, 8), 443, 443))
	many: [MAX_ANSWER_RECORDS + 1]Addr
	for i in 0 ..< len(many) { many[i] = good }
	_, d = answer_select(many[:])
	testing.expect_value(t, d, Denial.Too_Many_Records)
	_, d = answer_select(many[:MAX_ANSWER_RECORDS])
	testing.expect_value(t, d, Denial.None)
}

@(test)
time_rules :: proc(t: ^testing.T) {
	_, ok := ms_to_ns(-1)
	testing.expect(t, !ok)
	_, ok = ms_to_ns(max(i64))
	testing.expect(t, !ok)
	ns: i64
	ns, ok = ms_to_ns(3)
	testing.expect(t, ok && ns == 3_000_000)
	end, f := phase_end(100, CONNECT_CAP_NS, 50)
	testing.expect(t, f == .None && end == 50)
	end, f = phase_end(100, CONNECT_CAP_NS, max(i64))
	testing.expect(t, f == .None && end == 100 + CONNECT_CAP_NS)
	_, f = phase_end(max(i64) - 1, CONNECT_CAP_NS, max(i64))
	testing.expect_value(t, f, Time_Fault.Overflow)
	testing.expect_value(t, clock_check(10, 20, 19, 100), Time_Fault.Regression)
	testing.expect_value(t, clock_check(10, 10, 5, 100), Time_Fault.Regression)
	testing.expect_value(t, clock_check(10, 10, 100, 100), Time_Fault.Exhausted)
	testing.expect_value(t, clock_check(10, 10, 99, 100), Time_Fault.None)
	testing.expect_value(t, wait_slice(0, 5), i64(5))
	testing.expect_value(t, wait_slice(0, SECOND_NS), POLL_CAP_NS)
	testing.expect_value(t, wait_slice(7, 7), i64(0))
}

@(test)
addr_equal_rules :: proc(t: ^testing.T) {
	a := v4(8, 8, 8, 8)
	b := a
	b.b[9] = 7 // bytes past the fourth are ignored for V4
	testing.expect(t, addr_equal(a, b, 443, 443))
	testing.expect(t, !addr_equal(a, v4(8, 8, 8, 9), 443, 443))
	testing.expect(t, !addr_equal(a, a, 443, 8443))
	mapped := v6({0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 8, 8, 8, 8})
	testing.expect(t, !addr_equal(a, mapped, 443, 443)) // family differs
	c := v6({0x20, 0x01, 0x48, 0x60})
	d := c
	d.b[15] = 1 // all sixteen bytes are compared for V6
	testing.expect(t, !addr_equal(c, d, 443, 443))
	testing.expect(t, addr_equal(c, c, 443, 443))
}

@(test)
v6_answer_set_mixed :: proc(t: ^testing.T) {
	_, d := answer_select({v6({0x20, 0x01, 0x48, 0x60}), v6({0xfe, 0x80})})
	testing.expect_value(t, d, Denial.Mixed_Answer)
	_, d = answer_select({v6({0x20, 0x01, 0x48, 0x60}), v4(1, 1, 1, 1)})
	testing.expect_value(t, d, Denial.None)
}
