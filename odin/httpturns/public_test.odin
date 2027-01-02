#+test
package httpturns

// The public seam with a fake transport. The fake runs the real HTTP client over
// an in-memory connection, so the decide, stream and finish paths of this package
// are the production ones. No socket, name, credential file or provider is used.
// The installed table is process global: these tests run on one thread and reset
// it when they end.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "../adapter"
import httpturn "../../vendor/miko/httpturn"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
KEY :: "sk-test-public-1"
@(private = "file")
BASE :: "https://api.openai.com/v1"

// What an OpenAI stream looks like on the wire (tests/http_turns/check.py).
@(private = "file")
OPENAI_STREAM :: "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"ANSWER\"}\n\n" +
	"event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n"

@(private = "file")
Fx :: struct {
	calls:     int,
	clean:     bool,
	cancel:    bool, // stop source: cancellation
	revoke:    bool, // stop source: revocation
	stop_in:   httpturn.Stop, // set during perform
	saw_cancelled, saw_revoked: bool,
	auth:      [128]u8,
	auth_len:  int,
	model:     [64]u8,
	model_len: int,
	route:     adapter.Route,
	wire:      string, // the response bytes
	read_at:   int,
	received:  [1024]u8,
	got:       int,
	stop:      httpturn.Stop, // what the control reports
}

// lifetime: each test owns its Fx on its stack and clears g_fx before it returns.
@(private = "file")
g_fx: ^Fx

@(private = "file")
fx_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	f := (^Fx)(user)
	if f.read_at >= len(f.wire) {
		return 0, .Eof
	}
	n := copy(buf, f.wire[f.read_at:])
	f.read_at += n
	return n, .Ok
}

@(private = "file")
fx_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	return len(buf), .Ok
}

@(private = "file")
fx_dial :: proc(user: rawptr, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	return http.Conn{user = user, read = fx_read, write = fx_write}, .None, .Handshake
}

@(private = "file")
fx_perform :: proc(route: adapter.Route, model: string, ctl: Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, Public_End) {
	f := g_fx
	f.calls += 1
	f.route = route
	f.model_len = copy(f.model[:], model)
	for h in req.headers {
		if h.name == "Authorization" {
			f.auth_len = copy(f.auth[:], h.value)
		}
	}
	if f.stop_in != .None {
		f.stop = f.stop_in
		f.saw_cancelled = ctl.cancelled(ctl.ctx)
		f.saw_revoked = ctl.revoked(ctl.ctx)
		return {}, http.Failure{err = .Cancelled, phase = .Body}, Public_End{clean = true, possible_write = true, dials = 1, writes = 1}
	}
	resp, fail := http.perform_with(req, http.Dialer{user = f, dial = fx_dial}, a)
	return resp, fail, Public_End{clean = f.clean, possible_write = f.clean == false, dials = 1, writes = 3}
}

@(private = "file")
other_perform :: proc(route: adapter.Route, model: string, ctl: Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, Public_End) {
	return {}, http.Failure{err = .Connect, phase = .Dial}, {}
}

// Content-Length framing over the exact stream bytes. The caller frees the text.
@(private = "file")
wire_of :: proc(body: string) -> string {
	return fmt.aprintf("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(body), body)
}

@(private = "file")
reset :: proc() {
	g_public = {}
	g_fx = nil
}

@(private = "file")
binding :: proc(route: adapter.Route, base: string) -> Verdict {
	name := adapter.http_provider_name(route)
	return check_binding(route, name, name, "m-1", "m-1", base, base, .Public)
}

@(test)
public_bindings_stay_blocked_until_an_install :: proc(t: ^testing.T) {
	reset()
	defer reset()
	testing.expect(t, !public_installed())
	for route in ([5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}) {
		row, _ := endpoint_of(route)
		testing.expect_value(t, binding(route, row.public_base), Verdict.Public_Unavailable)
	}
}

@(test)
only_the_first_non_nil_install_wins :: proc(t: ^testing.T) {
	reset()
	defer reset()
	testing.expect(t, !install_public(nil))
	testing.expect(t, !public_installed())
	testing.expect(t, install_public(fx_perform))
	testing.expect(t, !install_public(other_perform))
	testing.expect(t, g_public.perform == Public_Perform(fx_perform))
	for route in ([5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}) {
		row, _ := endpoint_of(route)
		testing.expect_value(t, binding(route, row.public_base), Verdict.Ok)
	}
}

@(test)
an_install_widens_no_other_binding_rule :: proc(t: ^testing.T) {
	reset()
	defer reset()
	testing.expect(t, install_public(fx_perform))
	r := adapter.Route.OpenAi
	testing.expect_value(t, binding(r, "https://evil.example/v1"), Verdict.Endpoint_Invalid)
	testing.expect_value(t, binding(r, "https://api.openai.com/v1/"), Verdict.Endpoint_Invalid)
	testing.expect_value(t, check_binding(r, "openai", "openai", "m", "n", BASE, BASE, .Public), Verdict.Model_Mismatch)
	testing.expect_value(t, check_binding(r, "openai", "anthropic", "m", "m", BASE, BASE, .Public), Verdict.Provider_Mismatch)
}

@(private = "file")
fx_stop :: proc(ctx: rawptr) -> httpturn.Stop {
	return (^Fx)(ctx).stop
}

@(private = "file")
fx_now :: proc(ctx: rawptr) -> u64 {
	return 1000
}

@(private = "file")
fx_head :: proc(ctx: rawptr, status: u16) -> bool {
	return status == 200
}

@(private = "file")
fx_bytes :: proc(ctx: rawptr, chunk: []u8) -> bool {
	f := (^Fx)(ctx)
	f.got += copy(f.received[f.got:], chunk)
	return true
}

// One send_proc call over a public exchange, so the buffers can be inspected.
@(private = "file")
send_once :: proc(f: ^Fx, ex: ^Exchange) -> httpturn.Send_Result {
	ex^ = Exchange {
		mode = .Public, route = .OpenAi, model = "m-1", base = BASE, credential = KEY,
		clock = adapter.Clock{ctx = f, now_ms = fx_now}, alloc = context.allocator, response_cap = 65536,
	}
	body := []u8{'{', '}'}
	req := httpturn.Request {
		vendor = .OpenAi, provider = "openai", destination = .Public, base = BASE,
		target = BASE + "/responses", media_type = httpturn.JSON_MEDIA_TYPE, body = body,
	}
	control := httpturn.Control{ctx = f, deadline_ms = 6000, stop = fx_stop}
	return send_proc(ex, req, control, httpturn.Receiver{ctx = f, head = fx_head, bytes = fx_bytes})
}

@(private = "file")
all_zero :: proc(b: []u8) -> bool {
	for v in b {
		if v != 0 {
			return false
		}
	}
	return true
}

@(test)
a_public_send_uses_the_installed_transport_once :: proc(t: ^testing.T) {
	reset()
	defer reset()
	wire := wire_of(OPENAI_STREAM)
	defer delete(wire)
	f := Fx{clean = true, wire = wire}
	g_fx = &f
	testing.expect(t, install_public(fx_perform))
	ex: Exchange
	res := send_once(&f, &ex)
	testing.expect_value(t, res.end, httpturn.Termination.Eof)
	testing.expect_value(t, f.calls, 1)
	testing.expect_value(t, f.route, adapter.Route.OpenAi)
	testing.expect_value(t, string(f.model[:f.model_len]), "m-1")
	testing.expect_value(t, string(f.auth[:f.auth_len]), "Bearer " + KEY)
	testing.expect_value(t, string(f.received[:f.got]), OPENAI_STREAM)
	testing.expect_value(t, ex.counts.dials, 1)
	testing.expect_value(t, ex.counts.writes, 3)
	testing.expect(t, all_zero(ex.auth_buf[:]) && all_zero(ex.raw_buf[:]))
}

@(test)
an_unclean_end_turns_a_complete_response_into_a_failure :: proc(t: ^testing.T) {
	reset()
	defer reset()
	wire := wire_of(OPENAI_STREAM)
	defer delete(wire)
	f := Fx{clean = false, wire = wire}
	g_fx = &f
	testing.expect(t, install_public(fx_perform))
	ex: Exchange
	res := send_once(&f, &ex)
	testing.expect_value(t, res.end, httpturn.Termination.Failure)
	testing.expect(t, res.possible_write)
	testing.expect_value(t, ex.client_err, http.Error.Socket_Io)
	testing.expect_value(t, ex.client_phase, http.Phase.Done)
	testing.expect(t, all_zero(ex.auth_buf[:]) && all_zero(ex.raw_buf[:]))
}

@(test)
each_stop_probe_answers_only_for_its_own_cause :: proc(t: ^testing.T) {
	reset()
	defer reset()
	testing.expect(t, install_public(fx_perform))
	Row :: struct {
		stop:               httpturn.Stop,
		cancelled, revoked: bool,
		end:                httpturn.Termination,
	}
	for row in ([]Row{{.Revoked, false, true, .Revoked}, {.Cancelled, true, false, .Cancelled}}) {
		f := Fx{clean = true, stop_in = row.stop}
		g_fx = &f
		ex: Exchange
		res := send_once(&f, &ex)
		testing.expect_value(t, f.calls, 1)
		testing.expect_value(t, f.saw_cancelled, row.cancelled)
		testing.expect_value(t, f.saw_revoked, row.revoked)
		testing.expect_value(t, res.end, row.end)
		testing.expect(t, all_zero(ex.auth_buf[:]) && all_zero(ex.raw_buf[:]))
	}
}

// The whole sealed turn: Miko accepts the answer only over a clean session.
@(test)
a_sealed_public_turn_accepts_an_answer_only_when_clean :: proc(t: ^testing.T) {
	reset()
	defer reset()
	testing.expect(t, install_public(fx_perform))
	wire := wire_of(OPENAI_STREAM)
	defer delete(wire)
	for clean in ([]bool{true, false}) {
		f := Fx{clean = clean, wire = wire}
		g_fx = &f
		key := strings.clone(KEY)
		defer delete(key)
		in_ := Run_Input {
			route = .OpenAi,
			identity = adapter.Step_Identity{"noko-ai-run", "run", "cli", 1},
			provider = "openai", model = "m-1", endpoint = BASE,
			grant = Grant_Input{provider = "openai", model = "m-1", endpoint = BASE},
			mode = .Public, prompt = "hello", credential = key,
			limits = adapter.Limits{deadline_ms = 5000, absolute_deadline_ms = 6000, clock = adapter.Clock{ctx = &f, now_ms = fx_now}},
		}
		out, facts := run(in_, {}, {}, context.allocator)
		defer adapter.free_step_outcome(&out, context.allocator)
		testing.expect_value(t, f.calls, 1)
		testing.expect_value(t, facts.counts.sends, 1)
		if clean {
			testing.expect_value(t, out.reason, adapter.Reason.None)
			testing.expect_value(t, out.result_text, "ANSWER")
		} else {
			testing.expect(t, out.reason != .None)
			testing.expect_value(t, out.result_text, "")
			testing.expect(t, facts.possible_write)
		}
	}
}
