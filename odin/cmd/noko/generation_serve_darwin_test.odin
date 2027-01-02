#+test
#+build darwin
package main

// Native tests of the generation host. They drive the gate procedures directly
// over real private pipes with a fixed clock and a counting store read. The
// worker thread and the listener are covered by the process tests in
// tests/service_generation.

import "core:c"
import "core:strings"
import "core:sync"
import "core:testing"
import operator "../../operator"
import rs "../../runtimesession"
import sa "../../servingadmission"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

foreign import gen_test_libc "system:c"

@(default_calling_convention = "c")
foreign gen_test_libc {
	@(link_name = "pipe")
	gen_test_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(link_name = "close")
	gen_test_close :: proc(fd: c.int) -> c.int ---
}

GEN_TEST_PORT :: 4242
GEN_TEST_AUTHORITY :: "127.0.0.1:4242"

Gen_Harness :: struct {
	g:    Gen_Serve,
	fake: Fake_Read,
	ctl:  [2]c.int, // the parent writes ctl[1], the host reads ctl[0]
	out:  [2]c.int, // the host writes out[1], the parent reads out[0]
}

// A host at generation 1, call ordinal 1, with its wrapper begun.
@(private = "file")
gen_harness_init :: proc(t: ^testing.T, h: ^Gen_Harness, generation: u64 = 1) {
	h.fake = Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	testing.expect_value(t, gen_test_pipe(&h.ctl), 0)
	testing.expect_value(t, gen_test_pipe(&h.out), 0)
	state, state_ok := sa.init(generation)
	testing.expect(t, state_ok)
	h.g.st = state
	h.g.generation, h.g.root, h.g.run_id = generation, ROOT_SENTINEL, 7
	h.g.inner_read, h.g.inner_ctx = fake_read, rawptr(&h.fake)
	h.g.in_fd, h.g.out_fd = h.ctl[0], h.out[1]
	h.g.fixed_clock, h.g.clock = true, 1000
	for i in 0 ..< len(h.g.token) { h.g.token[i] = 'a' }
	h.g.authority_len = catalog_serve_authority(h.g.authority[:], GEN_TEST_PORT)
	testing.expect_value(t, string(h.g.authority[:h.g.authority_len]), GEN_TEST_AUTHORITY)
	h.g.calls, h.g.ordinal = 1, 1
	testing.expect(t, runtime_server_init(&h.g.conn, ROOT_SENTINEL, 7, gen_read, rawptr(&h.g)))
	testing.expect(t, rs.rs_prepare(&h.g.conn.session, true) && rs.rs_bind(&h.g.conn.session, true) && rs.rs_begin(&h.g.conn.session))
}

@(private = "file")
gen_harness_destroy :: proc(h: ^Gen_Harness) {
	for fd in ([4]c.int{h.ctl[0], h.ctl[1], h.out[0], h.out[1]}) {
		if fd > 2 { _ = gen_test_close(fd) }
	}
}

@(private = "file")
gen_send :: proc(h: ^Gen_Harness, text: string) {
	_ = gen_write_fd(h.ctl[1], raw_data(text), uint(len(text)))
}

@(private = "file")
gen_out_text :: proc(h: ^Gen_Harness) -> string {
	buf: [4096]u8
	total := 0
	for total < len(buf) {
		pfd := Gen_Pollfd{fd = h.out[0], events = GEN_POLLIN}
		if gen_poll(&pfd, 1, 0) != 1 || pfd.revents & GEN_POLLIN == 0 { break }
		got := gen_read_fd(h.out[0], &buf[total], uint(len(buf) - total))
		if got <= 0 { break }
		total += got
	}
	return strings.clone(string(buf[:total]), context.temp_allocator)
}

@(private = "file")
gen_pump :: proc(h: ^Gen_Harness) {
	sync.mutex_lock(&h.g.mu)
	gen_pump_locked(&h.g)
	sync.mutex_unlock(&h.g.mu)
}

@(private = "file")
gen_bearer :: proc(token_char: string = "a") -> string {
	return strings.concatenate({"Bearer ", strings.repeat(token_char, 64, context.temp_allocator)}, context.temp_allocator)
}

@(private = "file")
gen_identify_with :: proc(h: ^Gen_Harness, headers: []transport.Header) -> (rawptr, bool) {
	return gen_identify(rawptr(&h.g), headers, context.temp_allocator)
}

@(private = "file")
gen_good_identify :: proc(t: ^testing.T, h: ^Gen_Harness) -> rawptr {
	headers := [3]transport.Header{
		{"Host", GEN_TEST_AUTHORITY}, {"Authorization", gen_bearer()}, {"X-Noko-Generation", "1"},
	}
	principal, ok := gen_identify_with(h, headers[:])
	testing.expect(t, ok && principal != nil)
	return principal
}

@(private = "file")
gen_query_body :: proc() -> []byte {
	text := strings.concatenate({`{"query":"`, STATUS_QUERY, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
gen_execute_with :: proc(h: ^Gen_Harness, principal: rawptr) -> string {
	response, err := gen_execute(rawptr(&h.g), principal, gen_query_body(), runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "" }
	return strings.clone(string(response.body), context.temp_allocator)
}

@(test)
generation_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	opts, help, ok := generation_serve_parse([]string{"--generation", "3", "--runtime", "7", "--store", "/abs/root"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.generation, u64(3))
	testing.expect_value(t, opts.run_id, u64(7))
	testing.expect_value(t, opts.root, "/abs/root")
	_, help, ok = generation_serve_parse([]string{"--generation", "--help"})
	testing.expect(t, ok && help)
	bad := [][]string {
		{},
		{"--generation"},
		{"--generation", "--help", "extra"},
		{"--generation", "3"},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--once"},
		{"--generation", "3", "--runtime", "7", "--store"},
		{"--generation", "0", "--runtime", "7", "--store", "/abs/root"},
		{"--generation", "03", "--runtime", "7", "--store", "/abs/root"},
		{"--generation", "-3", "--runtime", "7", "--store", "/abs/root"},
		{"--generation", "18446744073709551616", "--runtime", "7", "--store", "/abs/root"},
		{"--generation", "3", "--runtime", "0", "--store", "/abs/root"},
		{"--generation", "3", "--runtime", "07", "--store", "/abs/root"},
		{"--generation", "3", "--store", "/abs/root", "--runtime", "7"},
		{"--runtime", "7", "--generation", "3", "--store", "/abs/root"},
		{"--generation", "3", "--runtime", "7", "--store", "relative/root"},
		{"--generation", "3", "--runtime", "7", "--store", ""},
		{"--generation", "3", "--runtime", "7", "--store", "/abs/root", "--generation", "4"},
		{"--catalog", "--generation", "3"},
	}
	for tail in bad {
		_, tail_help, tail_ok := generation_serve_parse(tail)
		testing.expectf(t, !tail_ok && !tail_help, "accepted %v", tail)
	}
}

@(test)
generation_mode_is_registered_after_every_earlier_operation :: proc(t: ^testing.T) {
	testing.expect_value(t, int(operator.Operation.Serve_Generation), 99)
	testing.expect_value(t, int(operator.Operation.Serve_Runtime), 70)
	e, ok := operator.lookup("noko.workflow.serve.generation")
	testing.expect(t, ok && e.op == .Serve_Generation && e.grant == .Loopback)
	testing.expect(t, strings.has_prefix(GEN_HELP, GEN_USAGE))
	testing.expect(t, strings.contains(e.offline, "noko workflow serve --generation --help"))
}

@(test)
generation_identify_queues_one_authenticated_slot_and_announces_it :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	principal := gen_good_identify(t, &h)
	testing.expect_value(t, principal, runtime_principal(&h.g.conn))
	testing.expect_value(t, h.g.st.queued, u8(1))
	testing.expect_value(t, h.g.st.ticket, u64(1))
	testing.expect_value(t, gen_out_text(&h), "QUEUED 1 1\n")
	// The one slot is taken. A second request of the same call is refused.
	headers := [3]transport.Header{{"host", GEN_TEST_AUTHORITY}, {"AUTHORIZATION", gen_bearer()}, {"x-noko-generation", "1"}}
	_, again := gen_identify_with(&h, headers[:])
	testing.expect(t, !again)
	testing.expect_value(t, gen_out_text(&h), "")
	testing.expect(t, sa.invariant(&h.g.st))
}

@(test)
generation_identify_refuses_bad_credentials_and_generations_without_queueing :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	good_host := transport.Header{"Host", GEN_TEST_AUTHORITY}
	good_auth := transport.Header{"Authorization", gen_bearer()}
	good_gen := transport.Header{"X-Noko-Generation", "1"}
	cases := [][]transport.Header {
		{good_host, good_auth},
		{good_host, good_auth, {"X-Noko-Generation", "2"}},
		{good_host, good_auth, {"X-Noko-Generation", "01"}},
		{good_host, good_auth, {"X-Noko-Generation", "0"}},
		{good_host, good_auth, {"X-Noko-Generation", "+1"}},
		{good_host, good_auth, {"X-Noko-Generation", ""}},
		{good_host, good_auth, good_gen, good_gen},
		{good_host, good_auth, good_gen, {"x-noko-generation", "2"}},
		{good_host, {"Authorization", gen_bearer("b")}, good_gen},
		{good_host, {"Authorization", "Bearer short"}, good_gen},
		{good_host, {"Authorization", strings.repeat("a", 71, context.temp_allocator)}, good_gen},
		{good_host, good_gen},
		{good_host, good_auth, good_auth, good_gen},
		{{"Host", "127.0.0.1:4243"}, good_auth, good_gen},
		{good_auth, good_gen},
		{good_host, good_host, good_auth, good_gen},
	}
	for headers, i in cases {
		principal, ok := gen_identify_with(&h, headers)
		testing.expectf(t, !ok && principal == nil, "case %d identified", i)
		testing.expectf(t, h.g.st.queued == 0 && h.g.st.running == 0, "case %d queued", i)
	}
	testing.expect_value(t, gen_out_text(&h), "")
	testing.expect_value(t, h.fake.calls, 0)
	// A retired generation refuses even a perfect request.
	gen_send(&h, "RETIRE 1\n")
	_, retired_ok := gen_identify_with(&h, []transport.Header{good_host, good_auth, good_gen})
	testing.expect(t, !retired_ok)
	testing.expect_value(t, gen_out_text(&h), "")
}

@(test)
generation_execute_runs_the_one_read_for_the_queued_ticket :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	principal := gen_good_identify(t, &h)
	text := gen_execute_with(&h, principal)
	testing.expect(t, strings.contains(text, `"sessionId":"7"`) && strings.contains(text, `"revision":"3"`), text)
	testing.expect_value(t, h.g.executes, 1)
	testing.expect_value(t, h.g.reads, 1)
	testing.expect_value(t, h.fake.calls, 1)
	testing.expect_value(t, h.fake.root_seen, ROOT_SENTINEL)
	testing.expect_value(t, h.g.st.running, u8(1))
	testing.expect(t, h.g.st.read_granted)
	gen_call_end(&h.g, .None)
	testing.expect(t, h.g.st.running == 0 && h.g.st.queued == 0 && h.g.st.ticket == 0)
	testing.expect_value(t, h.g.conn.session.read, rs.Read_State.Succeeded)
	testing.expect(t, !h.g.failed)
	// The whole text of the output is the one QUEUED line, no private value.
	testing.expect_value(t, gen_out_text(&h), "QUEUED 1 1\n")
}

@(test)
generation_execute_denies_foreign_principal_closed_lease_and_retirement_before_any_read :: proc(t: ^testing.T) {
	// A foreign or missing principal.
	other: u8
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		_ = gen_good_identify(t, &h)
		for who in ([]rawptr{nil, rawptr(&other), rawptr(&h.g)}) {
			text := gen_execute_with(&h, who)
			testing.expect(t, !strings.contains(text, "sessionId"), text)
		}
		testing.expect(t, h.g.executes == 0 && h.fake.calls == 0 && h.g.st.queued == 1)
	}
	// A close lease arriving after QUEUED and before the start.
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		principal := gen_good_identify(t, &h)
		gen_send(&h, "CLOSE 1 5\n")
		text := gen_execute_with(&h, principal)
		testing.expect(t, !strings.contains(text, "sessionId"), text)
		testing.expect(t, h.g.executes == 0 && h.g.reads == 0 && h.fake.calls == 0)
		testing.expect_value(t, gen_out_text(&h), "QUEUED 1 1\nACK 1 5 CLOSED 0 1\n")
		gen_call_end(&h.g, .None)
		testing.expect(t, h.g.st.queued == 0 && h.g.st.lease_live)
		// Reopen. A fresh call serves the fresh reader.
		gen_send(&h, "OPEN 1 5\n")
		gen_pump(&h)
		testing.expect_value(t, gen_out_text(&h), "ACK 1 5 OPEN 0 0\n")
		h.g.calls, h.g.ordinal = 2, 2
		testing.expect(t, runtime_server_init(&h.g.conn, ROOT_SENTINEL, 7, gen_read, rawptr(&h.g)))
		testing.expect(t, rs.rs_prepare(&h.g.conn.session, true) && rs.rs_bind(&h.g.conn.session, true) && rs.rs_begin(&h.g.conn.session))
		again := gen_good_identify(t, &h)
		fresh := gen_execute_with(&h, again)
		testing.expect(t, strings.contains(fresh, `"sessionId":"7"`), fresh)
		testing.expect_value(t, h.fake.calls, 1)
		gen_call_end(&h.g, .None)
	}
	// Retirement between the accept and the dispatch.
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		principal := gen_good_identify(t, &h)
		gen_send(&h, "RETIRE 1\nCLOSE 1 9\nOPEN 1 9\n")
		text := gen_execute_with(&h, principal)
		testing.expect(t, !strings.contains(text, "sessionId"), text)
		testing.expect(t, h.g.executes == 0 && h.fake.calls == 0 && h.g.st.retired)
		// No ACK follows a retirement, trailing controls included.
		testing.expect_value(t, gen_out_text(&h), "QUEUED 1 1\n")
		gen_call_end(&h.g, .None)
		testing.expect(t, h.g.st.queued == 0 && h.g.st.running == 0 && !h.g.failed)
	}
	// Control end of input after the accept.
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		principal := gen_good_identify(t, &h)
		_ = gen_test_close(h.ctl[1])
		h.ctl[1] = -1
		text := gen_execute_with(&h, principal)
		testing.expect(t, !strings.contains(text, "sessionId"), text)
		testing.expect(t, h.g.executes == 0 && h.fake.calls == 0 && h.g.st.retired && h.g.eof && !h.g.failed)
		gen_call_end(&h.g, .None)
	}
}

@(test)
generation_read_gate_grants_once_and_never_after_revocation :: proc(t: ^testing.T) {
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		_ = gen_good_identify(t, &h)
		testing.expect(t, sa.start(&h.g.st, 1, 1, 1000))
		status, ok := gen_read(rawptr(&h.g), ROOT_SENTINEL, 7)
		testing.expect(t, ok && status.session_id == 7)
		_, second := gen_read(rawptr(&h.g), ROOT_SENTINEL, 7)
		testing.expect(t, !second)
		testing.expect_value(t, h.g.reads, 1)
		testing.expect_value(t, h.fake.calls, 1)
	}
	{
		// Retirement after the start and before the read gate: control wins.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		_ = gen_good_identify(t, &h)
		testing.expect(t, sa.start(&h.g.st, 1, 1, 1000))
		gen_send(&h, "RETIRE 1\n")
		_, ok := gen_read(rawptr(&h.g), ROOT_SENTINEL, 7)
		testing.expect(t, !ok)
		testing.expect(t, h.g.reads == 0 && h.fake.calls == 0 && h.g.st.running == 1 && h.g.st.retired)
		gen_call_end(&h.g, .None)
		testing.expect(t, h.g.st.running == 0)
	}
	{
		// A wrong ticket never reads. A missing inner read never panics.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		_ = gen_good_identify(t, &h)
		testing.expect(t, sa.start(&h.g.st, 1, 1, 1000))
		h.g.ordinal = 2
		_, wrong := gen_read(rawptr(&h.g), ROOT_SENTINEL, 7)
		testing.expect(t, !wrong && h.fake.calls == 0)
		h.g.ordinal = 1
		h.g.inner_read = nil
		_, none := gen_read(rawptr(&h.g), ROOT_SENTINEL, 7)
		testing.expect(t, !none && h.fake.calls == 0)
		_, no_host := gen_read(nil, ROOT_SENTINEL, 7)
		testing.expect(t, !no_host)
	}
}

@(test)
generation_controls_ack_exact_lines_and_a_stale_generation_is_silent :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	gen_send(&h, "CLOSE 1 5\nCONFIRM 1 5\nCONFIRM 1 6\nCLOSE 2 9\nOPEN 3 9\nRETIRE 4\nCLOSE 1 7 600\nOPEN 1 8\nCONFIRM 1 7\n")
	gen_pump(&h)
	want := "ACK 1 5 CLOSED 0 0\nACK 1 5 CLOSED 0 0\nACK 1 6 EXPIRED 0 0\nACK 1 7 CLOSED 0 0\nACK 1 8 OPEN 0 0\nACK 1 7 EXPIRED 0 0\n"
	testing.expect_value(t, gen_out_text(&h), want)
	testing.expect(t, !h.g.st.retired && !h.g.failed && h.g.stale_notes == 3)
	// Counts in an ACK are the real ones after the transition.
	_ = gen_good_identify(t, &h)
	testing.expect_value(t, gen_out_text(&h), "QUEUED 1 1\n")
	gen_send(&h, "CLOSE 1 11 1\n")
	gen_pump(&h)
	testing.expect_value(t, gen_out_text(&h), "ACK 1 11 CLOSED 0 1\n")
	// A lease expires exactly at its deadline on the monotonic clock.
	h.g.clock = 1000 + sa.NS_PER_SECOND - 1
	gen_send(&h, "CONFIRM 1 11\n")
	gen_pump(&h)
	testing.expect_value(t, gen_out_text(&h), "ACK 1 11 CLOSED 0 1\n")
	h.g.clock = 1000 + sa.NS_PER_SECOND
	gen_send(&h, "CONFIRM 1 11\n")
	gen_pump(&h)
	testing.expect_value(t, gen_out_text(&h), "ACK 1 11 EXPIRED 0 1\n")
	testing.expect(t, sa.invariant(&h.g.st))
}

@(test)
generation_control_end_revokes_and_a_partial_end_fails :: proc(t: ^testing.T) {
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, "OPEN 1 1\n")
		_ = gen_test_close(h.ctl[1])
		h.ctl[1] = -1
		gen_pump(&h)
		testing.expect(t, h.g.eof && h.g.st.retired && !h.g.failed)
		testing.expect_value(t, gen_out_text(&h), "ACK 1 1 OPEN 0 0\n")
	}
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, "OPEN 1")
		_ = gen_test_close(h.ctl[1])
		h.ctl[1] = -1
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.st.retired && h.g.reason == "control" && h.g.code == 1)
		testing.expect_value(t, gen_out_text(&h), "")
	}
}

@(test)
generation_malformed_overlong_and_excess_controls_fail_closed :: proc(t: ^testing.T) {
	bad := [?]string{"BOGUS\n", "OPEN 1\n", "OPEN 01 1\n", "CLOSE 1 1 x\n", "\n", "open 1 1\n", "OPEN 1 1 \n"}
	for line in bad {
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, line)
		gen_pump(&h)
		testing.expectf(t, h.g.failed && h.g.st.retired && h.g.reason == "control", "accepted %q", line)
	}
	{
		// 128 bytes without a line feed.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, strings.repeat("A", sa.MAX_LINE, context.temp_allocator))
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.reason == "control")
	}
	{
		// A 127 byte line is still too long to parse and fails, a 129 byte line too.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, strings.concatenate({strings.repeat("A", 127, context.temp_allocator), "\n"}, context.temp_allocator))
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.reason == "control")
	}
	{
		// 64 controls are served and the 65th fails, the final allowed one first.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		for _ in 0 ..< GEN_MAX_CONTROLS {
			gen_send(&h, "OPEN 1 1\n")
			gen_pump(&h)
			testing.expect(t, !h.g.failed)
			_ = gen_out_text(&h)
		}
		testing.expect_value(t, h.g.controls, GEN_MAX_CONTROLS)
		gen_send(&h, "OPEN 1 1\n")
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.st.retired && h.g.reason == "control")
		testing.expect_value(t, gen_out_text(&h), "")
	}
}

@(test)
generation_output_budget_and_a_full_pipe_fail_closed :: proc(t: ^testing.T) {
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		h.g.out_bytes = GEN_MAX_OUT - 3
		gen_send(&h, "OPEN 1 1\n")
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.reason == "output" && h.g.st.retired)
		testing.expect_value(t, gen_out_text(&h), "")
	}
	{
		// Fill the pipe until it is no longer writable. The next ACK is refused, not blocked.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		chunk := strings.repeat("x", 512, context.temp_allocator)
		for _ in 0 ..< 4096 {
			pfd := Gen_Pollfd{fd = h.out[1], events = GEN_POLLOUT}
			if gen_poll(&pfd, 1, 0) != 1 || pfd.revents != GEN_POLLOUT { break }
			_ = gen_write_fd(h.out[1], raw_data(chunk), 512)
		}
		gen_send(&h, "OPEN 1 1\n")
		gen_pump(&h)
		testing.expect(t, h.g.failed && h.g.reason == "output" && h.g.st.retired)
	}
}

@(test)
generation_call_end_releases_only_its_own_slot_and_settles_a_granted_read :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	_ = gen_good_identify(t, &h)
	testing.expect(t, sa.start(&h.g.st, 1, 1, 1000))
	// A granted read that the call never settled becomes Unavailable.
	testing.expect(t, rs.rs_check(&h.g.conn.session, true) && rs.rs_dispatch(&h.g.conn.session))
	gen_call_end(&h.g, .Io)
	testing.expect_value(t, h.g.conn.session.read, rs.Read_State.Unavailable)
	testing.expect(t, h.g.st.running == 0 && h.g.st.queued == 0 && !h.g.failed)
	// A later call's slot survives a late end of an older ordinal.
	h.g.ordinal = 2
	testing.expect(t, sa.queue(&h.g.st, 1, 2, 1000))
	h.g.ordinal = 1
	gen_call_end(&h.g, .None)
	testing.expect(t, h.g.st.queued == 1 && h.g.st.ticket == 2)
	// A fatal transport error revokes the generation.
	h.g.ordinal = 2
	gen_call_end(&h.g, .Out_Of_Memory)
	testing.expect(t, h.g.failed && h.g.reason == "serve" && h.g.st.retired && h.g.st.queued == 0)
	gen_conn_release(&h.g)
}

@(test)
generation_bootstrap_reads_exactly_one_line_and_leaves_control_in_the_pipe :: proc(t: ^testing.T) {
	{
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		line := strings.concatenate({strings.repeat("ab01", 16, context.temp_allocator), "\nCLOSE 1 4\n"}, context.temp_allocator)
		gen_send(&h, line)
		testing.expect(t, gen_boot_secret(&h.g))
		testing.expect_value(t, string(h.g.token[:]), strings.repeat("ab01", 16, context.temp_allocator))
		gen_pump(&h)
		testing.expect_value(t, gen_out_text(&h), "ACK 1 4 CLOSED 0 0\n")
	}
	bad := []string {
		strings.concatenate({strings.repeat("a", 63, context.temp_allocator), "\n"}, context.temp_allocator),
		strings.concatenate({strings.repeat("A", 64, context.temp_allocator), "\n"}, context.temp_allocator),
		strings.concatenate({strings.repeat("g", 64, context.temp_allocator), "\n"}, context.temp_allocator),
		strings.concatenate({strings.repeat("a", 64, context.temp_allocator), "x"}, context.temp_allocator),
		strings.concatenate({strings.repeat("a", 64, context.temp_allocator), "\r"}, context.temp_allocator),
	}
	for line, i in bad {
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, line)
		_ = gen_test_close(h.ctl[1])
		h.ctl[1] = -1
		testing.expectf(t, !gen_boot_secret(&h.g), "case %d accepted", i)
	}
	{
		// Past the absolute bootstrap limit nothing is read at all.
		h: Gen_Harness
		gen_harness_init(t, &h)
		defer gen_harness_destroy(&h)
		gen_send(&h, strings.concatenate({strings.repeat("a", 64, context.temp_allocator), "\n"}, context.temp_allocator))
		h.g.clock = GEN_BOOT_NS
		testing.expect(t, !gen_boot_secret(&h.g))
	}
}

@(test)
generation_streams_must_be_private_pipes :: proc(t: ^testing.T) {
	h: Gen_Harness
	gen_harness_init(t, &h)
	defer gen_harness_destroy(&h)
	testing.expect(t, gen_private_pipes(h.ctl[0], h.out[1]))
	testing.expect(t, !gen_private_pipes(-1, h.out[1]))
	testing.expect(t, !gen_private_pipes(h.ctl[0], -1))
}
