#+build darwin
package handoff

import "core:bytes"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import link "../../transport/link"

@(test)
handoff_transport_preserves_exact_operands_without_expected_outputs :: proc(t: ^testing.T) {
	row := Row{dispatched = true, event = {.offerTakeExact, "", SERIAL_MAX, PLAN_A, .Taken}}
	row.event.input.stamp = 2
	first_buf, second_buf: [128]u8
	first, encoded := request_body(first_buf[:], row)
	if !testing.expect(t, encoded) {return}
	c := link.Cursor{data = first}
	testing.expect_value(t, link.get_be(&c, u8), u8(2))
	testing.expect_value(t, link.get_be(&c, u16), u16(Op.offerTakeExact)+1)
	testing.expect_value(t, link.get_be(&c, u64), SERIAL_MAX)
	testing.expect_value(t, link.get_be(&c, u64), u64(2))
	testing.expect(t, link.exact(&c))

	row.after = {phase = .Retired, issued = 1, physical = true, ticket = 7}
	row.history = {expected = .Indeterminate}
	row.event.result = .Refused
	row.event.input.grant = 99
	second, encoded_again := request_body(second_buf[:], row)
	testing.expect(t, encoded_again && bytes.equal(first, second))
}

@(test)
handoff_transport_start_uses_bound_selector :: proc(t: ^testing.T) {
	s := Site{"physical_independent_ticket_run.itf.json", 0}
	event := Event{op = .init, arg = "physical"}
	start, ok := trace_start(s, event, .Current, .Physical)
	testing.expect(t, ok && start == (Start{physical = true}))
	start, ok = trace_start(Site{"trace.itf.json", 0}, event, .Current, .Independent)
	testing.expect(t, ok && start == (Start{physical = true, hub_before = 6}))
	_, ok = trace_start(s, event, .Current, .Serial)
	testing.expect(t, !ok)
}

@(test)
handoff_frozen_words_preserve_first_divergence :: proc(t: ^testing.T) {
	for baseline, i in ([2][]byte{FROZEN_PHYSICAL, FROZEN_SERIAL}) {
		start := link.Start.Physical if i == 0 else link.Start.Serial
		source := frozen_baseline_source(t, baseline)
		if source == "" {return}
		s := Site{"frozen-handoff", 0}
		// The checked-in complete word is the historical model observation.
		rows, decoded := decode_trace(s, baseline, context.allocator, source, "ok",
			bound = start, bound_schema = .Frozen_Handoff)
		delete(source)
		if !testing.expect(t, decoded) {return}
		defer delete(rows)
		if !testing.expect(t, compare_frozen_word(s, rows, baseline, start, context.allocator)) {return}
		rows[9].after.childFailure = .AdmissionInterrupted
		testing.expect(t, !compare_frozen_word(s, rows, baseline, start, context.allocator))
	}
}

@(private = "file")
frozen_baseline_source :: proc(t: ^testing.T, baseline: []byte) -> string {
	value, err := json.parse(baseline, .JSON, true, context.allocator)
	if !testing.expect_value(t, err, json.Error(nil)) {return ""}
	defer json.destroy_value(value, context.allocator)
	root, ok := value.(json.Object)
	if !testing.expect(t, ok) {return ""}
	meta, meta_ok := root["#meta"].(json.Object)
	if !testing.expect(t, meta_ok) {return ""}
	source, source_ok := meta["source"].(json.String)
	if !testing.expect(t, source_ok) {return ""}
	copy, err_copy := strings.clone(string(source), context.allocator)
	if !testing.expect_value(t, err_copy, nil) {return ""}
	return copy
}

@(test)
handoff_replay_runs_physical_independent_ticket_prefix :: proc(t: ^testing.T) {
	start := Start{physical = true, hub_before = 6}
	initial := Projection{physical = true, owner = true, live = true, nextSession = 1,
		hubCounter = 6, frozen = PLAN_A, actual = PLAN_A}
	rows: [5]Row
	rows[0] = {Event{.init, "physical", 0, PLAN_A, .Idle}, initial, true, {}}

	published := initial
	published.offer, published.serial, published.offerKey = 1, 1, 2
	rows[1] = {Event{.offerSuccessor, "", 2, PLAN_A, .Published}, published, true, {}}
	rows[2] = {Event{.offerTakeExact, "", 1, PLAN_A, .Refused}, published, true, {}}

	taken := published
	taken.offer, taken.offerKey = 0, 0
	taken.takenSerial, taken.takenKey = 1, 2
	exact := PLAN_A
	exact.stamp = 2
	rows[3] = {Event{.offerTakeExact, "", 1, exact, .Taken}, taken, true, {}}
	allocated := taken
	allocated.ticket, allocated.hubCounter = 7, 7
	rows[4] = {Event{.allocateTicket, "", 2, PLAN_A, .Allocated}, allocated, true, {}}
	testing.expect(t, replay("independent-ticket", rows[:], context.allocator, start))
	rows[4].after.ticket = 1
	testing.expect(t, !replay("independent-ticket-wrong-ticket", rows[:], context.allocator, start))
}
