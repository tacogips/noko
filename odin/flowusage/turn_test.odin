#+test
package flowusage

import "core:mem"
import "core:testing"
import agent "../../vendor/miko/agent"
import au "../agentusage"
import fr "../flowrun"

@(private = "file")
snap :: proc(serial: u32, route: fr.Grant_Route, u: agent.Usage) -> fr.Usage_Snapshot {
	return {valid = true, ticket = {run_id = 7, serial = serial}, route = route, usage = u}
}

@(private = "file")
add :: proc(c: ^fr.Usage_Collector, s: fr.Usage_Snapshot) {
	fr.usage_collect(c, 7, s.ticket, s, false)
}

@(test)
http_turn_has_no_ledger_key :: proc(t: ^testing.T) {
	_, ok := route_vendor(.Http_Turn)
	testing.expect(t, !ok, "an HTTP turn must never be charged to a ledger provider")
	_, bound := vendor_key(7, snap(1, .Http_Turn, {}))
	testing.expect(t, !bound)
	v, cok := route_vendor(.Claude_Code)
	testing.expect(t, cok && v == .ClaudeCode)
	v, cok = route_vendor(.Codex)
	testing.expect(t, cok && v == .Codex)
}

@(test)
http_turn_sums_known_unknown_zero_mixed :: proc(t: ^testing.T) {
	c := new(fr.Usage_Collector)
	defer free(c)
	l := new(au.Ledger)
	defer free(l)
	// Known values and an actual zero output, plus a mixed ledger row.
	add(c, snap(1, .Http_Turn, {present = {.Input, .Output}, input_tokens = 5, output_tokens = 0}))
	add(c, snap(2, .Http_Turn, {present = {.Input, .Output}, input_tokens = 3, output_tokens = 0}))
	add(c, snap(3, .Claude_Code, {present = {.Input, .Output}, input_tokens = 2, output_tokens = 4}))
	tot, code := fold(c, 7, l)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, tot.attempts, u32(3))
	testing.expect(t, tot.input.known && tot.input.sum == 10)
	testing.expect(t, tot.output.known && tot.output.sum == 4)
	testing.expect(t, !tot.cost_nano.known && !tot.total.known)

	// One HTTP row without output makes output unknown, input stays known.
	c2 := new(fr.Usage_Collector)
	defer free(c2)
	l2 := new(au.Ledger)
	defer free(l2)
	add(c2, snap(1, .Http_Turn, {present = {.Input}, input_tokens = 1}))
	add(c2, snap(2, .Codex, {present = {.Input, .Output}, input_tokens = 1, output_tokens = 9}))
	tot, code = fold(c2, 7, l2)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect(t, tot.input.known && tot.input.sum == 2)
	testing.expect(t, !tot.output.known)
}

@(test)
http_turn_invalid_ticket_is_internal :: proc(t: ^testing.T) {
	// Wrong run id latches the collector.
	c := new(fr.Usage_Collector)
	defer free(c)
	l := new(au.Ledger)
	defer free(l)
	bad := snap(1, .Http_Turn, {})
	bad.ticket.run_id = 8
	fr.usage_collect(c, 7, bad.ticket, bad, false)
	_, code := fold(c, 7, l)
	testing.expect_value(t, code, fr.Code.Internal)

	// Wave zero with a nonzero item is not a valid key.
	c2 := new(fr.Usage_Collector)
	defer free(c2)
	l2 := new(au.Ledger)
	defer free(l2)
	odd := snap(1, .Http_Turn, {})
	odd.ticket.item = 1
	add(c2, odd)
	_, code = fold(c2, 7, l2)
	testing.expect_value(t, code, fr.Code.Internal)

	// A non-finite cost is invalid evidence.
	c3 := new(fr.Usage_Collector)
	defer free(c3)
	l3 := new(au.Ledger)
	defer free(l3)
	nan := 0.0
	nan /= nan
	add(c3, snap(1, .Http_Turn, {present = {.Cost_USD}, cost_usd = nan}))
	_, code = fold(c3, 7, l3)
	testing.expect_value(t, code, fr.Code.Internal)
}

@(private = "file")
Vendor_Case :: struct {
	route:     fr.Grant_Route,
	provider:  au.Provider,
	transport: au.Transport,
	filter:    au.Filter,
}

@(private = "file")
VENDORS := [8]Vendor_Case {
	{.Claude_Code, .Claude_Code, .Claude_Stream, .Claude_Code},
	{.Codex, .Codex, .Codex_App_Server, .Codex},
	{.Antigravity, .Antigravity, .Acp, .Antigravity},
	{.Pi_Rpc, .Pi_Rpc, .Pi_Rpc, .Pi_Rpc},
	{.Cursor_Acp, .Cursor_Acp, .Acp, .Cursor_Acp},
	{.Kiro_Acp, .Kiro_Acp, .Acp, .Kiro_Acp},
	{.OpenCode_Acp, .Open_Code_Acp, .Acp, .Open_Code_Acp},
	{.Muse_Acp, .Muse_Acp, .Acp, .Muse_Acp},
}

// Vendor serial 3i+1, HTTP serial 3i+2 and then a gap. Every row is step zero.
@(private = "file")
mixed :: proc(c: ^fr.Usage_Collector, reverse: bool) {
	for n in 0 ..< len(VENDORS) {
		i := len(VENDORS) - 1 - n if reverse else n
		vendor := snap(u32(3 * i + 1), VENDORS[i].route, {present = {.Input}, input_tokens = u64(i + 1)})
		turn := snap(u32(3 * i + 2), .Http_Turn, {present = {.Input}, input_tokens = 100})
		if reverse {
			add(c, turn)
			add(c, vendor)
		} else {
			add(c, vendor)
			add(c, turn)
		}
	}
}

@(test)
http_turn_keeps_eight_vendor_identities :: proc(t: ^testing.T) {
	c := new(fr.Usage_Collector)
	defer free(c)
	l := new(au.Ledger)
	defer free(l)
	mixed(c, false)
	tot, code := fold(c, 7, l)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, tot.attempts, u32(16))
	// Vendors report 1 through 8 and each of the eight HTTP rows reports 100.
	testing.expect(t, tot.input.known && tot.input.sum == 836)
	testing.expect(t, !tot.output.known && tot.output.sum == 0)

	for want, i in VENDORS {
		serial := u32(3 * i + 1)
		row, status := au.read(l, serial)
		testing.expect_value(t, status, au.Status.Applied)
		key := au.Key {
			run        = 7,
			generation = 1,
			route_id   = u64(want.route) + 1,
			serial     = serial,
			provider   = want.provider,
			transport  = want.transport,
		}
		testing.expect_value(t, row.key, key)
		sum, st := au.summary(l, want.filter)
		testing.expect_value(t, st, au.Status.Applied)
		testing.expect_value(t, sum.sealed, u32(1))
		testing.expect_value(t, sum.fields[int(au.Add_Field.Input)].sum, u128(i + 1))
		_, empty := au.read(l, serial + 1)
		testing.expect_value(t, empty, au.Status.Empty)
	}

	// Arrival order changes neither the totals nor the bytes.
	c2 := new(fr.Usage_Collector)
	defer free(c2)
	l2 := new(au.Ledger)
	defer free(l2)
	mixed(c2, true)
	rev, rcode := fold(c2, 7, l2)
	testing.expect_value(t, rcode, fr.Code.None)
	testing.expect_value(t, rev, tot)
	a, b: [MAX_LINE]u8
	line, lcode := render(tot, a[:])
	other, ocode := render(rev, b[:])
	testing.expect(t, lcode == .None && ocode == .None && line == other)
}

@(private = "file")
totals_of :: proc(t: ^testing.T, rows: []fr.Usage_Snapshot) -> Totals {
	c := new(fr.Usage_Collector)
	defer free(c)
	for r in rows {
		add(c, r)
	}
	tot, code := settle(c, 7, context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	return tot
}

@(test)
http_turn_partial_zero_and_boundaries :: proc(t: ^testing.T) {
	// Empty masks count as attempts and leave every field unknown.
	empty := totals_of(t, {snap(1, .Http_Turn, {}), snap(2, .Http_Turn, {input_tokens = 9})})
	testing.expect_value(t, empty, Totals{attempts = 2})

	// A reported zero is known.
	zero := totals_of(t, {snap(1, .Http_Turn, {present = {.Input}})})
	testing.expect(t, zero.input.known && zero.input.sum == 0 && !zero.output.known)

	// A field missing from a vendor row is unknown despite the HTTP value.
	partial := totals_of(t, {
		snap(1, .Http_Turn, {present = {.Input, .Output, .Cost_USD}, output_tokens = 4, cost_usd = 0.25}),
		snap(2, .Muse_Acp, {present = {.Input, .Cost_USD}, cost_usd = 0.5}),
	})
	testing.expect(t, partial.input.known && !partial.output.known && partial.output.sum == 0)
	testing.expect(t, partial.cost_nano.known && partial.cost_nano.sum == 750_000_000)

	// Two maximum inputs sum exactly, on the last serial and largest wave key.
	last := snap(au.MAX_SLOTS, .Http_Turn, {present = {.Input}, input_tokens = max(u64)})
	last.ticket.step = au.MAX_STEPS - 1
	last.ticket.wave = au.MAX_SLOTS - 1
	last.ticket.item = au.MAX_ITEMS - 1
	big := totals_of(t, {snap(1, .Codex, {present = {.Input}, input_tokens = max(u64)}), last})
	testing.expect_value(t, big.attempts, u32(2))
	testing.expect(t, big.input.known && big.input.sum == 2 * u128(max(u64)))
}

@(private = "file")
refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// A refused fold publishes zero totals and leaves the collector unchanged.
@(private = "file")
refused :: proc(t: ^testing.T, c: ^fr.Usage_Collector, run_id: u64 = 7, loc := #caller_location) {
	before := new(fr.Usage_Collector)
	defer free(before)
	before^ = c^
	l := new(au.Ledger)
	defer free(l)
	tot, code := fold(c, run_id, l)
	testing.expect_value(t, code, fr.Code.Internal, loc = loc)
	testing.expect_value(t, tot, Totals{}, loc = loc)
	testing.expect(t, c.count == before.count && c.failed == before.failed, loc = loc)
	for i in 0 ..< len(c.rows) {
		now, was := c.rows[i], before.rows[i]
		testing.expect(t, now.valid == was.valid && now.ticket == was.ticket && now.route == was.route, loc = loc)
	}
}

@(test)
http_turn_bad_counts_and_rows_are_refused :: proc(t: ^testing.T) {
	c := new(fr.Usage_Collector)
	defer free(c)
	add(c, snap(1, .Http_Turn, {}))
	add(c, snap(2, .Codex, {}))

	// Low and high counts, then foreign and zero runs.
	c.count = 1
	refused(t, c)
	c.count = 3
	refused(t, c)
	c.count = 2
	refused(t, c, 8)
	refused(t, c, 0)

	// Swapped serials.
	c.rows[0].ticket.serial = 2
	c.rows[1].ticket.serial = 1
	refused(t, c)
	c.rows[0].ticket.serial = 1
	c.rows[1].ticket.serial = 2

	// Invalid dimensions on either kind of row.
	for i in 0 ..< 2 {
		kept := c.rows[i].ticket
		c.rows[i].ticket.step = au.MAX_STEPS
		refused(t, c)
		c.rows[i].ticket = kept
		c.rows[i].ticket.wave = kept.serial
		refused(t, c)
		c.rows[i].ticket = kept
	}

	// A tag that is neither a vendor nor an HTTP turn.
	unknown: u8 = 200
	c.rows[0].route = fr.Grant_Route(unknown)
	refused(t, c)
	c.rows[0].route = .Http_Turn

	// HTTP costs follow the ledger rules.
	for bad in ([?]f64{-1.0, 1.0e-12, transmute(f64)u64(0x7ff0000000000000)}) {
		c.rows[0].usage = {present = {.Cost_USD}, cost_usd = bad}
		refused(t, c)
	}
	c.rows[0].usage = {}

	// A live ledger is never reused or reset.
	l := new(au.Ledger)
	defer free(l)
	_, first := fold(c, 7, l)
	testing.expect_value(t, first, fr.Code.None)
	kept := new(au.Ledger)
	defer free(kept)
	kept^ = l^
	tot, again := fold(c, 7, l)
	testing.expect_value(t, again, fr.Code.Internal)
	testing.expect_value(t, tot, Totals{})
	testing.expect(t, l^ == kept^)

	// Refusals leave the destination untouched.
	dst: [MAX_LINE]u8
	for &b in dst {
		b = 0xaa
	}
	_, oom := summary_line(c, 7, dst[:], mem.Allocator{procedure = refuse})
	testing.expect_value(t, oom, fr.Code.Out_Of_Memory)
	c.failed = true
	line, code := summary_line(c, 7, dst[:], context.allocator)
	testing.expect_value(t, code, fr.Code.Internal)
	testing.expect_value(t, line, "")
	for b in dst {
		testing.expect_value(t, b, u8(0xaa))
	}
}

@(test)
http_turn_projection_refuses_wrong_identity :: proc(t: ^testing.T) {
	c := new(fr.Usage_Collector)
	defer free(c)
	mixed(c, false)
	good := new(au.Ledger)
	defer free(good)
	want, code := fold(c, 7, good)
	testing.expect_value(t, code, fr.Code.None)

	http: Http_Rows
	for _ in 0 ..< len(VENDORS) {
		testing.expect(t, http_add(&http, {present = {.Input}, input_tokens = 100}))
	}

	// Slot 12 holds the Cursor ACP row. Serial 2 is HTTP and serial 3 is a gap.
	tampers := [?]proc(l: ^au.Ledger) {
		proc(l: ^au.Ledger) { l.slots[12].key.provider = .Kiro_Acp },
		proc(l: ^au.Ledger) { l.slots[12].key.route_id += 1 },
		proc(l: ^au.Ledger) { l.slots[12].key.step += 1 },
		proc(l: ^au.Ledger) { l.slots[12].key.run += 1 },
		proc(l: ^au.Ledger) { l.slots[12].disposition = .Failed },
		proc(l: ^au.Ledger) { l.slots[12] = {} },
		proc(l: ^au.Ledger) { l.run += 1 },
		proc(l: ^au.Ledger) {
			key, _ := vendor_key(7, snap(3, .Codex, {}))
			au.reserve(l, key)
		},
		proc(l: ^au.Ledger) {
			key, _ := vendor_key(7, snap(3, .Codex, {}))
			au.settle_success(l, key, {})
		},
		proc(l: ^au.Ledger) {
			key, _ := vendor_key(7, snap(2, .Codex, {}))
			au.settle_success(l, key, {})
		},
	}
	l := new(au.Ledger)
	defer free(l)
	before := new(au.Ledger)
	defer free(before)

	l^ = good^
	tot, accepted := project_totals(c, 7, l, &http)
	testing.expect_value(t, accepted, fr.Code.None)
	testing.expect_value(t, tot, want)
	testing.expect(t, l^ == good^)

	collected := new(fr.Usage_Collector)
	defer free(collected)
	collected^ = c^
	for tamper in tampers {
		l^ = good^
		tamper(l)
		testing.expect(t, l^ != good^)
		before^ = l^
		bad, refusal := project_totals(c, 7, l, &http)
		testing.expect_value(t, refusal, fr.Code.Internal)
		testing.expect_value(t, bad, Totals{})
		testing.expect(t, l^ == before^)
		testing.expect(t, c.count == collected.count && c.failed == collected.failed)
		for row, i in c.rows {
			was := collected.rows[i]
			testing.expect(t, row.valid == was.valid && row.ticket == was.ticket && row.route == was.route && row.usage == was.usage)
		}
	}

	// The private HTTP count must match the HTTP rows.
	http.count += 1
	_, miscounted := project_totals(c, 7, good, &http)
	testing.expect_value(t, miscounted, fr.Code.Internal)
}
