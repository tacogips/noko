#+test
package sessiondiff

import "base:runtime"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"

// Every fixture here is synthetic. Plans are compiled from literal JSON and the
// records come from the production runstate transition function, so the fold is
// cross-checked against real transitions and not against hand-built records.

FANOUT :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
FANOUT_NO :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"no"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
FAILING :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

MAX_RECORDS :: 64

Run :: struct {
	header:  rs.Header,
	plan:    ^fr.Plan,
	ws:      ^rs.Workspace,
	scratch: ^rs.Workspace,
	records: [MAX_RECORDS]rs.Record,
	n:       int,
	now:     u64,
}

Mode :: enum u8 {Sequential, Concurrent}

run_open :: proc(json: string, run_id: u64, policy_byte: u8 = 2) -> (r: ^Run, ok: bool) {
	r = new(Run)
	plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
	if code != .None || plan == nil {
		free(r)
		return nil, false
	}
	r.plan = plan
	r.header = rs.Header{identity = {run_id = run_id, definition = {0 = 1}, policy = {0 = policy_byte}}, limit = 16, deadline_ms = 1000, stall_ms = 100}
	r.ws, r.scratch = new(rs.Workspace), new(rs.Workspace)
	if !rs.create(r.ws, r.plan, r.header) {
		run_close(r)
		return nil, false
	}
	return r, true
}

run_close :: proc(r: ^Run) {
	if r == nil {return}
	fr.plan_release(&r.plan)
	free(r.ws)
	free(r.scratch)
	free(r)
}

run_step :: proc(r: ^Run, cmd: rs.Command) -> rs.Status {
	if r.n >= MAX_RECORDS {return .Invalid}
	r.now += 1
	d := rs.prepare(r.ws, r.plan, r.header.identity, r.ws.revision, {now_ms = r.now}, cmd, r.scratch)
	if d.status != .Prepared {return d.status}
	r.records[r.n] = d.record
	r.n += 1
	r.ws, r.scratch = r.scratch, r.ws
	return .Prepared
}

// Drive to a terminal head or until limit records exist.
run_drive :: proc(r: ^Run, mode: Mode, limit: int, progress := false) {
	progressed: [MAX_RECORDS]u64
	pn := 0
	for r.n < limit && r.ws.terminal.cause == .None {
		cmds: [8]rs.Command
		n := 0
		if mode == .Concurrent {
			cmds[n] = {event = {op = .Reserve}}
			n += 1
		}
		for a in r.ws.active[:r.ws.active_n] {
			if a.phase != .Dispatched {continue}
			seen := false
			for i in 0 ..< pn {
				if progressed[i] == a.key.attempt {seen = true}
			}
			outcome := rs.Outcome.Success
			if fr.plan_node_kind(r.plan, a.key.ticket.step) == .Fail {outcome = .Failed}
			if progress && !seen {
				cmds[n] = {event = {op = .Progress, key = a.key}}
			} else {
				cmds[n] = {event = {op = .Complete, key = a.key, outcome = outcome}}
			}
			n += 1
		}
		for a in r.ws.active[:r.ws.active_n] {
			if a.phase == .Reserved {
				cmds[n] = {event = {op = .Dispatch, key = a.key}}
				n += 1
			}
		}
		if mode == .Sequential {
			cmds[n] = {event = {op = .Reserve}}
			n += 1
		}
		advanced := false
		for i in 0 ..< n {
			if run_step(r, cmds[i]) == .Prepared {
				if cmds[i].op == .Progress {
					progressed[pn] = cmds[i].key.attempt
					pn += 1
				}
				advanced = true
				break
			}
		}
		if !advanced {return}
	}
}

policy_of :: proc(h: rs.Header) -> Policy {
	return {kind = 1, limit = h.limit, deadline_ms = h.deadline_ms, stall_ms = h.stall_ms}
}

fold_run :: proc(r: ^Run, f: ^Fold) -> (^Projection, bool) {
	if !fold_init(f, r.header, policy_of(r.header)) {return nil, false}
	if !fold_step(f, 1, nil) {return nil, false}
	for i in 0 ..< r.n {
		if !fold_step(f, u64(i) + 2, &r.records[i]) {return nil, false}
	}
	return fold_finish(f, r.ws.terminal, r.ws.revision)
}

// Two runs of one plan at the given depth, folded and compared.
Pair :: struct {
	a, b: ^Run,
	fa, fb: ^Fold,
	pa, pb: ^Projection,
}

pair_open :: proc(ja, jb: string, ida, idb: u64) -> (p: Pair, ok: bool) {
	p.a, ok = run_open(ja, ida)
	if !ok {return}
	p.b, ok = run_open(jb, idb)
	p.fa, p.fb = new(Fold), new(Fold)
	return p, ok
}

pair_fold :: proc(p: ^Pair) -> bool {
	ok_a, ok_b: bool
	p.pa, ok_a = fold_run(p.a, p.fa)
	p.pb, ok_b = fold_run(p.b, p.fb)
	return ok_a && ok_b
}

pair_close :: proc(p: ^Pair) {
	run_close(p.a)
	run_close(p.b)
	free(p.fa)
	free(p.fb)
}

@(test)
fold_matches_real_transitions :: proc(t: ^testing.T) {
	for mode in Mode {
		r, ok := run_open(FANOUT, 7)
		testing.expect(t, ok)
		if !ok {return}
		defer run_close(r)
		run_drive(r, mode, MAX_RECORDS)
		testing.expect_value(t, r.ws.terminal.cause, rs.Cause.Succeeded)
		f := new(Fold)
		defer free(f)
		p, fok := fold_run(r, f)
		testing.expect(t, fok)
		if !fok {return}
		testing.expect_value(t, p.row_count, r.ws.scheduler.used)
		testing.expect_value(t, p.row_count, u32(4))
		testing.expect_value(t, p.revision, r.ws.revision)
		testing.expect_value(t, p.terminal.cause, rs.Cause.Succeeded)
		testing.expect_value(t, p.terminal.highest_attempt, r.ws.highest_attempt)
		testing.expect(t, p.terminal.decisive.present && p.terminal.sink == r.ws.terminal.sink)
		for i in 0 ..< int(p.row_count) {
			row := p.rows[i]
			receipt := r.ws.receipts[i]
			testing.expect_value(t, receipt.ticket.serial, u32(i + 1))
			testing.expect_value(t, row.state, State.Success)
			testing.expect_value(t, row.output, receipt.output)
			testing.expect_value(t, row.attempt, receipt.attempt)
			testing.expect_value(t, row.occurrence, u32(0))
		}
	}
}

expect_rejected :: proc(t: ^testing.T, r: ^Run, f: ^Fold, index: int, saved: rs.Record, name: string) {
	_, accepted := fold_run(r, f)
	testing.expectf(t, !accepted, "record %d accepted after %s", index + 2, name)
	r.records[index] = saved
}

@(test)
fold_rejects_every_tampered_record :: proc(t: ^testing.T) {
	r, ok := run_open(FANOUT, 7)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Concurrent, MAX_RECORDS)
	f := new(Fold)
	defer free(f)
	_, good := fold_run(r, f)
	testing.expect(t, good)
	tampered := 0
	for i in 0 ..< r.n {
		saved := r.records[i]
		r.records[i].revision += 1
		expect_rejected(t, r, f, i, saved, "revision")
		r.records[i].expected += 1
		expect_rejected(t, r, f, i, saved, "expected")
		r.records[i].identity.run_id += 1
		expect_rejected(t, r, f, i, saved, "identity")
		tampered += 3
		if saved.issued_count > 0 {
			r.records[i].issued[0].attempt += 1
			expect_rejected(t, r, f, i, saved, "issued attempt")
			tampered += 1
		}
		if saved.closed_count > 0 {
			r.records[i].closed[0].attempt += 1
			expect_rejected(t, r, f, i, saved, "closed attempt")
			r.records[i].closed[0].disposition = .Failure
			expect_rejected(t, r, f, i, saved, "closed disposition")
			r.records[i].closed[saved.closed_count - 1] = {}
			r.records[i].closed_count -= 1
			expect_rejected(t, r, f, i, saved, "dropped closure")
			tampered += 3
		}
		if saved.terminal.cause != .None {
			r.records[i].terminal.used += 1
			expect_rejected(t, r, f, i, saved, "terminal used")
			r.records[i].terminal.highest_attempt += 1
			expect_rejected(t, r, f, i, saved, "terminal highest")
			r.records[i].terminal.sink.hash[0] ~= 1
			expect_rejected(t, r, f, i, saved, "terminal sink")
			tampered += 3
		}
	}
	testing.expect(t, tampered > 30)
	// Restored records fold again, and an invalid header never initializes.
	_, again := fold_run(r, f)
	testing.expect(t, again)
	testing.expect(t, !fold_init(f, rs.Header{}, {}))
	testing.expect(t, f.failed)
}

// Monitored-only operations are refused without changing the folded state, in
// the shape of a real record and of a terminal one.
@(test)
fold_rejects_monitored_only_operations :: proc(t: ^testing.T) {
	r, ok := run_open(FANOUT, 7)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, 2)
	testing.expect_value(t, r.n, 2)
	testing.expect_value(t, r.records[1].event.op, rs.Operation.Dispatch)
	f, before := new(Fold), new(Fold)
	defer free(f)
	defer free(before)
	for op in ([]rs.Operation{.Replace_Reserve, .Prompt_Reject, .Prompt_Retry}) {
		for cause in ([]rs.Cause{.None, .Failed}) {
			testing.expect(t, fold_init(f, r.header, policy_of(r.header)))
			testing.expect(t, fold_step(f, 1, nil) && fold_step(f, 2, &r.records[0]))
			before^ = f^
			rec := r.records[1]
			rec.event.op = op
			rec.terminal.cause = cause
			testing.expectf(t, !fold_step(f, 3, &rec), "%v accepted", op)
			testing.expect(t, f.failed)
			before.failed = true
			testing.expectf(t, f^ == before^, "%v changed the fold", op)
		}
	}
}

@(test)
fold_rejects_wrong_summary_and_gaps :: proc(t: ^testing.T) {
	r, ok := run_open(FANOUT, 7)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, 3)
	f := new(Fold)
	defer free(f)
	testing.expect(t, fold_init(f, r.header, policy_of(r.header)))
	testing.expect(t, fold_step(f, 1, nil))
	// A skipped revision and a replayed revision both poison the fold.
	testing.expect(t, !fold_step(f, 3, &r.records[1]))
	testing.expect(t, !fold_step(f, 2, &r.records[0]))
	_, fin := fold_finish(f, {}, 3)
	testing.expect(t, !fin)
	testing.expect(t, fold_init(f, r.header, policy_of(r.header)))
	testing.expect(t, fold_step(f, 1, nil) && fold_step(f, 2, &r.records[0]))
	_, fin = fold_finish(f, {}, 3)
	testing.expect(t, !fin)
	_, fin = fold_finish(f, rs.Terminal{cause = .Succeeded}, 2)
	testing.expect(t, !fin)
	_, fin = fold_finish(f, {}, 2)
	testing.expect(t, fin)
	// Steps after a terminal record are impossible.
	r2, ok2 := run_open(FAILING, 8)
	testing.expect(t, ok2)
	if !ok2 {return}
	defer run_close(r2)
	run_drive(r2, .Sequential, MAX_RECORDS)
	testing.expect_value(t, r2.ws.terminal.cause, rs.Cause.Failed)
	_ = run_step(r2, {event = {op = .Reserve}})
	testing.expect_value(t, r2.n, 3)
	p, pok := fold_run(r2, f)
	testing.expect(t, pok)
	if pok {
		testing.expect(t, p.terminal.decisive.present && p.terminal.sink == rs.Ref{})
		testing.expect_value(t, p.rows[0].state, State.Failure)
		testing.expect_value(t, p.rows[0].failure, rs.Cause.Failed)
	}
	testing.expect(t, !fold_step(f, 4, &r2.records[0]))
}

@(test)
fold_tracks_recovery_and_closures_on_stop :: proc(t: ^testing.T) {
	r, ok := run_open(FANOUT, 7)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	// Reserve, then replace the reservation with a fresh attempt.
	testing.expect_value(t, run_step(r, {event = {op = .Reserve}}), rs.Status.Prepared)
	testing.expect_value(t, run_step(r, {event = {op = .Recover}}), rs.Status.Prepared)
	f := new(Fold)
	defer free(f)
	p, fok := fold_run(r, f)
	testing.expect(t, fok)
	if !fok {return}
	testing.expect_value(t, p.rows[0].attempt, u64(2))
	testing.expect_value(t, p.rows[0].issuances, u32(2))
	testing.expect_value(t, p.rows[0].state, State.Reserved)
	// Finish the first step, open both fanout items, dispatch one, then stop.
	run_drive(r, .Sequential, 5)
	testing.expect_value(t, r.ws.active_n, 1)
	testing.expect_value(t, run_step(r, {event = {op = .Reserve}}), rs.Status.Prepared)
	testing.expect_value(t, r.ws.active_n, 2)
	first := r.ws.active[0].key
	testing.expect_value(t, run_step(r, {event = {op = .Dispatch, key = first}}), rs.Status.Prepared)
	testing.expect_value(t, run_step(r, {event = {op = .Stop, reason = .Cancel}}), rs.Status.Prepared)
	p, fok = fold_run(r, f)
	testing.expect(t, fok)
	if !fok {return}
	testing.expect_value(t, p.terminal.cause, rs.Cause.Cancelled)
	testing.expect_value(t, p.terminal.uncertain_count, u32(1))
	testing.expect(t, p.terminal.uncertain[0].present)
	uncertain, unlaunched := 0, 0
	for i in 0 ..< int(p.row_count) {
		if p.rows[i].state == .Uncertain {uncertain += 1}
		if p.rows[i].state == .Unlaunched {unlaunched += 1}
	}
	testing.expect_value(t, uncertain, 1)
	testing.expect_value(t, unlaunched, 1)
	// An internal stop closes dispatched work the same way.
	r2, ok2 := run_open(FANOUT, 9)
	testing.expect(t, ok2)
	if !ok2 {return}
	defer run_close(r2)
	testing.expect_value(t, run_step(r2, {event = {op = .Reserve}}), rs.Status.Prepared)
	testing.expect_value(t, run_step(r2, {event = {op = .Dispatch, key = r2.ws.active[0].key}}), rs.Status.Prepared)
	testing.expect_value(t, run_step(r2, {event = {op = .Stop, reason = .Internal}}), rs.Status.Prepared)
	p, fok = fold_run(r2, f)
	testing.expect(t, fok && p.terminal.cause == .Internal && p.rows[0].state == .Uncertain)
}

@(test)
equal_runs_with_distinct_ids_are_equal :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Concurrent, MAX_RECORDS, progress = true)
	testing.expect(t, pair_fold(&p))
	// Different revisions and issuance orders, one semantic result.
	testing.expect(t, p.pa.revision != p.pb.revision)
	rep, cok := compare(p.pa, p.pb, context.allocator)
	testing.expect(t, cok)
	defer report_release(&rep, context.allocator)
	testing.expect(t, rep.compatible && rep.equal && len(rep.entries) == 0)
	testing.expect_value(t, rep.unchanged, u32(4))
	testing.expect_value(t, rep.left.run_id, u64(7))
	testing.expect_value(t, rep.right.run_id, u64(9))
	// A run compared with itself is equal.
	self, sok := compare(p.pa, p.pa, context.allocator)
	testing.expect(t, sok && self.equal && self.unchanged == 4)
	report_release(&self, context.allocator)
	testing.expect_value(t, classify(p.pa, p.pb, context.allocator), Classification.Equal)
	testing.expect_value(t, classify(nil, p.pb, context.allocator), Classification.Invalid)
	testing.expect_value(t, classify(p.pa, nil, context.allocator), Classification.Invalid)
}

@(test)
changed_result_of_same_size_is_found :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT_NO, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, MAX_RECORDS)
	testing.expect(t, pair_fold(&p))
	// The fixture reuses one definition digest, so only outputs differ.
	rep, cok := compare(p.pa, p.pb, context.allocator)
	testing.expect(t, cok)
	defer report_release(&rep, context.allocator)
	testing.expect(t, rep.compatible && !rep.equal && !rep.definition_changed && !rep.policy_changed)
	// Only the literal source step changes. Fanout items are declared, not derived.
	testing.expect_value(t, rep.changed, u32(1))
	testing.expect(t, rep.added == 0 && rep.removed == 0)
	testing.expect_value(t, rep.unchanged, u32(3))
	testing.expect_value(t, len(rep.entries), 1)
	testing.expect_value(t, rep.entries[0].kind, Entry_Kind.Changed)
	testing.expect(t, rep.entries[0].result_changed)
	testing.expect_value(t, rep.entries[0].left, State.Success)
	testing.expect_value(t, rep.entries[0].right, State.Success)
	// The reverse comparison reports the same rows with sides exchanged.
	back, bok := compare(p.pb, p.pa, context.allocator)
	testing.expect(t, bok)
	defer report_release(&back, context.allocator)
	flipped, fok := swapped(rep, context.allocator)
	testing.expect(t, fok)
	defer report_release(&flipped, context.allocator)
	testing.expect_value(t, len(back.entries), len(flipped.entries))
	for e, i in back.entries {
		testing.expect_value(t, e, flipped.entries[i])
	}
	testing.expect_value(t, back.changed, rep.changed)
	testing.expect(t, back.equal == rep.equal && back.left == flipped.left && back.right == flipped.right)
}

@(test)
prefix_adds_and_removes_rows_by_side :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, 3)
	testing.expect(t, pair_fold(&p))
	rep, cok := compare(p.pa, p.pb, context.allocator)
	testing.expect(t, cok)
	defer report_release(&rep, context.allocator)
	testing.expect(t, rep.compatible && !rep.equal && rep.terminal_changed)
	testing.expect(t, rep.removed >= 1 && rep.added == 0)
	for e in rep.entries {
		testing.expect(t, e.kind == .Removed || e.kind == .Changed)
	}
	back, bok := compare(p.pb, p.pa, context.allocator)
	testing.expect(t, bok)
	defer report_release(&back, context.allocator)
	testing.expect_value(t, back.added, rep.removed)
	testing.expect_value(t, back.removed, rep.added)
	testing.expect_value(t, back.changed, rep.changed)
	testing.expect_value(t, back.unchanged, rep.unchanged)
	// Entries are in strict key order.
	for i in 1 ..< len(rep.entries) {
		a, b := rep.entries[i - 1], rep.entries[i]
		testing.expect(t, row_less(Row{step = a.step, wave = a.wave, item = a.item, occurrence = a.occurrence},
			Row{step = b.step, wave = b.wave, item = b.item, occurrence = b.occurrence}))
	}
}

@(test)
policy_only_difference_is_not_equal :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	p.b.header.stall_ms = 55
	// Rebuild the second run under its own policy.
	free(p.b.ws)
	p.b.ws = new(rs.Workspace)
	testing.expect(t, rs.create(p.b.ws, p.b.plan, p.b.header))
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, MAX_RECORDS)
	testing.expect(t, pair_fold(&p))
	rep, cok := compare(p.pa, p.pb, context.allocator)
	testing.expect(t, cok)
	defer report_release(&rep, context.allocator)
	testing.expect(t, rep.compatible && rep.policy_changed && !rep.equal)
	testing.expect(t, !rep.definition_changed && !rep.terminal_changed && len(rep.entries) == 0)
}

@(test)
incompatible_definitions_list_both_sides_without_alignment :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, MAX_RECORDS)
	testing.expect(t, pair_fold(&p))
	p.pb.definition[1] = 9
	rep, cok := compare(p.pa, p.pb, context.allocator)
	testing.expect(t, cok)
	defer report_release(&rep, context.allocator)
	testing.expect(t, !rep.compatible && !rep.equal && rep.definition_changed)
	testing.expect_value(t, len(rep.entries), 8)
	for e, i in rep.entries {
		testing.expect_value(t, e.kind, Entry_Kind.Left_Row if i < 4 else Entry_Kind.Right_Row)
	}
	flipped, fok := swapped(rep, context.allocator)
	testing.expect(t, fok)
	defer report_release(&flipped, context.allocator)
	back, bok := compare(p.pb, p.pa, context.allocator)
	testing.expect(t, bok)
	defer report_release(&back, context.allocator)
	testing.expect_value(t, len(back.entries), len(flipped.entries))
	for e, i in back.entries {
		testing.expect_value(t, e, flipped.entries[i])
	}
}

Fail_At :: struct {
	backing: runtime.Allocator,
	count:   int,
	at:      int,
}

fail_at_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Fail_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocation_failure_yields_no_report_at_every_acquisition :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT_NO, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, MAX_RECORDS)
	testing.expect(t, pair_fold(&p))
	// Count acquisitions for the compatible and the incompatible shape.
	for shape in 0 ..< 2 {
		if shape == 1 {p.pb.definition[1] = 9}
		counter := Fail_At{backing = context.allocator}
		rep, cok := compare(p.pa, p.pb, runtime.Allocator{procedure = fail_at_proc, data = &counter})
		testing.expect(t, cok)
		total := counter.count
		testing.expect(t, total >= 1)
		report_release(&rep, runtime.Allocator{procedure = fail_at_proc, data = &counter})
		for at in 1 ..= total {
			f := Fail_At{backing = context.allocator, at = at}
			failed, fok := compare(p.pa, p.pb, runtime.Allocator{procedure = fail_at_proc, data = &f})
			testing.expectf(t, !fok && failed.entries == nil && failed.left == Side{}, "acquisition %d produced a report", at)
		}
	}
}

@(test)
only_the_complete_confirmation_publishes :: proc(t: ^testing.T) {
	for bits in 0 ..< 64 {
		c := Confirmation{
			lock_held = bits & 1 != 0, left_valid = bits & 2 != 0, right_valid = bits & 4 != 0,
			left_stable = bits & 8 != 0, right_stable = bits & 16 != 0, pins_ok = bits & 32 != 0,
		}
		want := Verdict.Confirm if bits == 63 else Verdict.Reject
		testing.expect_value(t, confirm(c), want)
	}
}

@(test)
stamps_ignore_nothing_a_second_pass_could_change :: proc(t: ^testing.T) {
	p, ok := pair_open(FANOUT, FANOUT_NO, 7, 9)
	testing.expect(t, ok)
	if !ok {return}
	defer pair_close(&p)
	run_drive(p.a, .Sequential, MAX_RECORDS)
	run_drive(p.b, .Sequential, MAX_RECORDS)
	testing.expect(t, pair_fold(&p))
	testing.expect(t, stamps_equal(p.pa, p.pa))
	testing.expect(t, !stamps_equal(p.pa, p.pb))
}
