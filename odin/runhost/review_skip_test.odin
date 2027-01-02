#+test
package runhost

// Pause and Skip through the public host entry on a real private store. No
// worker or verifier may start for a Skip, and a failed allocation at any
// point records at most one visit.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rp "../reviewpersist"

@(private = "file")
HS_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Hs_World :: struct {
	tree: [32]u8,
	starts, proofs: int,
	lease_denied: bool,
	done: Review_Completion,
}

@(private = "file")
hs_tree :: proc(ctx: rawptr) -> ([32]u8, bool) {return (^Hs_World)(ctx).tree, true}

@(private = "file")
hs_proof :: proc(ctx: rawptr, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
	(^Hs_World)(ctx).proofs += 1
	digest = tree
	digest[31] = 0xA5
	return digest, true
}

@(private = "file")
hs_findings :: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (int, bool) {return 0, false}

@(private = "file")
hs_now :: proc(ctx: rawptr) -> u64 {return 1000}

@(private = "file")
hs_cancelled :: proc(ctx: rawptr) -> bool {return false}

@(private = "file")
hs_lease :: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool {
	return !(^Hs_World)(ctx).lease_denied
}

@(private = "file")
hs_start :: proc(ctx: rawptr, job: ^Review_Job) -> bool {
	w := (^Hs_World)(ctx)
	w.starts += 1
	w.done = Review_Completion{id = job.id, status = .Ok, verdict = .Passed}
	if job.id.role == .Accept {w.done.verdict = .Accepted}
	return true
}

@(private = "file")
hs_poll :: proc(ctx: rawptr, job: ^Review_Job) -> bool {return true}

@(private = "file")
hs_stop :: proc(ctx: rawptr, job: ^Review_Job) {}

@(private = "file")
hs_join :: proc(ctx: rawptr, job: ^Review_Job) -> Review_Completion {return (^Hs_World)(ctx).done}

@(private = "file")
hs_wait :: proc(ctx: rawptr, ms: u64) {}

@(private = "file")
hs_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	src := transmute([]u8)string(HS_PLAN)
	buf, err := make([]u8, len(src), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, src)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
hs_run :: proc(w: ^Hs_World, req: Review_Request, a: mem.Allocator) -> (code: int, out: Report, result: Review_Result) {
	hooks := Review_Hooks{ctx = w, tree = hs_tree, proof = hs_proof, findings = hs_findings}
	driver := Review_Driver{
		ctx = w, device = 5, inode = 6, now_ms = hs_now, cancelled = hs_cancelled, lease = hs_lease,
		start = hs_start, poll = hs_poll, stop = hs_stop, join = hs_join, wait = hs_wait,
	}
	platform := Platform{
		ctx = w, snapshot = hs_snapshot, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	code = review_execute(req, hooks, driver, platform, a, &out, &result)
	return
}

@(private = "file")
hs_create :: proc(root: string, run_id: u64) -> Review_Request {
	return Review_Request{
		root = root, run_id = run_id, file = "wf.json", max_steps = 12, deadline_ms = 100000,
		steps = {0 = 1, 1 = 2, 2 = 3, 3 = 4}, contract = {0 = 9}, action = .Pause,
		grant = fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = "m-1"},
	}
}

@(private = "file")
hs_resume :: proc(root: string, run_id: u64, action: Review_Action, head: [32]u8) -> Review_Request {
	req := hs_create(root, run_id)
	req.resume, req.file, req.max_steps, req.deadline_ms = true, "", 0, 0
	req.definition = sha256(transmute([]u8)string(HS_PLAN))
	req.action, req.head = action, head
	return req
}

@(test)
review_skip_host_commits_once_and_starts_nothing :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-skip-once-XXXXXX")
	w := Hs_World{tree = {0 = 1}}
	code, out, paused := hs_run(&w, hs_create(root, 61), context.allocator)
	testing.expect(t, code == 1 && out.kind != .Error)
	testing.expect_value(t, paused.outcome, Review_Action_Outcome.Paused)
	testing.expect(t, w.starts == 1 && w.proofs == 1 && paused.view.used == 1 && paused.view.visits == 0)

	w.lease_denied = true
	code, out, _ = hs_run(&w, hs_resume(root, 61, .Skip, paused.digest), context.allocator)
	testing.expect(t, code == 1 && out.kind == .Error && report_code(&out) == "denied")
	w.lease_denied = false

	skipped: Review_Result
	code, out, skipped = hs_run(&w, hs_resume(root, 61, .Skip, paused.digest), context.allocator)
	testing.expect(t, code == 1 && out.kind != .Error)
	testing.expect_value(t, skipped.outcome, Review_Action_Outcome.Skipped)
	testing.expect(t, skipped.view.visits == 1 && skipped.view.claim == paused.view.claim + 1 && skipped.revision == paused.revision + 2)
	testing.expect(t, skipped.view.pending == .Review && !skipped.view.approved && !skipped.accepted)
	testing.expect(t, w.starts == 1 && w.proofs == 1)

	// The old head is stale and the denied attempt left no record.
	code, out, _ = hs_run(&w, hs_resume(root, 61, .Skip, paused.digest), context.allocator)
	testing.expect(t, code == 1 && out.kind == .Error)
	testing.expect_value(t, w.starts, 1)
}

@(test)
review_skip_host_refuses_bad_requests_before_effects :: proc(t: ^testing.T) {
	w := Hs_World{tree = {0 = 1}}
	head := [32]u8{0 = 1}
	bad: [5]Review_Request
	bad[0] = hs_resume("/tmp/rh-skip-never", 62, .Skip, {})
	bad[1] = hs_create("/tmp/rh-skip-never", 62)
	bad[1].action, bad[1].head = .Skip, head
	bad[2] = hs_resume("/tmp/rh-skip-never", 62, .Pause, head)
	bad[3] = hs_resume("/tmp/rh-skip-never", 62, .Skip, head)
	bad[3].definition = {}
	bad[4] = hs_resume("/tmp/rh-skip-never", 62, .Drive, head)
	for req, i in bad {
		code, out, _ := hs_run(&w, req, context.allocator)
		testing.expectf(t, code == 2 && report_code(&out) == "usage", "request %d", i)
	}
	testing.expect_value(t, w.starts, 0)
}

@(private = "file")
Hs_Budget :: struct {
	backing: mem.Allocator,
	left: int,
	refused: bool,
}

@(private = "file")
hs_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	b := (^Hs_Budget)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if b.left == 0 {
			b.refused = true
			return nil, .Out_Of_Memory
		}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
review_skip_host_allocation_failures_debit_at_most_once :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-skip-alloc-XXXXXX")
	completed := false
	for n in 0 ..< 200 {
		w := Hs_World{tree = {0 = 1}}
		run_id := u64(1000 + n)
		_, _, paused := hs_run(&w, hs_create(root, run_id), context.allocator)
		if !testing.expect_value(t, paused.outcome, Review_Action_Outcome.Paused) {return}
		budget := Hs_Budget{backing = context.allocator, left = n}
		failing := mem.Allocator{procedure = hs_budget_proc, data = &budget}
		skipped: Review_Result
		{
			context.allocator = failing
			_, _, skipped = hs_run(&w, hs_resume(root, run_id, .Skip, paused.digest), failing)
		}
		// Inspect with a healthy allocator through a fresh pause.
		code, out, after := hs_run(&w, hs_resume(root, run_id, .Pause, {}), context.allocator)
		testing.expectf(t, code == 1 && out.kind != .Error, "budget %d reopen %s", n, report_code(&out))
		testing.expectf(t, after.view.visits <= 1, "budget %d debited twice", n)
		if skipped.outcome == .Skipped {testing.expectf(t, after.view.visits == 1, "budget %d lost a visit", n)}
		testing.expectf(t, w.starts == 1, "budget %d started work", n)
		if !budget.refused {
			completed = true
			testing.expect_value(t, skipped.outcome, Review_Action_Outcome.Skipped)
			break
		}
	}
	testing.expect(t, completed)
}
