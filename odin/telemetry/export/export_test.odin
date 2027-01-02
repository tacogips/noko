#+test
package telemetry_export

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import telemetry ".."

// Fails the allocation numbered fail_at and every later one.
@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	count:   int, // atomic
	fail_at: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if sync.atomic_add(&f.count, 1) + 1 >= f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
resolve_loopback :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	out[0] = transport.ipv4(127, 0, 0, 1)
	return 1
}

@(private = "file")
SHORT :: transport.Limits{connect = 500 * time.Millisecond, total = 2 * time.Second}

@(private = "file")
code_of :: proc(c: ^transport.Client, url: string, credential: Maybe(transport.Credential) = nil) -> transport.Code {
	response, failure := transport.perform(c, {method = .GET, url = url, limits = SHORT, credential = credential})
	transport.response_destroy(&response)
	return failure.code
}

// A test's own object. ok is false, and nothing is owned, when it is refused.
@(private = "file")
made :: proc($T: typeid, a := context.allocator) -> (^T, bool) {
	p, err := new(T, a)
	return p, err == nil && p != nil
}

@(private = "file")
refuse_setup :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
addresses_become_one_trace_url :: proc(t: ^testing.T) {
	Row :: struct {
		address, url: string,
	}
	good := [?]Row{
		{"http://localhost:4318", "http://127.0.0.1:4318/v1/traces"},
		{"HTTP://LocalHost:4318", "http://127.0.0.1:4318/v1/traces"},
		{"http://[::1]:4318/", "http://[::1]:4318/v1/traces"},
		{"https://c.example/otlp//", "https://c.example/otlp/v1/traces"},
	}
	_, exporter_made := made(Exporter, mem.Allocator{refuse_setup, nil})
	_, recorder_made := made(telemetry.Recorder, mem.Allocator{refuse_setup, nil})
	testing.expect(t, !exporter_made && !recorder_made, "a refused setup was taken for an object")
	e, ok := made(Exporter)
	if !testing.expect(t, ok) {return}
	defer free(e)
	for row in good {
		testing.expectf(t, open(e, row.address) == .Ok, "%s", row.address)
		testing.expect_value(t, string(e.url[:e.url_n]), row.url)
		testing.expect_value(t, e.total, FLUSH_TOTAL)
	}
	for address in ([]string{"", "not a url", "ftp://c.example", "https://user:pw@c.example", "https://@c.example", "https://c.example/?a=1", "https://c.example/#f", "http://127.0.0.1:0", "http://127.0.0.1:4318/a b"}) {
		testing.expectf(t, open(e, address) == .Invalid, "%s", address)
		testing.expect_value(t, e.url_n, 0)
	}
	for address in ([]string{"http://example.test", "http://10.0.0.5:4318", "http://localhost.example.test"}) {
		testing.expectf(t, open(e, address) == .Plain_Remote, "%s", address)
	}
}

@(test)
only_the_chosen_authority_is_reachable :: proc(t: ^testing.T) {
	// Port 1 on loopback is closed, so the one allowed authority ends in Connect.
	endpoint, code := transport.endpoint_of("http://127.0.0.1:1/v1/traces")
	if !testing.expect_value(t, code, transport.Code.None) {return}
	client: transport.Client
	if !testing.expect_value(t, transport.client_open(&client, {endpoint = &endpoint}), transport.Code.None) {return}
	defer transport.client_close(&client)
	testing.expect_value(t, code_of(&client, "http://127.0.0.1:1/v1/traces"), transport.Code.Connect)
	testing.expect_value(t, code_of(&client, "http://127.0.0.1:2/v1/traces"), transport.Code.Host_Refused)
	testing.expect_value(t, code_of(&client, "http://127.0.0.2:1/v1/traces"), transport.Code.Host_Refused)
	testing.expect_value(t, code_of(&client, "https://127.0.0.1:1/v1/traces"), transport.Code.Host_Refused)

	value, made := secret.make_secret("abc")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&value)
	credential := transport.Credential{host = "127.0.0.1:1", header = "Authorization", prefix = "Bearer ", value = value}
	testing.expect_value(t, code_of(&client, "http://127.0.0.1:1/v1/traces", credential), transport.Code.Invalid_Request)

	hosts := []string{"collector.test"}
	other: transport.Client
	testing.expect_value(t, transport.client_open(&other, {endpoint = &endpoint, hosts = hosts}), transport.Code.Invalid_Request)
	testing.expect_value(t, transport.client_open(&other, {endpoint = &endpoint, any_host = true}), transport.Code.Invalid_Request)

	// The zero Endpoint reaches nothing.
	none: transport.Endpoint
	if !testing.expect_value(t, transport.client_open(&other, {endpoint = &none}), transport.Code.None) {return}
	defer transport.client_close(&other)
	testing.expect_value(t, code_of(&other, "http://127.0.0.1:1/v1/traces"), transport.Code.Host_Refused)
}

@(test)
a_private_address_needs_the_users_choice :: proc(t: ^testing.T) {
	setup := transport.Test_Setup{resolve = resolve_loopback}
	hosts := []string{"collector.test"}
	listed: transport.Client
	if !testing.expect_value(t, transport.client_open(&listed, {hosts = hosts, test = &setup}), transport.Code.None) {return}
	defer transport.client_close(&listed)
	testing.expect_value(t, code_of(&listed, "https://collector.test/x"), transport.Code.Address_Refused)

	// The same answer is reachable once the user typed the name; literals too.
	for url in ([]string{"https://collector.test:1/x", "https://127.0.0.1:1/x", "http://[::1]:1/x"}) {
		endpoint, code := transport.endpoint_of(url)
		if !testing.expect_value(t, code, transport.Code.None) {return}
		chosen: transport.Client
		if !testing.expect_value(t, transport.client_open(&chosen, {endpoint = &endpoint, test = &setup}), transport.Code.None) {return}
		testing.expectf(t, code_of(&chosen, url) == .Connect, "%s", url)
		transport.client_close(&chosen)
	}
}

@(test)
losses_are_counted_and_named :: proc(t: ^testing.T) {
	dst: [192]u8
	testing.expect_value(t, render_loss(dst[:], {lost = 4, code = .Connect}), "noko: traces: 4 of 4 spans were not delivered: connection failed\n")
	testing.expect_value(t, render_loss(dst[:], {sent = 2, lost = 1, status = 503}), "noko: traces: 1 of 3 spans were not delivered: HTTP 503\n")
	testing.expect_value(t, render_loss(dst[:], {sent = 3, lost = 2}), "noko: traces: 2 of 5 spans were not delivered: buffer full\n")
	testing.expect_value(t, render_loss(dst[:], {sent = 3}), "")

	recorder, recorder_ok := made(telemetry.Recorder)
	if !testing.expect(t, recorder_ok) {return}
	defer free(recorder)
	if !testing.expect(t, telemetry.recorder_open(recorder, 8, "run", 1, context.allocator)) {return}
	defer telemetry.recorder_destroy(recorder)
	key := telemetry.Key{serial = 1, attempt = 1}
	telemetry.step_begin(recorder, key, "s", "literal")
	telemetry.step_end(recorder, key, "success", "")
	telemetry.run_end(recorder, "succeeded", "")

	exporter, exporter_ok := made(Exporter)
	if !testing.expect(t, exporter_ok) {return}
	defer free(exporter)
	if !testing.expect_value(t, open(exporter, "http://127.0.0.1:1"), Open_Status.Ok) {return}
	// A failure of any allocation loses both spans and leaks nothing.
	for fail_at in 1 ..= 8 {
		failing := Failing{backing = context.allocator, fail_at = fail_at}
		result := flush(exporter, recorder, "noko-cli", {failing_proc, &failing})
		testing.expectf(t, result.sent == 0 && result.lost == 2 && result.code != .None, "fail at %d: %v", fail_at, result)
		if fail_at == 1 {testing.expect_value(t, result.code, transport.Code.Memory)}
	}
	result := flush(exporter, recorder, "noko-cli", context.allocator)
	testing.expect(t, result.sent == 0 && result.lost == 2 && result.code == .Connect)
	exporter.total = 0
	result = flush(exporter, recorder, "noko-cli", context.allocator)
	testing.expect(t, result.lost == 2 && result.code == .Timeout)
}

// A scripted clock, one reading per question, and a POST that only records.
@(private = "file")
Timed :: struct {
	readings: []time.Duration,
	asked:    int,
	posts:    int,
	budgets:  [2]time.Duration,
}

@(private = "file")
timed_elapsed :: proc(ctx: rawptr) -> time.Duration {
	s := (^Timed)(ctx)
	at := s.readings[min(s.asked, len(s.readings) - 1)]
	s.asked += 1
	return at
}

@(private = "file")
timed_post :: proc(ctx: rawptr, request: transport.Request) -> (int, transport.Code) {
	s := (^Timed)(ctx)
	if s.posts < len(s.budgets) {s.budgets[s.posts] = request.limits.total}
	s.posts += 1
	return 200, .None
}

// The budget starts with the call and is read again before each POST. 513 steps
// and the run are two batches of at most BATCH_SPANS.
@(test)
the_budget_covers_setup_and_encoding :: proc(t: ^testing.T) {
	STEPS :: BATCH_SPANS + 1
	SPANS :: u64(STEPS + 1)
	recorder, recorder_ok := made(telemetry.Recorder)
	if !testing.expect(t, recorder_ok) {return}
	defer free(recorder)
	if !testing.expect(t, telemetry.recorder_open(recorder, STEPS + 8, "run", 1, context.allocator)) {return}
	defer telemetry.recorder_destroy(recorder)
	for i in 0 ..< STEPS {
		key := telemetry.Key{serial = u32(i + 1), attempt = 1}
		telemetry.step_begin(recorder, key, "s", "literal")
		telemetry.step_end(recorder, key, "success", "")
	}
	telemetry.run_end(recorder, "succeeded", "")
	exporter, exporter_ok := made(Exporter)
	if !testing.expect(t, exporter_ok) {return}
	defer free(exporter)
	if !testing.expect_value(t, open(exporter, "http://127.0.0.1:1"), Open_Status.Ok) {return}
	testing.expect_value(t, exporter.total, 5 * time.Second)

	S :: time.Second
	Row :: struct {
		name:     string,
		readings: []time.Duration, // before and after the encoding of each batch
		posts:    int,
		sent:     u64,
		budgets:  [2]time.Duration,
	}
	rows := [?]Row{
		{"used up by setup", {6 * S}, 0, 0, {}},
		{"used up by the first encoding", {0, 5 * S}, 0, 0, {}},
		{"used up by the second encoding", {0, 1 * S, 2 * S, 6 * S}, 1, u64(BATCH_SPANS), {4 * S, 0}},
		{"timely", {0, 1 * S, 2 * S, 3 * S}, 2, SPANS, {4 * S, 2 * S}},
	}
	for row in rows {
		timed := Timed{readings = row.readings}
		exporter.seam = {ctx = &timed, elapsed = timed_elapsed, post = timed_post}
		result := flush(exporter, recorder, "noko-cli", context.allocator)
		testing.expectf(t, timed.posts == row.posts, "%s: %d posts", row.name, timed.posts)
		testing.expectf(t, result.sent == row.sent && result.lost == SPANS - row.sent, "%s: %v", row.name, result)
		testing.expectf(t, result.code == (transport.Code.None if row.sent == SPANS else .Timeout), "%s: %v", row.name, result.code)
		testing.expectf(t, timed.budgets == row.budgets, "%s: budgets %v", row.name, timed.budgets)
	}
}
