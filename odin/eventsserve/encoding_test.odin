#+test
package eventsserve

// Allocation failures, budgets and capacities of the encoders.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"

// Refuses one allocation or growth, counted from one, and everything that would
// pass cap requested bytes. Zero refuses none.
@(private = "file")
Refusing :: struct {
	backing:                 runtime.Allocator,
	calls, fail_at:          int,
	requested, cap:          int,
	refused_count, refused_cap: bool,
}

@(private = "file")
refusing_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.fail_at {
			r.refused_count = true
			return nil, .Out_Of_Memory
		}
		r.requested += size
		if r.cap != 0 && r.requested > r.cap {
			r.refused_cap = true
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
refusing :: proc(r: ^Refusing) -> runtime.Allocator {
	return {refusing_proc, r}
}

@(private = "file")
LOG := `{"envelope":{"event_id":"a","occurred_at":1,"payload":{},"source_id":"s"},"event_id":"a","outcome":{"kind":"dispatched","session_id":"1"},"receipt_id":"evt-a","rule_id":"r"}

{"envelope":{"event_id":"b","occurred_at":2,"payload":{},"source_id":"s"},"event_id":"b","outcome":{"kind":"dispatched","session_id":"2"},"receipt_id":"evt-b","rule_id":"r"}
{"envelope":{"event_id":"a","occurred_at":1,"payload":{},"source_id":"s"},"event_id":"a","outcome":{"kind":"failed","reason":"agent run was not recorded"},"receipt_id":"evt-a","rule_id":"r"}`

@(test)
a_log_is_returned_whole_or_not_at_all :: proc(t: ^testing.T) {
	// The test allocator reports every leak and bad free of a partial list.
	for fail_at := 1; ; fail_at += 1 {
		r := Refusing{backing = context.allocator, fail_at = fail_at}
		list, ok := parse_log(transmute([]u8)LOG, refusing(&r))
		if !r.refused_count {
			testing.expect(t, ok)
			testing.expect_value(t, len(list), 3)
			if len(list) == 3 {
				keys := [3]Key{receipt_key(list[0]), receipt_key(list[1]), receipt_key(list[2])}
				plan := match_and_deduplicate(keys[:], {"s", "a", "r"}, .Serve, false)
				testing.expect_value(t, plan.existing, 2)
				testing.expect_value(t, list[plan.existing].outcome, Outcome.Failed)
			}
			log_destroy(&list, refusing(&r))
			testing.expect(t, fail_at > 3 * 6, "every copy of every record was refused once")
			return
		}
		testing.expectf(t, !ok && len(list) == 0, "allocation %d left a partial log of %d", fail_at, len(list))
		if fail_at > 1000 {
			testing.fail_now(t, "the parser never completed")
		}
	}
}

@(test)
a_partial_encoding_is_never_reported_whole :: proc(t: ^testing.T) {
	source := `{"z":"\u0001\n\"quoted\"","a":{"long":"` + "0123456789012345678901234567890123456789" + `","b":[1,2,3]}}`
	d, parsed := parse(transmute([]u8)string(source), context.allocator)
	testing.expect(t, parsed)
	defer destroy(&d)
	envelope := Envelope{source_id = "s", event_id = "e", occurred_at = -7, payload = 0}
	want := `{"event_id":"e","occurred_at":-7,"payload":{"a":{"b":[1,2,3],"long":"0123456789012345678901234567890123456789"},"z":"\u0001\n\"quoted\""},"source_id":"s"}`
	// The key sort takes its scratch from the document.
	healthy := d.allocator
	for fail_at := 1; ; fail_at += 1 {
		r := Refusing{backing = context.allocator, fail_at = fail_at}
		d.allocator = refusing(&r)
		out := writer(refusing(&r))
		render_envelope(&d, envelope, &out)
		d.allocator = healthy
		if !r.refused_count {
			testing.expect(t, !out.failed)
			testing.expect_value(t, string(out.bytes[:]), want)
			delete(out.bytes)
			break
		}
		testing.expectf(t, out.failed, "allocation %d was lost: %q", fail_at, string(out.bytes[:]))
		delete(out.bytes)
		if fail_at > 1000 {
			testing.fail_now(t, "the encoder never completed")
		}
	}

	request := Agent_Request{
		store = "/runs/1", snapshot = "00/a/1", claude = "/c", workdir = "/w", home = "/h", model = "m",
		run_id = 1, deadline_ms = 1, max_steps = 1, inputs = {{"text", "line\nline"}},
	}
	expected := `{"claude":"/c","deadline_ms":1,"home":"/h","inputs":{"text":"line\nline"},"max_steps":1,"model":"m","run_id":"1","snapshot":"00/a/1","store":"/runs/1","workdir":"/w"}`
	for fail_at := 1; ; fail_at += 1 {
		r := Refusing{backing = context.allocator, fail_at = fail_at}
		out := writer(refusing(&r))
		render_agent_request(&out, request)
		defer delete(out.bytes)
		if !r.refused_count {
			testing.expect(t, !out.failed)
			testing.expect_value(t, string(out.bytes[:]), expected)
			return
		}
		testing.expectf(t, out.failed, "allocation %d was lost", fail_at)
		if fail_at > 100 {
			testing.fail_now(t, "the encoder never completed")
		}
	}
}

@(test)
a_writer_refuses_past_its_limit_and_stays_refused :: proc(t: ^testing.T) {
	out := writer(context.allocator, 4)
	defer delete(out.bytes)
	put(&out, "abcd")
	testing.expect(t, !out.failed)
	put(&out, "e")
	testing.expect(t, out.failed)
	put(&out, "")
	testing.expect_value(t, string(out.bytes[:]), "abcd")
}

@(private = "file")
template_of :: proc(t: ^testing.T, text: string) -> Doc {
	d, ok := parse(transmute([]u8)text, context.temp_allocator, MAX_CONFIG_DEPTH)
	testing.expect(t, ok)
	return d
}

@(test)
repeated_references_are_refused_before_they_grow :: proc(t: ^testing.T) {
	events := template_of(t, strings.concatenate({`{"f":"`, strings.repeat("x", 512 * 1024, context.temp_allocator), `"}`}, context.temp_allocator))
	text := strings.concatenate({`{"a":"`, strings.repeat("{{event.payload.f}}", 2048, context.temp_allocator), `"}`}, context.temp_allocator)
	config := template_of(t, text)
	envelope := Envelope{"s", "e", 1, 0}
	// 2048 copies would be one gibibyte.
	r := Refusing{backing = context.temp_allocator, cap = 4 * 1024 * 1024}
	pairs, ok := render_template(&config, 0, &events, envelope, {64, 270336}, refusing(&r))
	testing.expect(t, !ok && len(pairs) == 0)
	testing.expect(t, !r.refused_cap, "the budget refused, not the allocator")
}

@(test)
the_binding_budget_is_exact :: proc(t: ^testing.T) {
	events := template_of(t, `{}`)
	envelope := Envelope{"s", "e", 1, 0}
	for count in ([2]int{64, 65}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '{')
		for i in 0 ..< count {
			fmt.sbprintf(&b, `%s"k%d":""`, "," if i != 0 else "", i)
		}
		strings.write_byte(&b, '}')
		config := template_of(t, strings.to_string(b))
		pairs, ok := render_template(&config, 0, &events, envelope, {64, 270336}, context.temp_allocator)
		testing.expect_value(t, ok, count == 64)
		testing.expect_value(t, len(pairs), 64 if count == 64 else 0)
	}
	// The one byte name and the value together.
	for size in ([2]int{270335, 270336}) {
		value := strings.repeat("x", size, context.temp_allocator)
		payload := template_of(t, strings.concatenate({`{"f":"`, value, `"}`}, context.temp_allocator))
		for template in ([2]string{`{"a":"{{event.payload.f}}"}`, strings.concatenate({`{"a":"`, value, `"}`}, context.temp_allocator)}) {
			config := template_of(t, template)
			pairs, ok := render_template(&config, 0, &payload, envelope, {64, 270336}, context.temp_allocator)
			testing.expect_value(t, ok, size == 270335)
			testing.expect_value(t, len(pairs), 1 if size == 270335 else 0)
		}
	}
	// Nested JSON is charged in its canonical form, 7 bytes and the name.
	nested := template_of(t, `{"o":{"b":1}}`)
	config := template_of(t, `{"a":"{{event.payload.o}}"}`)
	_, ok := render_template(&config, 0, &nested, envelope, {64, 8}, context.temp_allocator)
	testing.expect(t, ok)
	_, ok = render_template(&config, 0, &nested, envelope, {64, 7}, context.temp_allocator)
	testing.expect(t, !ok)
}

@(test)
a_template_that_cannot_grow_yields_no_pair :: proc(t: ^testing.T) {
	events := template_of(t, `{"o":{"b":1,"a":[2]}}`)
	config := template_of(t, `{"x":"{{event.payload.o}}","y":"literal {{event.id}}"}`)
	envelope := Envelope{"s", "e", 1, 0}
	// Nested values are sorted with scratch of the events document.
	healthy := events.allocator
	for fail_at := 1; ; fail_at += 1 {
		r := Refusing{backing = context.temp_allocator, fail_at = fail_at}
		events.allocator = refusing(&r)
		pairs, ok := render_template(&config, 0, &events, envelope, {64, 270336}, refusing(&r))
		events.allocator = healthy
		if !r.refused_count {
			testing.expect(t, ok)
			testing.expect_value(t, len(pairs), 2)
			if len(pairs) == 2 {
				testing.expect_value(t, pairs[0], Pair{"x", `{"a":[2],"b":1}`})
				testing.expect_value(t, pairs[1], Pair{"y", "literal e"})
			}
			return
		}
		testing.expectf(t, !ok && len(pairs) == 0, "allocation %d left %d pairs", fail_at, len(pairs))
		if fail_at > 100 {
			testing.fail_now(t, "the template never completed")
		}
	}
}

@(test)
a_line_bound_covers_every_outcome :: proc(t: ^testing.T) {
	r := Receipt{receipt_id = "evt-1", event_id = "e\n\"", rule_id = "r", source_id = "s", envelope = `{"x":1}`}
	bound, ok := receipt_line_bound(r, context.allocator)
	testing.expect(t, ok)
	// The static reasons, the longest session number and a local run name.
	details: [3 + len(Agent_Verdict)]string
	details[0] = "18446744073709551615"
	details[1] = "local-0123456789abcdef0123456789abcdef"
	details[2] = "run folder unavailable"
	for verdict in Agent_Verdict {
		details[3 + int(verdict)] = agent_verdict_reason(verdict)
	}
	for detail in details {
		testing.expect(t, len(detail) <= MAX_DETAIL_BYTES, detail)
		for outcome in Outcome {
			for access in Agent_Access {
				line := r
				line.outcome, line.detail, line.agent_access = outcome, detail, access
				out := writer(context.allocator)
				defer delete(out.bytes)
				render_receipt(&out, line)
				testing.expect(t, len(out.bytes) + 2 <= bound, detail)
			}
		}
	}
}

@(test)
a_log_takes_bytes_up_to_what_is_read_again :: proc(t: ^testing.T) {
	testing.expect_value(t, MAX_LOG_BYTES, 67108864)
	testing.expect(t, log_fits(0, 67108864))
	testing.expect(t, log_fits(67108863, 1))
	testing.expect(t, !log_fits(67108863, 2))
	testing.expect(t, !log_fits(67108864, 1))
	testing.expect(t, !log_fits(1, max(int)))
	testing.expect(t, !log_fits(-1, 1))
}

@(test)
a_stop_publishes_nothing :: proc(t: ^testing.T) {
	testing.expect(t, launch_may_record(.Idle, false))
	testing.expect(t, !launch_may_record(.Idle, true))
	for phase in Launch_Phase {
		if phase != .Idle {
			testing.expect(t, !launch_may_record(phase, false))
		}
	}
}

// An array of zeros, inside a complete envelope when wrapped.
@(private = "file")
zeros_input :: proc(count: int, wrapped: bool) -> []u8 {
	out := strings.builder_make(context.temp_allocator)
	if wrapped {
		strings.write_string(&out, `{"event_id":"big","occurred_at":1,"source_id":"s","payload":`)
	}
	strings.write_byte(&out, '[')
	for i in 0 ..< count {
		strings.write_string(&out, ",0" if i > 0 else "0")
	}
	strings.write_byte(&out, ']')
	if wrapped {
		strings.write_byte(&out, '}')
	}
	return out.buf[:]
}

@(test)
a_line_for_the_largest_admitted_payload_is_read_again :: proc(t: ^testing.T) {
	// One array and its zeros are the whole input cap, bare. The complete
	// envelope adds four nodes, so four zeros fewer fit there.
	for each in ([2]struct { count: int, wrapped: bool }{{65_535, false}, {65_531, true}}) {
		defer free_all(context.temp_allocator)
		_, over := parse(zeros_input(each.count + 1, each.wrapped), context.temp_allocator)
		testing.expect(t, !over, "one node over the input cap")

		events, admitted := parse(zeros_input(each.count, each.wrapped), context.temp_allocator)
		if !testing.expect(t, admitted) {
			return
		}
		envelope := envelope_for_emit(&events, "s", "big", 1)
		rendered := writer(context.temp_allocator)
		render_envelope(&events, envelope, &rendered)

		// The historical skipped line, an agent dispatch and its correction. A
		// short prior key stands before them.
		receipt := Receipt{receipt_id = "evt-1", event_id = "big", rule_id = "r", source_id = "s",
			envelope = string(rendered.bytes[:]), outcome = .Dispatched, detail = "7", agent_access = .Danger_Full_Access}
		log := writer(context.temp_allocator)
		put(&log, `{"envelope":{"event_id":"a","occurred_at":1,"payload":{},"source_id":"s"},"event_id":"a","outcome":{"kind":"skipped","reason":"read-only"},"receipt_id":"evt-a","rule_id":"r"}`)
		put(&log, "\n")
		legacy := receipt
		legacy.receipt_id, legacy.rule_id, legacy.outcome, legacy.detail = "evt-2", "old", .Skipped, READ_ONLY_REASON
		legacy.agent_access = .Unstated
		render_receipt(&log, legacy)
		put(&log, "\n")
		render_receipt(&log, receipt)
		put(&log, "\n")
		receipt.outcome, receipt.detail, receipt.agent_access = .Failed, "agent run was not recorded", .None
		render_receipt(&log, receipt)
		put(&log, "\n")
		testing.expect(t, !log.failed)

		list, ok := parse_log(log.bytes[:], context.temp_allocator)
		if !testing.expect(t, ok, "the written log is not readable") {
			return
		}
		testing.expect_value(t, len(list), 4)
		if len(list) != 4 {
			return
		}
		keys := [4]Key{receipt_key(list[0]), receipt_key(list[1]), receipt_key(list[2]), receipt_key(list[3])}
		plan := match_and_deduplicate(keys[:], {"s", "big", "r"}, .Serve, false)
		testing.expect_value(t, plan.step, Step.Duplicate)
		testing.expect_value(t, plan.existing, 3)
		testing.expect_value(t, list[3].outcome, Outcome.Failed)
		testing.expect_value(t, list[3].envelope, string(rendered.bytes[:]))
		testing.expect_value(t, match_and_deduplicate(keys[:], {"s", "a", "r"}, .Serve, false).existing, 0)
		testing.expect_value(t, match_and_deduplicate(keys[:], {"s", "big", "old"}, .Serve, false).existing, 1)
	}
}
