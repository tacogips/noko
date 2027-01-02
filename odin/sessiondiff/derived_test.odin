#+test
package sessiondiff

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

// Derived children start from the checked runstate seed. A worker wave child
// reserves serial 1 as the wave context, so base_used is 1 and the first issued
// ticket is serial 2. Every record here comes from production transitions.

DERIVED_KIND :: u8(4)

derived_open :: proc(json: string, run_id: u64, kind: rs.Seed_Kind, step: u32) -> (r: ^Run, ok: bool) {
	r = new(Run)
	plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
	if code != .None || plan == nil {
		free(r)
		return nil, false
	}
	r.plan = plan
	identity := rs.Identity{run_id = run_id, definition = {0 = 1}}
	seed := rs.Seed{kind = kind, step = step, manifest = {0 = 3}, grant = {0 = 4}}
	commitment, committed := rs.seed_commitment(identity, seed)
	identity.policy = rs.derived_policy(seed.manifest, seed.grant, commitment)
	r.header = rs.Header{identity = identity, limit = 16, deadline_ms = 1000, stall_ms = 100}
	r.ws, r.scratch = new(rs.Workspace), new(rs.Workspace)
	if !committed || !rs.create_derived(r.ws, r.plan, r.header, seed) {
		run_close(r)
		return nil, false
	}
	return r, true
}

fold_with_base :: proc(r: ^Run, f: ^Fold, base: u32) -> (^Projection, bool) {
	policy := policy_of(r.header)
	policy.kind = DERIVED_KIND
	if !fold_init(f, r.header, policy, base) {return nil, false}
	if !fold_step(f, 1, nil) {return nil, false}
	for i in 0 ..< r.n {
		if !fold_step(f, u64(i) + 2, &r.records[i]) {return nil, false}
	}
	return fold_finish(f, r.ws.terminal, r.ws.revision)
}

@(test)
wave_child_folds_with_reserved_serial :: proc(t: ^testing.T) {
	for mode in Mode {
		r, ok := derived_open(FANOUT, 9, .Wave, 0)
		testing.expect(t, ok)
		if !ok {return}
		defer run_close(r)
		run_drive(r, mode, MAX_RECORDS)
		testing.expect_value(t, r.ws.terminal.cause, rs.Cause.Succeeded)
		f := new(Fold)
		defer free(f)
		p, fok := fold_with_base(r, f, 1)
		testing.expect(t, fok)
		if !fok {return}
		testing.expect_value(t, p.base_used, u32(1))
		testing.expect_value(t, p.row_count, u32(3))
		testing.expect_value(t, r.ws.terminal.used, p.base_used + p.row_count)
		testing.expect_value(t, r.ws.scheduler.used, u32(4))
		for i in 0 ..< int(p.row_count) {
			testing.expect_value(t, r.ws.receipts[i + 1].ticket.serial, u32(i + 2))
			testing.expect_value(t, p.rows[i].state, State.Success)
			testing.expect_value(t, p.rows[i].occurrence, u32(0))
		}
		testing.expect_value(t, p.rows[0].wave, u32(1))
		testing.expect_value(t, p.rows[1].wave, u32(1))
		testing.expect_value(t, p.rows[1].item, u32(1))
		testing.expect_value(t, p.rows[2].step, u32(2))
		testing.expect(t, p.terminal.decisive.present)
		testing.expect_value(t, p.terminal.decisive.step, u32(2))
		testing.expect_value(t, p.terminal.used, u32(4))
	}
}

@(test)
wave_child_rejects_wrong_base :: proc(t: ^testing.T) {
	r, ok := derived_open(FANOUT, 9, .Wave, 0)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, MAX_RECORDS)
	f := new(Fold)
	defer free(f)
	_, plain := fold_with_base(r, f, 0)
	testing.expect(t, !plain)
	testing.expect(t, f.failed)
	_, derived := fold_with_base(r, f, 1)
	testing.expect(t, derived)
}

@(test)
plain_run_rejects_reserved_base :: proc(t: ^testing.T) {
	r, ok := run_open(FANOUT, 7)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, MAX_RECORDS)
	f := new(Fold)
	defer free(f)
	_, shifted := fold_with_base(r, f, 1)
	testing.expect(t, !shifted)
	_, plain := fold_run(r, f)
	testing.expect(t, plain)
}

@(test)
base_is_bounded_to_zero_or_one :: proc(t: ^testing.T) {
	r, ok := derived_open(FANOUT, 9, .Wave, 0)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	testing.expect(t, !fold_init(f, r.header, policy_of(r.header), 2))
	testing.expect(t, f.failed)
	small := r.header
	small.limit = 1
	testing.expect(t, !fold_init(f, small, policy_of(small), 1))
	testing.expect(t, fold_init(f, r.header, policy_of(r.header), 1))
	testing.expect(t, fold_init(f, r.header, policy_of(r.header)))
}

@(test)
wave_child_rejects_record_naming_the_reserved_serial :: proc(t: ^testing.T) {
	r, ok := derived_open(FANOUT, 9, .Wave, 0)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, MAX_RECORDS)
	f := new(Fold)
	defer free(f)
	testing.expect_value(t, r.records[0].event.op, rs.Operation.Reserve)
	saved := r.records[0]
	r.records[0].issued[0].ticket.serial = 1
	_, tampered := fold_with_base(r, f, 1)
	testing.expect(t, !tampered)
	r.records[0] = saved
	// A closure naming serial 1 has no row either.
	for i in 0 ..< r.n {
		rec := r.records[i]
		if rec.closed_count == 0 {continue}
		r.records[i].closed[0].ticket.serial = 1
		_, closed := fold_with_base(r, f, 1)
		testing.expectf(t, !closed, "closure %d accepted serial 1", i)
		r.records[i] = rec
	}
	_, restored := fold_with_base(r, f, 1)
	testing.expect(t, restored)
}

@(test)
entry_child_keeps_base_zero :: proc(t: ^testing.T) {
	r, ok := derived_open(FANOUT, 11, .Ready, 0)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, MAX_RECORDS)
	testing.expect_value(t, r.ws.terminal.cause, rs.Cause.Succeeded)
	f := new(Fold)
	defer free(f)
	p, fok := fold_with_base(r, f, 0)
	testing.expect(t, fok)
	if !fok {return}
	testing.expect_value(t, p.base_used, u32(0))
	testing.expect_value(t, p.row_count, u32(4))
	testing.expect_value(t, r.ws.receipts[0].ticket.serial, u32(1))
	_, shifted := fold_with_base(r, f, 1)
	testing.expect(t, !shifted)
}

@(test)
base_changes_the_projection_stamp :: proc(t: ^testing.T) {
	r, ok := derived_open(FANOUT, 9, .Wave, 0)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	run_drive(r, .Sequential, MAX_RECORDS)
	f := new(Fold)
	defer free(f)
	p, fok := fold_with_base(r, f, 1)
	testing.expect(t, fok)
	if !fok {return}
	other := p^
	testing.expect(t, stamps_equal(p, &other))
	other.base_used = 0
	testing.expect(t, !stamps_equal(p, &other))
}
