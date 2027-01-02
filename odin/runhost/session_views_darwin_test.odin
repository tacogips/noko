#+test
#+build darwin
package runhost

import "core:sys/posix"
import "core:testing"
import ps "../publicsessions"
import ss "../sessionsnapshot"

@(private = "file")
Tree_Limits_Clock :: struct {
	using bar: Bar_Ctx, // bar_write reads the context as a Bar_Ctx.
	now_ms:    u64,
}

@(private = "file")
tree_limits_now :: proc(ctx: rawptr) -> (u64, bool) {
	return (^Tree_Limits_Clock)(ctx).now_ms, true
}

@(private = "file")
tree_limits_session :: proc(t: ^testing.T, item: ^Public_Session, id, parent, revision: u64) -> bool {
	if !testing.expect_value(t, item.outcome, ss.Outcome.Confirmed) {return false}
	if !testing.expectf(t, item.id == id && item.parent == parent && item.revision == revision,
		"run %v: expected (id, parent, revision) = (%v, %v, %v), got (%v, %v, %v)",
		id, id, parent, revision, item.id, item.parent, item.revision) {return false}
	testing.expect_value(t, item.cause, ps.Cause.Succeeded)
	testing.expect_value(t, item.workflow_id, "test")
	testing.expect_value(t, item.current_step, "")
	if !testing.expect_value(t, len(item.executions), 1) {return false}
	testing.expect_value(t, item.executions[0].step, "start")
	testing.expect_value(t, item.executions[0].status, ps.Exec_Status.Completed)
	return true
}

@(test)
session_public_tree_limits_two_and_three :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-public-tree-limits-XXXXXX")
	a := context.allocator
	clock := Tree_Limits_Clock{now_ms = 500}
	platform := Platform{
		ctx = &clock, write = bar_write, snapshot = bar_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = tree_limits_now, boot_uuid = fake_boot,
	}
	ids := [3]u64{7, 10, 11}
	parents := [3]u64{0, 7, 10}
	revisions: [3]u64
	out: Report
	req, kind := parse_request("run", {"--store", root, "--run-id", "7", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	exit := execute(req, platform, a, &out)
	if !testing.expectf(t, exit == 0 && out.kind == .View_Report && out.view.has_terminal &&
		out.view.terminal.cause == .Succeeded && out.view.identity.run_id == ids[0],
		"root run failed (%v): %s", exit, report_code(&out)) {return}
	revisions[0] = out.view.revision

	for i in 1 ..< len(ids) {
		clock.now_ms += 100
		derive := Derive_Request{root = root, parent = parents[i], child = ids[i], step_id = "start"}
		res: Derive_Outcome
		exit = rerun_derive(derive, platform, a, &out, &res)
		if !testing.expectf(t, exit == 0 && out.kind == .View_Report && out.view.has_terminal &&
			out.view.terminal.cause == .Succeeded && out.view.identity.run_id == ids[i],
			"derive %v to %v failed (%v): %s", parents[i], ids[i], exit, report_code(&out)) {return}
		if !testing.expect(t, res.published && res.parent == parents[i] && res.child == ids[i] &&
			res.kind == .Ready && res.form == .Empty && res.count == 0 && res.n_deliveries == 0 &&
			res.revision == revisions[i - 1]) {return}
		revisions[i] = out.view.revision
	}

	// Confirm the reopened ancestry and capture the selected receipt of each run.
	receipts: [3]Receipt_Data
	for id, i in ids {
		receipt, reason := session_read(root, id)
		if !testing.expect(t, reason == .None && receipt.run_id == id && receipt.revision == revisions[i] &&
			receipt.terminal.cause == .Succeeded) {return}
		receipts[i] = receipt
		item := session_public_read(root, id, a)
		defer public_session_release(&item)
		if !tree_limits_session(t, &item, id, parents[i], revisions[i]) {return}
		if !testing.expect_value(t, item.root, u64(7)) {return}
	}
	before, listed := session_public_list(root, {limit = 4}, a)
	if !testing.expect(t, listed && before.count == len(ids)) {return}

	for limit in 2 ..= 3 {
		tree := session_public_tree(root, 7, limit, a)
		defer public_tree_release(&tree)
		if !testing.expect_value(t, tree.outcome, ss.Outcome.Confirmed) {continue}
		testing.expect_value(t, tree.truncated, limit == 2)
		entries_ok := testing.expect_value(t, len(tree.entries), limit)
		sessions_ok := testing.expect_value(t, len(tree.sessions), limit)
		if !entries_ok || !sessions_ok {continue}
		want := [3]ps.Entry{
			{id = 7, above = -1, depth = 0},
			{id = 10, above = 0, depth = 1, truncated_children = limit == 2},
			{id = 11, above = 1, depth = 2},
		}
		for i in 0 ..< limit {
			testing.expect_value(t, tree.entries[i], want[i])
			_ = tree_limits_session(t, &tree.sessions[i], ids[i], parents[i], revisions[i])
		}
	}

	after, relisted := session_public_list(root, {limit = 4}, a)
	testing.expect(t, relisted && after == before)
	for id, i in ids {
		receipt, reason := session_read(root, id)
		testing.expectf(t, reason == .None && receipt == receipts[i], "receipt for run %v changed", id)
	}
}
