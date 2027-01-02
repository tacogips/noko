#+test
package modelfetch

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
Wire_Peer :: struct {
	response: string,
	pos, dials, writes, closes: int,
	sent: [512]u8,
	n: int,
	tls, target_ok: bool,
	port: u16,
}

@(private = "file")
wire_dial :: proc(user: rawptr, target: ^http.Target, _: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	p := (^Wire_Peer)(user)
	p.dials += 1
	p.target_ok = target.origin == "/api/v1/models" && target.port == p.port &&
		target.tls == p.tls && (target.tls && target.authority == "openrouter.ai" ||
			!target.tls && target.kind == .Ip4 && target.ip4 == [4]u8{127, 0, 0, 1})
	return {
		user = user,
		read = proc(user: rawptr, out: []u8) -> (int, http.Io_Status) {
			p := (^Wire_Peer)(user)
			n := copy(out, p.response[p.pos:])
			p.pos += n
			return n, .Ok if n != 0 else .Eof
		},
		write = proc(user: rawptr, data: []u8) -> (int, http.Io_Status) {
			p := (^Wire_Peer)(user)
			p.writes += 1
			n := copy(p.sent[p.n:], data)
			p.n += n
			return n, .Ok
		},
		close = proc(user: rawptr) { (^Wire_Peer)(user).closes += 1 },
	}, .None, .Dial
}

@(private = "file")
WIRE_MODEL :: "fixture/pricing"
@(private = "file")
WIRE_BODY :: `{"data":[{"id":"fixture/pricing","pricing":{"prompt":"0.000000000000000001","completion":"999999999999999999.123456789012345678"}}]}`

@(private = "file")
wire_request :: proc() -> Quote_Request {
	return {route = .OpenRouter, source = .OpenRouter_Api, listed_source = .OpenRouter_Api,
		model = WIRE_MODEL, start = time.tick_now(), wall_floor = time.to_unix_seconds(time.now())}
}

@(test)
pricing_quote_uses_one_fixed_keyless_request_and_checks_send :: proc(t: ^testing.T) {
	response := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(WIRE_BODY), WIRE_BODY)
	for local in ([2]bool{false, true}) {
		p := Wire_Peer{response = response, tls = !local, port = 443}
		r := wire_request()
		if local {
			p.port, r.loopback_port, r.listed_source = 32123, 32123, .Test_Loopback
		}
		d := http.Dialer{&p, wire_dial}
		q, why := quote_with(r, d, context.allocator)
		testing.expect_value(t, why, Reason.None)
		testing.expect_value(t, q.source, r.listed_source)
		testing.expect_value(t, rate_amount(&q.input), "0.000000000000000001")
		testing.expect_value(t, rate_amount(&q.output), "999999999999999999.123456789012345678")
		testing.expect(t, p.target_ok)
		testing.expect_value(t, p.dials, 1)
		testing.expect_value(t, p.closes, 1)
		testing.expect(t, strings.has_prefix(string(p.sent[:p.n]), "GET /api/v1/models HTTP/1.1\r\n"))
		testing.expect(t, strings.has_suffix(string(p.sent[:p.n]), "\r\n\r\n"))
		testing.expect(t, !strings.contains(string(p.sent[:p.n]), "Authorization"))
		testing.expect(t, !strings.contains(string(p.sent[:p.n]), "Cookie"))
		testing.expect(t, !strings.contains(string(p.sent[:p.n]), LOOPBACK_TOKEN))

		for secret in ([2]string{"fixture-secret", LOOPBACK_TOKEN}) {
			r.credential = secret
			_, why = quote_with(r, d, context.allocator)
			testing.expect_value(t, why, Reason.Credential)
		}
		r.credential = ""
		r.listed_source = quote_source(0) if local else quote_source(1)
		_, why = quote_with(r, d, context.allocator)
		testing.expect_value(t, why, Reason.Stale)
		r.listed_source = quote_source(r.loopback_port)
		r.cancel = proc() -> bool {return true}
		_, why = quote_with(r, d, context.allocator)
		testing.expect_value(t, why, Reason.Cancelled)
		r.cancel = nil
		testing.expect_value(t, p.dials, 1)

		r.recheck = proc(_: rawptr) -> Reason {return .Stale}
		writes := p.writes
		_, why = quote_with(r, d, context.allocator)
		testing.expect_value(t, why, Reason.Stale)
		testing.expect_value(t, p.dials, 2)
		testing.expect_value(t, p.closes, 2)
		testing.expect_value(t, p.writes, writes)
	}
}

@(test)
pricing_freshness_requires_consistent_current_evidence :: proc(t: ^testing.T) {
	base, parsed := http_date("Sun, 06 Nov 1994 08:49:37 GMT")
	testing.expect(t, parsed)
	for bad in ([?]string{"Mon, 06 Nov 1994 08:49:37 GMT", "Thu, 31 Nov 1994 08:49:37 GMT",
		"Sun, 06 Nov 1994 08:49:60 GMT", "Sun, 06 Nov 1994 08:49:37 UTC"}) {
		_, ok := http_date(bad)
		testing.expect(t, !ok, bad)
	}
	fields := []http.Field{{"Date", "Sun, 06 Nov 1994 08:49:37 GMT"}, {"Age", "0"},
		{"Cache-Control", "public, max-age=8"}}
	head := http.Head{fields = fields}
	expires, why := pricing_freshness(&head, base + 7)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, expires, base + 8)
	_, why = pricing_freshness(&head, base + 8)
	testing.expect_value(t, why, Reason.Stale)
	start := time.tick_now()
	q := Quote{observed_at = base + 7, expires_at = base + 8}
	testing.expect_value(t, quote_current(start, &q, base + 7), Reason.None)
	testing.expect_value(t, quote_current(start, &q, base + 8), Reason.Stale)
	testing.expect_value(t, quote_current(start, &q, base + 6), Reason.Stale)
	start._nsec -= i64(TOTAL_LIMIT)
	testing.expect_value(t, quote_current(start, &q, base + 7), Reason.Timeout)
}

@(private = "file")
Pricing_Fault :: struct {
	backing: mem.Allocator,
	at, count: int,
}

@(private = "file")
pricing_fault :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Pricing_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := f.count
		f.count += 1
		if index == f.at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
pricing_decoder_reports_allocation_failure_without_a_partial_quote :: proc(t: ^testing.T) {
	base := Pricing_Fault{context.allocator, -1, 0}
	_, reason := decode_pricing(transmute([]u8)string(WIRE_BODY), WIRE_MODEL, {pricing_fault, &base})
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, base.count >= 5)
	for i in 0 ..< base.count {
		f := Pricing_Fault{context.allocator, i, 0}
		rates, why := decode_pricing(transmute([]u8)string(WIRE_BODY), WIRE_MODEL, {pricing_fault, &f})
		testing.expect_value(t, why, Reason.Memory)
		testing.expect_value(t, rates.input.length, 0)
		testing.expect_value(t, rates.output.length, 0)
	}
}
