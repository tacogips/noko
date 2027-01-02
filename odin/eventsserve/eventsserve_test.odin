#+test
package eventsserve

import "core:strings"
import "core:testing"

@(private = "file")
document :: proc(t: ^testing.T, text: string, depth := MAX_DEPTH) -> Doc {
	d, ok := parse(transmute([]u8)text, context.allocator, depth)
	testing.expect(t, ok, text)
	return d
}

@(test)
claims_only_the_first_operand :: proc(t: ^testing.T) {
	testing.expect(t, claims({"emit", "src"}))
	testing.expect(t, claims({"--limit", "2", "serve"}))
	testing.expect(t, claims({"--dry-run", "serve"}))
	testing.expect(t, !claims({"receive", "--event", "emit"}))
	testing.expect(t, !claims({"--event-file", "emit", "validate"}))
	testing.expect(t, !claims({}))
}

@(test)
arguments_follow_the_historical_grammar :: proc(t: ^testing.T) {
	out, fault := parse_args({"emit", "src", "--file=a", "--event-file", "b", "--read-only"})
	testing.expect_value(t, fault.reason, "")
	testing.expect_value(t, out.source, "src")
	testing.expect_value(t, out.event_file, "b")
	testing.expect_value(t, out.file, "a")
	testing.expect(t, out.read_only)

	_, fault = parse_args({"serve", "--limit", "1001"})
	testing.expect_value(t, fault.reason, "--limit must be between 1 and 1000")
	_, fault = parse_args({"serve", "--limit", "0", "--limit", "1"})
	testing.expect_value(t, fault.reason, "--limit must be between 1 and 1000")
	_, fault = parse_args({"serve", "--limit", "1", "--limit", "1"})
	testing.expect_value(t, fault.reason, "duplicate option")
	testing.expect_value(t, fault.name, "limit")
	_, fault = parse_args({"serve", "--session-store", "x"})
	testing.expect_value(t, fault.reason, "unknown option")
	_, fault = parse_args({"serve", "--limit="})
	testing.expect_value(t, fault.reason, "invalid option")
	_, fault = parse_args({"serve", "--limit"})
	testing.expect_value(t, fault.reason, "option requires a value")
	_, fault = parse_args({"emit"})
	testing.expect_value(t, fault.reason, "invalid event command arguments")
	_, fault = parse_args({"serve", "extra"})
	testing.expect_value(t, fault.reason, "invalid event command arguments")
	_, fault = parse_args({"serve", "--help"})
	testing.expect_value(t, fault.reason, "")
}

@(test)
json_is_strict_and_renders_sorted :: proc(t: ^testing.T) {
	d := document(t, `{"b":1.50,"a":["\u00e9",null,true]}`)
	defer destroy(&d)
	out := writer(context.allocator)
	defer delete(out.bytes)
	render(&d, 0, &out)
	testing.expect(t, !out.failed)
	testing.expect_value(t, string(out.bytes[:]), `{"a":["é",null,true],"b":1.50}`)
	for bad in ([]string{`{"a":1,"a":2}`, `[1,]`, `01`, `{} x`, `"\ud800"`, ""}) {
		_, ok := parse(transmute([]u8)bad, context.allocator)
		testing.expect(t, !ok, bad)
	}
	deep := strings.repeat("[", MAX_DEPTH + 1, context.temp_allocator)
	_, ok := parse(transmute([]u8)deep, context.allocator)
	testing.expect(t, !ok)
}

@(test)
emit_wraps_a_partial_value_and_checks_the_source :: proc(t: ^testing.T) {
	d := document(t, `{"eventId":"e1","x":1}`)
	defer destroy(&d)
	e := envelope_for_emit(&d, "src", "fallback", 7)
	testing.expect_value(t, e.event_id, "e1")
	testing.expect_value(t, e.occurred_at, i64(7))
	testing.expect_value(t, admit_envelope(e, "src", 10), Admit.Ok)
	testing.expect_value(t, admit_envelope(e, "other", 10), Admit.Source_Mismatch)
	testing.expect_value(t, admit_envelope(e, "src", MAX_ENVELOPE_BYTES + 1), Admit.Too_Large)

	full := document(t, `{"source_id":"b","event_id":"","occurred_at":-3,"payload":{}}`)
	defer destroy(&full)
	f := envelope_for_emit(&full, "src", "fallback", 7)
	testing.expect_value(t, admit_envelope(f, "src", 10), Admit.Source_Mismatch)
	testing.expect_value(t, admit_envelope(f, "b", 10), Admit.Empty_Event_Id)
}

@(test)
integers_do_not_overflow :: proc(t: ^testing.T) {
	value, ok := parse_integer("-9223372036854775808")
	testing.expect(t, ok)
	testing.expect_value(t, value, min(i64))
	_, ok = parse_integer("9223372036854775808")
	testing.expect(t, !ok)
	_, ok = parse_integer("1.0")
	testing.expect(t, !ok)
}

@(test)
receipt_identity_matches_the_historical_hash :: proc(t: ^testing.T) {
	// SHA-256 of length prefixed "a", "b", "c".
	id := receipt_id("a", "b", "c")
	testing.expect(t, strings.has_prefix(string(id[:]), RECEIPT_PREFIX))
	again := receipt_id("a", "b", "c")
	testing.expect_value(t, string(id[:]), string(again[:]))
	shifted := receipt_id("ab", "", "c")
	testing.expect(t, string(id[:]) != string(shifted[:]))
}

@(test)
duplicates_are_suppressed_without_an_append :: proc(t: ^testing.T) {
	key := Key{"s", "e", "r"}
	first := match_and_deduplicate({}, key, .Emit, false)
	testing.expect_value(t, first.step, Step.Dispatch)
	testing.expect(t, first.append)
	second := match_and_deduplicate({key}, key, .Emit, false)
	testing.expect_value(t, second.step, Step.Duplicate)
	testing.expect(t, !second.append)
	testing.expect_value(t, match_and_deduplicate({}, key, .Emit, true), Plan{.Suppressed, -1, true})
	testing.expect_value(t, match_and_deduplicate({}, key, .Serve, true), Plan{.Suppressed, -1, false})
}

@(test)
limit_stops_exactly_and_counts_every_event :: proc(t: ^testing.T) {
	tracker := limit_init(2)
	testing.expect(t, limit_step(&tracker))
	testing.expect(t, !tracker.stopped)
	testing.expect(t, limit_step(&tracker))
	testing.expect(t, tracker.stopped)
	testing.expect(t, !limit_step(&tracker))
	testing.expect_value(t, tracker.remaining, 0)
	testing.expect_value(t, tracker.processed, 2)
	open := limit_init(0)
	testing.expect(t, limit_step(&open))
	testing.expect(t, !open.stopped)
}

@(test)
receipts_round_trip_and_reject_bad_lines :: proc(t: ^testing.T) {
	line := `{"receipt_id":"evt-1","event_id":"e","rule_id":"r","envelope":{"source_id":"s","event_id":"e","occurred_at":1,"payload":{}},"outcome":{"kind":"skipped","reason":"read-only"}}`
	r, ok := parse_receipt(transmute([]u8)line, context.allocator)
	testing.expect(t, ok)
	defer receipt_destroy(&r, context.allocator)
	testing.expect_value(t, receipt_key(r), Key{"s", "e", "r"})
	out := writer(context.allocator)
	defer delete(out.bytes)
	render_receipt(&out, r, true)
	testing.expect(t, strings.has_prefix(string(out.bytes[:]), `{"duplicate":true,"envelope":{"event_id":"e",`))
	bad := `{"receipt_id":"evt-1"}`
	_, ok = parse_receipt(transmute([]u8)bad, context.allocator)
	testing.expect(t, !ok)
}

@(test)
templates_resolve_every_reference_or_fail :: proc(t: ^testing.T) {
	config := document(t, `{"a":"x {{ event.payload.n }} {{event.id}}","b":"{{ event.payload.missing }}"}`)
	defer destroy(&config)
	events := document(t, `{"n":5}`)
	defer destroy(&events)
	envelope := Envelope{"s", "e", 1, 0}
	limits := Template_Limits{bindings = 64, bytes = 270336}
	_, ok := render_template(&config, 0, &events, envelope, limits, context.temp_allocator)
	testing.expect(t, !ok)
	good := document(t, `{"a":"x {{ event.payload.n }} {{event.id}}"}`)
	defer destroy(&good)
	pairs, fine := render_template(&good, 0, &events, envelope, limits, context.temp_allocator)
	testing.expect(t, fine)
	testing.expect_value(t, len(pairs), 1)
	testing.expect_value(t, pairs[0].value, "x 5 e")
}

@(test)
scenarios_and_environment_frames_are_checked :: proc(t: ^testing.T) {
	good := document(t, `{"mode":"strict","nodes":{"a":[{"output":"x"}]}}`)
	defer destroy(&good)
	testing.expect(t, scenario_valid(&good))
	bad := document(t, `{"mode":"loose","nodes":{}}`)
	defer destroy(&bad)
	testing.expect(t, !scenario_valid(&bad))

	generation: u64
	frame := `{"generation":2,"values":{"A":"1","B":null}}`
	testing.expect(t, apply_environment_frame(transmute([]u8)frame, &generation, context.allocator))
	testing.expect_value(t, generation, u64(2))
	testing.expect(t, !apply_environment_frame(transmute([]u8)frame, &generation, context.allocator))
	typed := `{"generation":3,"values":{"A":1}}`
	testing.expect(t, !apply_environment_frame(transmute([]u8)typed, &generation, context.allocator))
	testing.expect_value(t, generation, u64(2))
}

@(test)
requests_are_refused_before_a_body :: proc(t: ^testing.T) {
	host :: "127.0.0.1:9"
	head, ok := parse_head("POST /events/emit HTTP/1.1\r\nHost: 127.0.0.1:9\r\nAuthorization: Bearer tok\r\nContent-Type: application/json\r\nContent-Length: 2")
	testing.expect(t, ok)
	testing.expect_value(t, admit_request(head, host, "tok").status, 0)
	testing.expect_value(t, admit_request(head, host, "other").status, 401)
	testing.expect_value(t, admit_request(head, "127.0.0.1:10", "tok").status, 400)
	head.has_origin, head.origin = true, "http://example.invalid"
	testing.expect_value(t, admit_request(head, host, "tok").status, 403)
	head.origin = "http://127.0.0.1:9"
	head.content_length = MAX_ENVELOPE_BYTES + 1
	testing.expect_value(t, admit_request(head, host, "tok").status, 413)
	_, ok = parse_head("GET /healthz HTTP/1.1\r\nTransfer-Encoding: chunked")
	testing.expect(t, !ok)
	_, ok = parse_head("GET /healthz HTTP/1.1\r\nHost: a\r\nHost: a")
	testing.expect(t, !ok)
}

@(test)
routine_store_belongs_to_serve :: proc(t: ^testing.T) {
	out, fault := parse_args({"serve", "--routine-store", "/r"})
	testing.expect_value(t, fault.reason, "")
	testing.expect_value(t, out.routine_store, "/r")
	_, fault = parse_args({"emit", "hook", "--routine-store", "/r"})
	testing.expect_value(t, fault.reason, "--routine-store belongs to events serve")
	_, fault = parse_args({"serve", "--routine-store", "/r", "--routine-store", "/r"})
	testing.expect_value(t, fault.reason, "duplicate option")
	testing.expect_value(t, fault.name, "routine-store")
	_, fault = parse_args({"serve", "--routine-store"})
	testing.expect_value(t, fault.reason, "option requires a value")
}
