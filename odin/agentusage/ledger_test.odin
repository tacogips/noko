#+test
package agentusage

import "core:mem"
import "core:strings"
import "core:testing"
import agent "../../vendor/miko/agent"

key1 :: proc(serial: u32 = 1, provider: Provider = .Claude_Code, gen: u64 = 1) -> Key {
	tr := Transport.Claude_Stream if provider == .Claude_Code else Transport.Codex_App_Server
	return Key{run = 7, generation = gen, route_id = 3, serial = serial, provider = provider, transport = tr}
}

@(test)
nil_candidate_destination_preserves_ledger :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	testing.expect_value(t, reserve(&l, k), .Applied)
	before, _ := snapshot(&l, 1)
	rc := Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None}
	testing.expect_value(t, finish_candidate(&l, k, rc, nil), .Invalid_Argument)
	after, _ := snapshot(&l, 1)
	testing.expect_value(t, after, before)
	testing.expect_value(t, finish(&l, k, rc), .Applied)
}

@(test)
out_of_range_enums_refused_atomically :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	testing.expect_value(t, reserve(&l, k), .Applied)
	before, _ := snapshot(&l, 1)
	bad_kind := transmute(Event_Kind)u8(255)
	bad_disposition := transmute(Disposition)u8(255)
	bad_mode := transmute(Final_Mode)u8(255)
	bad_filter := transmute(Filter)u8(255)
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 9, kind = bad_kind}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = bad_disposition, mode = .None}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = bad_mode}), .Invalid_Event)
	_, status := summary(&l, bad_filter)
	testing.expect_value(t, status, .Invalid_Argument)
	after, _ := snapshot(&l, 1)
	testing.expect_value(t, after, before)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None}), .Applied)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = bad_disposition, mode = .None}), .Conflict)
}

u_in :: proc(v: u64) -> agent.Usage {
	return agent.Usage{present = {.Input}, input_tokens = v}
}

@(test)
filtered_summary_total_reasoning_and_unknown :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	a, b := key1(1), key1(2, .Codex)
	testing.expect_value(t, reserve(&l, a), .Applied)
	testing.expect_value(t, reserve(&l, b), .Applied)
	u := agent.Usage{present = {.Total, .Reasoning_Output}, total_tokens = 42, reasoning_output_tokens = 3}
	testing.expect_value(t, finish(&l, a, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u}), .Applied)
	testing.expect_value(t, finish(&l, b, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Discard}), .Applied)
	s, status := summary(&l, .All)
	testing.expect_value(t, status, .Applied)
	testing.expect_value(t, s.sealed, u32(2))
	testing.expect_value(t, s.disp_counts[int(Disposition.Unknown)], u32(1))
	testing.expect_value(t, s.fields[int(Add_Field.Total)], Field_Summary{sum = 42, known_intervals = 1, total_intervals = 2, full_rows = 1})
	testing.expect_value(t, s.fields[int(Add_Field.Reasoning_Output)], Field_Summary{sum = 3, known_intervals = 1, total_intervals = 2, full_rows = 1})
	c, cs := summary(&l, .Codex)
	testing.expect_value(t, cs, .Applied)
	testing.expect_value(t, c.sealed, u32(1))
	testing.expect_value(t, c.disp_counts[int(Disposition.Unknown)], u32(1))
	testing.expect_value(t, c.fields[int(Add_Field.Total)], Field_Summary{total_intervals = 1})
}

u_in_cost :: proc(v: u64, usd: f64) -> agent.Usage {
	return agent.Usage{present = {.Input, .Cost_USD}, input_tokens = v, cost_usd = usd}
}

@(test)
mixed_route_correction_reset_and_redelivery :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	a, b := key1(1), key1(2, .Codex)
	testing.expect_value(t, reserve(&l, a), .Applied)
	testing.expect_value(t, reserve(&l, b), .Applied)
	testing.expect_value(t, observe(&l, b, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in_cost(9, 0)}), .Applied)
	testing.expect_value(t, observe(&l, b, Event{sequence = 2, epoch = 1, kind = .Patch, usage = u_in(4)}), .Applied)
	testing.expect_value(t, observe(&l, b, Event{sequence = 3, epoch = 2, kind = .Reset, usage = u_in(2)}), .Applied)
	rc := Receipt{sequence = 4, epoch = 2, disposition = .Success, mode = .None}
	testing.expect_value(t, finish(&l, b, rc), .Applied)
	testing.expect_value(t, finish(&l, b, rc), .Duplicate)
	testing.expect_value(t, observe(&l, b, Event{sequence = 5, epoch = 2, kind = .Patch, usage = u_in(99)}), .Closed)
	testing.expect_value(t, finish(&l, a, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in_cost(10, 0.25)}), .Applied)
	c, cs := summary(&l, .Codex)
	testing.expect_value(t, cs, .Applied)
	testing.expect_value(t, c.fields[int(Add_Field.Input)], Field_Summary{sum = 6, known_intervals = 2, total_intervals = 2, full_rows = 1})
	testing.expect_value(t, c.fields[int(Add_Field.Cost)], Field_Summary{sum = 0, known_intervals = 1, total_intervals = 2})
	s, ss := summary(&l, .All)
	testing.expect_value(t, ss, .Applied)
	testing.expect_value(t, s.fields[int(Add_Field.Input)], Field_Summary{sum = 16, known_intervals = 3, total_intervals = 3, full_rows = 2})
	testing.expect_value(t, s.fields[int(Add_Field.Cost)], Field_Summary{sum = 250000000, known_intervals = 2, total_intervals = 3, full_rows = 1})
}

@(test)
summary_filters_all_fields_and_pending :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	a, b, pending := key1(1), key1(2, .Codex), key1(3, .Claude_Code)
	keys := [?]Key{a, b, pending}
	for k in keys {
		testing.expect_value(t, reserve(&l, k), .Applied)
	}
	u := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD}, input_tokens = 10, output_tokens = 5, cached_input_tokens = 2, total_tokens = 15, reasoning_output_tokens = 3, cost_usd = 1}
	testing.expect_value(t, finish(&l, a, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u}), .Applied)
	testing.expect_value(t, finish(&l, b, Receipt{sequence = 1, epoch = 1, disposition = .Failed, mode = .None}), .Applied)
	filters := [?]Filter{.All, .Claude_Code, .Codex}
	values := [?]u128{10, 5, 2, 15, 3, 1000000000}
	for filter in filters {
		s, status := summary(&l, filter)
		testing.expect_value(t, status, .Applied)
		claude := filter != .Codex
		codex := filter != .Claude_Code
		testing.expect_value(t, s.pending, u32(1) if claude else 0)
		testing.expect_value(t, s.sealed, u32(2) if filter == .All else 1)
		testing.expect_value(t, s.disp_counts[int(Disposition.Success)], u32(1) if claude else 0)
		testing.expect_value(t, s.disp_counts[int(Disposition.Failed)], u32(1) if codex else 0)
		for value, i in values {
			want := Field_Summary{total_intervals = u64(s.sealed)}
			if claude { want.sum = value; want.known_intervals = 1; want.full_rows = 1 }
			testing.expect_value(t, s.fields[i], want)
		}
	}
}

fresh :: proc(t: ^testing.T, l: ^Ledger, run: u64 = 7) {
	testing.expect_value(t, init(l, run), .Applied)
}

@(test)
summary_distinguishes_provider_values :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	a, b := key1(1), key1(2, .Codex)
	testing.expect_value(t, reserve(&l, a), .Applied)
	testing.expect_value(t, reserve(&l, b), .Applied)
	claude := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD}, input_tokens = 10, output_tokens = 5, cached_input_tokens = 2, total_tokens = 15, reasoning_output_tokens = 3, cost_usd = 1}
	codex := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD}, input_tokens = 20, output_tokens = 7, cached_input_tokens = 4, total_tokens = 27, reasoning_output_tokens = 6, cost_usd = 2}
	testing.expect_value(t, finish(&l, a, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = claude}), .Applied)
	testing.expect_value(t, finish(&l, b, Receipt{sequence = 1, epoch = 1, disposition = .Failed, mode = .Replace, usage = codex}), .Applied)
	filters := [?]Filter{.Claude_Code, .Codex, .All}
	values := [?][6]u128{{10, 5, 2, 15, 3, 1000000000}, {20, 7, 4, 27, 6, 2000000000}, {30, 12, 6, 42, 9, 3000000000}}
	for filter, n in filters {
		s, status := summary(&l, filter)
		testing.expect_value(t, status, .Applied)
		rows := u64(2) if filter == .All else 1
		for value, i in values[n] {
			testing.expect_value(t, s.fields[i], Field_Summary{sum = value, known_intervals = rows, total_intervals = rows, full_rows = u32(rows)})
		}
	}
}

@(test)
sizes_within_caps :: proc(t: ^testing.T) {
	testing.expect(t, size_of(Slot) <= 1024)
	testing.expect(t, size_of(Ledger) <= 257 * 1024)
	testing.expect(t, size_of(Sample) <= 512)
}

@(test)
init_and_reserve_guards :: proc(t: ^testing.T) {
	testing.expect_value(t, init(nil, 7), .Invalid_Argument)
	l: Ledger
	testing.expect_value(t, reserve(&l, key1()), .Invalid_Argument)
	testing.expect_value(t, init(&l, 0), .Invalid_Argument)
	fresh(t, &l)
	testing.expect_value(t, init(&l, 7), .Invalid_Argument)
	testing.expect_value(t, init(&l, 9), .Invalid_Argument)

	bad := key1()
	bad.serial = 0
	testing.expect_value(t, reserve(&l, bad), .Invalid_Argument)
	bad = key1()
	bad.serial = 257
	testing.expect_value(t, reserve(&l, bad), .Invalid_Argument)
	bad = key1()
	bad.run = 8
	testing.expect_value(t, reserve(&l, bad), .Wrong_Run)
	// Wrong_Run precedes Invalid_Key.
	bad.step = 999
	testing.expect_value(t, reserve(&l, bad), .Wrong_Run)

	mk := key1()
	m := mk
	add_case := proc(cases: ^[dynamic]Key, k: Key) { append(cases, k) }
	dyn: [dynamic]Key
	defer delete(dyn)
	m = mk; m.step = 128; add_case(&dyn, m)
	m = mk; m.generation = 0; add_case(&dyn, m)
	m = mk; m.route_id = 0; add_case(&dyn, m)
	m = mk; m.provider = .Invalid; add_case(&dyn, m)
	m = mk; m.transport = .Invalid; add_case(&dyn, m)
	m = mk; m.transport = .Codex_App_Server; add_case(&dyn, m)
	m = mk; m.provider = .Codex; add_case(&dyn, m)
	m = mk; m.item = 1; add_case(&dyn, m)
	m = mk; m.wave = 1; m.item = 0; add_case(&dyn, m) // wave !< serial(1)
	m = key1(3); m.wave = 2; m.item = 8; add_case(&dyn, m)
	for c in dyn {
		testing.expect_value(t, reserve(&l, c), .Invalid_Key)
	}
	// valid wave child
	w := key1(3)
	w.wave, w.item = 2, 7
	testing.expect_value(t, reserve(&l, w), .Applied)

	testing.expect_value(t, reserve(&l, key1()), .Applied)
	testing.expect_value(t, reserve(&l, key1()), .Duplicate)
	testing.expect_value(t, reserve(&l, key1(1, .Claude_Code, 2)), .Wrong_Owner)
	testing.expect_value(t, reserve(&l, key1(1, .Codex)), .Wrong_Owner)
	// step boundary: 127 valid, distinct serial
	s := key1(2)
	s.step = 127
	testing.expect_value(t, reserve(&l, s), .Applied)
	// AI-style key: step/wave/item zero valid on codex
	testing.expect_value(t, reserve(&l, key1(4, .Codex, 1)), .Applied)
}

@(test)
worked_example_and_duplicate_finish :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	testing.expect_value(t, reserve(&l, k), .Applied)
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in_cost(10, 0.25)}), .Applied)
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 1, kind = .Patch, usage = u_in(7)}), .Applied)
	reset_u := agent.Usage{present = {.Input, .Output}, input_tokens = 2, output_tokens = 0}
	testing.expect_value(t, observe(&l, k, Event{sequence = 3, epoch = 2, kind = .Reset, usage = reset_u}), .Applied)
	rcpt := Receipt{sequence = 4, epoch = 2, disposition = .Success, mode = .None}
	testing.expect_value(t, finish(&l, k, rcpt), .Applied)
	row, st := read(&l, 1)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, row.epoch, u32(2))
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(9))
	testing.expect_value(t, row.known[int(Add_Field.Input)], u32(2))
	testing.expect_value(t, row.sums[int(Add_Field.Output)], u128(0))
	testing.expect_value(t, row.known[int(Add_Field.Output)], u32(1))
	testing.expect_value(t, row.sums[int(Add_Field.Cost)], u128(250000000))
	testing.expect_value(t, row.known[int(Add_Field.Cost)], u32(1))
	testing.expect_value(t, row.known[int(Add_Field.Total)], u32(0))
	testing.expect(t, row_field_complete(row, .Input))
	testing.expect(t, !row_field_complete(row, .Output))
	// Repeat: Duplicate, no double charge.
	testing.expect_value(t, finish(&l, k, rcpt), .Duplicate)
	row2, _ := read(&l, 1)
	testing.expect_value(t, row2, row)
	// Conflicting post-terminal finish at same sequence; different seq Closed.
	bad := rcpt
	bad.disposition = .Failed
	bad.mode = .Discard
	testing.expect_value(t, finish(&l, k, bad), .Conflict)
	bad2 := rcpt
	bad2.sequence = 5
	testing.expect_value(t, finish(&l, k, bad2), .Closed)
	// Reserve same key after sealing still Duplicate.
	testing.expect_value(t, reserve(&l, k), .Duplicate)
	testing.expect_value(t, reserve(&l, key1(1, .Claude_Code, 9)), .Wrong_Owner)
}

@(test)
correction_without_reset_and_replace :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Replace, usage = u_in(10)})
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 1, kind = .Patch, usage = u_in(7)}), .Applied)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 3, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in(3)}), .Applied)
	row, _ := read(&l, 1)
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(3))
	testing.expect_value(t, row.known[int(Add_Field.Input)], u32(1))
	testing.expect_value(t, row.epoch, u32(1))
}

@(test)
sequence_epoch_and_precedence :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	ev1 := Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(10)}
	testing.expect_value(t, observe(&l, k, ev1), .Applied)
	snap_before, _ := snapshot(&l, 1)
	// duplicate identical
	testing.expect_value(t, observe(&l, k, ev1), .Duplicate)
	// same seq different payload -> Conflict
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(11)}), .Conflict)
	// gap
	testing.expect_value(t, observe(&l, k, Event{sequence = 3, epoch = 1, kind = .Patch, usage = u_in(1)}), .Gap)
	// bad epoch (not stale/dup): next seq wrong epoch
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 2, kind = .Patch, usage = u_in(1)}), .Bad_Epoch)
	// invalid kind precedes epoch
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 9, kind = .Invalid, usage = u_in(1)}), .Invalid_Event)
	// all refusals unchanged
	snap_after, _ := snapshot(&l, 1)
	testing.expect_value(t, snap_after, snap_before)

	// Reset at seq2 epoch2; replaying it is Duplicate, not Bad_Epoch.
	reset_ev := Event{sequence = 2, epoch = 2, kind = .Reset, usage = u_in(2)}
	testing.expect_value(t, observe(&l, k, reset_ev), .Applied)
	testing.expect_value(t, observe(&l, k, reset_ev), .Duplicate)
	// stale patch across reset (seq1 < 2) -> Stale
	testing.expect_value(t, observe(&l, k, ev1), .Stale)
	// seq0 event on fresh slot -> Conflict (equal zero)
	k2 := key1(2)
	reserve(&l, k2)
	testing.expect_value(t, observe(&l, k2, Event{sequence = 0, epoch = 1, kind = .Patch, usage = u_in(1)}), .Conflict)
	// terminal at seq equal to last observation -> Conflict; stale terminal
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 2, epoch = 2, disposition = .Success, mode = .None}), .Conflict)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None}), .Stale)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 9, epoch = 2, disposition = .Success, mode = .None}), .Gap)
	// wrong owner precedes sequence checks
	wrong := key1(1, .Claude_Code, 77)
	testing.expect_value(t, observe(&l, wrong, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(1)}), .Wrong_Owner)
}

@(test)
rc3_two_attempts_both_orders :: proc(t: ^testing.T) {
	revs := [2]bool{false, true}
	for reverse in revs {
		l: Ledger
		fresh(t, &l)
		ka := key1(1, .Claude_Code, 1)
		kb := key1(2, .Claude_Code, 2)
		ka.step, kb.step = 5, 5
		seal_fail :: proc(l: ^Ledger, k: Key) -> Status {
			if st := reserve(l, k); st != .Applied && st != .Duplicate { return st }
			return finish(l, k, Receipt{sequence = 1, epoch = 1, disposition = .Failed, mode = .Replace, usage = u_in_cost(4, 0.25)})
		}
		seal_ok :: proc(l: ^Ledger, k: Key) -> Status {
			if st := reserve(l, k); st != .Applied && st != .Duplicate { return st }
			return finish(l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in_cost(9, 0)})
		}
		s1, s2: Status
		if reverse {
			s1, s2 = seal_ok(&l, kb), seal_fail(&l, ka)
		} else {
			s1, s2 = seal_fail(&l, ka), seal_ok(&l, kb)
		}
		testing.expect_value(t, s1, .Applied)
		testing.expect_value(t, s2, .Applied)
		// replay both twice: duplicates change nothing
		testing.expect_value(t, seal_fail(&l, ka), .Duplicate)
		testing.expect_value(t, seal_ok(&l, kb), .Duplicate)
		sum, st := summary(&l, .All)
		testing.expect_value(t, st, .Applied)
		testing.expect_value(t, sum.sealed, u32(2))
		testing.expect_value(t, sum.pending, u32(0))
		testing.expect_value(t, sum.disp_counts[int(Disposition.Failed)], u32(1))
		testing.expect_value(t, sum.disp_counts[int(Disposition.Success)], u32(1))
		cost := sum.fields[int(Add_Field.Cost)]
		testing.expect_value(t, cost.sum, u128(250000000))
		testing.expect_value(t, cost.known_intervals, u64(2))
		testing.expect_value(t, cost.total_intervals, u64(2))
		testing.expect_value(t, cost.full_rows, u32(2))
		testing.expect_value(t, classify_field(sum, .Cost), .Complete)
		// exactly one success renders; failed is Unpublished
		buf: [512]u8
		line, rst := render(buf[:], &l, 2)
		testing.expect_value(t, rst, .Applied)
		testing.expect(t, line != "")
		_, rst2 := render(buf[:], &l, 1)
		testing.expect_value(t, rst2, .Unpublished)
	}
}

@(test)
rc3_partial_and_absent_cost :: proc(t: ^testing.T) {
	// omitted retry cost: one known of two
	l: Ledger
	fresh(t, &l)
	ka := key1(1)
	kb := key1(2, .Claude_Code, 2)
	reserve(&l, ka); reserve(&l, kb)
	finish(&l, ka, Receipt{sequence = 1, epoch = 1, disposition = .Failed, mode = .Replace, usage = u_in_cost(1, 0.25)})
	finish(&l, kb, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in(2)})
	sum, _ := summary(&l, .All)
	cost := sum.fields[int(Add_Field.Cost)]
	testing.expect_value(t, cost.sum, u128(250000000))
	testing.expect_value(t, cost.known_intervals, u64(1))
	testing.expect_value(t, classify_field(sum, .Cost), .Partial)

	// both absent
	l2: Ledger
	fresh(t, &l2)
	reserve(&l2, ka); reserve(&l2, kb)
	finish(&l2, ka, Receipt{sequence = 1, epoch = 1, disposition = .Failed, mode = .Replace, usage = u_in(1)})
	finish(&l2, kb, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in(2)})
	sum2, _ := summary(&l2, .All)
	testing.expect_value(t, sum2.fields[int(Add_Field.Cost)].known_intervals, u64(0))
	testing.expect_value(t, classify_field(sum2, .Cost), .Absent)

	// failed evidence withheld (Discard): cost stays absent, gauges cleared
	l3: Ledger
	fresh(t, &l3)
	reserve(&l3, ka)
	gu := agent.Usage{present = {.Input, .Context_Used, .Context_Window, .Cost_USD}, input_tokens = 8, context_used = 8, context_window = 100, cost_usd = 0.25}
	observe(&l3, ka, Event{sequence = 1, epoch = 1, kind = .Patch, usage = gu})
	testing.expect_value(t, finish(&l3, ka, Receipt{sequence = 2, epoch = 1, disposition = .Failed, mode = .Discard}), .Applied)
	row, _ := read(&l3, 1)
	testing.expect_value(t, row.known[int(Add_Field.Cost)], u32(0))
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(0))
	testing.expect_value(t, row.epoch, u32(1))
	testing.expect(t, row.gauge_present == {})
}

@(test)
disposition_mode_legality :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	// Unknown requires Discard; Success forbids Discard; invalid enums invalid.
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Patch, usage = u_in(1)}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .None}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Discard}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Invalid, mode = .None}), .Invalid_Event)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Invalid}), .Invalid_Event)
	// nonempty mask on None
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None, usage = u_in(1)}), .Invalid_Event)
	// maskBad precedes Bad_Epoch
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 9, disposition = .Success, mode = .None, usage = u_in(1)}), .Invalid_Event)
	// bad epoch with legal shape
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 9, disposition = .Success, mode = .None}), .Bad_Epoch)
	// slot still open; Unknown/Discard seals.
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Discard}), .Applied)
	row, _ := read(&l, 1)
	testing.expect_value(t, row.disposition, .Unknown)
}

@(test)
invalid_usage_then_explicit_unknown_seal :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	nan_u := agent.Usage{present = {.Cost_USD}, cost_usd = transmute(f64)u64(0x7ff8000000000000)}
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = nan_u}), .Invalid_Usage)
	neg := agent.Usage{present = {.Cost_USD}, cost_usd = -1}
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = neg}), .Invalid_Usage)
	inf := agent.Usage{present = {.Cost_USD}, cost_usd = transmute(f64)u64(0x7ff0000000000000)}
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = inf}), .Invalid_Usage)
	// still open at seq 0; coordinator seals Unknown/Discard at ordinal 1
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Discard}), .Applied)
	// invalid evidence at equal seq on sealed slot -> Conflict, never Duplicate
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = inf}), .Conflict)
}

@(test)
poisoned_absent_and_explicit_zero :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	// absent fields carry garbage: NaN cost storage, huge absent tokens.
	poison := agent.Usage{
		present = {.Input}, input_tokens = 0,
		output_tokens = 999, total_tokens = max(u64),
		cost_usd = transmute(f64)u64(0x7ff8000000000000),
	}
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = poison}), .Applied)
	snap, _ := snapshot(&l, 1)
	testing.expect_value(t, snap.cur.output_tokens, u64(0))
	testing.expect_value(t, snap.cur.cost_nano, u64(0))
	testing.expect(t, .Input in snap.cur.present)
	testing.expect(t, !(.Output in snap.cur.present))
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 2, epoch = 1, disposition = .Success, mode = .None}), .Applied)
	row, _ := read(&l, 1)
	testing.expect_value(t, row.known[int(Add_Field.Input)], u32(1)) // explicit zero is known
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(0))
	testing.expect_value(t, row.known[int(Add_Field.Output)], u32(0))
}

@(test)
gauges_only_and_no_samples :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	g := agent.Usage{present = {.Context_Used, .Context_Window}, context_used = 50, context_window = 200}
	observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = g})
	finish(&l, k, Receipt{sequence = 2, epoch = 1, disposition = .Success, mode = .None})
	row, _ := read(&l, 1)
	testing.expect_value(t, row.context_used, u64(50))
	testing.expect_value(t, row.context_window, u64(200))
	testing.expect_value(t, row.known[int(Add_Field.Input)], u32(0))
	// no samples at all
	k2 := key1(2)
	reserve(&l, k2)
	finish(&l, k2, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None})
	row2, _ := read(&l, 2)
	testing.expect_value(t, row2.epoch, u32(1))
	testing.expect_value(t, row2.known[int(Add_Field.Input)], u32(0))
	buf: [512]u8
	line, st := render(buf[:], &l, 2)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, line, "noko: claude usage serial=2 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?")
}

@(test)
cost_conversion_edges :: proc(t: ^testing.T) {
	cases := [?]struct{v: f64, nano: u64, st: Status}{
		{0, 0, .Applied},
		{transmute(f64)u64(0x8000000000000000), 0, .Applied}, // -0.0
		{0.25, 250000000, .Applied},
		{1.0 / 1024.0, 976562, .Applied},
		{3.0 / 1024.0, 2929688, .Applied},
		{5.0 / 1024.0, 4882812, .Applied}, // 4882812.5 ties to even (down)
		{7.0 / 1024.0, 6835938, .Applied}, // 6835937.5 ties to even (up)
		{18446744073.0, 18446744073000000000, .Applied},
		{18446744074.0, 0, .Range},
		{0.0000000004, 0, .Range}, // positive, rounds to zero nanodollars
		{1, 1000000000, .Applied},
		{19, 19000000000, .Applied},
		{0.000000001, 1, .Applied},
		{-1, 0, .Invalid_Usage},
		{transmute(f64)u64(0x7ff8000000000000), 0, .Invalid_Usage},
		{transmute(f64)u64(0x7ff0000000000000), 0, .Invalid_Usage},
		{transmute(f64)u64(0xfff0000000000000), 0, .Invalid_Usage},
		{1e20, 0, .Range},
		{1e300, 0, .Range},
		{5e-324, 0, .Range},
		{1e-300, 0, .Range},
		{1e-12, 0, .Range},
	}
	for c in cases {
		nano, st := cost_nano_from_usd(c.v)
		testing.expect_value(t, st, c.st)
		if c.st == .Applied {
			testing.expect_value(t, nano, c.nano)
		}
	}
	// exact binary halves are covered above (1/1024, 3/1024 are exact).
}

@(test)
render_exact_and_short_buffer :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(1, .Codex)
	reserve(&l, k)
	u := agent.Usage{
		present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window},
		input_tokens = 7, output_tokens = 3, cached_input_tokens = 0,
		total_tokens = 42, reasoning_output_tokens = 1, context_window = 200000,
	}
	observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Replace, usage = u})
	finish(&l, k, Receipt{sequence = 2, epoch = 1, disposition = .Success, mode = .None})
	want := "noko: codex usage serial=1 input=7 output=3 cached=0 total=42 reasoning=1 window=200000 cost_usd=?"
	buf: [512]u8
	line, st := render(buf[:], &l, 1)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, line, want)
	// one-short: Short_Buffer, dst bytes unchanged
	short: [128]u8
	for i in 0 ..< len(short) { short[i] = 0xAB }
	_, st2 := render(short[:len(want) - 1], &l, 1)
	testing.expect_value(t, st2, .Short_Buffer)
	for b in short { testing.expect_value(t, b, u8(0xAB)) }
	// exact fit
	exact: [128]u8
	line3, st3 := render(exact[:len(want)], &l, 1)
	testing.expect_value(t, st3, .Applied)
	testing.expect_value(t, line3, want)
	// nil / bounds / empty / pending
	_, st4 := render(buf[:], nil, 1)
	testing.expect_value(t, st4, .Invalid_Argument)
	_, st5 := render(buf[:], &l, 0)
	testing.expect_value(t, st5, .Invalid_Argument)
	_, st6 := render(buf[:], &l, 9)
	testing.expect_value(t, st6, .Empty)
	kp := key1(3, .Codex)
	reserve(&l, kp)
	observe(&l, kp, Event{sequence = 1, epoch = 1, kind = .Replace, usage = u})
	_, st7 := render(buf[:], &l, 3)
	testing.expect_value(t, st7, .Pending)
	pending_row, rst := read(&l, 3)
	testing.expect_value(t, rst, .Pending)
	testing.expect_value(t, pending_row, Row{})
	_, est := read(&l, 9)
	testing.expect_value(t, est, .Empty)
	// retained copies independent
	row_a, _ := read(&l, 1)
	row_a.sums[0] = 12345
	row_b, _ := read(&l, 1)
	testing.expect_value(t, row_b.sums[0], u128(7))
}

@(test)
ticket_mutations_leave_state_unchanged :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(2)
	k.step, k.wave, k.item = 3, 1, 2
	k.generation = 4
	reserve(&l, k)
	observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(10)})
	before, _ := snapshot(&l, 2)
	mutants := [?]Key{}
	_ = mutants
	dyn: [dynamic]Key
	defer delete(dyn)
	m := k; m.run = 8; append(&dyn, m)
	m = k; m.step = 4; append(&dyn, m)
	m = k; m.wave = 0; m.item = 0; append(&dyn, m)
	m = k; m.item = 3; append(&dyn, m)
	m = k; m.generation = 5; append(&dyn, m)
	m = k; m.route_id = 99; append(&dyn, m)
	m = k; m.provider = .Codex; m.transport = .Codex_App_Server; append(&dyn, m)
	for mut in dyn {
		st := observe(&l, mut, Event{sequence = 2, epoch = 1, kind = .Patch, usage = u_in(1)})
		testing.expect(t, st == .Wrong_Run || st == .Wrong_Owner)
		st2 := finish(&l, mut, Receipt{sequence = 2, epoch = 1, disposition = .Success, mode = .None})
		testing.expect(t, st2 == .Wrong_Run || st2 == .Wrong_Owner)
		after, _ := snapshot(&l, 2)
		testing.expect_value(t, after, before)
	}
	// Empty-slot mutations
	testing.expect_value(t, observe(&l, key1(9), Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(1)}), .Empty)
	testing.expect_value(t, finish(&l, key1(9), Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None}), .Empty)
}

@(test)
summary_filters_pending_and_second_run :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	ka := key1(1, .Claude_Code)
	kx := key1(2, .Codex)
	kp := key1(3, .Codex, 2)
	reserve(&l, ka); reserve(&l, kx); reserve(&l, kp)
	finish(&l, ka, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in_cost(10, 0.25)})
	finish(&l, kx, Receipt{sequence = 1, epoch = 1, disposition = .Cancelled, mode = .Replace, usage = u_in(5)})
	all, _ := summary(&l, .All)
	testing.expect_value(t, all.sealed, u32(2))
	testing.expect_value(t, all.pending, u32(1))
	testing.expect_value(t, all.fields[int(Add_Field.Input)].sum, u128(15))
	testing.expect_value(t, all.fields[int(Add_Field.Cost)].sum, u128(250000000))
	// pending blocks Complete even when known==total
	testing.expect_value(t, classify_field(all, .Input), .Partial)
	cl, _ := summary(&l, .Claude_Code)
	testing.expect_value(t, cl.sealed, u32(1))
	testing.expect_value(t, cl.pending, u32(0))
	testing.expect_value(t, classify_field(cl, .Cost), .Complete)
	cx, _ := summary(&l, .Codex)
	testing.expect_value(t, cx.sealed, u32(1))
	testing.expect_value(t, cx.pending, u32(1))
	testing.expect_value(t, cx.fields[int(Add_Field.Cost)].known_intervals, u64(0))
	_, st_inv := summary(&l, .Invalid)
	testing.expect_value(t, st_inv, .Invalid_Argument)
	_, st_nil := summary(nil, .All)
	testing.expect_value(t, st_nil, .Invalid_Argument)
	// clean second run (RC6): fresh ledger, fresh serials, cross-run refused
	l2: Ledger
	fresh(t, &l2, 8)
	k_other_run := ka
	testing.expect_value(t, reserve(&l2, k_other_run), .Wrong_Run)
	k8 := ka
	k8.run = 8
	testing.expect_value(t, reserve(&l2, k8), .Applied)
	testing.expect_value(t, finish(&l2, k8, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None}), .Applied)
	// original ledger unaffected
	row, _ := read(&l, 1)
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(10))
}

@(test)
max_tokens_across_resets :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(max(u64))})
	observe(&l, k, Event{sequence = 2, epoch = 2, kind = .Reset, usage = u_in(max(u64))})
	finish(&l, k, Receipt{sequence = 3, epoch = 2, disposition = .Success, mode = .None})
	row, _ := read(&l, 1)
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(max(u64)) * 2)
	sum, _ := summary(&l, .All)
	testing.expect_value(t, sum.fields[int(Add_Field.Input)].sum, u128(max(u64)) * 2)
	testing.expect_value(t, sum.fields[int(Add_Field.Input)].known_intervals, u64(2))
}

@(test)
zero_allocations_hot_path :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	old := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	l: Ledger
	testing.expect_value(t, init(&l, 7), .Applied)
	k := key1()
	reserve(&l, k)
	for seq in 1 ..= 8 {
		observe(&l, k, Event{sequence = u32(seq), epoch = 1, kind = .Patch, usage = u_in_cost(u64(seq), 0.1)})
	}
	finish(&l, k, Receipt{sequence = 9, epoch = 1, disposition = .Success, mode = .None})
	_, _ = summary(&l, .All)
	_, _ = read(&l, 1)
	buf: [512]u8
	_, _ = render(buf[:], &l, 1)
	testing.expect_value(t, track.total_allocation_count, i64(0))
	context.allocator = old
	mem.tracking_allocator_destroy(&track)
}

@(private)
fail_all_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	_ = data; _ = mode; _ = size; _ = alignment; _ = old; _ = old_size; _ = loc
	return nil, .Out_Of_Memory
}

// Allocation-failure injection: with an allocator that fails every
// allocation, the production hot path must still apply, because it
// attempts no allocation at all. Statuses are recorded under the failing
// allocator and asserted only after the real allocator is restored.
@(test)
allocation_failure_hot_path_applies :: proc(t: ^testing.T) {
	l: Ledger
	testing.expect_value(t, init(&l, 7), .Applied)
	k := key1()
	old := context.allocator
	context.allocator = mem.Allocator{procedure = fail_all_alloc}
	s1 := reserve(&l, k)
	s2 := observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in_cost(4, 0.5)})
	s3 := finish(&l, k, Receipt{sequence = 2, epoch = 1, disposition = .Success, mode = .None})
	_, s4 := read(&l, 1)
	_, s5 := summary(&l, .All)
	buf: [512]u8
	_, s6 := render(buf[:], &l, 1)
	context.allocator = old
	testing.expect_value(t, s1, .Applied)
	testing.expect_value(t, s2, .Applied)
	testing.expect_value(t, s3, .Applied)
	testing.expect_value(t, s4, .Applied)
	testing.expect_value(t, s5, .Applied)
	testing.expect_value(t, s6, .Applied)
	row, st := read(&l, 1)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, row.sums[int(Add_Field.Cost)], u128(500000000))
}

@(test)
sequence_limit :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1()
	reserve(&l, k)
	empty_u := agent.Usage{}
	for seq in u32(1) ..= MAX_OBS {
		st := observe(&l, k, Event{sequence = seq, epoch = 1, kind = .Patch, usage = empty_u})
		if st != .Applied {
			testing.expect_value(t, st, .Applied)
			break
		}
	}
	testing.expect_value(t, observe(&l, k, Event{sequence = MAX_OBS + 1, epoch = 1, kind = .Patch, usage = empty_u}), .Limit)
	// terminal position remains available
	testing.expect_value(t, finish(&l, k, Receipt{sequence = MAX_OBS + 1, epoch = 1, disposition = .Success, mode = .None}), .Applied)
}

@(test)
banked_cost_render_and_atomic_reset_refusal :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(1, .Codex)
	reserve(&l, k)
	uc := proc(v: f64) -> agent.Usage { return agent.Usage{present = {.Cost_USD}, cost_usd = v} }
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = uc(18446744073)}), .Applied)
	// Reset with invalid usage banks nothing and does not advance the epoch.
	snap0, _ := snapshot(&l, 1)
	nan_u := agent.Usage{present = {.Cost_USD}, cost_usd = transmute(f64)u64(0xfff8000000000000)}
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 2, kind = .Reset, usage = nan_u}), .Invalid_Usage)
	snap1, _ := snapshot(&l, 1)
	testing.expect(t, snap0.epoch == snap1.epoch && snap0.cur == snap1.cur && snap0.banked_sum == snap1.banked_sum)
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 2, kind = .Reset, usage = uc(18446744073)}), .Applied)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 3, epoch = 2, disposition = .Success, mode = .None}), .Applied)
	row, st := read(&l, 1)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, row.sums[int(Add_Field.Cost)], u128(36893488146000000000))
	dst: [512]u8
	line, rst := render(dst[:], &l, 1)
	testing.expect_value(t, rst, .Applied)
	testing.expect(t, strings.contains(line, "cost_usd=36893488146.000000000"))
}

@(test)
sealed_owner_precedence_and_cost_statuses :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(2, .Codex)
	reserve(&l, k)
	finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .None})
	other := key1(2, .Codex, 2)
	testing.expect_value(t, observe(&l, other, Event{sequence = 2, epoch = 1, kind = .Patch, usage = u_in(1)}), .Wrong_Owner)
	testing.expect_value(t, finish(&l, other, Receipt{sequence = 9, epoch = 1, disposition = .Success, mode = .None}), .Wrong_Owner)
	testing.expect_value(t, reserve(&l, k), .Duplicate)
	testing.expect_value(t, reserve(&l, other), .Wrong_Owner)
	// Cost status distinction on a fresh slot: negative tiny is Invalid_Usage,
	// positive rounds-to-zero (incl. subnormal) is Range; ordinal stays reusable.
	k2 := key1(3, .Codex)
	reserve(&l, k2)
	uc := proc(v: f64) -> agent.Usage { return agent.Usage{present = {.Cost_USD}, cost_usd = v} }
	testing.expect_value(t, observe(&l, k2, Event{sequence = 1, epoch = 1, kind = .Patch, usage = uc(-1e-300)}), .Invalid_Usage)
	testing.expect_value(t, observe(&l, k2, Event{sequence = 1, epoch = 1, kind = .Patch, usage = uc(1e-300)}), .Range)
	testing.expect_value(t, observe(&l, k2, Event{sequence = 1, epoch = 1, kind = .Patch, usage = uc(transmute(f64)u64(1))}), .Range)
	testing.expect_value(t, observe(&l, k2, Event{sequence = 1, epoch = 1, kind = .Patch, usage = u_in(3)}), .Applied)
}

@(test)
replace_clears_gauges_and_seq0_finish :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(6, .Codex)
	reserve(&l, k)
	// Seq-0 finish on an open slot conflicts and leaves it open.
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 0, epoch = 1, disposition = .Success, mode = .None}), .Conflict)
	gauged := agent.Usage{present = {.Input, .Context_Used, .Context_Window}, input_tokens = 10, context_used = 77, context_window = 200000}
	testing.expect_value(t, observe(&l, k, Event{sequence = 1, epoch = 1, kind = .Patch, usage = gauged}), .Applied)
	only_out := agent.Usage{present = {.Output}, output_tokens = 5}
	testing.expect_value(t, observe(&l, k, Event{sequence = 2, epoch = 1, kind = .Replace, usage = only_out}), .Applied)
	snap, _ := snapshot(&l, 6)
	testing.expect(t, .Input not_in snap.cur.present && .Context_Used not_in snap.cur.present && .Context_Window not_in snap.cur.present)
	// 1/2048 USD rounds ties-to-even to 488281 nanodollars.
	cost_u := agent.Usage{present = {.Cost_USD}, cost_usd = 1.0 / 2048.0}
	testing.expect_value(t, observe(&l, k, Event{sequence = 3, epoch = 1, kind = .Patch, usage = cost_u}), .Applied)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 4, epoch = 1, disposition = .Success, mode = .None}), .Applied)
	row, st := read(&l, 6)
	testing.expect_value(t, st, .Applied)
	testing.expect_value(t, row.known[int(Add_Field.Input)], u32(0))
	testing.expect_value(t, row.sums[int(Add_Field.Cost)], u128(488281))
	sum, sst := summary(&l, .All)
	testing.expect_value(t, sst, .Applied)
	testing.expect_value(t, classify_field(sum, .Input), Completeness.Absent)
}

@(test)
invalid_add_field_is_not_indexed :: proc(t: ^testing.T) {
	bad := Add_Field(255)
	row := Row{epoch = 1}
	sum := Summary{}
	testing.expect(t, !row_field_complete(row, bad))
	testing.expect_value(t, classify_field(sum, bad), Completeness.Invalid)
}

@(test)
refused_terminal_can_be_sealed_unknown_at_same_ordinal :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	k := key1(1)
	testing.expect_value(t, reserve(&l, k), .Applied)
	invalid := agent.Usage{present = {.Cost_USD}, cost_usd = -1}
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = invalid}), .Invalid_Usage)
	testing.expect_value(t, finish(&l, k, Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Discard}), .Applied)
	row, status := read(&l, 1)
	testing.expect_value(t, status, .Applied)
	testing.expect_value(t, row.disposition, Disposition.Unknown)
}

@(test)
refused_fractional_cost_preserves_prior_receipt :: proc(t: ^testing.T) {
	l: Ledger
	fresh(t, &l)
	first := key1(1, .Claude_Code)
	second := key1(2, .Codex)
	testing.expect_value(t, reserve(&l, first), .Applied)
	testing.expect_value(t, finish(&l, first, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = u_in(7)}), .Applied)
	testing.expect_value(t, reserve(&l, second), .Applied)
	tiny := agent.Usage{present = {.Cost_USD}, cost_usd = 1e-12}
	testing.expect_value(t, finish(&l, second, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = tiny}), .Range)
	receipt := Receipt{sequence = 1, epoch = 1, disposition = .Unknown, mode = .Discard}
	testing.expect_value(t, finish(&l, second, receipt), .Applied)
	testing.expect_value(t, finish(&l, second, receipt), .Duplicate)
	row, status := read(&l, 1)
	testing.expect_value(t, status, .Applied)
	testing.expect_value(t, row.sums[int(Add_Field.Input)], u128(7))
}
