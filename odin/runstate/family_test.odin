#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(private="file")
PARENT_JSON :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
@(private="file")
CHILD_FAIL :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"f","kind":"fail"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_Z :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"z"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_SINK :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_ONE :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"one"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_TWO :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"two"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private="file")
Rig :: struct {
	pp, cp: ^fc.Plan,
	cur, next: ^Family_Workspace,
	records: [64]Family_Record,
	n: int,
	id: Identity,
}

@(private="file")
rig_make :: proc(t: ^testing.T, child_json: string, limit: u32) -> (r: Rig, ok: bool) {
	code: fc.Code
	r.pp, code = fc.plan_compile(transmute([]u8)string(PARENT_JSON), context.allocator)
	if code != .None {return}
	r.cp, code = fc.plan_compile_seeded(transmute([]u8)child_json, context.allocator)
	if code != .None {return}
	r.cur, r.next = new(Family_Workspace), new(Family_Workspace)
	h := Family_Header{
		root = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = limit, deadline_ms = 1000},
		child_definition = {0 = 3}, child_policy = {0 = 4},
		input = result_ref(transmute([]u8)string("seed")),
	}
	call, shaped := family_shape(r.pp, r.cp)
	testing.expect(t, shaped)
	h.call_step = call
	r.id = h.root.identity
	ok = family_create(r.cur, r.pp, r.cp, h)
	testing.expect(t, ok)
	return
}

@(private="file")
rig_free :: proc(r: ^Rig) {
	free(r.cur); free(r.next)
	fc.plan_release(&r.pp)
	fc.plan_release(&r.cp)
}

@(private="file")
step :: proc(r: ^Rig, now: u64, c: Family_Command, cancel := false) -> Status {
	d := family_prepare(r.cur, r.pp, r.cp, r.id, r.cur.revision, {now_ms = now, cancel = cancel}, c, r.next)
	if d.status == .Prepared {
		r.records[r.n] = d.record
		r.n += 1
		r.cur, r.next = r.next, r.cur
	}
	return d.status
}

@(private="file")
parent_key :: proc(r: ^Rig) -> Key {return r.cur.parent.active[0].key}
@(private="file")
child_key :: proc(r: ^Rig) -> Key {return r.cur.child.active[0].key}

@(private="file")
run_member :: proc(t: ^testing.T, r: ^Rig, op: Family_Op, now: u64) {
	testing.expect_value(t, step(r, now, {op = op, event = {op = .Reserve}}), Status.Prepared)
	key := r.cur.parent.active[0].key if op == .Parent else r.cur.child.active[0].key
	testing.expect_value(t, step(r, now+1, {op = op, event = {op = .Dispatch, key = key}}), Status.Prepared)
	testing.expect_value(t, step(r, now+2, {op = op, event = {op = .Complete, key = key, outcome = .Success}}), Status.Prepared)
}

// The full example uses six units and reaches the child's literal through the
// parent's last pass.
@(private="file")
run_to_end :: proc(t: ^testing.T, r: ^Rig) {
	run_member(t, r, .Parent, 1)
	testing.expect_value(t, step(r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(r)
	testing.expect_value(t, step(r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	run_member(t, r, .Child, 7)
	run_member(t, r, .Child, 10)
	testing.expect_value(t, step(r, 13, {op = .Publish_Call, key = key}), Status.Prepared)
	run_member(t, r, .Parent, 14)
}

@(test)
test_family_success_and_replay :: proc(t: ^testing.T) {
	r, ok := rig_make(t, CHILD_SINK, 6)
	if !ok {return}
	defer rig_free(&r)
	run_to_end(t, &r)
	v, _ := family_view(r.cur)
	testing.expect_value(t, v.charged, u32(6))
	testing.expect_value(t, v.link.phase, Link_Phase.Consumed)
	testing.expect_value(t, v.parent.cause, Cause.Succeeded)
	testing.expect_value(t, v.parent.sink, result_ref(transmute([]u8)string("child-sink")))
	testing.expect(t, v.parent.sink != result_ref(transmute([]u8)string("seed")))

	// Fold the whole journal from create and compare every observable.
	a, b := new(Family_Workspace), new(Family_Workspace)
	defer free(a)
	defer free(b)
	testing.expect(t, family_create(a, r.pp, r.cp, r.cur.header))
	for i in 0..<r.n {
		testing.expectf(t, family_apply(a, r.pp, r.cp, r.records[i], b), "replay %d", i)
		a, b = b, a
		testing.expect_value(t, a.revision, r.records[i].revision)
		testing.expect_value(t, a.charged, r.records[i].charged)
	}
	va, _ := family_view(a)
	testing.expect(t, va == v)
}

@(test)
test_family_order_uniqueness_and_stale_claims :: proc(t: ^testing.T) {
	json := CHILD_Z
	r, ok := rig_make(t, json, 8)
	if !ok {return}
	defer rig_free(&r)
	run_member(t, &r, .Parent, 1)
	testing.expect_value(t, step(&r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(&r)
	// No Start without a reservation, no ordinary parent work on the call.
	testing.expect_value(t, step(&r, 5, {op = .Start_Child, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 5, {op = .Parent, event = {op = .Dispatch, key = key}}), Status.Stale)
	testing.expect_value(t, step(&r, 5, {op = .Child, event = {op = .Reserve}}), Status.Stale)
	wrong := key
	wrong.attempt += 9
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = wrong}), Status.Stale)
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 6, {op = .Reserve_Call, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 6, {op = .Publish_Call, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = wrong}), Status.Stale)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	// A duplicate Start is a stale claimant and never a second child.
	testing.expect_value(t, step(&r, 7, {op = .Start_Child, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 7, {op = .Publish_Call, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 7, {op = .Parent, event = {op = .Reserve}}), Status.Stale)
	run_member(t, &r, .Child, 7)
	run_member(t, &r, .Child, 10)
	testing.expect_value(t, step(&r, 13, {op = .Publish_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 14, {op = .Publish_Call, key = key}), Status.Stale)
	testing.expect_value(t, step(&r, 14, {op = .Child, event = {op = .Reserve}}), Status.Stale)
	// Wrong identity or revision never decides.
	d := family_prepare(r.cur, r.pp, r.cp, {run_id = 8}, r.cur.revision, {now_ms = 15}, {op = .Parent, event = {op = .Reserve}}, r.next)
	testing.expect_value(t, d.status, Status.Rejected_Identity)
	d = family_prepare(r.cur, r.pp, r.cp, r.id, r.cur.revision-1, {now_ms = 15}, {op = .Parent, event = {op = .Reserve}}, r.next)
	testing.expect_value(t, d.status, Status.Rejected_Revision)
}

@(test)
test_family_budget_limit_five_and_six :: proc(t: ^testing.T) {
	json := CHILD_Z
	r, ok := rig_make(t, json, 5)
	if !ok {return}
	defer rig_free(&r)
	run_member(t, &r, .Parent, 1)
	testing.expect_value(t, step(&r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(&r)
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	run_member(t, &r, .Child, 7)
	run_member(t, &r, .Child, 10)
	testing.expect_value(t, step(&r, 13, {op = .Publish_Call, key = key}), Status.Prepared)
	// Paid work settled. The sixth unit is refused before any new work.
	testing.expect_value(t, step(&r, 14, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	v, _ := family_view(r.cur)
	testing.expect_value(t, v.parent.cause, Cause.Step_Limit)
	testing.expect_value(t, v.charged, u32(5))
	testing.expect_value(t, step(&r, 15, {op = .Parent, event = {op = .Reserve}}), Status.Frozen)
}

@(test)
test_family_stop_blocks_delivery_and_child_failure :: proc(t: ^testing.T) {
	json := CHILD_Z
	r, ok := rig_make(t, json, 8)
	if !ok {return}
	defer rig_free(&r)
	run_member(t, &r, .Parent, 1)
	testing.expect_value(t, step(&r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(&r)
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	run_member(t, &r, .Child, 7)
	run_member(t, &r, .Child, 10)
	// Cancel after settlement and before delivery freezes the family.
	testing.expect_value(t, step(&r, 13, {op = .Stop, event = {op = .Stop, reason = .Cancel}}), Status.Prepared)
	v, _ := family_view(r.cur)
	testing.expect_value(t, v.parent.cause, Cause.Cancelled)
	testing.expect_value(t, v.link.phase, Link_Phase.Settled)
	testing.expect_value(t, step(&r, 14, {op = .Publish_Call, key = key}), Status.Frozen)
	testing.expect_value(t, step(&r, 14, {op = .Parent, event = {op = .Reserve}}), Status.Frozen)
	// Replay of the stopped prefix is exact and a tampered stop is rejected.
	a, b := new(Family_Workspace), new(Family_Workspace)
	defer free(a)
	defer free(b)
	testing.expect(t, family_create(a, r.pp, r.cp, r.cur.header))
	for i in 0..<r.n {
		rec := r.records[i]
		if i == r.n-1 {
			bad := rec
			bad.op = .Publish_Call
			testing.expect(t, !family_apply(a, r.pp, r.cp, bad, b))
			bad = rec
			bad.now_ms += 1
			testing.expect(t, !family_apply(a, r.pp, r.cp, bad, b))
		}
		testing.expectf(t, family_apply(a, r.pp, r.cp, rec, b), "replay %d", i)
		a, b = b, a
	}
	testing.expect_value(t, a.parent.terminal.cause, Cause.Cancelled)
}

@(test)
test_family_deadline_stops_both_members :: proc(t: ^testing.T) {
	json := CHILD_Z
	r, ok := rig_make(t, json, 8)
	if !ok {return}
	defer rig_free(&r)
	run_member(t, &r, .Parent, 1)
	testing.expect_value(t, step(&r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(&r)
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	// The original absolute expiry applies to the child after a restart.
	testing.expect_value(t, step(&r, 1000, {op = .Child, event = {op = .Reserve}}), Status.Prepared)
	v, _ := family_view(r.cur)
	testing.expect_value(t, v.parent.cause, Cause.Timeout)
	testing.expect_value(t, v.child.cause, Cause.Timeout)
	// A clock that moves backwards fails closed for the whole family.
	r2, ok2 := rig_make(t, json, 8)
	if !ok2 {return}
	defer rig_free(&r2)
	run_member(t, &r2, .Parent, 50)
	testing.expect_value(t, step(&r2, 10, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	v, _ = family_view(r2.cur)
	testing.expect_value(t, v.parent.cause, Cause.Timeout)
}

@(test)
test_family_child_failure_prevents_last_step :: proc(t: ^testing.T) {
	r, ok := rig_make(t, CHILD_FAIL, 8)
	if !ok {return}
	defer rig_free(&r)
	run_member(t, &r, .Parent, 1)
	testing.expect_value(t, step(&r, 4, {op = .Parent, event = {op = .Reserve}}), Status.Prepared)
	key := parent_key(&r)
	testing.expect_value(t, step(&r, 5, {op = .Reserve_Call, key = key}), Status.Prepared)
	testing.expect_value(t, step(&r, 6, {op = .Start_Child, key = key}), Status.Prepared)
	run_member(t, &r, .Child, 7)
	testing.expect_value(t, step(&r, 10, {op = .Child, event = {op = .Reserve}}), Status.Prepared)
	ck := child_key(&r)
	testing.expect_value(t, step(&r, 11, {op = .Child, event = {op = .Dispatch, key = ck}}), Status.Prepared)
	testing.expect_value(t, step(&r, 12, {op = .Child, event = {op = .Complete, key = ck, outcome = .Failed}}), Status.Prepared)
	testing.expect_value(t, r.cur.link.phase, Link_Phase.Settled)
	testing.expect_value(t, step(&r, 13, {op = .Publish_Call, key = key}), Status.Prepared)
	v, _ := family_view(r.cur)
	testing.expect_value(t, v.parent.cause, Cause.Failed)
	testing.expect_value(t, step(&r, 14, {op = .Parent, event = {op = .Reserve}}), Status.Frozen)
}

@(test)
test_family_different_child_changes_sink_and_shape_rejections :: proc(t: ^testing.T) {
	sinks: [2]Ref
	for json, i in ([2]string{CHILD_ONE, CHILD_TWO}) {
		r, ok := rig_make(t, json, 6)
		if !ok {return}
		run_to_end(t, &r)
		v, _ := family_view(r.cur)
		sinks[i] = v.parent.sink
		rig_free(&r)
	}
	testing.expect(t, sinks[0] != sinks[1] && sinks[0].size != 0)
	// A single step child and a parent used as its own child are refused.
	single := `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"p"}],"transitions":[]}`
	pp, _ := fc.plan_compile(transmute([]u8)string(PARENT_JSON), context.allocator)
	cp, _ := fc.plan_compile_seeded(transmute([]u8)string(single), context.allocator)
	_, shaped := family_shape(pp, cp)
	testing.expect(t, !shaped)
	// The ordinary compiler still rejects a pass entry.
	plain, code := fc.plan_compile(transmute([]u8)string(CHILD_Z), context.allocator)
	testing.expect(t, plain == nil && code == .Invalid_Plan)
	_, shaped = family_shape(pp, pp)
	testing.expect(t, !shaped)
	fc.plan_release(&pp)
	fc.plan_release(&cp)
}
