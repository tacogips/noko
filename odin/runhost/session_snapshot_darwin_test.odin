#+test
#+build darwin
package runhost

// Public session reads over real private stores written by the production
// durable dispatch. Clocks, boot ids and sources are injected at the platform
// seam. No provider and no network is involved.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import ps "../publicsessions"

@(private = "file")
PUB_OK :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"SENTINEL-go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
@(private = "file")
PUB_FAIL :: `{"format":"noko-local-v1","id":"other","entryStepId":"start","nodes":[{"id":"seed","kind":"fail"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
Pub_Ctx :: struct {
	using bar: Bar_Ctx, // bar_write reads the context as a Bar_Ctx
	start:     u64,
	source:    string,
}

@(private = "file")
pub_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	c := (^Pub_Ctx)(ctx)
	buf, err := make([]u8, len(c.source), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, c.source)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
pub_now :: proc(ctx: rawptr) -> (u64, bool) {return (^Pub_Ctx)(ctx).start, true}
@(private = "file")
pub_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {return arr16(1), true}

@(private = "file")
pub_run :: proc(t: ^testing.T, root, id: string, start: u64, source := PUB_OK) {
	c := new(Pub_Ctx)
	defer free(c)
	c.start, c.source = start, source
	platform := Platform {
		ctx = c, write = bar_write, snapshot = pub_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = pub_now, boot_uuid = pub_boot,
	}
	req, kind := parse_request("run", {"--store", root, "--run-id", id, "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	_ = execute(req, platform, context.allocator, &out)
}

@(test)
session_public_read_projects_confirmed_runs :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-public-read-XXXXXX")
	pub_run(t, root, "1", 500)
	pub_run(t, root, "2", 600, PUB_FAIL)

	done := session_public_read(root, 1, context.allocator)
	defer public_session_release(&done)
	testing.expect_value(t, done.outcome, .Confirmed)
	testing.expect(t, !done.family && done.id == 1 && done.root == 1 && done.parent == 0)
	testing.expect_value(t, done.cause, ps.Cause.Succeeded)
	testing.expect_value(t, done.workflow_id, "test")
	testing.expect_value(t, done.current_step, "")
	if testing.expect_value(t, len(done.executions), 1) {
		testing.expect_value(t, done.executions[0].step, "start")
		testing.expect_value(t, done.executions[0].status, ps.Exec_Status.Completed)
	}

	failed := session_public_read(root, 2, context.allocator)
	defer public_session_release(&failed)
	testing.expect_value(t, failed.cause, ps.Cause.Failed)
	testing.expect_value(t, failed.workflow_id, "other")

	missing := session_public_read(root, 99, context.allocator)
	testing.expect_value(t, missing.outcome, .Missing)
	zero := session_public_read(root, 0, context.allocator)
	testing.expect_value(t, zero.outcome, .Failed)
}

@(private = "file")
Pub_Live :: struct {
	using pub:        Pub_Ctx,
	root:             string,
	created, running: ps.Page,
	read_created:     bool,
	read_running:     bool,
}

// Read through the public list while the run stands at a committed point.
@(private = "file")
pub_observe :: proc(ctx: rawptr, point: Barrier_Point) {
	c := (^Pub_Live)(ctx)
	#partial switch point {
	case .After_Create:
		c.created, c.read_created = session_public_list(c.root, {filter = ps.Filter{.Created}, limit = 10}, context.allocator)
	case .After_Dispatch:
		c.running, c.read_running = session_public_list(c.root, {filter = ps.Filter{.Running}, limit = 10}, context.allocator)
	}
}

@(test)
session_public_list_observes_created_and_running_runs :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-public-live-XXXXXX")
	c := new(Pub_Live)
	defer free(c)
	c.start, c.source, c.root = 500, PUB_OK, root
	platform := Platform {
		ctx = c, write = bar_write, snapshot = pub_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = pub_now, boot_uuid = pub_boot,
		barrier = pub_observe,
	}
	req, kind := parse_request("run", {"--store", root, "--run-id", "3", "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	_ = execute(req, platform, context.allocator, &out)
	testing.expect(t, c.read_created && c.created.count == 1 && c.created.items[0].run_id == 3)
	testing.expect(t, c.read_running && c.running.count == 1 && c.running.items[0].run_id == 3)
}

@(test)
session_public_list_filters_and_tree_of_a_root_run :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-public-list-XXXXXX")
	pub_run(t, root, "1", 500)
	pub_run(t, root, "2", 600, PUB_FAIL)

	all, ok := session_public_list(root, {limit = 10}, context.allocator)
	testing.expect(t, ok && all.count == 2 && all.items[0].run_id == 2 && all.items[1].run_id == 1)
	failed, filtered := session_public_list(root, {filter = ps.Filter{.Failed}, limit = 10}, context.allocator)
	testing.expect(t, filtered && failed.count == 1 && failed.items[0].run_id == 2)
	open, none := session_public_list(root, {filter = ps.NONTERMINAL_STATUSES, limit = 10}, context.allocator)
	testing.expect(t, none && open.count == 0)

	tree := session_public_tree(root, 1, ps.ROLLUP_DEFAULT_LIMIT, context.allocator)
	defer public_tree_release(&tree)
	testing.expect_value(t, tree.outcome, .Confirmed)
	testing.expect(t, len(tree.entries) == 1 && !tree.truncated && tree.sessions[0].id == 1)
	absent := session_public_tree(root, 99, ps.ROLLUP_DEFAULT_LIMIT, context.allocator)
	testing.expect_value(t, absent.outcome, .Missing)
	refused := session_public_tree(root, 1, 0, context.allocator)
	testing.expect_value(t, refused.outcome, .Failed)
}
