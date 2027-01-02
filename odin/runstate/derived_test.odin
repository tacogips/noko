#+test
package runstate

import "core:testing"
import "core:mem"
import fc "../flowcore"

derived_json :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(private)
derived_step :: proc(p: ^fc.Plan, id: string) -> u32 {
	for i in 0..<p.n_steps {
		if fc.plan_step_id(p, u32(i)) == id {return u32(i)}
	}
	return 0
}

@(private)
derived_header :: proc(limit: u32, seed: Seed) -> Header {
	h := Header{identity = {run_id = 31, definition = {0 = 1}, policy = {0 = 2}}, limit = limit, deadline_ms = 999}
	commitment, _ := seed_commitment(h.identity, seed)
	h.identity.policy = derived_policy(seed.manifest, seed.grant, commitment)
	return h
}

@(private)
Drive :: struct {
	p: ^fc.Plan,
	h: Header,
	cur, scr: ^Workspace,
	j: Journal,
	now: u64,
}

@(private)
drive :: proc(d: ^Drive, c: Command, bytes: string = "") -> bool {
	c := c
	if bytes != "" {c.payload = transmute([]u8)bytes}
	dec := prepare(d.cur, d.p, d.h.identity, d.cur.revision, {now_ms = d.now}, c, d.scr)
	d.now += 1
	if dec.status != .Prepared {return false}
	d.j.records[d.j.n], d.j.bytes[d.j.n] = dec.record, bytes
	d.j.n += 1
	d.cur, d.scr = d.scr, d.cur
	return true
}

@(test)
test_derived_wave_seed_reserves_context_and_replays :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(derived_json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	a, b, x, y := new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer {free(a); free(b); free(x); free(y)}
	seed := Seed{kind = .Wave, step = derived_step(p, "start"), manifest = {0 = 7}, grant = {0 = 8}}
	h := derived_header(4, seed)
	testing.expect(t, create_derived(a, p, h, seed))
	testing.expect_value(t, a.scheduler.used, u32(1))
	testing.expect(t, a.scheduler.has_wave && !a.scheduler.has_ready && a.active_n == 0 && a.highest_attempt == 0)
	testing.expect_value(t, seed_base(.Wave), u32(1))
	d := Drive{p = p, h = h, cur = a, scr = b, now = 1}
	each := derived_step(p, "each")
	for _ in 0..<2 {testing.expect(t, drive(&d, {event = {op = .Reserve}}))}
	testing.expect_value(t, d.cur.active_n, 2)
	for i in 0..<2 {
		tk := d.cur.active[i].key.ticket
		testing.expect(t, tk.serial == u32(i)+2 && tk.wave == 1 && tk.item == u32(i) && tk.step == each)
	}
	for i in 0..<2 {
		testing.expect(t, drive(&d, {event = {op = .Dispatch, key = d.cur.active[i].key}}))
	}
	// Complete in reverse. The join keeps item order.
	k0, k1 := d.cur.active[0].key, d.cur.active[1].key
	testing.expect(t, drive(&d, {event = {op = .Complete, key = k1, outcome = .Success}}, "b"))
	testing.expect(t, drive(&d, {event = {op = .Complete, key = k0, outcome = .Success}}, "a"))
	testing.expect(t, drive(&d, {event = {op = .Reserve}}))
	testing.expect_value(t, d.cur.active[0].key.ticket.serial, u32(4))
	testing.expect(t, drive(&d, {event = {op = .Dispatch, key = d.cur.active[0].key}}))
	testing.expect(t, drive(&d, {event = {op = .Complete, key = d.cur.active[0].key, outcome = .Success}}))
	end, output, frozen := terminal_result(d.cur)
	testing.expect(t, frozen && end.cause == .Succeeded && end.used == 4)
	testing.expect_value(t, output, `["a","b"]`)
	// The reserved context has no receipt and no key.
	_, has := receipt(d.cur, fc.Ticket{run_id = h.identity.run_id, serial = 1})
	testing.expect(t, !has)
	r, found := receipt(d.cur, k0.ticket)
	testing.expect(t, found && r.disposition == .Success)
	// Replay agrees and refuses every changed seed.
	d.j.cursor = 0
	head, ok := rebuild_derived(x, y, p, h, seed, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, ok && head != nil && head^ == d.cur^)
	bad := seed
	bad.manifest[0] = 9
	d.j.cursor = 0
	head, ok = rebuild_derived(x, y, p, h, bad, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, !ok && head == nil && x.revision == 0 && y.revision == 0)
	bad = seed
	bad.grant[0] = 9
	d.j.cursor = 0
	_, ok = rebuild_derived(x, y, p, h, bad, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, !ok)
	// Ordinary entry never replays a derived journal.
	d.j.cursor = 0
	head, ok = rebuild(x, y, p, h, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, !ok && head == nil && x.revision == 0 && y.revision == 0)
	// A different selected step changes the commitment and the replay.
	bad = seed
	bad.kind, bad.step = .Ready, derived_step(p, "end")
	d.j.cursor = 0
	_, ok = rebuild_derived(x, y, p, h, bad, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, !ok)
}

@(test)
test_derived_wave_charges_reserved_slot_against_limit :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(derived_json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	a, b := new(Workspace), new(Workspace)
	defer {free(a); free(b)}
	seed := Seed{kind = .Wave, step = derived_step(p, "start"), manifest = {0 = 7}, grant = {0 = 8}}
	// Limit 2 funds the slot and one worker, not the batch of two.
	h := derived_header(2, seed)
	testing.expect(t, create_derived(a, p, h, seed))
	d := Drive{p = p, h = h, cur = a, scr = b, now = 1}
	testing.expect(t, drive(&d, {event = {op = .Reserve}}))
	end, _, frozen := terminal_result(d.cur)
	testing.expect(t, frozen && end.cause == .Step_Limit && end.used == 1 && d.cur.active_n == 0)
	// Limit 1 leaves no room for the slot plus work.
	h1 := derived_header(1, seed)
	other := new(Workspace)
	defer free(other)
	testing.expect(t, !create_derived(other, p, h1, seed) && other.revision == 0)
}

@(test)
test_derived_ready_seed_carries_verified_input :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(derived_json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	a, b, x, y := new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer {free(a); free(b); free(x); free(y)}
	input := "carried \"text\""
	seed := Seed{kind = .Ready, step = derived_step(p, "end"), input = transmute([]u8)input, manifest = {0 = 3}, grant = {0 = 4}}
	h := derived_header(3, seed)
	testing.expect(t, create_derived(a, p, h, seed))
	testing.expect_value(t, a.scheduler.used, u32(0))
	testing.expect(t, a.scheduler.has_ready && a.scheduler.ready == seed.step && !a.scheduler.has_wave)
	d := Drive{p = p, h = h, cur = a, scr = b, now = 1}
	testing.expect(t, drive(&d, {event = {op = .Reserve}}))
	key := d.cur.active[0].key
	testing.expect_value(t, key.ticket.serial, u32(1))
	kind, view, live := reservation_input(d.cur, p, key)
	testing.expect(t, live && kind == .Pass && view == input)
	testing.expect(t, drive(&d, {event = {op = .Dispatch, key = key}}))
	testing.expect(t, drive(&d, {event = {op = .Complete, key = key, outcome = .Success}}))
	end, output, frozen := terminal_result(d.cur)
	testing.expect(t, frozen && end.cause == .Succeeded && end.used == 1)
	testing.expect_value(t, output, input)
	d.j.cursor = 0
	head, ok := rebuild_derived(x, y, p, h, seed, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, ok && head != nil && head^ == d.cur^)
	// A substituted input does not match the bound commitment.
	changed := "carried 'text'"
	bad := seed
	bad.input = transmute([]u8)changed
	d.j.cursor = 0
	head, ok = rebuild_derived(x, y, p, h, bad, h.identity, d.cur.revision, read_next, &d.j)
	testing.expect(t, !ok && head == nil && x.revision == 0 && y.revision == 0)
}

@(test)
test_derived_ready_with_entry_matches_plain_create :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(derived_json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	a, b := new(Workspace), new(Workspace)
	defer {free(a); free(b)}
	seed := Seed{kind = .Ready, step = p.entry, manifest = {0 = 3}, grant = {0 = 4}}
	h := derived_header(4, seed)
	testing.expect(t, create_derived(a, p, h, seed))
	testing.expect(t, create(b, p, h))
	testing.expect(t, a^ == b^)
}

@(test)
test_derived_seed_refusals_leave_output_untouched :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(derived_json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	out := new(Workspace)
	defer free(out)
	good := Seed{kind = .Ready, step = derived_step(p, "end"), manifest = {0 = 3}, grant = {0 = 4}}
	h := derived_header(4, good)
	testing.expect(t, seed_valid(p, h, good))
	big := make([]u8, fc.MAX_JOINED_BYTES+1)
	defer delete(big)
	for i in 0..<len(big) {big[i] = 'a'}
	cases: [8]Seed
	cases[0] = good; cases[0].step = derived_step(p, "each") // worker as ready
	cases[1] = good; cases[1].step = 99 // unknown step
	cases[2] = good; cases[2].manifest = {}
	cases[3] = good; cases[3].grant = {}
	cases[4] = good; cases[4].input = big
	cases[5] = Seed{kind = .Wave, step = derived_step(p, "end"), manifest = {0 = 3}, grant = {0 = 4}} // not a fanout
	cases[6] = Seed{kind = .Wave, step = derived_step(p, "start"), input = transmute([]u8)string("x"), manifest = {0 = 3}, grant = {0 = 4}}
	bogus: u8 = 7
	cases[7] = good; cases[7].kind = Seed_Kind(bogus)
	for c, i in cases {
		out.revision = 42
		hc := derived_header(4, c)
		if i == 7 {hc = h}
		testing.expectf(t, !seed_valid(p, hc, c) && !create_derived(out, p, hc, c) && out.revision == 42, "refusal %d", i)
	}
	// A plain policy never satisfies the derived check.
	plain := h
	plain.identity.policy = {0 = 2}
	testing.expect(t, !seed_valid(p, plain, good) && !create_derived(out, p, plain, good))
	testing.expect(t, !create_derived(nil, p, h, good))
	_, bad_commit := seed_commitment({}, good)
	testing.expect(t, !bad_commit)
}

@(test)
test_derived_verified_prefix_is_evidence_without_execution_rights :: proc(t: ^testing.T) {
	source :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
"nodes":[{"id":"literal","kind":"literal","text":"carried"},{"id":"copy","kind":"pass"}],
"steps":[{"id":"start","nodeId":"literal"},{"id":"middle","nodeId":"copy"},{"id":"end","nodeId":"copy"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"middle"}},
{"fromStepId":"middle","target":{"kind":"local","toStepId":"end"}}]}`
	p, code := fc.plan_compile(transmute([]u8)string(source), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)

	out, alloc_error := new(Workspace)
	testing.expect_value(t, alloc_error, mem.Allocator_Error.None)
	if alloc_error != .None {return}
	defer free(out)
	scratch, scratch_error := new(Workspace)
	testing.expect_value(t, scratch_error, mem.Allocator_Error.None)
	if scratch_error != .None {return}
	defer free(scratch)

	start, middle, target := p.entry, derived_step(p, "middle"), derived_step(p, "end")
	input := transmute([]u8)string("carried")
	parent := Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 9}}
	rows := [2]Imported_Closure{
		{key = {identity = parent, ticket = {run_id = 7, serial = 1, step = start}, attempt = 1},
		 output = result_ref(input), issue_revision = 2, dispatch_revision = 3, close_revision = 4,
		 head_revision = 10, head_chain = {0 = 3}, publisher = {0 = 4}, receiving_step = middle},
		{key = {identity = parent, ticket = {run_id = 7, serial = 2, step = middle}, attempt = 2},
		 output = result_ref(input), issue_revision = 5, dispatch_revision = 6, close_revision = 7,
		 head_revision = 10, head_chain = {0 = 3}, publisher = {0 = 4}, receiving_step = target},
	}
	seed := Seed{
		version = 2, mode = .Preserve, history = rows[:], provenance = {0 = 1},
		kind = .Ready, step = target, input = input, manifest = {0 = 5}, grant = {0 = 6},
	}
	h := derived_header(1, seed)
	testing.expect(t, create_derived(out, p, h, seed))
	testing.expect(t, out.revision == 1 && out.scheduler.has_ready && out.scheduler.ready == target &&
		out.scheduler.used == 0 && out.highest_attempt == 0 && out.active_n == 0)
	_, receipt_found := receipt(out, rows[0].key.ticket)
	testing.expect(t, !receipt_found)
	journal: Journal
	head, rebuilt := rebuild_derived(out, scratch, p, h, seed, h.identity, 1, read_next, &journal)
	testing.expect(t, rebuilt && head == out && out.scheduler.ready == target && out.highest_attempt == 0)
	wrong_order := [2]Imported_Closure{rows[1], rows[0]}
	duplicates := [2]Imported_Closure{rows[0], rows[0]}
	changed := rows
	changed[1].publisher[0] += 1
	for i in 0 ..< 9 {
		bad := seed
		header := h
		switch i {
		case 0: bad.history = nil
		case 1: bad.history = rows[:1]
		case 2: bad.history = wrong_order[:]
		case 3: bad.history = duplicates[:]
		case 4: bad.history = changed[:]
		case 5: bad.version = 3
		case 6: bad.input = transmute([]u8)string("changed")
		case 7: bad.mode = .Fresh
		case 8: header.limit = 0
		}
		out.revision = 42
		testing.expectf(t, !create_derived(out, p, header, bad) && out.revision == 42, "create case %d", i)
		head, rebuilt = rebuild_derived(out, scratch, p, header, bad, h.identity, 1, read_next, &journal)
		testing.expectf(t, !rebuilt && head == nil && out.revision == 0 && scratch.revision == 0, "rebuild case %d", i)
	}
}
