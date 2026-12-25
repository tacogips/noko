package agent_usage_settlement_replay

// Independent consumer of the public agentusage API. Expectations are literals
// or the table written in replay_test.odin. Synthetic values only.

import "core:fmt"
import "core:testing"
import au "../../../odin/agentusage"
import agent "../../../vendor/miko/agent"

one_input :: proc(v: u64) -> agent.Usage {
	return agent.Usage{present = {.Input}, input_tokens = v}
}

key_for :: proc(v: agent.Vendor, serial: u32) -> au.Key {
	key, _ := au.bind(v, RUN, u64(v) + 1, {serial = serial})
	return key
}

fresh_ledger :: proc() -> ^au.Ledger {
	l := new(au.Ledger)
	au.init(l, RUN)
	return l
}

@(test)
every_vendor_has_one_checked_identity :: proc(t: ^testing.T) {
	transports := [?]au.Transport{.Invalid, .Claude_Stream, .Codex_App_Server, .Acp, .Pi_Rpc, .Cursor_Cli, .Http}
	for v in agent.vendor_all() {
		matched := 0
		for e in ENTRIES {
			if e.vendor != v { continue }
			matched += 1
			provider, ok := au.vendor_provider(v)
			testing.expect(t, ok && provider == e.provider)
			d, described := au.describe(provider)
			testing.expect(t, described && d.transport == e.transport)
			testing.expect_value(t, d.label, e.label)
			testing.expect_value(t, d.style, au.Row_Style.Standalone if v == .Cursor else au.Row_Style.Serial)
			for tr in transports {
				testing.expect_value(t, au.route_pair_valid(provider, tr), tr == e.transport)
			}
			testing.expect(t, au.filter_matches(.All, provider))
			testing.expect(t, !au.filter_matches(.Invalid, provider))
			testing.expect(t, !au.filter_matches(transmute(au.Filter)u8(255), provider))
			for other in ENTRIES {
				testing.expect_value(t, au.filter_matches(other.filter, provider), other.provider == provider)
			}
		}
		testing.expect_value(t, matched, 1)
	}
	testing.expect(t, !au.filter_matches(.All, .Invalid))
	testing.expect(t, !au.filter_matches(.All, transmute(au.Provider)u8(15)))
	_, bad := au.vendor_provider(transmute(agent.Vendor)u8(14))
	testing.expect(t, !bad)
	testing.expect_value(t, u8(au.Provider.Claude_Code), u8(1))
	testing.expect_value(t, u8(au.Provider.Open_Router), u8(14))
	testing.expect_value(t, u8(au.Filter.Codex), u8(3))
	testing.expect_value(t, u8(au.Filter.Open_Router), u8(15))
}

@(test)
binding_limits_and_refusals_preserve_state :: proc(t: ^testing.T) {
	for serial in ([?]u32{1, 256}) {
		_, ok := au.bind(.Gemini, RUN, 1, {serial = serial})
		testing.expect(t, ok)
	}
	for at in ([?]au.Position{{serial = 0}, {serial = 257}, {serial = 1, step = 128}, {serial = 1, wave = 1}, {serial = 9, wave = 1, item = 8}, {serial = 2, item = 1}}) {
		key, ok := au.bind(.Gemini, RUN, 1, at)
		testing.expect(t, !ok && key == au.Key{})
	}
	_, no_run := au.bind(.Gemini, 0, 1, {serial = 1})
	_, no_route := au.bind(.Gemini, RUN, 0, {serial = 1})
	testing.expect(t, !no_run && !no_route)

	l := fresh_ledger()
	defer free(l)
	before := new(au.Ledger)
	defer free(before)
	key := key_for(.PiRpc, 1)
	testing.expect_value(t, au.settle_success(l, key, one_input(7)), au.Status.Applied)
	before^ = l^

	other_run := key_for(.PiRpc, 2)
	other_run.run = 2
	swapped := key_for(.MuseAcp, 1)
	testing.expect_value(t, au.settle_success(l, key, one_input(7)), au.Status.Duplicate)
	testing.expect_value(t, au.settle_success(l, swapped, one_input(7)), au.Status.Wrong_Owner)
	testing.expect_value(t, au.settle_success(l, other_run, one_input(7)), au.Status.Wrong_Run)
	invalid := agent.Usage{present = {.Cost_USD}, cost_usd = -1}
	testing.expect_value(t, au.settle_success(l, key_for(.Codex, 2), invalid), au.Status.Invalid_Usage)
	rc := au.Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = one_input(8)}
	testing.expect_value(t, au.finish(l, key, rc), au.Status.Conflict)
	rc.sequence = 2
	testing.expect_value(t, au.finish(l, key, rc), au.Status.Closed)
	testing.expect(t, l^ == before^)
}

@(test)
sums_are_order_free_and_presence_is_exact :: proc(t: ^testing.T) {
	forward := fresh_ledger()
	defer free(forward)
	reverse := fresh_ledger()
	defer free(reverse)
	// Absent storage is poisoned. Explicit zero is a report.
	a := agent.Usage{present = {.Input, .Output}, input_tokens = 0, output_tokens = 2, total_tokens = 99, cost_usd = -5}
	b := one_input(5)
	testing.expect_value(t, au.settle_success(forward, key_for(.OpenAi, 1), a), au.Status.Applied)
	testing.expect_value(t, au.settle_success(forward, key_for(.Cursor, 2), b), au.Status.Applied)
	testing.expect_value(t, au.settle_success(reverse, key_for(.Cursor, 2), b), au.Status.Applied)
	testing.expect_value(t, au.settle_success(reverse, key_for(.OpenAi, 1), a), au.Status.Applied)
	x, _ := au.summary(forward, .All)
	y, _ := au.summary(reverse, .All)
	testing.expect(t, x == y)
	values := au.project_values(x)
	testing.expect(t, values[int(au.Add_Field.Input)] == au.Value{known = true, sum = 5})
	testing.expect(t, values[int(au.Add_Field.Output)] == au.Value{})
	testing.expect(t, values[int(au.Add_Field.Total)] == au.Value{})
}

@(test)
maximum_rows_and_cost_ties :: proc(t: ^testing.T) {
	l := fresh_ledger()
	defer free(l)
	for serial in 1 ..= u32(au.MAX_SLOTS) {
		testing.expect_value(t, au.settle_success(l, key_for(.Anthropic, serial), one_input(max(u64))), au.Status.Applied)
	}
	sum, st := au.summary(l, .Anthropic)
	testing.expect_value(t, st, au.Status.Applied)
	testing.expect_value(t, sum.fields[int(au.Add_Field.Input)].sum, u128(4722366482869645213440))

	ties := [?]struct{usd: f64, nano: u64}{{1.0 / 1024.0, 976562}, {3.0 / 1024.0, 2929688}}
	for tie in ties {
		nano, status := au.cost_nano_from_usd(tie.usd)
		testing.expect_value(t, status, au.Status.Applied)
		testing.expect_value(t, nano, tie.nano)
	}
	testing.expect(t, size_of(au.Slot) <= 1024)
	testing.expect(t, size_of(au.Ledger) <= 257 * 1024)
}

// The added providers keep the ledger's stale, reset and discard rules. Reset
// adds an interval. Discard leaves its interval unknown, never zero.
@(test)
stale_reset_and_discard_keep_coverage_exact :: proc(t: ^testing.T) {
	l := fresh_ledger()
	defer free(l)
	before := new(au.Ledger)
	defer free(before)

	kept := key_for(.Gemini, 1)
	testing.expect_value(t, au.reserve(l, kept), au.Status.Applied)
	first := au.Event{sequence = 1, epoch = 1, kind = .Replace, usage = one_input(3)}
	testing.expect_value(t, au.observe(l, kept, first), au.Status.Applied)
	restart := au.Event{sequence = 2, epoch = 2, kind = .Reset, usage = one_input(4)}
	testing.expect_value(t, au.observe(l, kept, restart), au.Status.Applied)

	before^ = l^
	testing.expect_value(t, au.observe(l, kept, first), au.Status.Stale)
	rc := au.Receipt{sequence = 1, epoch = 2, disposition = .Success, mode = .Replace, usage = one_input(5)}
	testing.expect_value(t, au.finish(l, kept, rc), au.Status.Stale)
	testing.expect(t, l^ == before^)

	rc.sequence = 3
	testing.expect_value(t, au.finish(l, kept, rc), au.Status.Applied)
	sum, _ := au.summary(l, .Gemini)
	testing.expect_value(t, sum.fields[int(au.Add_Field.Input)].total_intervals, u64(2))
	testing.expect(t, au.project_values(sum)[int(au.Add_Field.Input)] == au.Value{known = true, sum = 8})

	dropped := key_for(.MuseAcp, 2)
	testing.expect_value(t, au.reserve(l, dropped), au.Status.Applied)
	testing.expect_value(t, au.observe(l, dropped, first), au.Status.Applied)
	discard := au.Receipt{sequence = 2, epoch = 1, disposition = .Unknown, mode = .Discard}
	testing.expect_value(t, au.finish(l, dropped, discard), au.Status.Applied)
	all, _ := au.summary(l, .All)
	input := all.fields[int(au.Add_Field.Input)]
	testing.expect_value(t, input.sum, u128(8))
	testing.expect_value(t, input.known_intervals, u64(2))
	testing.expect_value(t, input.total_intervals, u64(3))
	testing.expect(t, au.project_values(all)[int(au.Add_Field.Input)] == au.Value{})

	buf: [au.MAX_LINE]u8
	_, unpublished := au.render(buf[:], l, 2)
	testing.expect_value(t, unpublished, au.Status.Unpublished)
}

short_buffer :: proc(t: ^testing.T, want: string,render: proc(dst: []u8) -> (string, au.Status)) {
	buf: [au.MAX_LINE]u8
	line, st := render(buf[:len(want)])
	testing.expect_value(t, st, au.Status.Applied)
	testing.expect_value(t, line, want)
	for &b in buf { b = 'x' }
	none, short := render(buf[:len(want) - 1])
	testing.expect_value(t, short, au.Status.Short_Buffer)
	testing.expect_value(t, none, "")
	for b in buf { testing.expect_value(t, b, u8('x')) }
}

@(test)
lines_fit_exactly_or_leave_the_buffer :: proc(t: ^testing.T) {
	short_buffer(t, "noko: cursor usage input=? output=? cached=? total=? reasoning=? context_used=? window=? cost_usd=?", proc(dst: []u8) -> (string, au.Status) {
		return au.render_sample(dst, .Cursor, {})
	})
	short_buffer(t, "noko: openrouter usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?", proc(dst: []u8) -> (string, au.Status) {
		return au.render_sample(dst, .Open_Router, {})
	})
	short_buffer(t, "noko: workflow usage attempts=0 input=? output=? cached=? total=? reasoning=? cost_usd=?\n", proc(dst: []u8) -> (string, au.Status) {
		return au.render_totals(dst, 0, {})
	})
	// The widest totals still fit the bounded line.
	values: [au.ADD_COUNT]au.Value
	for &v in values { v = {known = true, sum = max(u128)} }
	buf: [au.MAX_LINE]u8
	line, st := au.render_totals(buf[:], max(u32), values)
	testing.expect_value(t, st, au.Status.Applied)
	testing.expect(t, len(line) <= au.MAX_LINE)
	_, invalid := au.render_sample(buf[:], .Invalid, {})
	testing.expect_value(t, fmt.tprintf("%v", invalid), "Invalid_Key")
}
