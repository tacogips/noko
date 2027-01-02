#+test
#+build darwin
package runhost

// Native evidence for two histories that no CLI process can produce. The
// frozen journal never emits a second terminal, so a failed replacement of one
// logical instance and a stale parent completion are shown only through the
// production fold and the production runstate decision. They are required by
// tests/rerun_evidence/native.py and never claimed by the process suite.

import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

@(test)
native_failed_replacement_blocks_downstream_and_regenerates_from_the_producer :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	f := new(Select_Fold)
	defer free(f)
	testing.expect(t, select_fold_init(f, h.plan, h.header, false, .Ready, 0))
	_, _, status := st.committed(h.root_fd, SELECT_PARENT, nil, nil, select_fold_observe, f)
	testing.expect_value(t, status.reason, st_none())
	testing.expect(t, select_fold_finish(f))

	// Both items succeeded, so the join carries two origins before the shadow.
	end := hist_step(&h, "end")
	each := hist_step(&h, "each")
	first, first_status := select_resolve(f, end)
	testing.expect(t, first_status.reason == .None && first.n_origins == 2)

	// A newer failed attempt of item 0 shadows its older success.
	who := re.Instance{each, 1, 0}
	serial: u32
	for i in 1 ..= fr.MAX_BUDGET {
		if f.tickets[i].used && instance_of(&f.tickets[i]) == who {serial = u32(i)}
	}
	if !testing.expect(t, serial != 0) {return}
	next := f.n_attempts
	f.attempts[next] = re.Attempt{revision = attempt_order(900, 0), instance = who, attempt = u32(next + 1), serial = serial, outcome = .Failure}
	f.tickets[serial].last = next
	f.n_attempts += 1

	// Every downstream selection names the failed producer and carries nothing.
	for target in ([]string{"end", "after"}) {
		_, blocked := select_resolve(f, hist_step(&h, target))
		testing.expect_value(t, blocked.reason, Select_Reason.Blocked)
		testing.expect_value(t, blocked.blocking, who)
		testing.expect_value(t, blocked.blocked_by, re.Reason.Latest_Failed)
	}

	// Selecting the producer needs only its own trigger and regenerates the wave.
	worker, regenerated := select_resolve(f, each)
	testing.expect_value(t, regenerated.reason, Select_Reason.None)
	testing.expect(t, worker.kind == .Wave && worker.n_origins == 0 && worker.n_slots == 1)
	testing.expect_value(t, worker.target, re.Instance{each, 1, 0})
}

@(test)
native_stale_parent_completion_is_refused_by_a_live_child :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	child := new(rs.Workspace)
	scratch := new(rs.Workspace)
	defer {
		free(child)
		free(scratch)
	}
	if !derive_craft(t, &h, 130, child) {return}
	if !testing.expect(t, child.terminal.cause == .None && child.header.identity.run_id == 130) {return}

	// The parent settled long ago. Replay its genuine receipts against the child.
	revision := child.revision
	identity := child.header.identity
	for serial in 1 ..= 2 {
		rc := h.head.receipts[serial - 1]
		parent_key := rs.Key{identity = h.header.identity, ticket = rc.ticket, attempt = rc.attempt}
		if !testing.expect(t, rc.attempt != 0 && parent_key.identity.run_id == SELECT_PARENT) {return}
		late := rs.Command{event = {op = .Complete, key = parent_key, outcome = .Success}}
		d := rs.prepare(child, h.plan, identity, revision, {now_ms = 5000}, late, scratch)
		testing.expect_value(t, d.status, rs.Status.Stale)

		// The same ticket under the child identity is no live work either.
		forged := parent_key
		forged.identity = identity
		forged_cmd := rs.Command{event = {op = .Complete, key = forged, outcome = .Success}}
		d = rs.prepare(child, h.plan, identity, revision, {now_ms = 5000}, forged_cmd, scratch)
		testing.expect_value(t, d.status, rs.Status.Stale)
	}
	// Nothing changed in the child and the parent source is as it was.
	testing.expect(t, child.revision == revision && child.terminal.cause == .None && child.active_n == 0)
	testing.expect(t, h.head.terminal.cause == .Succeeded)
}
