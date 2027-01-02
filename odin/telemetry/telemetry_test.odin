#+test
package telemetry

// Expected values are written by hand from
// docs/migration/noko-otlp-traces.md, never taken from the encoder.

import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
fake_clock :: proc(ctx: rawptr) -> u64 {
	return (^u64)(ctx)^
}

@(private = "file")
Counter :: struct {
	calls: u8,
}

// Call n fills every byte with n.
@(private = "file")
counting_ids :: proc(ctx: rawptr, dst: []u8) {
	c := (^Counter)(ctx)
	c.calls += 1
	for i in 0 ..< len(dst) {dst[i] = c.calls}
}

@(private = "file")
zero_ids :: proc(ctx: rawptr, dst: []u8) {
	for i in 0 ..< len(dst) {dst[i] = 0}
}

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
config_of :: proc(c: ^Config, env: Env) -> State {
	config_from(c, env)
	return c.state
}

@(test)
off_unless_an_address_is_set :: proc(t: ^testing.T) {
	c := new(Config)
	defer free(c)
	testing.expect_value(t, config_of(c, {}), State.Off)
	testing.expect_value(t, config_of(c, {noko_endpoint = "", otel_endpoint = ""}), State.Off)
	testing.expect_value(t, config_of(c, {noko_endpoint = "", otel_endpoint = "http://127.0.0.1:1"}), State.Off)
	testing.expect_value(t, config_of(c, {disabled = "TRUE", noko_endpoint = "http://127.0.0.1:1", buffer_records = "x"}), State.Off)
	testing.expect_value(t, config_of(c, {disabled = "false", noko_endpoint = "http://127.0.0.1:1"}), State.On)

	testing.expect_value(t, config_of(c, {noko_endpoint = "http://127.0.0.1:1", otel_endpoint = "http://127.0.0.1:2"}), State.On)
	testing.expect_value(t, c.source, "NOKO_OTEL_ENDPOINT")
	testing.expect_value(t, config_address(c), "http://127.0.0.1:1")
	testing.expect_value(t, config_of(c, {otel_endpoint = "http://127.0.0.1:2"}), State.On)
	testing.expect_value(t, c.source, "OTEL_EXPORTER_OTLP_ENDPOINT")
	testing.expect_value(t, config_address(c), "http://127.0.0.1:2")

	long := strings.repeat("a", 1025, context.temp_allocator)
	testing.expect_value(t, config_of(c, {noko_endpoint = long}), State.Bad_Address)
	testing.expect_value(t, config_of(c, {noko_endpoint = long[:1024]}), State.On)
}

@(test)
capacity_and_service_rules :: proc(t: ^testing.T) {
	c := new(Config)
	defer free(c)
	address := "http://127.0.0.1:1"
	for bad in ([]string{"0", "-1", "+5", " 5", "2147483648", "99999999999999999999", ""}) {
		testing.expectf(t, config_of(c, {noko_endpoint = address, buffer_records = bad}) == .Bad_Capacity, "%q", bad)
	}
	testing.expect_value(t, config_of(c, {noko_endpoint = address, buffer_records = "1"}), State.On)
	testing.expect_value(t, c.capacity, 1)
	testing.expect_value(t, config_of(c, {noko_endpoint = address, buffer_records = "2147483647"}), State.On)
	testing.expect_value(t, c.capacity, 2147483647)

	testing.expect_value(t, config_of(c, {noko_endpoint = address}), State.On)
	testing.expect_value(t, c.capacity, 2048)
	testing.expect_value(t, config_service(c), "noko-cli")
	config_from(c, {noko_endpoint = address, service_name = ""})
	testing.expect_value(t, config_service(c), "noko-cli")
	config_from(c, {noko_endpoint = address, service_name = "My-Session"})
	testing.expect_value(t, config_service(c), "[REDACTED]")
	// Two bytes each: 256 characters are kept.
	config_from(c, {noko_endpoint = address, service_name = strings.repeat("é", 300, context.temp_allocator)})
	testing.expect_value(t, c.service_n, 512)
}

@(test)
each_sensitive_word_redacts_in_any_case :: proc(t: ^testing.T) {
	words := [?]string{"TOKEN", "SECRET", "PASSWORD", "AUTHORIZATION", "COOKIE", "APIKEY", "API_KEY", "API-KEY", "SESSION"}
	dst: [64]u8
	for word in words {
		text := strings.concatenate({"my", word, "x"}, context.temp_allocator)
		n := scrub(dst[:], text)
		testing.expectf(t, string(dst[:n]) == "[REDACTED]", "%s", word)
		lower := strings.to_lower(text, context.temp_allocator)
		n = scrub(dst[:], lower)
		testing.expectf(t, string(dst[:n]) == "[REDACTED]", "%s", lower)
	}
	for plain in ([]string{"tokyo", "passage", "ses-sion"}) {
		n := scrub(dst[:], plain)
		testing.expect_value(t, string(dst[:n]), plain)
	}
}

@(test)
the_ring_equals_a_plain_list :: proc(t: ^testing.T) {
	clock: u64 = 1000
	r := new(Recorder)
	defer free(r)
	for capacity in 1 ..= 4 {
		for count in 0 ..= 9 {
			if !testing.expect(t, recorder_open(r, capacity, "run", 1, context.allocator, {ctx = &clock, now = fake_clock})) {return}
			for i in 0 ..< count {
				key := Key{serial = u32(i + 1), step = u32(i), attempt = u64(i + 1)}
				step_begin(r, key, "s", "literal")
				step_end(r, key, "success", "")
			}
			kept := min(count, capacity)
			testing.expectf(t, recorder_len(r) == kept, "%d/%d len %d", capacity, count, recorder_len(r))
			testing.expectf(t, r.dropped == u64(max(0, count - capacity)), "%d/%d dropped %d", capacity, count, r.dropped)
			// The list holds attempts 1..count; the newest kept stay in order.
			for j in 0 ..< kept {
				span := recorder_at(r, j)
				testing.expectf(t, span.count == u64(count - kept + j + 1), "%d/%d at %d: %d", capacity, count, j, span.count)
			}
			run_end(r, "succeeded", "")
			last := recorder_at(r, recorder_len(r) - 1)
			testing.expect(t, last != nil && last.root)
			recorder_destroy(r)
		}
	}

	// A growth that fails loses only its own span, wherever it happens.
	for fail_at in 1 ..= 6 {
		failing := Failing{backing = context.allocator, fail_at = fail_at}
		allocator := mem.Allocator{failing_proc, &failing}
		if !testing.expect(t, recorder_open(r, 64, "run", 1, allocator, {ctx = &clock, now = fake_clock})) {return}
		for i in 0 ..< 40 {
			key := Key{serial = u32(i + 1), attempt = 1}
			step_begin(r, key, "s", "literal")
			step_end(r, key, "success", "")
		}
		testing.expectf(t, u64(recorder_len(r)) + r.dropped == 40, "fail at %d: %d + %d", fail_at, recorder_len(r), r.dropped)
		if fail_at == 1 {testing.expect_value(t, recorder_len(r), 0)}
		recorder_destroy(r)
	}
	testing.expect(t, !recorder_open(r, 0, "run", 1, context.allocator))
	recorder_destroy(r)
	recorder_destroy(r)
}

@(test)
steps_begin_and_end_once :: proc(t: ^testing.T) {
	clock: u64 = 1000
	r := new(Recorder)
	defer free(r)
	if !testing.expect(t, recorder_open(r, 100, "run", 7, context.allocator, {ctx = &clock, now = fake_clock})) {return}
	defer recorder_destroy(r)
	a := Key{serial = 1, step = 0, attempt = 1}
	b := Key{serial = 2, step = 1, attempt = 1}
	step_begin(r, a, "a", "AGENT")
	step_begin(r, b, "b", "Command")
	step_begin(r, a, "a", "AGENT")
	step_end(r, {serial = 9, step = 9, attempt = 9}, "success", "")
	testing.expect_value(t, recorder_len(r), 0)
	step_end(r, b, "success", "")
	step_end(r, a, "failed", "failed")
	testing.expect_value(t, r.begun, u64(2))
	if !testing.expect_value(t, recorder_len(r), 2) {return}
	first, second := recorder_at(r, 0), recorder_at(r, 1)
	testing.expect_value(t, text_of(&first.name), "step b")
	testing.expect_value(t, text_of(&first.component), "command")
	testing.expect_value(t, text_of(&first.error), "")
	testing.expect_value(t, text_of(&second.name), "step a")
	testing.expect_value(t, text_of(&second.component), "agent")
	testing.expect_value(t, text_of(&second.error), "failed")

	// Eight are open at once; the ninth is counted as dropped.
	keys: [9]Key
	for &key, i in keys {
		key = {serial = u32(10 + i), step = u32(i), attempt = 1}
		step_begin(r, key, "k", "literal")
	}
	testing.expect_value(t, r.begun, u64(11))
	testing.expect_value(t, r.dropped, u64(1))

	// A wall clock set back gives no negative duration.
	clock = 500
	step_end(r, keys[0], "success", "")
	ended := recorder_at(r, 2)
	testing.expect(t, ended != nil && ended.start == 1000 && ended.end == 1000)

	run_end(r, "succeeded", "")
	// Two, one ended by hand, seven ended as unknown and the root.
	testing.expect_value(t, recorder_len(r), 11)
	root := recorder_at(r, 10)
	testing.expect(t, root != nil && root.root && root.count == 11 && root.end == 1000)
	unknown := recorder_at(r, 3)
	testing.expect(t, unknown != nil && unknown.status == "unknown" && text_of(&unknown.error) == "unknown")
	run_end(r, "failed", "failed")
	step_begin(r, a, "a", "agent")
	testing.expect_value(t, recorder_len(r), 11)
	testing.expect_value(t, r.begun, u64(11))

	zero := new(Recorder)
	defer free(zero)
	if !testing.expect(t, recorder_open(zero, 1, "run", 1, context.allocator, ids = {fill = zero_ids})) {return}
	defer recorder_destroy(zero)
	testing.expect_value(t, zero.root.id, [8]u8{0, 0, 0, 0, 0, 0, 0, 1})
	testing.expect_value(t, zero.trace[15], u8(1))

	step_begin(nil, a, "a", "agent")
	step_end(nil, a, "success", "")
	steps_end(nil, "stopped", "cancelled")
	run_end(nil, "succeeded", "")
	testing.expect_value(t, recorder_len(nil), 0)
	recorder_destroy(nil)
}

// Two spans: a step that failed after 3 ms inside a root of 7 ms.
@(private = "file")
two_spans :: proc(r: ^Recorder, clock: ^u64, ids: ^Counter) -> bool {
	clock^ = 1_000_000_000
	if !recorder_open(r, 16, "run", 7, context.allocator, {ctx = clock, now = fake_clock}, {ctx = ids, fill = counting_ids}) {
		return false
	}
	key := Key{serial = 1, step = 0, attempt = 2}
	clock^ = 1_000_500_000
	step_begin(r, key, "start", "Literal")
	clock^ = 1_003_500_000
	step_end(r, key, "failed", "failed")
	clock^ = 1_007_000_000
	run_end(r, "succeeded", "")
	return true
}

@(private = "file")
HEAD :: `{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"noko-cli"}}]},"scopeSpans":[{"scope":{"name":"noko-telemetry"},"spans":[`
@(private = "file")
STEP :: `{"traceId":"01010101010101010101010101010101","spanId":"0303030303030303","parentSpanId":"0202020202020202","flags":257,"name":"step start","kind":1,"startTimeUnixNano":"1000500000","endTimeUnixNano":"1003500000","attributes":[{"key":"operation","value":{"stringValue":"step"}},{"key":"component","value":{"stringValue":"literal"}},{"key":"count","value":{"stringValue":"2"}},{"key":"duration_ms","value":{"stringValue":"3"}},{"key":"status","value":{"stringValue":"failed"}},{"key":"error.type","value":{"stringValue":"failed"}}],"status":{"code":2}}`
@(private = "file")
ROOT :: `{"traceId":"01010101010101010101010101010101","spanId":"0202020202020202","flags":257,"name":"noko workflow run","kind":1,"startTimeUnixNano":"1000000000","endTimeUnixNano":"1007000000","attributes":[{"key":"operation","value":{"stringValue":"run 7"}},{"key":"component","value":{"stringValue":"workflow"}},{"key":"count","value":{"stringValue":"1"}},{"key":"duration_ms","value":{"stringValue":"7"}},{"key":"status","value":{"stringValue":"succeeded"}}],"status":{"code":0}}`
@(private = "file")
TAIL :: `]}]}]}`

@(test)
the_body_is_exact :: proc(t: ^testing.T) {
	clock: u64
	ids: Counter
	r := new(Recorder)
	defer free(r)
	if !testing.expect(t, two_spans(r, &clock, &ids)) {return}
	defer recorder_destroy(r)
	dst := make([]u8, MIN_BODY, context.temp_allocator)
	n, taken := encode_batch(r, "noko-cli", 0, 512, dst)
	testing.expect_value(t, taken, 2)
	testing.expect_value(t, string(dst[:n]), HEAD + STEP + "," + ROOT + TAIL)
}

@(test)
a_batch_ends_at_a_whole_span :: proc(t: ^testing.T) {
	clock: u64
	ids: Counter
	r := new(Recorder)
	defer free(r)
	if !testing.expect(t, two_spans(r, &clock, &ids)) {return}
	defer recorder_destroy(r)
	both := len(HEAD) + len(STEP) + 1 + len(ROOT) + len(TAIL)
	dst := make([]u8, both, context.temp_allocator)
	n, taken := encode_batch(r, "noko-cli", 0, 512, dst)
	testing.expect(t, n == both && taken == 2)
	n, taken = encode_batch(r, "noko-cli", 0, 512, dst[:both - 1])
	testing.expect_value(t, taken, 1)
	testing.expect_value(t, string(dst[:n]), HEAD + STEP + TAIL)

	big := make([]u8, MIN_BODY, context.temp_allocator)
	n, taken = encode_batch(r, "noko-cli", 0, 1, big)
	testing.expect(t, taken == 1 && string(big[:n]) == HEAD + STEP + TAIL)
	n, taken = encode_batch(r, "noko-cli", 1, 1, big)
	testing.expect(t, taken == 1 && string(big[:n]) == HEAD + ROOT + TAIL)
	n, taken = encode_batch(r, "noko-cli", 2, 1, big)
	testing.expect(t, n == 0 && taken == 0)
	n, taken = encode_batch(r, "noko-cli", 0, 512, big[:8])
	testing.expect(t, n == 0 && taken == 0)

	raw := [?]u8{'a', '"', 'b', '\\', 'c', 1, '\n', 0xff}
	n, taken = encode_batch(r, string(raw[:]), 0, 512, big)
	testing.expect_value(t, taken, 2)
	escaped := `"stringValue":"a\"b\\c\u0001\u000a` + "\uFFFD" + `"}}]}`
	testing.expect(t, strings.contains(string(big[:n]), escaped))
}
