#+test
package runstate

import "core:testing"
import fc "../flowcore"

DIGEST :: [32]u8{0 = 0xab, 31 = 1}

@(private)
Rig :: struct {
	t: ^testing.T,
	p: ^fc.Plan,
	h: Header,
	s, scratch: ^Workspace,
	j: Journal,
}

@(private)
rig_start :: proc(t: ^testing.T, p: ^fc.Plan, limit: u32, v2: bool) -> (r: Rig) {
	r = {t = t, p = p, s = new(Workspace), scratch = new(Workspace)}
	r.h = Header{identity = {run_id = 77, definition = {0 = 5}, policy = {0 = 6}}, limit = limit, deadline_ms = 1000}
	ok := create_v2(r.s, p, r.h) if v2 else create(r.s, p, r.h)
	testing.expect(t, ok)
	return
}

@(private)
rig_free :: proc(r: ^Rig) {
	free(r.s)
	free(r.scratch)
}

@(private)
rig_step :: proc(r: ^Rig, c: Command) -> bool {
	d := prepare(r.s, r.p, r.h.identity, r.s.revision, {now_ms = r.s.revision}, c, r.scratch)
	testing.expect_value(r.t, d.status, Status.Prepared)
	if d.status != .Prepared {return false}
	r.j.records[r.j.n], r.j.bytes[r.j.n] = d.record, string(c.payload)
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	return true
}

@(private)
rig_dispatch_all :: proc(r: ^Rig) {
	for i in 0..<r.s.active_n {
		if r.s.active[i].phase == .Reserved {
			testing.expect(r.t, rig_step(r, {event = {op = .Dispatch, key = r.s.active[i].key}}))
		}
	}
}

@(private)
rig_replay :: proc(r: ^Rig, v2: bool) -> (^Workspace, bool) {
	a, b := new(Workspace), new(Workspace)
	r.j.cursor = 0
	head: ^Workspace
	ok: bool
	if v2 {
		head, ok = rebuild_v2(a, b, r.p, r.h, r.h.identity, r.s.revision, read_next, &r.j)
	} else {
		head, ok = rebuild(a, b, r.p, r.h, r.h.identity, r.s.revision, read_next, &r.j)
	}
	if !ok {free(a); free(b); return nil, false}
	if head == a {free(b)} else {free(a)}
	return head, true
}

SINGLE :: `{"format":"noko-local-v1","id":"one","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
FANOUT :: `{"format":"noko-local-v1","id":"two","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(test)
test_operation_id_binds_digest_and_every_key_field :: proc(t: ^testing.T) {
	key := Key{identity = {run_id = 3, definition = {0 = 1}, policy = {0 = 2}}, ticket = {run_id = 3, serial = 1, step = 2, wave = 0, item = 0}, attempt = 4}
	base := operation_id(DIGEST, key)
	testing.expect_value(t, base, operation_id(DIGEST, key))
	testing.expect(t, base != ([32]u8{}))
	other := DIGEST
	other[5] ~= 1
	testing.expect(t, operation_id(other, key) != base)
	for field in 0..<9 {
		k := key
		switch field {
		case 0: k.identity.run_id += 1
		case 1: k.identity.definition[31] += 1
		case 2: k.identity.policy[31] += 1
		case 3: k.ticket.run_id += 1
		case 4: k.ticket.serial += 1
		case 5: k.ticket.step += 1
		case 6: k.ticket.wave += 1
		case 7: k.ticket.item += 1
		case 8: k.attempt += 1
		}
		testing.expectf(t, operation_id(DIGEST, k) != base, "key field %d", field)
	}
}

@(test)
test_takeover_pauses_and_reconcile_settles_once :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	r := rig_start(t, p, 1, true)
	defer rig_free(&r)
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	testing.expect_value(t, project(r.s), Projection.Running)
	key := r.s.active[0].key
	// A reservation alone never issued anything. Takeover replaces it.
	testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
	testing.expect_value(t, project(r.s), Projection.Paused_Uncertain)

	// Recovery of an open dispatch writes nothing and grants no right.
	saved := new(Workspace)
	defer free(saved)
	saved^ = r.s^
	for _ in 0..<3 {
		d := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 5}, {event = {op = .Recover}}, r.scratch)
		testing.expect(t, d.status == .Idle && d.record == (Record{}) && r.s^ == saved^)
	}
	list: [2]Pending
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 1)
	testing.expect(t, list[0].key == key && list[0].id == operation_id(DIGEST, key) && list[0].dispatch_revision == 3)

	// The same history under version one still freezes into Ambiguous.
	legacy := rig_start(t, p, 1, false)
	defer rig_free(&legacy)
	testing.expect(t, rig_step(&legacy, {event = {op = .Reserve}}))
	testing.expect(t, rig_step(&legacy, {event = {op = .Dispatch, key = legacy.s.active[0].key}}))
	ld := prepare(legacy.s, p, legacy.h.identity, legacy.s.revision, {now_ms = 5}, {event = {op = .Recover}}, legacy.scratch)
	testing.expect(t, ld.status == .Prepared && ld.record.terminal.cause == .Ambiguous)
	good := Evidence{header_digest = DIGEST, id = operation_id(DIGEST, key), key = key, dispatch_revision = 3}
	lv := check_evidence(legacy.s, good)
	testing.expect_value(t, lv, Verdict.Not_Paused_Contract)

	// Every rejection leaves the head alone and appends nothing.
	bad := [?]struct{ ev: Evidence, want: Verdict }{
		{{header_digest = {}, id = good.id, key = key, dispatch_revision = 3}, .Bad_Digest},
		{{header_digest = DIGEST, id = {}, key = key, dispatch_revision = 3}, .Wrong_Id},
		{{header_digest = DIGEST, id = good.id, key = key, dispatch_revision = 2}, .Wrong_Dispatch_Revision},
		{{header_digest = DIGEST, id = good.id, key = key, dispatch_revision = 4}, .Wrong_Dispatch_Revision},
		{{header_digest = {0 = 9}, id = good.id, key = key, dispatch_revision = 3}, .Wrong_Id},
		{{header_digest = DIGEST, id = good.id, key = {identity = key.identity, ticket = key.ticket, attempt = key.attempt+1}, dispatch_revision = 3}, .Not_Dispatched},
	}
	for c, i in bad {
		d, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 6}, c.ev, r.scratch)
		testing.expectf(t, v == c.want && d.status == .Invalid && r.s^ == saved^, "rejection %d got %v", i, v)
	}
	stale, sv := reconcile_failure(r.s, p, r.h.identity, r.s.revision-1, {now_ms = 6}, good, r.scratch)
	testing.expect(t, sv == .Accepted && stale.status == .Rejected_Revision && r.s^ == saved^)
	other_run := r.h.identity
	other_run.run_id += 1
	fd, _ := reconcile_failure(r.s, p, other_run,r.s.revision, {now_ms = 6}, good, r.scratch)
	testing.expect_value(t, fd.status, Status.Rejected_Identity)

	// Version one replay rejects a reconcile record. Version two accepts it.
	won, wv := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 6}, good, r.scratch)
	testing.expect_value(t, wv, Verdict.Accepted)
	testing.expect_value(t, won.status, Status.Prepared)
	end := won.record.terminal
	testing.expect(t, end.cause == .Failed && end.decisive == key && end.uncertain_count == 1 && end.uncertain[0] == key)
	testing.expect(t, end.sink == (Ref{}) && won.record.event.op == .Reconcile)
	r.j.records[r.j.n] = won.record
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	testing.expect_value(t, project(r.s), Projection.Terminal)
	item, found := receipt(r.s, key.ticket)
	testing.expect(t, found && item.disposition == .Uncertain && item.output == (Ref{}) && item.revision == r.s.revision)
	head, ok := rig_replay(&r, true)
	testing.expect(t, ok && head != nil && head^ == r.s^)
	if head != nil {free(head)}
	_, v1ok := rig_replay(&r, false)
	testing.expect(t, !v1ok)

	// One winner. A second decision or a late success finds a frozen head.
	again, av := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 7}, good, r.scratch)
	testing.expect(t, av == .Frozen && again.status == .Invalid)
	late := prepare(r.s, p, r.h.identity, r.s.revision, {}, {event = {op = .Complete, key = key, outcome = .Success}}, r.scratch)
	testing.expect_value(t, late.status, Status.Frozen)
	retry := prepare(r.s, p, r.h.identity, r.s.revision, {}, {event = {op = .Recover}}, r.scratch)
	testing.expect_value(t, retry.status, Status.Frozen)
}

@(test)
test_reconcile_not_allowed_in_version_one_or_without_dispatch :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	for v2 in 0..<2 {
		r := rig_start(t, p, 1, v2 == 1)
		defer rig_free(&r)
		testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
		key := r.s.active[0].key
		cmd := Command{event = {op = .Reconcile, key = key, outcome = .Failed}}
		saved := new(Workspace)
		defer free(saved)
		saved^ = r.s^
		d := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, cmd, r.scratch)
		// A reserved entry was never issued. It can never be reconciled.
		testing.expect(t, d.status != .Prepared && r.s^ == saved^)
		testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
		saved^ = r.s^
		d = prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, cmd, r.scratch)
		testing.expectf(t, (d.status == .Prepared) == (v2 == 1) && r.s^ == saved^, "mode %d status %v", v2, d.status)
		// Output, wrong outcome or a stop reason never ride along.
		for variant in 0..<3 {
			c := cmd
			switch variant {
			case 0: c.outcome = .Success
			case 1: c.reason = .Cancel
			case 2: c.payload = transmute([]u8)string("forged")
			}
			bd := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, c, r.scratch)
			testing.expectf(t, bd.status == .Invalid && r.s^ == saved^, "variant %d", variant)
		}
	}
}

@(test)
test_cancel_and_clock_loss_win_over_reconcile :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	for variant in 0..<3 {
		r := rig_start(t, p, 1, true)
		defer rig_free(&r)
		testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
		key := r.s.active[0].key
		testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
		good := Evidence{header_digest = DIGEST, id = operation_id(DIGEST, key), key = key, dispatch_revision = 3}
		sample := Sample{now_ms = 6}
		want := Cause.Failed
		switch variant {
		case 1: sample.cancel = true; want = .Cancelled
		case 2: sample.now_ms = 1000; want = .Timeout
		}
		d, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, sample, good, r.scratch)
		testing.expect_value(t, v, Verdict.Accepted)
		testing.expectf(t, d.status == .Prepared && d.record.terminal.cause == want, "variant %d cause %v", variant, d.record.terminal.cause)
		// The unresolved key stays listed whichever stop wins.
		testing.expect(t, d.record.terminal.uncertain_count == 1 && d.record.terminal.uncertain[0] == key)
	}
}

@(test)
test_several_pending_fail_closed_and_siblings_preserved :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(FANOUT), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	r := rig_start(t, p, 4, true)
	defer rig_free(&r)
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	src := r.s.active[0].key
	testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = src}}))
	testing.expect(t, rig_step(&r, {event = {op = .Complete, key = src, outcome = .Success}}))
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	rig_dispatch_all(&r)
	testing.expect_value(t, project(r.s), Projection.Paused_Uncertain)
	list: [2]Pending
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 2)
	testing.expect(t, list[0].key.ticket.serial < list[1].key.ticket.serial)
	testing.expect(t, list[0].id != list[1].id)
	short: [1]Pending
	testing.expect_value(t, pending(r.s, DIGEST, short[:]), 2)
	testing.expect(t, short[0] == list[0])

	saved := new(Workspace)
	defer free(saved)
	saved^ = r.s^
	for e in list {
		ev := Evidence{header_digest = DIGEST, id = e.id, key = e.key, dispatch_revision = e.dispatch_revision}
		d, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 20}, ev, r.scratch)
		testing.expect(t, v == .Multiple_Pending && d.status == .Invalid && r.s^ == saved^)
	}
	// Recovery with two pending still writes nothing and keeps both IDs.
	rd := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 20}, {event = {op = .Recover}}, r.scratch)
	testing.expect(t, rd.status == .Idle && r.s^ == saved^)

	// Reverse completion of the later sibling leaves one pending item.
	later := list[1]
	bytes := "R"
	testing.expect(t, rig_step(&r, {event = {op = .Complete, key = later.key, outcome = .Success}, payload = transmute([]u8)bytes}))
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 1)
	first := list[0]
	ev := Evidence{header_digest = DIGEST, id = first.id, key = first.key, dispatch_revision = first.dispatch_revision}
	d, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 21}, ev, r.scratch)
	testing.expect_value(t, v, Verdict.Accepted)
	testing.expect_value(t, d.status, Status.Prepared)
	testing.expect(t, d.record.terminal.cause == .Failed && d.record.terminal.sink == (Ref{}) && d.record.terminal.uncertain_count == 1)
	r.j.records[r.j.n] = d.record
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	done, found := receipt(r.s, later.key.ticket)
	testing.expect(t, found && done.disposition == .Success)
	open, found2 := receipt(r.s, first.key.ticket)
	testing.expect(t, found2 && open.disposition == .Uncertain)
	head, ok := rig_replay(&r, true)
	testing.expect(t, ok && head != nil && head^ == r.s^)
	if head != nil {free(head)}
}

@(test)
test_live_loss_is_explicit_once_and_replays :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	r := rig_start(t, p, 1, true)
	defer rig_free(&r)
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	key := r.s.active[0].key
	testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
	d := record_loss(r.s, p, r.h.identity, r.s.revision, {now_ms = 5}, key, r.scratch)
	testing.expect_value(t, d.status, Status.Prepared)
	testing.expect(t, d.record.event == (Event{op = .Loss, key = key, outcome = .Lost}))
	testing.expect(t, d.record.closed_count == 0 && d.record.issued_count == 0 && d.record.terminal.cause == .None)
	r.j.records[r.j.n] = d.record
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	// The loss closes nothing and the dispatch stays pending and marked.
	testing.expect_value(t, project(r.s), Projection.Paused_Uncertain)
	_, closed := receipt(r.s, key.ticket)
	testing.expect(t, !closed && r.s.active_n == 1 && r.s.active[0].lost)
	list: [1]Pending
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 1)
	testing.expect(t, list[0].lost && list[0].key == key && list[0].dispatch_revision == 3)

	head, ok := rig_replay(&r, true)
	testing.expect(t, ok && head != nil && head^ == r.s^)
	if head != nil {free(head)}
	_, v1ok := rig_replay(&r, false)
	testing.expect(t, !v1ok)

	// A repeated loss, late progress, late settlement and recovery change nothing.
	saved := new(Workspace)
	defer free(saved)
	saved^ = r.s^
	later := [?]Command{
		{event = {op = .Loss, key = key, outcome = .Lost}},
		{event = {op = .Progress, key = key}},
		{event = {op = .Complete, key = key, outcome = .Success}},
		{event = {op = .Complete, key = key, outcome = .Failed}},
	}
	for c, i in later {
		bd := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 9}, c, r.scratch)
		testing.expectf(t, bd.status == .Stale && r.s^ == saved^, "late command %d status %v", i, bd.status)
	}
	rd := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 9}, {event = {op = .Recover}}, r.scratch)
	testing.expect(t, rd.status == .Idle && r.s^ == saved^)

	// The one operator decision still settles a lost dispatch exactly once.
	good := Evidence{header_digest = DIGEST, id = operation_id(DIGEST, key), key = key, dispatch_revision = 3}
	won, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 10}, good, r.scratch)
	testing.expect_value(t, v, Verdict.Accepted)
	testing.expect(t, won.status == .Prepared && won.record.terminal.cause == .Failed && won.record.terminal.sink == (Ref{}))
	r.j.records[r.j.n] = won.record
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	head, ok = rig_replay(&r, true)
	testing.expect(t, ok && head != nil && head^ == r.s^)
	if head != nil {free(head)}
}

@(test)
test_loss_rejects_invalid_caller_evidence :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	for v2 in 0..<2 {
		r := rig_start(t, p, 1, v2 == 1)
		defer rig_free(&r)
		testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
		key := r.s.active[0].key
		saved := new(Workspace)
		defer free(saved)
		saved^ = r.s^
		// A reservation was never issued, so no loss can name it.
		rd := record_loss(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, key, r.scratch)
		testing.expectf(t, rd.status != .Prepared && r.s^ == saved^, "reserved mode %d", v2)
		testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
		saved^ = r.s^
		d := record_loss(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, key, r.scratch)
		testing.expectf(t, (d.status == .Prepared) == (v2 == 1) && r.s^ == saved^, "mode %d status %v", v2, d.status)
		if v2 == 0 {continue}
		wrong := key
		wrong.attempt += 1
		other_run_key := key
		other_run_key.identity.run_id += 1
		bad := [?]Command{
			{event = {op = .Loss, key = key, outcome = .Failed}},
			{event = {op = .Loss, key = key, outcome = .Success}},
			{event = {op = .Loss, key = key}},
			{event = {op = .Loss, key = key, outcome = .Lost, reason = .Cancel}},
			{event = {op = .Loss, key = key, outcome = .Lost}, payload = transmute([]u8)string("forged")},
		}
		for c, i in bad {
			bd := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, c, r.scratch)
			testing.expectf(t, bd.status == .Invalid && r.s^ == saved^, "variant %d status %v", i, bd.status)
		}
		missing := [?]Key{{}, wrong, other_run_key}
		for k, i in missing {
			bd := record_loss(r.s, p, r.h.identity, r.s.revision, {now_ms = 3}, k, r.scratch)
			testing.expectf(t, bd.status == .Stale && r.s^ == saved^, "key %d status %v", i, bd.status)
		}
		stale := record_loss(r.s, p, r.h.identity, r.s.revision-1, {now_ms = 3}, key, r.scratch)
		testing.expect_value(t, stale.status, Status.Rejected_Revision)
		other := r.h.identity
		other.run_id += 1
		wrong_run := record_loss(r.s, p, other, r.s.revision, {now_ms = 3}, key, r.scratch)
		testing.expect_value(t, wrong_run.status, Status.Rejected_Identity)
		testing.expect(t, r.s^ == saved^)
	}
}

@(test)
test_cancel_and_timeout_win_over_loss :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	for variant in 0..<2 {
		r := rig_start(t, p, 1, true)
		defer rig_free(&r)
		testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
		key := r.s.active[0].key
		testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
		sample := Sample{now_ms = 6}
		want := Cause.Cancelled
		if variant == 0 {sample.cancel = true} else {sample.now_ms = 1000; want = .Timeout}
		d := record_loss(r.s, p, r.h.identity, r.s.revision, sample, key, r.scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expectf(t, d.record.terminal.cause == want && d.record.event.op != .Loss, "variant %d cause %v", variant, d.record.terminal.cause)
		// The stop lists the unresolved key and never turns it into success.
		testing.expect(t, d.record.terminal.uncertain_count == 1 && d.record.terminal.uncertain[0] == key)
		testing.expect(t, d.record.terminal.sink == (Ref{}))
	}
}

@(test)
test_loss_preserves_verified_sibling_and_pending_order :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(FANOUT), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	r := rig_start(t, p, 4, true)
	defer rig_free(&r)
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	src := r.s.active[0].key
	testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = src}}))
	testing.expect(t, rig_step(&r, {event = {op = .Complete, key = src, outcome = .Success}}))
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	rig_dispatch_all(&r)
	list: [2]Pending
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 2)
	first, second := list[0], list[1]

	// Lose the later sibling first. Pending order and the other sibling stay.
	d := record_loss(r.s, p, r.h.identity, r.s.revision, {now_ms = r.s.revision}, second.key, r.scratch)
	testing.expect_value(t, d.status, Status.Prepared)
	r.j.records[r.j.n] = d.record
	r.j.n += 1
	r.s, r.scratch = r.scratch, r.s
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 2)
	testing.expect(t, list[0].key == first.key && !list[0].lost && list[1].key == second.key && list[1].lost)
	testing.expect_value(t, project(r.s), Projection.Paused_Uncertain)

	// The verified sibling still settles and no join advances around the loss.
	joins := r.s.scheduler.joins
	bytes := "L"
	testing.expect(t, rig_step(&r, {event = {op = .Complete, key = first.key, outcome = .Success}, payload = transmute([]u8)bytes}))
	testing.expect_value(t, r.s.scheduler.joins, joins)
	testing.expect_value(t, pending(r.s, DIGEST, list[:]), 1)
	testing.expect(t, list[0].key == second.key && list[0].lost)
	done, found := receipt(r.s, first.key.ticket)
	testing.expect(t, found && done.disposition == .Success)
	_, open := receipt(r.s, second.key.ticket)
	testing.expect(t, !open && r.s.terminal.cause == .None)

	head, ok := rig_replay(&r, true)
	testing.expect(t, ok && head != nil && head^ == r.s^)
	if head != nil {free(head)}

	// The single remaining lost dispatch can then be reconciled once.
	ev := Evidence{header_digest = DIGEST, id = second.id, key = second.key, dispatch_revision = second.dispatch_revision}
	w, v := reconcile_failure(r.s, p, r.h.identity, r.s.revision, {now_ms = 31}, ev, r.scratch)
	testing.expect_value(t, v, Verdict.Accepted)
	testing.expect(t, w.status == .Prepared && w.record.terminal.cause == .Failed && w.record.terminal.uncertain_count == 1)
}

@(test)
create_v2_refuses_monitored_header :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	h := Header{identity = {run_id = 78, definition = {0 = 5}, policy = {0 = 6}}, limit = 1, deadline_ms = 1000}
	a, b, c, d := new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer {free(a); free(b); free(c); free(d)}
	// The unmonitored twin of the same header succeeds under both creators.
	testing.expect(t, create_v2(a, p, h))
	testing.expect(t, a.pause_uncertain)
	testing.expect(t, create(b, p, h))
	// A monitored header is admitted by version one, and refused by version two.
	h.monitored = true
	h.stall_ms = 500
	testing.expect(t, create(c, p, h))
	testing.expect(t, !create_v2(d, p, h))
	testing.expect(t, d^ == Workspace{})
}

// A workspace that is both monitored and version two is an unsafe mixture.
// Tag 12 and the version two tags 10 and 11 are all refused, nothing changes.
@(test)
test_mixed_monitored_and_v2_workspace_refuses_tags :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(SINGLE), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	r := Rig{t = t, p = p, s = new(Workspace), scratch = new(Workspace)}
	defer rig_free(&r)
	r.h = Header{identity = {run_id = 79, definition = {0 = 5}, policy = {0 = 6}}, limit = 1, deadline_ms = 1000, monitored = true, stall_ms = 500}
	testing.expect(t, create(r.s, p, r.h))
	testing.expect(t, rig_step(&r, {event = {op = .Reserve}}))
	key := r.s.active[0].key
	testing.expect(t, rig_step(&r, {event = {op = .Dispatch, key = key}}))
	r.s.pause_uncertain = true
	saved := new(Workspace)
	defer free(saved)
	saved^ = r.s^
	for op in ([]Operation{.Replace_Reserve, .Reconcile, .Loss}) {
		d := prepare(r.s, p, r.h.identity, r.s.revision, {now_ms = 501}, {event = {op = op, key = key}}, r.scratch)
		testing.expect(t, d.status != .Prepared)
		testing.expect(t, r.s^ == saved^)
	}
}
