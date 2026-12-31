#+test
package runstate

import "core:testing"
import fc "../flowcore"

// Tests of the window transition bridge. The plan is the ordinary three step
// plan. Its source row is rewritten to a tagged window source with zero legacy
// items, and the operands come from a Window_Set, exactly as the checked owner
// of the durable window supplies them. Live proposals and replay share one
// function, so every test also replays the log it just produced.

@(private = "file")
WB_AGENT :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(private = "file")
WB_PASS :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"pass"},{"id":"join","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(private = "file")
Fixture :: struct {
	plan:  ^fc.Plan,
	set:   fc.Window_Set,
	spans: [fc.WINDOW_MAX_ITEMS]fc.Span,
	pool:  [fc.WINDOW_MAX_ITEMS * 4]u8,
	env:   Window_Env,
}

@(private = "file")
wb_fixture :: proc(json: string, n, c: u32) -> ^Fixture {
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if code != .None || plan == nil {return nil}
	fx := new(Fixture)
	fx.plan = plan
	st := &plan.steps[plan.entry]
	st.n_items = 0
	st.conc = c
	for k in 0 ..< n {
		at := k * 4
		fx.pool[at] = 'w'
		fx.pool[at + 1] = '0' + u8(k / 100)
		fx.pool[at + 2] = '0' + u8(k / 10 % 10)
		fx.pool[at + 3] = '0' + u8(k % 10)
		fx.spans[k] = {off = at, len = 4}
	}
	fx.set.rows[plan.entry] = {present = true, worker = st.a, join = st.b, first = 0, n = n, c = c}
	fx.set.items = fx.spans[:n]
	fx.set.pool = fx.pool[:]
	view, ok := fc.window_view_make(plan, &fx.set)
	if !ok {
		fc.plan_release(&fx.plan)
		free(fx)
		return nil
	}
	fx.env = {plan = plan, view = view}
	return fx
}

@(private = "file")
wb_free_fixture :: proc(fx: ^Fixture) {
	if fx == nil {return}
	fc.plan_release(&fx.plan)
	free(fx)
}

@(private = "file")
Rig :: struct {
	fx:       ^Fixture,
	h:        Header,
	cur, scr: ^Workspace,
	cc, sc:   ^Window_Cache,
	now:      u64,
	records:  [1100]Record,
	payloads: [1100]string,
	count:    int,
	arena:    [1 << 18]u8,
	used:     int,
}

@(private = "file")
wb_rig_free :: proc(g: ^Rig) {
	if g == nil {return}
	window_cache_release(g.cc)
	window_cache_release(g.sc)
	free(g.cc)
	free(g.sc)
	free(g.cur)
	free(g.scr)
	free(g)
}

@(private = "file")
wb_rig :: proc(fx: ^Fixture, limit: u32) -> ^Rig {
	if fx == nil {return nil}
	g := new(Rig)
	g.fx = fx
	g.h = Header{identity = {run_id = 31, definition = {0 = 1}, policy = {0 = 2}}, limit = limit, deadline_ms = 1_000_000}
	g.cur, g.scr = new(Workspace), new(Workspace)
	g.cc, g.sc = new(Window_Cache), new(Window_Cache)
	if !create(g.cur, fx.plan, g.h) || !window_cache_init(g.cc, context.allocator) || !window_cache_init(g.sc, context.allocator) {
		wb_rig_free(g)
		return nil
	}
	return g
}

@(private = "file")
wb_cmd :: proc(op: Operation, key := Key{}, outcome := Outcome.None, payload: []u8 = nil) -> Command {
	return Command{event = {op = op, key = key, outcome = outcome}, payload = payload}
}

// Proposes through the real prepare and swaps both pairs only on Prepared.
// Payloads passed in must stay alive for the whole test, they live in the arena.
@(private = "file")
wb_do :: proc(g: ^Rig, command: Command, cancel := false) -> Decision {
	g.now += 1
	d := window_prepare(g.cur, g.cc, g.fx.env, g.h.identity, g.cur.revision, Sample{now_ms = g.now, cancel = cancel}, command, g.scr, g.sc)
	if d.status != .Prepared {return d}
	g.records[g.count] = d.record
	if len(command.payload) > 0 {g.payloads[g.count] = string(command.payload)}
	g.count += 1
	g.cur, g.scr = g.scr, g.cur
	g.cc, g.sc = g.sc, g.cc
	return d
}

@(private = "file")
Kind :: enum u8 {Plain, Escaped, Big, Control, Limit_Tail, Operand}

// The agent output of item k. Operand means no payload, the worker is a pass.
@(private = "file")
wb_fill :: proc(kind: Kind, k: u32, out: []u8) -> int {
	digits := [3]u8{'0' + u8(k / 100), '0' + u8(k / 10 % 10), '0' + u8(k % 10)}
	switch kind {
	case .Plain:
		out[0] = 'r'
		copy(out[1:], digits[:])
		return 4
	case .Operand:
		out[0] = 'w'
		copy(out[1:], digits[:])
		return 4
	case .Escaped:
		copy(out, `a"b\`)
		copy(out[4:], digits[:])
		out[7] = 9
		out[8], out[9] = 0xC3, 0xA9
		return 10
	case .Big, .Control, .Limit_Tail:
		if kind == .Limit_Tail && k >= 8 {
			out[0] = 'z'
			return 1
		}
		fill := u8('x') if kind == .Big else u8(1)
		for j in 0 ..< fc.MAX_TEXT_BYTES {out[j] = fill}
		return fc.MAX_TEXT_BYTES
	}
	return 0
}

@(private = "file")
wb_payload :: proc(g: ^Rig, kind: Kind, k: u32) -> []u8 {
	if kind == .Operand {return nil}
	at := g.used
	g.used += wb_fill(kind, k, g.arena[at:])
	return g.arena[at:g.used]
}

// Independent encoder of the expected compact array.
@(private = "file")
wb_oracle :: proc(kind: Kind, n: u32) -> [dynamic]u8 {
	out: [dynamic]u8
	append(&out, '[')
	buf: [fc.MAX_TEXT_BYTES]u8
	hex := "0123456789abcdef"
	for k in 0 ..< n {
		if k > 0 {append(&out, ',')}
		append(&out, '"')
		size := wb_fill(kind, k, buf[:])
		for b in buf[:size] {
			switch {
			case b == '"' || b == 92: append(&out, 92, b)
			case b < 32: append(&out, 92, 'u', '0', '0', hex[b >> 4], hex[b & 15])
			case: append(&out, b)
			}
		}
		append(&out, '"')
	}
	append(&out, ']')
	return out
}

// Source reserve, dispatch and success.
@(private = "file")
wb_open :: proc(g: ^Rig) -> bool {
	d := wb_do(g, wb_cmd(.Reserve))
	if d.status != .Prepared || d.record.issued_count != 1 {return false}
	key := d.record.issued[0]
	return wb_do(g, wb_cmd(.Dispatch, key)).status == .Prepared && wb_do(g, wb_cmd(.Complete, key, .Success)).status == .Prepared
}

@(private = "file")
wb_issue :: proc(g: ^Rig, dispatch: bool) -> (key: Key, ok: bool) {
	d := wb_do(g, wb_cmd(.Reserve))
	if d.status != .Prepared || d.record.issued_count != 1 {return {}, false}
	key = d.record.issued[0]
	if dispatch && wb_do(g, wb_cmd(.Dispatch, key)).status != .Prepared {return {}, false}
	return key, true
}

// Runs one whole window. Settles the lowest or the highest dispatched index.
// Returns the peak number of live workers. Stops early at any terminal.
@(private = "file")
wb_drive :: proc(g: ^Rig, kind: Kind, reverse: bool) -> (peak: int, ok: bool) {
	if !wb_open(g) {return 0, false}
	worker := g.fx.set.rows[g.fx.plan.entry].worker
	join_key: Key
	for {
		for {
			d := wb_do(g, wb_cmd(.Reserve))
			if d.status != .Prepared {break}
			k := d.record.issued[0]
			if k.ticket.step != worker {
				join_key = k
				break
			}
			if wb_do(g, wb_cmd(.Dispatch, k)).status != .Prepared {return 0, false}
			live := 0
			for e in g.cur.active[:g.cur.active_n] {
				if e.key.ticket.step == worker {live += 1}
			}
			peak = max(peak, live)
		}
		if join_key != (Key{}) {break}
		pick := -1
		for e, i in g.cur.active[:g.cur.active_n] {
			if e.phase != .Dispatched {continue}
			if pick < 0 || (e.key.ticket.item < g.cur.active[pick].key.ticket.item) != reverse {pick = i}
		}
		if pick < 0 {return peak, false}
		key := g.cur.active[pick].key
		if wb_do(g, wb_cmd(.Complete, key, .Success, wb_payload(g, kind, key.ticket.item))).status != .Prepared {return peak, false}
		if g.cur.terminal.cause != .None {return peak, true}
	}
	if wb_do(g, wb_cmd(.Dispatch, join_key)).status != .Prepared {return peak, false}
	return peak, wb_do(g, wb_cmd(.Complete, join_key, .Success)).status == .Prepared
}

@(private = "file")
Reader :: struct {
	g:        ^Rig,
	at, upto: int,
}

@(private = "file")
wb_read :: proc(ctx: rawptr) -> (record: Record, payload: []u8, status: Read_Status) {
	rd := cast(^Reader)ctx
	if rd.at >= rd.upto {return {}, nil, .End}
	i := rd.at
	rd.at += 1
	return rd.g.records[i], transmute([]u8)rd.g.payloads[i], .Next
}

@(private = "file")
Replayer :: struct {
	a, b:   ^Workspace,
	ca, cb: ^Window_Cache,
}

@(private = "file")
wb_replayer :: proc() -> ^Replayer {
	rp := new(Replayer)
	rp.a, rp.b = new(Workspace), new(Workspace)
	rp.ca, rp.cb = new(Window_Cache), new(Window_Cache)
	if !window_cache_init(rp.ca, context.allocator) || !window_cache_init(rp.cb, context.allocator) {
		window_cache_release(rp.ca)
		window_cache_release(rp.cb)
		free(rp.ca); free(rp.cb); free(rp.a); free(rp.b); free(rp)
		return nil
	}
	return rp
}

@(private = "file")
wb_replayer_free :: proc(rp: ^Replayer) {
	if rp == nil {return}
	window_cache_release(rp.ca)
	window_cache_release(rp.cb)
	free(rp.ca); free(rp.cb); free(rp.a); free(rp.b); free(rp)
}

// Replays the first `cut` records of the log into the replayer pair.
@(private = "file")
wb_replay :: proc(rp: ^Replayer, g: ^Rig, cut: int) -> (^Workspace, ^Window_Cache, bool) {
	rd := Reader{g = g, upto = cut}
	return window_replay_prefix(rp.a, rp.b, rp.ca, rp.cb, g.fx.env, g.h, g.h.identity, u64(cut + 1), wb_read, &rd)
}

@(private = "file")
wb_spare :: proc(rp: ^Replayer, head: ^Workspace, cache: ^Window_Cache) -> (^Workspace, ^Window_Cache) {
	scr, sc := rp.a, rp.ca
	if head == rp.a {scr = rp.b}
	if cache == rp.ca {sc = rp.cb}
	return scr, sc
}

// Applies the rest of the log on top of a replayed head.
@(private = "file")
wb_continue :: proc(rp: ^Replayer, g: ^Rig, head: ^Workspace, cache: ^Window_Cache, from: int) -> (^Workspace, ^Window_Cache, bool) {
	cur, cc := head, cache
	scr, sc := wb_spare(rp, head, cache)
	for i in from ..< g.count {
		if window_apply_record(cur, cc, g.fx.env, g.records[i], transmute([]u8)g.payloads[i], scr, sc) != .Ok {return cur, cc, false}
		cur, scr = scr, cur
		cc, sc = sc, cc
	}
	return cur, cc, true
}

@(private = "file")
wb_same :: proc(a: ^Workspace, ac: ^Window_Cache, b: ^Workspace, bc: ^Window_Cache) -> bool {
	if a^ != b^ || ac.cursor != bc.cursor || ac.refs != bc.refs || ac.opened != bc.opened || ac.source_step != bc.source_step {return false}
	for i in 0 ..< u32(fc.WINDOW_MAX_ITEMS) {
		if string(window_cache_item(ac, i)) != string(window_cache_item(bc, i)) {return false}
	}
	return true
}

@(test)
window_bridge_runs_zero_nine_and_over_eight_with_capacity_two :: proc(t: ^testing.T) {
	testing.expect(t, size_of(Workspace) <= 512 * 1024, "general workspace keeps its size")
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	for n in ([]u32{0, 1, 2, 9, 17, 254}) {
		for c in 1 ..= u32(2) {
			for rev in 0 ..< 2 {
				for kind in ([]Kind{.Plain, .Escaped}) {
					if kind == .Escaped && n > 17 {continue}
					fx := wb_fixture(WB_AGENT, n, c)
					g := wb_rig(fx, 256)
					if !testing.expect(t, g != nil, "fixture") {wb_free_fixture(fx); continue}
					defer wb_free_fixture(fx)
					defer wb_rig_free(g)
					peak, ok := wb_drive(g, kind, rev == 1)
					testing.expectf(t, ok, "live n=%d c=%d rev=%d", n, c, rev)
					if !ok {continue}
					term, has := terminal_view(g.cur)
					testing.expect(t, has && term.cause == .Succeeded, "succeeded")
					testing.expect_value(t, g.cur.scheduler.used, n + 2)
					testing.expect_value(t, peak, int(min(c, n)))
					oracle := wb_oracle(kind, n)
					defer delete(oracle)
					testing.expect(t, string(input_view(g.cur)) == string(oracle[:]), "sink bytes equal the independent array")
					testing.expect_value(t, term.sink, result_ref(oracle[:]))
					testing.expect(t, window_cache_verify(g.cur, g.cc), "cache matches the receipts")
					// One dispatch per index and per source and join.
					seen: [fc.WINDOW_MAX_ITEMS]u8
					starts := 0
					worker := g.fx.set.rows[g.fx.plan.entry].worker
					for r in g.records[:g.count] {
						if r.event.op != .Dispatch {continue}
						starts += 1
						if r.event.key.ticket.step == worker {seen[r.event.key.ticket.item] += 1}
					}
					testing.expect_value(t, starts, int(n) + 2)
					for k in 0 ..< n {testing.expectf(t, seen[k] == 1, "index %d started once", k)}
					// Every cut replays to the live prefix and continues to the live end.
					stride := 1 if g.count < 40 else g.count / 3
					for cut := 0; cut <= g.count; cut += stride {
						head, cache, rok := wb_replay(rp, g, cut)
						if !testing.expectf(t, rok, "replay cut %d", cut) {continue}
						testing.expect(t, window_cache_verify(head, cache), "replayed cache verifies")
						fin, fcache, cok := wb_continue(rp, g, head, cache, cut)
						testing.expectf(t, cok && wb_same(fin, fcache, g.cur, g.cc), "cut %d continues to the live end", cut)
					}
					head, cache, rok := wb_replay(rp, g, g.count)
					testing.expect(t, rok && wb_same(head, cache, g.cur, g.cc), "full replay equals live")
				}
			}
		}
	}
}

@(test)
window_bridge_restart_decisions_follow_the_committed_prefix :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	fx := wb_fixture(WB_AGENT, 3, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	defer wb_free_fixture(fx)
	defer wb_rig_free(g)
	same :: proc(t: ^testing.T, rp: ^Replayer, g: ^Rig, want: Window_Next) {
		testing.expect_value(t, window_head_next(g.cc), want)
		_, cache, ok := wb_replay(rp, g, g.count)
		testing.expect(t, ok, "replay")
		if ok {testing.expect_value(t, window_head_next(cache), want)}
	}
	testing.expect(t, wb_do(g, wb_cmd(.Reserve)).status == .Prepared)
	same(t, rp, g, .Open_Window)
	src := g.records[0].issued[0]
	testing.expect(t, wb_do(g, wb_cmd(.Dispatch, src)).status == .Prepared)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, src, .Success)).status == .Prepared)
	same(t, rp, g, .Issue)
	k0, ok0 := wb_issue(g, false)
	testing.expect(t, ok0)
	same(t, rp, g, .Replace)
	testing.expect(t, wb_do(g, wb_cmd(.Dispatch, k0)).status == .Prepared)
	same(t, rp, g, .Ambiguous)
	k1, ok1 := wb_issue(g, true)
	testing.expect(t, ok1)
	// Full window. Nothing more to issue and the reply of a sibling is awaited.
	testing.expect_value(t, wb_do(g, wb_cmd(.Reserve)).status, Status.Idle)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k1, .Success, wb_payload(g, .Plain, 1))).status == .Prepared)
	// The higher index settled first. Refill comes at once, without waiting for index zero.
	k2, ok2 := wb_issue(g, true)
	testing.expect(t, ok2 && k2.ticket.item == 2, "refill after a committed sibling")
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0))).status == .Prepared)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k2, .Success, wb_payload(g, .Plain, 2))).status == .Prepared)
	same(t, rp, g, .Claim_Join)
	jk, okj := wb_issue(g, false)
	testing.expect(t, okj && jk.ticket.step == g.fx.set.rows[g.fx.plan.entry].join && jk.ticket.wave == k0.ticket.wave && jk.ticket.item == 0, "join is tagged by step")
	same(t, rp, g, .Join_Claimed)
	// The claim is consumed once, also after a restart.
	testing.expect_value(t, wb_do(g, wb_cmd(.Reserve)).status, Status.Idle)
	testing.expect_value(t, g.cur.scheduler.used, u32(5))
	// The join array is assembled by index, not by completion order.
	testing.expect_value(t, string(input_view(g.cur)), `["r000","r001","r002"]`)
}

@(test)
window_bridge_refuses_forged_stale_swapped_and_duplicate_input :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	fx := wb_fixture(WB_AGENT, 3, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	defer wb_free_fixture(fx)
	defer wb_rig_free(g)
	_, ok := wb_drive(g, .Plain, false)
	if !testing.expect(t, ok) {return}
	mutate :: proc(rec: Record, variant: int) -> (out: Record, want: Window_Verdict, exact: bool, valid: bool) {
		out = rec
		keyed := rec.event.op == .Dispatch || rec.event.op == .Complete
		switch variant {
		case 0: out.identity.run_id += 1; return out, .Identity, true, true
		case 1: out.expected += 1; return out, .Stale, true, true
		case 2: out.revision += 1; return out, .Mismatch, true, true
		case 3: if keyed {out.event.key.attempt += 1; return out, .Stale, true, true}
		case 4: if keyed {out.event.key.ticket.item += 1; return out, .Stale, true, true}
		case 5: if rec.issued_count > 0 {out.issued[0].attempt += 1; return out, .Mismatch, true, true}
		case 6: if rec.issued_count > 0 {out.issued[0].ticket.item += 1; return out, .Mismatch, true, true}
		case 7:
			if rec.closed_count > 0 && rec.closed[0].disposition == .Success {
				out.closed[0].output.hash[0] ~= 1
				return out, .Mismatch, true, true
			}
		case 8: if rec.event.op == .Complete {out.event.outcome = .Failed; return out, .Ok, false, true}
		case 9: if rec.has_route {out.route.n += 1; return out, .Mismatch, true, true}
		}
		return out, .Ok, false, false
	}
	applied := 0
	for cut in 0 ..< g.count {
		head, cache, rok := wb_replay(rp, g, cut)
		if !testing.expectf(t, rok, "prefix %d", cut) {continue}
		scr, sc := wb_spare(rp, head, cache)
		payload := transmute([]u8)g.payloads[cut]
		for variant in 0 ..< 10 {
			bad, want, exact, valid := mutate(g.records[cut], variant)
			if !valid {continue}
			applied += 1
			got := window_apply_record(head, cache, g.fx.env, bad, payload, scr, sc)
			testing.expectf(t, got != .Ok, "record %d variant %d accepted", cut, variant)
			if exact {testing.expectf(t, got == want, "record %d variant %d verdict %v", cut, variant, got)}
			testing.expect_value(t, head.revision, u64(cut + 1))
		}
		// A swapped agent output no longer matches the recorded reference.
		if len(payload) > 0 {
			got := window_apply_record(head, cache, g.fx.env, g.records[cut], transmute([]u8)string("zz"), scr, sc)
			testing.expect_value(t, got, Window_Verdict.Mismatch)
		}
		testing.expect_value(t, window_apply_record(head, cache, g.fx.env, g.records[cut], payload, scr, sc), Window_Verdict.Ok)
	}
	testing.expect(t, applied > 40, "mutations were applied")

	// A forged record inside a stored prefix revokes the replay pair.
	g.records[3].issued[0].ticket.item += 1
	_, _, bad_ok := wb_replay(rp, g, g.count)
	testing.expect(t, !bad_ok && rp.a.revision == 0 && rp.b.revision == 0, "tampered prefix is revoked")
	g.records[3].issued[0].ticket.item -= 1
	// Anything after the terminal record is refused.
	g.records[g.count] = g.records[g.count - 1]
	_, _, extra_ok := wb_replay(rp, g, g.count + 1)
	testing.expect(t, !extra_ok, "record after the terminal")
	_, _, again := wb_replay(rp, g, g.count)
	testing.expect(t, again, "the honest prefix still replays")
}

@(test)
window_bridge_live_refusals_charge_nothing_and_publish_nothing :: proc(t: ^testing.T) {
	fx := wb_fixture(WB_AGENT, 3, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	defer wb_free_fixture(fx)
	defer wb_rig_free(g)
	saved := new(Workspace)
	defer free(saved)
	refused :: proc(t: ^testing.T, g: ^Rig, saved: ^Workspace, c: Command, want: Status, why: string) {
		saved^ = g.cur^
		count := g.count
		d := wb_do(g, c)
		testing.expectf(t, d.status == want && d.record == (Record{}), "%s status %v", why, d.status)
		testing.expectf(t, g.count == count && g.cur^ == saved^, "%s changed the head", why)
	}
	testing.expect(t, wb_open(g))
	k0, ok0 := wb_issue(g, true)
	k1, ok1 := wb_issue(g, false)
	testing.expect(t, ok0 && ok1)
	wb_refuses_version_two(t, g, k0, k1)
	// Unstarted, duplicate, forged and foreign keys.
	refused(t, g, saved, wb_cmd(.Complete, k1, .Success, wb_payload(g, .Plain, 1)), .Stale, "complete before dispatch")
	refused(t, g, saved, wb_cmd(.Dispatch, k0), .Stale, "second dispatch")
	forged := k1
	forged.ticket.serial += 5
	refused(t, g, saved, wb_cmd(.Dispatch, forged), .Stale, "forged serial")
	alien_key := k1
	alien_key.identity.run_id += 1
	refused(t, g, saved, wb_cmd(.Dispatch, alien_key), .Stale, "foreign identity")
	refused(t, g, saved, wb_cmd(.Park, k0), .Invalid, "waits do not exist in a window")
	// Monitored-only replacement, offered from the Dispatched phase it would need.
	refused(t, g, saved, wb_cmd(.Replace_Reserve, k0), .Invalid, "replacement is monitored-only")
	refused(t, g, saved, wb_cmd(.Prompt_Reject, k0), .Invalid, "prompt rejection is monitored-only")
	refused(t, g, saved, wb_cmd(.Prompt_Retry, k0), .Invalid, "prompt repair is monitored-only")
	// The same operation inside a stored record revokes the scratch pair only.
	g.now += 1
	stored := window_prepare(g.cur, g.cc, g.fx.env, g.h.identity, g.cur.revision, {now_ms = g.now}, wb_cmd(.Progress, k0), g.scr, g.sc)
	testing.expect_value(t, stored.status, Status.Prepared)
	stored.record.event.op = .Replace_Reserve
	saved^ = g.cur^
	testing.expect_value(t, window_apply_record(g.cur, g.cc, g.fx.env, stored.record, nil, g.scr, g.sc), Window_Verdict.Invalid)
	testing.expect(t, g.cur^ == saved^ && g.scr.revision == 0 && !g.sc.opened, "a refused replacement publishes nothing")
	testing.expect(t, window_cache_verify(g.cur, g.cc))
	refused(t, g, saved, wb_cmd(.Reserve, k0), .Invalid, "reserve carries no key")
	refused(t, g, saved, wb_cmd(.Complete, k0, .Lost, wb_payload(g, .Plain, 0)), .Invalid, "payload on a lost reply")
	// A stale revision and a foreign identity at the prepare boundary.
	g.now += 1
	d := window_prepare(g.cur, g.cc, g.fx.env, g.h.identity, g.cur.revision - 1, {now_ms = g.now}, wb_cmd(.Reserve), g.scr, g.sc)
	testing.expect_value(t, d.status, Status.Rejected_Revision)
	other := g.h.identity
	other.run_id += 1
	d = window_prepare(g.cur, g.cc, g.fx.env, other, g.cur.revision, {now_ms = g.now}, wb_cmd(.Reserve), g.scr, g.sc)
	testing.expect_value(t, d.status, Status.Rejected_Identity)
	// A valid completion commits once. Its repeat is stale and charges nothing.
	used := g.cur.scheduler.used
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0))).status == .Prepared)
	refused(t, g, saved, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0)), .Stale, "second completion")
	testing.expect_value(t, g.cur.scheduler.used, used)
	testing.expect_value(t, g.cc.cursor.window.done, u32(1))
	testing.expect(t, window_cache_verify(g.cur, g.cc))
}

// A window admits none of the question, replacement, version two or prompt
// repair tags and no unknown tag. It refuses them before priority, so neither
// cancellation nor the deadline turns one into a record, and before the scratch
// pair is written.
// Takes a running head with one dispatched and one reserved worker. The head
// pair stays unchanged and the scratch pair is left revoked.
@(private = "file")
wb_refuses_version_two :: proc(t: ^testing.T, g: ^Rig, k0, k1: Key) {
	head, scratch_before := new(Workspace), new(Workspace)
	defer free(head)
	defer free(scratch_before)
	head^ = g.cur^
	// A marker that any write to the scratch pair would destroy.
	g.scr.revision = 0xfeed
	g.sc.source_step = 0xfe
	scratch_before^ = g.scr^
	cursor, refs, opened := g.cc.cursor, g.cc.refs, g.cc.opened
	sc_cursor, sc_refs, sc_opened := g.sc.cursor, g.sc.refs, g.sc.opened
	data := make([]u8, len(g.cc.data))
	defer delete(data)
	copy(data, g.cc.data)
	sc_data := make([]u8, len(g.sc.data))
	defer delete(sc_data)
	copy(sc_data, g.sc.data)

	late := g.h.deadline_ms
	samples := [?]Sample{{now_ms = g.now + 1}, {now_ms = g.now + 1, cancel = true}, {now_ms = late}, {now_ms = late, cancel = true}}
	for key in ([]Key{k0, k1}) {
		for event in ([]Event{
			{op = .Park, key = key}, {op = .Answer_True, key = key}, {op = .Answer_False, key = key},
			{op = .Replace_Reserve, key = key}, {op = .Reconcile, key = key, outcome = .Failed},
			{op = .Loss, key = key, outcome = .Lost}, {op = .Prompt_Reject, key = key}, {op = .Prompt_Retry, key = key},
			{op = Operation(15), key = key}, {op = Operation(255), key = key},
		}) {
			for sample in samples {
				for reason in ([]Stop_Reason{.None, .Cancel, .Clock_Lost}) {
					command := Command{event = event}
					command.event.reason = reason
					d := window_prepare(g.cur, g.cc, g.fx.env, g.h.identity, g.cur.revision, sample, command, g.scr, g.sc)
					testing.expectf(t, d.status == .Invalid && d.record == (Record{}), "%v %v status %v", event.op, reason, d.status)
					testing.expect(t, g.cur^ == head^ && g.cc.cursor == cursor && g.cc.refs == refs && g.cc.opened == opened && string(g.cc.data) == string(data), "head pair changed")
					testing.expect(t, g.scr^ == scratch_before^ && g.sc.source_step == 0xfe && g.sc.cursor == sc_cursor && g.sc.refs == sc_refs && g.sc.opened == sc_opened && string(g.sc.data) == string(sc_data), "scratch pair written")
				}
			}
		}
	}

	// Control: the same cancelling sample does publish for an admitted operation.
	control := window_prepare(g.cur, g.cc, g.fx.env, g.h.identity, g.cur.revision, samples[1], wb_cmd(.Poll), g.scr, g.sc)
	testing.expect(t, control.status == .Prepared && control.record.event.reason == .Cancel, "control cancels")

	// The same operations inside a stored record fail replay and revoke scratch.
	for op in ([]Operation{.Park, .Answer_True, .Answer_False, .Replace_Reserve, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry, Operation(15), Operation(255)}) {
		stored := control.record
		stored.event = {op = op, key = k0}
		if op == .Reconcile {stored.event.outcome = .Failed}
		if op == .Loss {stored.event.outcome = .Lost}
		testing.expect_value(t, window_apply_record(g.cur, g.cc, g.fx.env, stored, nil, g.scr, g.sc), Window_Verdict.Invalid)
		testing.expect(t, g.cur^ == head^ && g.cc.cursor == cursor && g.cc.refs == refs && string(g.cc.data) == string(data), "head pair changed by replay")
		testing.expect(t, g.scr.revision == 0 && !g.sc.opened, "scratch published")
	}
}

@(test)
window_bridge_pure_worker_outputs_and_forged_views_fail_closed :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	fx := wb_fixture(WB_PASS, 3, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	defer wb_free_fixture(fx)
	defer wb_rig_free(g)
	// A pass worker returns its operand, recomputed from the view, with no payload.
	testing.expect(t, wb_open(g))
	k0, ok := wb_issue(g, true)
	testing.expect(t, ok)
	kind, input, live := window_reservation_input(g.cur, g.cc, fx.env, k0)
	testing.expect(t, !live, "a dispatched attempt gives no reservation input")
	_ = kind
	_ = input
	bad := wb_do(g, wb_cmd(.Complete, k0, .Success, transmute([]u8)string("x")))
	testing.expect_value(t, bad.status, Status.Invalid)
	// A truncated or missing source row makes the whole view unusable.
	items := fx.set.items
	fx.set.items = fx.set.items[:0]
	testing.expect_value(t, wb_do(g, wb_cmd(.Complete, k0, .Success)).status, Status.Invalid)
	fx.set.items = items
	row := fx.set.rows[fx.plan.entry]
	fx.set.rows[fx.plan.entry].present = false
	testing.expect_value(t, wb_do(g, wb_cmd(.Complete, k0, .Success)).status, Status.Invalid)
	fx.set.rows[fx.plan.entry] = row
	nil_view := fx.env
	nil_view.view = {}
	d := window_prepare(g.cur, g.cc, nil_view, g.h.identity, g.cur.revision, {now_ms = 99}, wb_cmd(.Reserve), g.scr, g.sc)
	testing.expect_value(t, d.status, Status.Invalid)
	// The honest view still works and the reservation input is the operand.
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k0, .Success)).status == .Prepared)
	k1, ok1 := wb_issue(g, false)
	testing.expect(t, ok1)
	kind, input, live = window_reservation_input(g.cur, g.cc, fx.env, k1)
	testing.expect(t, live && kind == .Pass && input == "w001", "operand of index one")
	testing.expect(t, wb_do(g, wb_cmd(.Dispatch, k1)).status == .Prepared)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k1, .Success)).status == .Prepared)
	k2, ok2 := wb_issue(g, true)
	testing.expect(t, ok2)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k2, .Success)).status == .Prepared)
	jk, okj := wb_issue(g, true)
	testing.expect(t, okj)
	testing.expect_value(t, string(input_view(g.cur)), `["w000","w001","w002"]`)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, jk, .Success)).status == .Prepared)
	term, has := terminal_view(g.cur)
	testing.expect(t, has && term.cause == .Succeeded)
	testing.expect_value(t, string(input_view(g.cur)), `["w000","w001","w002"]`)
	_, cache, rok := wb_replay(rp, g, g.count)
	testing.expect(t, rok && window_cache_verify(g.cur, g.cc) && cache != nil)
}

@(test)
window_bridge_exact_sink_ceiling_and_budget :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	// Eight items of 4096 control bytes fill the array to exactly 196633 bytes.
	fx := wb_fixture(WB_AGENT, 8, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	_, ok := wb_drive(g, .Control, false)
	testing.expect(t, ok)
	term, has := terminal_view(g.cur)
	testing.expect(t, has && term.cause == .Succeeded)
	testing.expect_value(t, term.sink.size, u32(fc.MAX_JOINED_BYTES))
	testing.expect_value(t, g.cc.cursor.window.bytes, u32(0)) // the closed wave is cleared
	oracle := wb_oracle(.Control, 8)
	testing.expect(t, string(input_view(g.cur)) == string(oracle[:]), "exact ceiling sink")
	delete(oracle)
	_, _, rok := wb_replay(rp, g, g.count)
	testing.expect(t, rok)
	wb_rig_free(g)
	wb_free_fixture(fx)

	// One more item after the ceiling fails the wave whole and publishes no sink.
	fx = wb_fixture(WB_AGENT, 9, 2)
	g = wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	_, ok = wb_drive(g, .Limit_Tail, false)
	testing.expect(t, ok)
	term, has = terminal_view(g.cur)
	testing.expect(t, has && term.cause == .Failed && term.sink == (Ref{}), "limit fails the wave")
	testing.expect_value(t, g.cc.cursor.window.stop, fc.Window_Stop.Limit)
	testing.expect_value(t, g.cc.cursor.window.done, u32(8))
	testing.expect_value(t, g.cur.scheduler.used, u32(10))
	testing.expect_value(t, term.decisive.ticket.item, u32(8))
	testing.expect(t, window_cache_verify(g.cur, g.cc))
	// The decisive Failure receipt keeps the agent reply as input evidence only.
	// The event stays a Success and no later success can consume the ref.
	decisive := g.cur.receipts[term.decisive.ticket.serial - 1]
	testing.expect(t, decisive.disposition == .Failure && decisive.failure == .Failed, "decisive failure")
	testing.expect(t, decisive.output.size != 0 && decisive.output.hash != ([32]u8{}), "overflow keeps the evidence ref")
	testing.expect(t, g.cc.cursor.window.done == 8 && !fc.window_committed(&g.cc.cursor.window, term.decisive.ticket.item), "dropped index is never committed")
	_, cache, lok := wb_replay(rp, g, g.count)
	testing.expect(t, lok && cache != nil && cache.cursor == g.cc.cursor, "limit replays")
	wb_rig_free(g)
	wb_free_fixture(fx)

	// The budget is source, every worker and the join. 17 items need 19.
	for limit in ([]u32{19, 20}) {
		fx = wb_fixture(WB_AGENT, 17, 2)
		g = wb_rig(fx, limit)
		if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
		_, ok = wb_drive(g, .Plain, false)
		term, has = terminal_view(g.cur)
		testing.expectf(t, ok && has && term.cause == .Succeeded && g.cur.scheduler.used == 19, "limit %d", limit)
		wb_rig_free(g)
		wb_free_fixture(fx)
	}
	fx = wb_fixture(WB_AGENT, 17, 2)
	g = wb_rig(fx, 18)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	d := wb_do(g, wb_cmd(.Reserve))
	testing.expect(t, d.status == .Prepared && d.record.issued_count == 0 && d.record.terminal.cause == .Step_Limit, "one short stops before any start")
	testing.expect_value(t, g.cur.scheduler.used, u32(0))
	testing.expect_value(t, wb_do(g, wb_cmd(.Reserve)).status, Status.Frozen)
	_, _, sok := wb_replay(rp, g, g.count)
	testing.expect(t, sok)
	wb_rig_free(g)
	wb_free_fixture(fx)
}

@(test)
window_bridge_cancel_replace_and_ambiguity :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)

	// Cancellation at a refill stops the wave, closes the live sibling as uncertain and drops it.
	fx := wb_fixture(WB_AGENT, 4, 2)
	g := wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	testing.expect(t, wb_open(g))
	k0, _ := wb_issue(g, true)
	k1, _ := wb_issue(g, true)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0))).status == .Prepared)
	d := wb_do(g, wb_cmd(.Reserve), true)
	testing.expect(t, d.status == .Prepared && d.record.event == (Event{op = .Stop, reason = .Cancel}) && d.record.issued_count == 0, "cancel precedes the refill")
	term, has := terminal_view(g.cur)
	testing.expect(t, has && term.cause == .Cancelled && term.uncertain_count == 1 && term.uncertain[0] == k1, "uncertain sibling")
	w := g.cc.cursor.window
	testing.expect(t, w.phase == .Stopped && w.stop == .Cancelled && w.live == 0 && w.dropped == 1 && w.done == 1, "dropped, not refilled")
	testing.expect_value(t, g.cur.receipts[k0.ticket.serial - 1].disposition, Disposition.Success)
	testing.expect_value(t, g.cur.receipts[k1.ticket.serial - 1].disposition, Disposition.Uncertain)
	testing.expect_value(t, wb_do(g, wb_cmd(.Reserve)).status, Status.Frozen)
	testing.expect_value(t, wb_do(g, wb_cmd(.Complete, k1, .Success, wb_payload(g, .Plain, 1))).status, Status.Frozen)
	head, cache, rok := wb_replay(rp, g, g.count)
	testing.expect(t, rok && wb_same(head, cache, g.cur, g.cc) && window_cache_verify(head, cache), "cancel replays")
	wb_rig_free(g)
	wb_free_fixture(fx)

	// Cancellation racing the final success wins and the success is not recorded.
	fx = wb_fixture(WB_AGENT, 1, 1)
	g = wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	testing.expect(t, wb_open(g))
	k0, _ = wb_issue(g, true)
	d = wb_do(g, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0)), true)
	testing.expect(t, d.status == .Prepared && d.record.event.op == .Stop && d.record.closed_count == 1 && d.record.closed[0].disposition == .Uncertain, "cancel wins")
	term, has = terminal_view(g.cur)
	testing.expect(t, has && term.cause == .Cancelled && term.sink == (Ref{}) && g.cc.cursor.window.done == 0, "no late output")
	wb_rig_free(g)
	wb_free_fixture(fx)

	// Replacement keeps serials and the cursor, debits nothing and fences old attempts.
	fx = wb_fixture(WB_AGENT, 3, 2)
	g = wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	testing.expect(t, wb_open(g))
	k0, _ = wb_issue(g, false)
	k1, _ = wb_issue(g, false)
	testing.expect_value(t, window_head_next(g.cc), Window_Next.Replace)
	d = wb_do(g, wb_cmd(.Recover))
	testing.expect(t, d.status == .Prepared && d.record.issued_count == 2, "one fenced set")
	n0, n1 := d.record.issued[0], d.record.issued[1]
	testing.expect(t, n0.ticket == k0.ticket && n1.ticket == k1.ticket && n0.attempt > k1.attempt && n1.attempt > n0.attempt, "same tickets, new attempts")
	testing.expect_value(t, g.cur.scheduler.used, u32(3))
	testing.expect(t, g.cc.cursor.window.next == 2 && g.cc.cursor.window.live == 2 && g.cc.cursor.used == 3, "cursor kept")
	testing.expect_value(t, window_head_next(g.cc), Window_Next.Replace)
	testing.expect_value(t, wb_do(g, wb_cmd(.Dispatch, k0)).status, Status.Stale)
	testing.expect(t, wb_do(g, wb_cmd(.Dispatch, n0)).status == .Prepared)
	// A dispatched attempt without a completion is never repeated.
	testing.expect_value(t, window_head_next(g.cc), Window_Next.Ambiguous)
	d = wb_do(g, wb_cmd(.Recover))
	term, has = terminal_view(g.cur)
	testing.expect(t, d.status == .Prepared && has && term.cause == .Ambiguous && term.uncertain_count == 1 && term.uncertain[0] == n0, "ambiguous freeze")
	w = g.cc.cursor.window
	testing.expect(t, w.phase == .Stopped && w.live == 0 && w.dropped == 2 && w.done == 0, "both indices dropped")
	testing.expect_value(t, g.cur.receipts[n1.ticket.serial - 1].disposition, Disposition.Unlaunched)
	head, cache, rok = wb_replay(rp, g, g.count)
	testing.expect(t, rok && wb_same(head, cache, g.cur, g.cc), "ambiguity replays")
	wb_rig_free(g)
	wb_free_fixture(fx)

	// A committed completion survives recovery. Nothing repeats and the join is claimed.
	fx = wb_fixture(WB_AGENT, 1, 2)
	g = wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	testing.expect(t, wb_open(g))
	k0, _ = wb_issue(g, true)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, k0, .Success, wb_payload(g, .Plain, 0))).status == .Prepared)
	testing.expect_value(t, wb_do(g, wb_cmd(.Recover)).status, Status.Idle)
	jk, okj := wb_issue(g, false)
	testing.expect(t, okj && jk.ticket.step == fx.set.rows[fx.plan.entry].join)
	wb_rig_free(g)
	wb_free_fixture(fx)

	// A dispatched source is ambiguous before any window exists.
	fx = wb_fixture(WB_AGENT, 2, 2)
	g = wb_rig(fx, 256)
	if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
	src, _ := wb_issue(g, true)
	d = wb_do(g, wb_cmd(.Recover))
	term, has = terminal_view(g.cur)
	testing.expect(t, d.status == .Prepared && has && term.cause == .Ambiguous && term.uncertain[0] == src, "source ambiguity")
	testing.expect(t, !g.cc.opened && window_cache_verify(g.cur, g.cc))
	wb_rig_free(g)
	wb_free_fixture(fx)
}

@(test)
window_bridge_failed_worker_drains_siblings_without_a_join :: proc(t: ^testing.T) {
	rp := wb_replayer()
	if !testing.expect(t, rp != nil) {return}
	defer wb_replayer_free(rp)
	for outcome in ([]Outcome{.Failed, .Timeout, .Cancelled, .Lost}) {
		fx := wb_fixture(WB_AGENT, 5, 2)
		g := wb_rig(fx, 256)
		if !testing.expect(t, g != nil) {wb_free_fixture(fx); return}
		testing.expect(t, wb_open(g))
		k0, _ := wb_issue(g, true)
		k1, _ := wb_issue(g, true)
		d := wb_do(g, wb_cmd(.Complete, k1, outcome))
		testing.expectf(t, d.status == .Prepared, "outcome %v", outcome)
		term, has := terminal_view(g.cur)
		testing.expect(t, has && term.cause != .None && term.cause != .Succeeded, "first cause freezes")
		testing.expect_value(t, g.cur.receipts[k0.ticket.serial - 1].disposition, Disposition.Uncertain)
		w := g.cc.cursor.window
		testing.expect(t, w.phase == .Stopped && w.live == 0 && w.done == 0 && !w.joined, "no refill and no join")
		testing.expect_value(t, g.cur.scheduler.used, u32(3))
		testing.expect_value(t, wb_do(g, wb_cmd(.Reserve)).status, Status.Frozen)
		head, cache, rok := wb_replay(rp, g, g.count)
		testing.expect(t, rok && wb_same(head, cache, g.cur, g.cc) && window_cache_verify(head, cache), "failure replays")
		wb_rig_free(g)
		wb_free_fixture(fx)
	}
}

@(test)
window_cache_lifetime_is_explicit_and_repeatable :: proc(t: ^testing.T) {
	a, b := new(Window_Cache), new(Window_Cache)
	defer free(a)
	defer free(b)
	testing.expect(t, !window_cache_copy(a, b), "uninitialized pair")
	testing.expect(t, window_cache_init(a, context.allocator))
	testing.expect(t, !window_cache_init(a, context.allocator), "no second allocation")
	testing.expect(t, window_cache_init(b, context.allocator))
	testing.expect(t, !window_cache_copy(a, a), "no self copy")
	text := transmute([]u8)string("hello")
	ref := result_ref(text)
	testing.expect(t, window_cache_store(a, 253, text, ref), "last index")
	testing.expect(t, !window_cache_store(a, 253, text, ref), "an index is stored once")
	testing.expect(t, !window_cache_store(a, 254, text, ref), "no index past the bound")
	testing.expect(t, !window_cache_store(a, 0, text, Ref{size = 4}), "ref must match the bytes")
	a.opened = true
	testing.expect(t, window_cache_copy(b, a))
	testing.expect(t, string(window_cache_item(b, 253)) == "hello" && b.opened && b.refs == a.refs)
	window_cache_clear(a)
	testing.expect(t, window_cache_item(a, 253) == nil && !a.opened && len(a.data) == WINDOW_CACHE_BYTES)
	window_cache_release(a)
	window_cache_release(a)
	window_cache_release(b)
	testing.expect(t, a.data == nil && b.data == nil && window_cache_item(b, 253) == nil)
}

@(test)
attempt_watch_window_metadata_replays_without_moving_progress :: proc(t: ^testing.T) {
	fx := wb_fixture(WB_AGENT, 2, 2)
	if !testing.expect(t, fx != nil) {return}
	defer wb_free_fixture(fx)
	g := wb_rig(fx, 8)
	if !testing.expect(t, g != nil) {return}
	defer wb_rig_free(g)
	g.h.watch, g.h.monitored, g.h.stall_ms = .Window, true, 1000
	if !testing.expect(t, create(g.cur, fx.plan, g.h)) {return}

	source := wb_do(g, wb_cmd(.Reserve)).record.issued[0]
	if !testing.expect(t, wb_do(g, wb_cmd(.Dispatch, source)).status == .Prepared) {return}
	testing.expect(t, wb_do(g, wb_cmd(.Watch_Meta, source)).status == .Invalid)
	if !testing.expect(t, wb_do(g, wb_cmd(.Complete, source, .Success)).status == .Prepared) {return}
	left := wb_do(g, wb_cmd(.Reserve)).record.issued[0]
	right := wb_do(g, wb_cmd(.Reserve)).record.issued[0]
	if !testing.expect(t, wb_do(g, wb_cmd(.Dispatch, left)).status == .Prepared) {return}
	testing.expect(t, wb_do(g, wb_cmd(.Watch_Meta, right)).status == .Stale)
	if !testing.expect(t, wb_do(g, wb_cmd(.Dispatch, right)).status == .Prepared) {return}
	forged := left
	forged.ticket.item = right.ticket.item
	testing.expect(t, wb_do(g, wb_cmd(.Watch_Meta, forged)).status == .Stale)

	old_active, old_cursor := g.cur.active, g.cc.cursor
	head := g.cur.revision
	meta := wb_do(g, wb_cmd(.Watch_Meta, right))
	testing.expect(t, meta.status == .Prepared && meta.record.revision == head + 1)
	testing.expect(t, meta.record.issued_count == 0 && meta.record.closed_count == 0)
	testing.expect(t, g.cur.active == old_active && g.cc.cursor == old_cursor)

	replayer := wb_replayer()
	if !testing.expect(t, replayer != nil) {return}
	defer wb_replayer_free(replayer)
	replayed, cache, ok := wb_replay(replayer, g, g.count)
	testing.expect(t, ok && wb_same(g.cur, g.cc, replayed, cache))

	cancel := wb_do(g, wb_cmd(.Watch_Meta, left), true)
	testing.expect(t, cancel.status == .Prepared && cancel.record.event.op == .Stop && cancel.record.terminal.cause == .Cancelled)
}

@(test)
attempt_watch_window_replacement_retains_high_index_and_issue :: proc(t: ^testing.T) {
	fx := wb_fixture(WB_AGENT, 10, 2)
	if !testing.expect(t, fx != nil) {return}
	defer wb_free_fixture(fx)
	g := wb_rig(fx, 16)
	if !testing.expect(t, g != nil) {return}
	defer wb_rig_free(g)
	g.h.watch, g.h.monitored, g.h.stall_ms = .Window, true, 1000
	if !testing.expect(t, create(g.cur, fx.plan, g.h)) {return}
	source, issued := wb_issue(g, true)
	if !testing.expect(t, issued && wb_do(g, wb_cmd(.Complete, source, .Success)).status == .Prepared) {return}
	for i in 0 ..< u32(9) {
		key, started := wb_issue(g, true)
		if !testing.expect(t, started && key.ticket.item == i) {return}
		if !testing.expect(t, wb_do(g, wb_cmd(.Complete, key, .Success, wb_payload(g, .Plain, i))).status == .Prepared) {return}
	}
	old, started := wb_issue(g, true)
	if !testing.expect(t, started && old.ticket.item == 9) {return}
	cursor := g.cc.cursor
	moved := wb_do(g, wb_cmd(.Replace_Reserve, old))
	if !testing.expect(t, moved.status == .Prepared && moved.record.issued_count == 1) {return}
	replacement := moved.record.issued[0]
	testing.expect(t, replacement.ticket == old.ticket && replacement.attempt > old.attempt)
	testing.expect(t, cursor == g.cc.cursor && g.cur.scheduler.used == cursor.used)
	testing.expect(t, wb_do(g, wb_cmd(.Complete, old, .Success, wb_payload(g, .Plain, 9))).status == .Stale)

	replayer := wb_replayer()
	if !testing.expect(t, replayer != nil) {return}
	defer wb_replayer_free(replayer)
	replayed, cache, ok := wb_replay(replayer, g, g.count)
	testing.expect(t, ok && wb_same(g.cur, g.cc, replayed, cache))

	rotated := wb_do(g, wb_cmd(.Recover))
	if !testing.expect(t, rotated.status == .Prepared && rotated.record.issued_count == 1) {return}
	fresh := rotated.record.issued[0]
	testing.expect(t, fresh.ticket == old.ticket && fresh.attempt > replacement.attempt)
	testing.expect(t, wb_do(g, wb_cmd(.Dispatch, replacement)).status == .Stale)
	if !testing.expect(t, wb_do(g, wb_cmd(.Dispatch, fresh)).status == .Prepared) {return}
	testing.expect(t, cursor == g.cc.cursor && g.cur.scheduler.used == cursor.used)
	if !testing.expect(t, wb_do(g, wb_cmd(.Complete, fresh, .Success, wb_payload(g, .Plain, 9))).status == .Prepared) {return}
	testing.expect(t, wb_do(g, wb_cmd(.Complete, fresh, .Success, wb_payload(g, .Plain, 9))).status == .Stale)
	_, joined := wb_issue(g, false)
	testing.expect(t, joined)
	testing.expect_value(t, string(input_view(g.cur)), `["r000","r001","r002","r003","r004","r005","r006","r007","r008","r009"]`)
	replayed, cache, ok = wb_replay(replayer, g, g.count)
	testing.expect(t, ok && wb_same(g.cur, g.cc, replayed, cache))
}
