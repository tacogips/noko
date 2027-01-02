#+test
package httpturns

// Offline checks of the transport pieces and of the sealed run. No socket is
// opened here. Counters separate resolver, dial, write, head and receiver
// activity, so a denied turn is shown to reach none of them. The end-to-end
// loopback turns run in tests/http_turns against the real binaries.

import "core:mem"
import "core:testing"
import "core:time"
import "../adapter"
import agent "../../vendor/miko/agent"
import httpturn "../../vendor/miko/httpturn"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
Fake :: struct {
	now:                  u64,
	clock_reads:          int,
	stop:                 httpturn.Stop,
	stop_after:           int, // 1 based poll number from which stop is reported, 0 never
	polls:                int,
	revoke:               bool,
	read_calls:           int,
	timeouts_before_data: int,
	data:                 bool,
	max_slice:            time.Duration,
	writes:               int,
}

@(private = "file")
fake_now :: proc(ctx: rawptr) -> u64 {
	f := (^Fake)(ctx)
	f.clock_reads += 1
	return f.now
}

@(private = "file")
fake_stop :: proc(ctx: rawptr) -> httpturn.Stop {
	f := (^Fake)(ctx)
	f.polls += 1
	if f.stop_after > 0 && f.polls >= f.stop_after {
		return f.stop
	}
	return .None
}

@(private = "file")
fake_revoke :: proc(ctx: rawptr) -> bool {
	return (^Fake)(ctx).revoke
}

@(private = "file")
fake_set_timeout :: proc(user: rawptr, d: time.Duration) -> bool {
	f := (^Fake)(user)
	f.max_slice = max(f.max_slice, d)
	return true
}

@(private = "file")
fake_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	f := (^Fake)(user)
	f.read_calls += 1
	if f.read_calls <= f.timeouts_before_data || !f.data {
		return 0, .Timeout
	}
	buf[0] = 'x'
	return 1, .Ok
}

@(private = "file")
fake_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	f := (^Fake)(user)
	f.writes += 1
	return len(buf), .Ok
}

@(private = "file")
wrapped_of :: proc(ex: ^Exchange, f: ^Fake, budget: time.Duration) -> Wrapped {
	ex.control = httpturn.Control{ctx = f, stop = fake_stop}
	return Wrapped {
		ex = ex,
		inner = http.Conn{user = f, read = fake_read, write = fake_write, set_timeout = fake_set_timeout},
		budget = budget,
	}
}

@(test)
test_base64_vectors :: proc(t: ^testing.T) {
	Row :: struct {
		in_, out: string,
	}
	rows := []Row{{"", ""}, {"a", "YQ=="}, {"ab", "YWI="}, {"abc", "YWJj"}, {"key:", "a2V5Og=="}, {"k:", "azo="}, {"abcd", "YWJjZA=="}}
	for row in rows {
		dst: [16]u8
		n := b64_encode(dst[:], transmute([]u8)row.in_)
		testing.expect_value(t, string(dst[:n]), row.out)
	}
}

@(test)
test_auth_headers_per_provider :: proc(t: ^testing.T) {
	ex := Exchange{credential = "k"}
	name, value, ok := build_auth(&ex, .Basic)
	testing.expect(t, ok)
	testing.expect_value(t, name, "Authorization")
	testing.expect_value(t, value, "Basic azo=")
	name, value, ok = build_auth(&ex, .Bearer)
	testing.expect(t, ok)
	testing.expect_value(t, name, "Authorization")
	testing.expect_value(t, value, "Bearer k")
	name, value, ok = build_auth(&ex, .Api_Key)
	testing.expect_value(t, name, "x-api-key")
	testing.expect_value(t, value, "k")
	name, value, ok = build_auth(&ex, .Goog_Api_Key)
	testing.expect_value(t, name, "x-goog-api-key")
	testing.expect_value(t, value, "k")
	// A credential that is not a plain token never reaches a header.
	for bad in ([]string{"", "a b", "a:b", "a\r\nX: y"}) {
		ex2 := Exchange{credential = bad}
		_, _, ok2 := build_auth(&ex2, .Bearer)
		testing.expectf(t, !ok2, "%q", bad)
	}
	wipe_secrets(&ex)
	for b in ex.auth_buf {
		testing.expect_value(t, b, u8(0))
	}
	for b in ex.raw_buf {
		testing.expect_value(t, b, u8(0))
	}
}

@(test)
test_provider_auth_styles_are_fixed :: proc(t: ^testing.T) {
	Row :: struct {
		route: adapter.Route,
		style: Auth_Style,
	}
	rows := []Row{{.Cursor_Api, .Basic}, {.OpenAi, .Bearer}, {.Anthropic, .Api_Key}, {.Gemini, .Goog_Api_Key}, {.OpenRouter, .Bearer}}
	for row in rows {
		e, ok := endpoint_of(row.route)
		testing.expect(t, ok)
		testing.expect_value(t, e.auth, row.style)
	}
}

@(test)
test_request_must_match_sealed_grant :: proc(t: ^testing.T) {
	base := "http://127.0.0.1:9/v1"
	ex := Exchange{mode = .Loopback, route = .OpenAi, base = base}
	body := []u8{'{', '}'}
	good := httpturn.Request {
		vendor = .OpenAi, provider = "openai", destination = .Loopback, base = base,
		target = "http://127.0.0.1:9/v1/responses", media_type = httpturn.JSON_MEDIA_TYPE, body = body,
	}
	testing.expect(t, request_matches(&ex, good))
	r := good
	r.vendor = .Anthropic
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.provider = "anthropic"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.destination = .Public
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.base = "http://127.0.0.1:10/v1"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.target = "http://127.0.0.1:10/v1/responses"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.target = "http://127.0.0.1:9/v1x/responses"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.target = "http://127.0.0.1:9/v1"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.media_type = "text/plain"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.protocol_version = "2023-06-01"
	testing.expect(t, !request_matches(&ex, r))
	r = good
	r.body = nil
	testing.expect(t, !request_matches(&ex, r))
	// Anthropic needs exactly its version, and only Anthropic carries one.
	ax := Exchange{mode = .Loopback, route = .Anthropic, base = base}
	a := good
	a.vendor = .Anthropic
	a.provider = "anthropic"
	a.target = "http://127.0.0.1:9/v1/messages"
	testing.expect(t, !request_matches(&ax, a))
	a.protocol_version = "2023-06-01"
	testing.expect(t, request_matches(&ax, a))
	a.protocol_version = "2024-01-01"
	testing.expect(t, !request_matches(&ax, a))
}

@(test)
test_authority_of_base :: proc(t: ^testing.T) {
	testing.expect_value(t, authority_of("http://127.0.0.1:8080/v1"), "127.0.0.1:8080")
	testing.expect_value(t, authority_of("http://127.0.0.1:8080"), "127.0.0.1:8080")
	testing.expect_value(t, authority_of("https://api.openai.com/v1"), "api.openai.com")
}

@(test)
test_revocation_is_sticky_and_a_spent_grant_reads_revoked :: proc(t: ^testing.T) {
	f := Fake{}
	ex := Exchange{revoke = Revoke{ctx = &f, revoked = fake_revoke}}
	testing.expect(t, !revoked_proc(&ex))
	testing.expect_value(t, ex.latch, Latch.None)
	f.revoke = true
	testing.expect(t, revoked_proc(&ex))
	testing.expect_value(t, ex.latch, Latch.Revoked)
	f.revoke = false
	testing.expect(t, revoked_proc(&ex)) // never reverts
	ex2 := Exchange{}
	testing.expect(t, !revoked_proc(&ex2)) // no probe, never revoked while live
	ex2.done = true
	testing.expect(t, revoked_proc(&ex2))
	// A fault latched earlier is never replaced by a later revocation.
	ex3 := Exchange{revoke = Revoke{ctx = &f, revoked = fake_revoke}, latch = .Receiver}
	f.revoke = true
	testing.expect(t, revoked_proc(&ex3))
	testing.expect_value(t, ex3.latch, Latch.Receiver)
}

@(test)
test_dial_denies_before_any_connection :: proc(t: ^testing.T) {
	Row :: struct {
		mode:   Mode,
		target: http.Target,
	}
	ok_target := http.Target{authority = "127.0.0.1:9", loopback = true, kind = .Ip4}
	tls := ok_target
	tls.tls = true
	remote := ok_target
	remote.loopback = false
	dns := ok_target
	dns.kind = .Dns
	other := ok_target
	other.authority = "127.0.0.1:10"
	rows := []Row{{.Loopback, tls}, {.Loopback, remote}, {.Loopback, dns}, {.Loopback, other}, {.Public, ok_target}}
	for row, i in rows {
		ex := Exchange{mode = row.mode, authority = "127.0.0.1:9"}
		target := row.target
		_, err, phase := dial_proc(&ex, &target, http.Limits{})
		testing.expectf(t, err == .Policy_Denied && phase == .Dial, "row %d: %v %v", i, err, phase)
		testing.expect_value(t, ex.counts.dials, 0)
		testing.expect_value(t, ex.latch, Latch.Other)
	}
	// A pending stop also keeps the socket closed.
	f := Fake{stop = .Cancelled, stop_after = 1}
	ex := Exchange{mode = .Loopback, authority = "127.0.0.1:9", control = httpturn.Control{ctx = &f, stop = fake_stop}}
	target := ok_target
	_, err, _ := dial_proc(&ex, &target, http.Limits{})
	testing.expect_value(t, err, http.Error.Cancelled)
	testing.expect_value(t, ex.counts.dials, 0)
	testing.expect_value(t, ex.latch, Latch.Cancel)
}

@(test)
test_read_polls_in_short_slices_and_stops_promptly :: proc(t: ^testing.T) {
	// Budget exhaustion with a silent peer: five 20 ms slices, then a timeout.
	{
		f := Fake{}
		ex := Exchange{}
		w := wrapped_of(&ex, &f, 100 * time.Millisecond)
		buf: [4]u8
		n, st := wrap_read(&w, buf[:])
		testing.expect_value(t, n, 0)
		testing.expect_value(t, st, http.Io_Status.Timeout)
		testing.expect_value(t, f.read_calls, 5)
		testing.expect(t, f.max_slice <= SLICE)
		testing.expect_value(t, ex.latch, Latch.None)
	}
	// A revocation is seen between slices and no further read happens.
	{
		f := Fake{stop = .Revoked, stop_after = 3}
		ex := Exchange{}
		w := wrapped_of(&ex, &f, 10 * time.Second)
		buf: [4]u8
		n, st := wrap_read(&w, buf[:])
		testing.expect_value(t, n, 0)
		testing.expect_value(t, st, http.Io_Status.Error)
		testing.expect_value(t, f.read_calls, 2)
		testing.expect_value(t, ex.latch, Latch.Revoked)
		testing.expect_value(t, ex.stop, httpturn.Stop.Revoked)
	}
	// Data after two silent slices is returned unchanged.
	{
		f := Fake{timeouts_before_data = 2, data = true}
		ex := Exchange{}
		w := wrapped_of(&ex, &f, 10 * time.Second)
		buf: [4]u8
		n, st := wrap_read(&w, buf[:])
		testing.expect_value(t, n, 1)
		testing.expect_value(t, st, http.Io_Status.Ok)
		testing.expect_value(t, buf[0], u8('x'))
		testing.expect_value(t, f.read_calls, 3)
	}
}

@(test)
test_write_never_starts_after_a_stop :: proc(t: ^testing.T) {
	f := Fake{stop = .Expired, stop_after = 1}
	ex := Exchange{}
	w := wrapped_of(&ex, &f, 10 * time.Second)
	buf: [3]u8
	n, st := wrap_write(&w, buf[:])
	testing.expect_value(t, n, 0)
	testing.expect_value(t, st, http.Io_Status.Error)
	testing.expect_value(t, f.writes, 0)
	testing.expect(t, !ex.possible_write)
	testing.expect_value(t, ex.counts.writes, 0)
	testing.expect_value(t, ex.latch, Latch.Expired)

	// A live write marks the possible write before the bytes can leave.
	g := Fake{}
	ex2 := Exchange{}
	w2 := wrapped_of(&ex2, &g, 10 * time.Second)
	n, st = wrap_write(&w2, buf[:])
	testing.expect_value(t, n, 3)
	testing.expect_value(t, st, http.Io_Status.Ok)
	testing.expect(t, ex2.possible_write)
	testing.expect_value(t, ex2.counts.writes, 1)
}

@(test)
test_finish_attributes_the_first_fault :: proc(t: ^testing.T) {
	Row :: struct {
		fail:  http.Failure,
		now:   u64,
		latch: Latch,
		end:   httpturn.Termination,
		wrote: bool,
	}
	rows := []Row {
		{http.Failure{err = .Timeout, phase = .Dial}, 10, .Connect_Timeout, .Failure, false},
		{http.Failure{err = .Timeout, phase = .Handshake}, 10, .Connect_Timeout, .Failure, false},
		{http.Failure{err = .Timeout, phase = .Send}, 10, .Head_Timeout, .Failure, true},
		{http.Failure{err = .Timeout, phase = .Head}, 10, .Head_Timeout, .Failure, true},
		{http.Failure{err = .Timeout, phase = .Body}, 10, .Idle_Timeout, .Failure, true},
		{http.Failure{err = .Timeout, phase = .Body}, 1000, .Expired, .Expired, true},
		{http.Failure{err = .Connect, phase = .Dial}, 10, .Other, .Failure, false},
		{http.Failure{err = .Truncated, phase = .Body}, 10, .Other, .Failure, true},
		{http.Failure{err = .Head_Rejected, phase = .Head, status = 429}, 10, .Other, .Failure, true},
	}
	for row, i in rows {
		f := Fake{now = row.now}
		ex := Exchange{clock = adapter.Clock{ctx = &f, now_ms = fake_now}}
		ex.control = httpturn.Control{ctx = &f, deadline_ms = 1000, stop = fake_stop}
		res := finish(&ex, row.fail)
		testing.expectf(t, ex.latch == row.latch && res.end == row.end && res.possible_write == row.wrote, "row %d: %v %v %v", i, ex.latch, res.end, res.possible_write)
	}
	// Clean EOF.
	f := Fake{}
	ex := Exchange{clock = adapter.Clock{ctx = &f, now_ms = fake_now}}
	res := finish(&ex, http.Failure{})
	testing.expect_value(t, res.end, httpturn.Termination.Eof)
	testing.expect_value(t, ex.latch, Latch.None)
	// A status or receiver fault that came first keeps its place over a later timeout.
	ex2 := Exchange{clock = adapter.Clock{ctx = &f, now_ms = fake_now}, latch = .Status}
	ex2.control = httpturn.Control{ctx = &f, deadline_ms = 1000, stop = fake_stop}
	_ = finish(&ex2, http.Failure{err = .Timeout, phase = .Body})
	testing.expect_value(t, ex2.latch, Latch.Status)
	// A stop the wrapper saw maps to its own termination.
	for st in ([3]httpturn.Stop{.Cancelled, .Expired, .Revoked}) {
		ex3 := Exchange{stop = st, possible_write = true}
		res3 := finish(&ex3, http.Failure{err = .Socket_Io, phase = .Body})
		want_end := httpturn.Termination.Cancelled
		#partial switch st {
		case .Expired:
			want_end = .Expired
		case .Revoked:
			want_end = .Revoked
		}
		testing.expect_value(t, res3.end, want_end)
	}
}

@(test)
test_one_send_per_sealed_exchange :: proc(t: ^testing.T) {
	ex := Exchange{}
	ex.counts.sends = 1 // a first send already happened
	res := send_proc(&ex, httpturn.Request{}, httpturn.Control{}, httpturn.Receiver{})
	testing.expect_value(t, res.end, httpturn.Termination.Failure)
	testing.expect(t, !res.possible_write)
	testing.expect_value(t, ex.counts.sends, 2)
	testing.expect_value(t, ex.counts.dials, 0)
	ex2 := Exchange{done = true}
	res = send_proc(&ex2, httpturn.Request{}, httpturn.Control{}, httpturn.Receiver{})
	testing.expect_value(t, res.end, httpturn.Termination.Failure)
	testing.expect_value(t, ex2.counts.dials, 0)
}

// --- run ----------------------------------------------------------------------

@(private = "file")
run_input :: proc(f: ^Fake, route: adapter.Route, base: string, mode: Mode) -> Run_Input {
	name := adapter.http_provider_name(route)
	return Run_Input {
		route = route,
		identity = adapter.Step_Identity{"noko-ai-run", "run", "cli", 1},
		provider = name,
		model = "m-1",
		endpoint = base,
		grant = Grant_Input{provider = name, model = "m-1", endpoint = base},
		mode = mode,
		prompt = "hello",
		limits = adapter.Limits {
			deadline_ms = 5000,
			absolute_deadline_ms = 5000,
			clock = adapter.Clock{ctx = f, now_ms = fake_now},
		},
	}
}

@(test)
test_run_denials_reach_no_clock_dial_or_allocation :: proc(t: ^testing.T) {
	for route in ([5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}) {
		row, _ := endpoint_of(route)
		f := Fake{}
		// Public input is valid and still blocked before any effect.
		in_ := run_input(&f, route, row.public_base, .Public)
		out, facts := run(in_, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, adapter.Reason.Capability_Blocked)
		testing.expect_value(t, out.category, adapter.Category.Policy_Blocked)
		testing.expect_value(t, facts.counts, Counts{})
		testing.expect_value(t, f.clock_reads, 0)
		testing.expect_value(t, out.counts.opens, u32(0))
		testing.expect_value(t, out.counts.prompts, u32(0))
		testing.expect(t, len(out.result_text) == 0 && !out.unknown_outcome)

		// Each binding mismatch is denied with the same zero counters.
		bad := run_input(&f, route, "http://127.0.0.1:9", .Loopback)
		out, facts = run(bad, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, adapter.Reason.Invalid_Driver)
		testing.expect_value(t, facts.counts, Counts{})

		mismatch := run_input(&f, route, "http://127.0.0.1:9", .Loopback)
		mismatch.endpoint = row.path
		out, facts = run(mismatch, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, adapter.Reason.Authorization_Mismatch)
		testing.expect_value(t, f.clock_reads, 0)

		model := run_input(&f, route, "http://127.0.0.1:9", .Loopback)
		model.grant.model = "other"
		out, _ = run(model, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, adapter.Reason.Authorization_Mismatch)
		testing.expect_value(t, f.clock_reads, 0)
	}
}

@(test)
test_run_requires_clock_and_absolute_deadline :: proc(t: ^testing.T) {
	f := Fake{}
	route := adapter.Route.OpenAi
	base := "http://127.0.0.1:9/v1"
	in_ := run_input(&f, route, base, .Loopback)
	in_.limits.clock = {}
	out, _ := run(in_, {}, {}, context.allocator)
	testing.expect_value(t, out.reason, adapter.Reason.Invalid_Limits)
	in_ = run_input(&f, route, base, .Loopback)
	in_.limits.absolute_deadline_ms = 0
	out, _ = run(in_, {}, {}, context.allocator)
	testing.expect_value(t, out.reason, adapter.Reason.Invalid_Limits)
	testing.expect_value(t, f.clock_reads, 0)
}

@(test)
test_http_routes_are_unreachable_through_generic_entries :: proc(t: ^testing.T) {
	// run_step has no HTTP admission: the five routes are refused as unsupported
	// before any callback of the driver is used.
	for route in ([5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}) {
		id := adapter.Step_Identity{"w", "s", "n", 1}
		auth := adapter.authorize(id, route, .Deny_All)
		step := adapter.Step{identity = id, route = route, permission = .Deny_All, model = "m", prompt = "p", tools = .NoTools}
		driver := agent.Driver {
			open = proc(_: rawptr, _: agent.Session_Config, _: agent.Cancel, _: mem.Allocator) -> (rawptr, agent.Agent_Error) {
				return nil, agent.Agent_Error{kind = .Internal}
			},
			prompt = proc(_: rawptr, _: agent.Turn_Input, _: u32, _: agent.Event_Sink, _: agent.Cancel, _: mem.Allocator) -> (agent.Turn_Result, agent.Agent_Error) {
				return {}, agent.Agent_Error{kind = .Internal}
			},
			close = proc(_: rawptr, _: mem.Allocator) -> agent.Agent_Error {
				return {}
			},
		}
		out := adapter.run_step(driver, step, &auth, adapter.Launch{}, adapter.Limits{}, adapter.Clock{}, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, adapter.Reason.Unsupported_Route)
		testing.expect_value(t, out.counts.opens, u32(0))
		testing.expect_value(t, auth.state, adapter.Auth_State.Spent)
	}
}
