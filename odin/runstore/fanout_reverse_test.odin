#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

// Distinct payload per wave item (item 0 = "left", item 1 = "right") so a
// swapped join order changes the observable joined text.
fanout_payload :: proc(key: rs.Key) -> string {
	if key.ticket.wave == 0 {return "x"}
	return "left-out" if key.ticket.item == 0 else "right-out"
}

fanout_reverse_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
	if ref.size == 0 {return 0, .None}
	payload := fanout_payload(key)
	if int(ref.size) > len(dst) {return 0, .Bad_Result}
	if key.ticket.wave != 0 && int(ref.size) != len(payload) {return 0, .Bad_Result}
	copy(dst, transmute([]u8)payload[:min(len(payload), int(ref.size))])
	return int(ref.size), .None
}

fanout_json :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(private)
fanout_step :: proc(t: ^testing.T, owner: ^Owner, token: u64, stamp: ^Stamp, current: ^^rs.Workspace, scratch: ^^rs.Workspace, binding: Binding, plan: ^fc.Plan, h: rs.Header, cmd: rs.Command) -> bool {
	d := rs.prepare(current^, plan, h.identity, current^.revision, {now_ms = 1}, cmd, scratch^)
	if !testing.expect_value(t, d.status, rs.Status.Prepared) {return false}
	saved, next := append(owner, token, stamp^, current^, binding, {now_ms = 1}, cmd, d.record, fanout_reverse_reader, nil, scratch^)
	if !testing.expect(t, saved.status.reason == .None) {return false}
	stamp^ = next
	tmp := current^
	current^ = scratch^
	scratch^ = tmp
	return true
}

// A two-item fanout wave dispatched and completed in reverse input order
// must commit through the public append path, join in input order, and
// rebuild/inspect to the same terminal head. Completion is matched by
// ticket key (odin/runstate worker_slot), never by active position.
@(test)
public_fanout_reverse_order_completion_joins :: proc(t: ^testing.T) {
	owner: Owner
	token: u64
	root, root_meta, ok := coverage_root(t, &owner, &token, "rev")
	if !ok {return}
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.close(root)
	plan, code := fc.plan_compile(transmute([]u8)string(fanout_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 32, deadline_ms = 1000000}
	binding := Binding{plan = plan, identity = h.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	created, stamp := create(&owner, token, h, binding, a)
	if !testing.expect(t, created.status.reason == .None) {return}
	current, scratch := a, b
	// Reserve/Dispatch/Complete the literal seed; its route opens the wave.
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Reserve}}) {return}
	seed_key := current.active[0].key
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Dispatch, key = seed_key}}) {return}
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Complete, key = seed_key, outcome = .Success}}) {return}
	// Each wave Reserve issues one batch slot; two Reserves fill the batch.
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Reserve}}) {return}
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Reserve}}) {return}
	if !testing.expect_value(t, current.active_n, 2) {return}
	key_lo := current.active[0].key
	key_hi := current.active[1].key
	if !testing.expect(t, key_lo != key_hi) {return}
	// Dispatch and complete the second item before the first is dispatched.
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Dispatch, key = key_hi}}) {return}
	complete_hi := rs.Command{event = {op = .Complete, key = key_hi, outcome = .Success}, payload = transmute([]u8)fanout_payload(key_hi)}
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, complete_hi) {return}
	// Interrupt the wave after one accepted sibling: lose the owner,
	// reacquire, and reopen. The accepted completion survives, the other
	// sibling is still reserved (never dispatched), and nothing is terminal.
	if !testing.expect(t, close(&owner, token).reason == .None) {return}
	owner = {}
	token2, acquired := acquire(&owner, i32(root), root_meta.device, root_meta.inode)
	if !testing.expect(t, acquired.reason == .None && token2 != 0) {return}
	token = token2
	interrupted_stamp := stamp
	head_mid, mid_stamp, rebuilt_mid := rebuild(&owner, token, h, binding, 0, {}, fanout_reverse_reader, nil, a, b)
	if !testing.expect(t, rebuilt_mid.reason == .None && head_mid != nil) {return}
	if !testing.expect(t, mid_stamp.revision == interrupted_stamp.revision && mid_stamp.digest == interrupted_stamp.digest) {return}
	if !testing.expect(t, head_mid.terminal.cause == .None && head_mid.active_n == 1 && head_mid.active[0].key == key_lo && head_mid.active[0].phase == .Reserved) {return}
	// Recover renews only the reservation with a fresh attempt; the prior
	// attempt key is stale and can no longer complete.
	current = head_mid
	scratch = b if head_mid == a else a
	recovered, rec_stamp := recover(&owner, token, mid_stamp, head_mid, binding, {now_ms = 1}, scratch)
	if !testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Committed) {return}
	stamp = rec_stamp
	current, scratch = scratch, current
	if !testing.expect(t, current.active_n == 1 && current.active[0].key.ticket == key_lo.ticket && current.active[0].key.attempt > key_lo.attempt) {return}
	stale := rs.prepare(current, plan, h.identity, current.revision, {now_ms = 1}, rs.Command{event = {op = .Complete, key = key_lo, outcome = .Success}, payload = transmute([]u8)fanout_payload(key_lo)}, scratch)
	if !testing.expect(t, stale.status == .Stale) {return}
	key_lo2 := current.active[0].key
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, {event = {op = .Dispatch, key = key_lo2}}) {return}
	complete_lo := rs.Command{event = {op = .Complete, key = key_lo2, outcome = .Success}, payload = transmute([]u8)fanout_payload(key_lo2)}
	if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, complete_lo) {return}
	for current.terminal.cause == .None {
		cmd := rs.Command{event = {op = .Reserve}}
		if current.active_n != 0 {
			cmd.key = current.active[0].key
			if current.active[0].phase == .Reserved {cmd.op = .Dispatch} else {cmd.op, cmd.outcome = .Complete, .Success}
		}
		if cmd.op == .Complete && fc.plan_node_kind(plan, cmd.key.ticket.step) == .Agent {cmd.payload = transmute([]u8)fanout_payload(cmd.key)}
		if !fanout_step(t, &owner, token, &stamp, &current, &scratch, binding, plan, h, cmd) {return}
	}
	if !testing.expect(t, current.terminal.cause == .Succeeded) {return}
	// Distinct per-item outputs joined in input order, even though the
	// second item completed first: a swapped join fails these exact texts.
	_, joined, joined_ok := rs.terminal_result(current)
	if !testing.expect(t, joined_ok) {return}
	testing.expect_value(t, joined, `["left-out","right-out"]`)
	c, d := new(rs.Workspace), new(rs.Workspace)
	defer free(c); defer free(d)
	head, rstamp, rebuilt := rebuild(&owner, token, h, binding, 0, {}, fanout_reverse_reader, nil, c, d)
	testing.expect(t, rebuilt.reason == .None && head != nil && head.terminal.cause == .Succeeded)
	if head != nil {
		_, joined2, joined2_ok := rs.terminal_result(head)
		testing.expect(t, joined2_ok)
		testing.expect_value(t, joined2, `["left-out","right-out"]`)
	}
	testing.expect(t, rstamp.revision == stamp.revision && rstamp.digest == stamp.digest)
	summary, inspected := inspect(&owner, token, h.identity, 0, {})
	testing.expect(t, inspected.reason == .None && summary.revision == stamp.revision && summary.digest == stamp.digest)
	testing.expect(t, summary.terminal.cause == .Succeeded)
}
