#+test
package runhost

// The durable review host runs on a real private store root with a scripted
// in process driver and evidence hooks. The journal, payload blobs, owner lock
// and receipts are the actual disk backing. Process kill and reopen fixtures
// belong to the CLI step.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rp "../reviewpersist"
import rs "../runstate"
import st "../runstore"

@(private = "file")
RH_REVIEW_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Rv_World :: struct {
	tree: [32]u8,
	rejects, starts, cancel_after: int,
	proof_fails: bool,
	roles: [16]fr.Review_Role,
	done: Review_Completion,
	// Checked releases; release fail_at (one based) reports failure.
	count: st.Release_Count,
}

@(private = "file")
rv_tree :: proc(ctx: rawptr) -> (digest: [32]u8, ok: bool) {
	return (^Rv_World)(ctx).tree, true
}

@(private = "file")
rv_proof :: proc(ctx: rawptr, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
	w := (^Rv_World)(ctx)
	digest = tree
	digest[31] = 0xA5
	return digest, !w.proof_fails
}

@(private = "file")
rv_findings :: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (n: int, ok: bool) {
	dst[0] = rp.Finding{rule = "R1", location = "src/a.odin", severity = .High, defect = "D1"}
	return 1, true
}

@(private = "file")
rv_now :: proc(ctx: rawptr) -> u64 {return 1000}

@(private = "file")
rv_cancelled :: proc(ctx: rawptr) -> bool {
	w := (^Rv_World)(ctx)
	return w.cancel_after > 0 && w.starts >= w.cancel_after
}

@(private = "file")
rv_lease :: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool {return true}

@(private = "file")
rv_start :: proc(ctx: rawptr, job: ^Review_Job) -> bool {
	w := (^Rv_World)(ctx)
	if w.starts < len(w.roles) {w.roles[w.starts] = job.id.role}
	w.starts += 1
	w.done = Review_Completion{id = job.id, status = .Ok}
	switch job.id.role {
	case .Verify: w.done.verdict = .Passed
	case .Review:
		w.done.verdict = .Passed
		if w.rejects > 0 {
			w.rejects -= 1
			w.done.verdict = .Rejected
		}
	case .Repair:
		w.done.verdict = .Repaired
		w.tree[0] += 1
	case .Accept: w.done.verdict = .Accepted
	}
	return true
}

@(private = "file")
rv_poll :: proc(ctx: rawptr, job: ^Review_Job) -> bool {return true}

@(private = "file")
rv_stop :: proc(ctx: rawptr, job: ^Review_Job) {}

@(private = "file")
rv_join :: proc(ctx: rawptr, job: ^Review_Job) -> Review_Completion {
	return (^Rv_World)(ctx).done
}

@(private = "file")
rv_wait :: proc(ctx: rawptr, ms: u64) {}

@(private = "file")
rv_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	src := transmute([]u8)string(RH_REVIEW_PLAN)
	buf, err := make([]u8, len(src), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, src)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
rv_world :: proc() -> Rv_World {
	w := Rv_World{}
	w.tree[0] = 1
	return w
}

@(private = "file")
rv_platform :: proc(w: ^Rv_World) -> Platform {
	return Platform{
		ctx = w, snapshot = rv_snapshot, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot, release_probe = {count = &w.count},
	}
}

@(private = "file")
rv_hooks :: proc(w: ^Rv_World) -> Review_Hooks {
	return Review_Hooks{ctx = w, tree = rv_tree, proof = rv_proof, findings = rv_findings}
}

@(private = "file")
rv_driver :: proc(w: ^Rv_World) -> Review_Driver {
	return Review_Driver{
		ctx = w, device = 5, inode = 6, now_ms = rv_now, cancelled = rv_cancelled, lease = rv_lease,
		start = rv_start, poll = rv_poll, stop = rv_stop, join = rv_join, wait = rv_wait,
	}
}

@(private = "file")
rv_request :: proc(root: string, run_id: u64) -> Review_Request {
	return Review_Request{
		root = root, run_id = run_id, file = "wf.json", max_steps = 12, deadline_ms = 100000,
		steps = {0 = 1, 1 = 2, 2 = 3, 3 = 4}, contract = {0 = 9},
		grant = fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = "m-1"},
	}
}

@(private = "file")
rv_run :: proc(w: ^Rv_World, req: Review_Request) -> (code: int, out: Report, result: Review_Result) {
	code = review_execute(req, rv_hooks(w), rv_driver(w), rv_platform(w), context.allocator, &out, &result)
	return
}

@(test)
review_host_accepts_after_reject_repair_and_fresh_verify :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-accept-XXXXXX")
	w := rv_world()
	w.rejects = 1
	req := rv_request(root, 41)
	code, out, result := rv_run(&w, req)
	testing.expect_value(t, code, 0)
	testing.expect(t, out.kind != .Error)
	testing.expect(t, result.accepted && result.has_terminal && result.terminal.cause == .Succeeded)
	testing.expect_value(t, w.starts, 6)
	want := [6]fr.Review_Role{0 = .Verify, 1 = .Review, 2 = .Repair, 3 = .Verify, 4 = .Review, 5 = .Accept}
	for role, i in want {
		testing.expect_value(t, w.roles[i], role)
	}
	testing.expect(t, result.has_view && result.view.used == 6 && result.view.content == 1 && result.view.claim == 1)
	testing.expect(t, result.view.accepted && result.view.stop == .None)
	// A terminal resume is observational. It starts nothing and adds no record.
	again := rv_request(root, 41)
	again.resume, again.file, again.max_steps, again.deadline_ms = true, "", 0, 0
	code2, out2, result2 := rv_run(&w, again)
	testing.expect_value(t, code2, 0)
	testing.expect(t, out2.kind != .Error)
	testing.expect_value(t, w.starts, 6)
	testing.expect_value(t, result2.revision, result.revision)
	testing.expect_value(t, result2.digest, result.digest)
	testing.expect(t, result2.accepted && result2.view.claim == 1)
}

@(test)
review_host_stops_on_a_repeated_rejection :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-repeat-XXXXXX")
	w := rv_world()
	w.rejects = 10
	code, _, result := rv_run(&w, rv_request(root, 42))
	testing.expect_value(t, code, 1)
	testing.expect(t, !result.accepted && result.has_terminal && result.terminal.cause == .Failed)
	testing.expect(t, result.has_view && result.view.stop == .Repeat && result.view.visits == 2)
	// Verify, Review, Repair, Verify, Review and then the stop. No unfunded repair.
	testing.expect_value(t, w.starts, 5)
}

@(test)
review_host_missing_proof_never_reaches_review :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-proof-XXXXXX")
	w := rv_world()
	w.proof_fails = true
	code, _, result := rv_run(&w, rv_request(root, 43))
	testing.expect_value(t, code, 1)
	testing.expect(t, !result.accepted && result.has_terminal && result.terminal.cause == .Failed)
	testing.expect_value(t, w.starts, 1)
	testing.expect(t, result.has_view && !result.view.verified && !result.view.approved)
}

@(test)
review_host_cancellation_drains_and_commits_a_stop :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-cancel-XXXXXX")
	w := rv_world()
	w.cancel_after = 1
	code, _, result := rv_run(&w, rv_request(root, 44))
	testing.expect_value(t, code, 1)
	testing.expect(t, !result.accepted && result.has_terminal && result.terminal.cause == .Cancelled)
	testing.expect_value(t, w.starts, 1)
}

@(test)
review_host_refuses_duplicate_create_and_missing_resume :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-dup-XXXXXX")
	w := rv_world()
	code, _, _ := rv_run(&w, rv_request(root, 45))
	testing.expect_value(t, code, 0)
	starts := w.starts
	dup_code, dup_out, dup := rv_run(&w, rv_request(root, 45))
	testing.expect_value(t, dup_code, 1)
	testing.expect(t, dup_out.kind == .Error && !dup.accepted)
	testing.expect_value(t, w.starts, starts)
	missing := rv_request(root, 46)
	missing.resume, missing.file, missing.max_steps, missing.deadline_ms = true, "", 0, 0
	miss_code, miss_out, _ := rv_run(&w, missing)
	testing.expect_value(t, miss_code, 1)
	testing.expect(t, miss_out.kind == .Error)
	testing.expect_value(t, w.starts, starts)
	// A missing run is never turned into a new one.
	retry := rv_request(root, 46)
	retry.resume, retry.file, retry.max_steps, retry.deadline_ms = true, "", 0, 0
	retry_code, _, _ := rv_run(&w, retry)
	testing.expect_value(t, retry_code, 1)
}

@(test)
review_host_rejects_bad_requests_before_effects :: proc(t: ^testing.T) {
	w := rv_world()
	bad := rv_request("/tmp/rh-review-never", 47)
	bad.contract = {}
	code, out, _ := rv_run(&w, bad)
	testing.expect_value(t, code, 2)
	testing.expect(t, out.kind == .Error && report_code(&out) == "usage")
	same := rv_request("/tmp/rh-review-never", 47)
	same.steps = {0 = 1, 1 = 1, 2 = 3, 3 = 4}
	code, _, _ = rv_run(&w, same)
	testing.expect_value(t, code, 2)
	overridden := rv_request("/tmp/rh-review-never", 47)
	overridden.resume = true
	code, _, _ = rv_run(&w, overridden)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, w.starts, 0)
}

@(private = "file")
review_test_identity :: proc() -> rs.Identity {
	return {run_id = 9, definition = arr32(3), policy = arr32(4)}
}

@(test)
review_host_binding_marker_is_review_only :: proc(t: ^testing.T) {
	h := rs.Header{identity = review_test_identity(), limit = 10, start_ms = 100, deadline_ms = 1000}
	boot := [16]u8{0 = 1}
	fp := [32]u8{0 = 2}
	plain, plain_ok := build_binding(h, boot, fp)
	marked, marked_ok := build_binding_review(h, boot, fp)
	testing.expect(t, plain_ok && marked_ok)
	testing.expect(t, binding_is_review(marked[:]) && !binding_is_review(plain[:]))
	// Ordinary decoding never accepts the review marker and the review decode
	// never accepts an ordinary one.
	_, _, _, ordinary := decode_binding(marked[:])
	testing.expect(t, !ordinary)
	_, _, _, crossed := decode_binding_review(plain[:])
	testing.expect(t, !crossed)
	got, got_boot, got_fp, reviewed := decode_binding_review(marked[:])
	testing.expect(t, reviewed && got == h && got_boot == boot && got_fp == fp)
	marked[100] ~= 1
	_, _, _, damaged := decode_binding_review(marked[:])
	testing.expect(t, !damaged)
}

@(test)
review_host_ordinary_verbs_reject_review_run_by_name :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-marker-XXXXXX")
	w := rv_world()
	code, _, _ := rv_run(&w, rv_request(root, 48))
	testing.expect_value(t, code, 0)
	starts := w.starts
	grant := fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = "m-1"}
	requests := [?]Request{
		{op = .Status, verb = "status", root = root, run_id = 48},
		{op = .Resume, verb = "resume", root = root, run_id = 48, has_grant = true, grant = grant},
		{op = .Cancel, verb = "cancel", root = root, run_id = 48},
	}
	for req, i in requests {
		out: Report
		_ = execute(req, rv_platform(&w), context.allocator, &out)
		testing.expectf(t, out.kind == .Error && report_code(&out) == REVIEW_BINDING_REJECTED, "verb %d got %s", i, report_code(&out))
	}
	testing.expect_value(t, w.starts, starts)
	// A definition that differs from the sealed one is refused before any work.
	wrong := rv_request(root, 48)
	wrong.resume, wrong.file, wrong.max_steps, wrong.deadline_ms = true, "", 0, 0
	wrong.definition = {0 = 5}
	wrong_code, wrong_out, _ := rv_run(&w, wrong)
	testing.expect_value(t, wrong_code, 1)
	testing.expect(t, wrong_out.kind == .Error)
	testing.expect_value(t, w.starts, starts)
}

// Flips one byte of a file in the review run's private host directory and
// returns the damaged bytes so the caller can prove they were not rewritten.
@(private = "file")
review_tamper :: proc(t: ^testing.T, root: string, run_id: u64, file: string) -> (damaged: []u8, path: string, ok: bool) {
	name := review_host_name(run_id)
	path = strings.concatenate({root, "/", string(name[:]), "/", file}, context.temp_allocator)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR})
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if !testing.expectf(t, rerr == nil && len(data) > 0, "read %s", path) {return}
	data[len(data) / 2] ~= 1
	if !testing.expectf(t, os.write_entire_file(path, data) == nil, "write %s", path) {return}
	return data, path, true
}

@(test)
review_host_wrong_source_is_refused_before_work :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-source-XXXXXX")
	w := rv_world()
	code, _, _ := rv_run(&w, rv_request(root, 49))
	testing.expect_value(t, code, 0)
	starts := w.starts
	damaged, path, ok := review_tamper(t, root, 49, "source")
	if !ok {return}
	again := rv_request(root, 49)
	again.resume, again.file, again.max_steps, again.deadline_ms = true, "", 0, 0
	code2, out2, result2 := rv_run(&w, again)
	testing.expect_value(t, code2, 1)
	testing.expect(t, out2.kind == .Error && !result2.accepted)
	testing.expect_value(t, w.starts, starts)
	// The untrusted source is left as found.
	now, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && string(now) == string(damaged))
}

@(test)
review_host_wrong_receipt_fails_closed_without_overwrite :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-receipt-XXXXXX")
	w := rv_world()
	code, _, _ := rv_run(&w, rv_request(root, 50))
	testing.expect_value(t, code, 0)
	starts := w.starts
	damaged, path, ok := review_tamper(t, root, 50, "receipt")
	if !ok {return}
	again := rv_request(root, 50)
	again.resume, again.file, again.max_steps, again.deadline_ms = true, "", 0, 0
	code2, out2, _ := rv_run(&w, again)
	testing.expect_value(t, code2, 1)
	testing.expect(t, out2.kind == .Error)
	testing.expect_value(t, w.starts, starts)
	// The untrusted receipt is neither repaired nor replaced.
	now, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && string(now) == string(damaged))
}

// An accepted review whose final release fails keeps the acceptance, starts no
// further role and exits nonzero.
@(test)
review_host_exit_reports_a_failed_release_beside_acceptance :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-review-release-XXXXXX")
	w := rv_world()
	code, _, first := rv_run(&w, rv_request(root, 43))
	testing.expect(t, code == 0 && first.accepted)
	releases, starts := w.count.calls, w.starts

	// The same drive on its own store, failing its last release.
	other: [posix.PATH_MAX + 1]u8
	fresh := fixture_store(t, &other, "/rh-review-release-late-XXXXXX")
	faulted := rv_world()
	faulted.count.fail_at = releases
	code2, out2, second := rv_run(&faulted, rv_request(fresh, 43))
	testing.expect(t, code2 == 1 && out2.cleanup_failed && out2.kind != .Error)
	testing.expect(t, second.accepted && second.revision == first.revision && second.view == first.view)
	testing.expect(t, faulted.count.calls == releases && faulted.starts == starts)

	again := rv_request(root, 43)
	again.resume, again.file, again.max_steps, again.deadline_ms = true, "", 0, 0
	w.count.calls = 0
	code3, out3, clean := rv_run(&w, again)
	testing.expect(t, code3 == 0 && !out3.cleanup_failed && clean.accepted)
	observed := w.count.calls
	for k in 1 ..= observed {
		w.count = {fail_at = k}
		code4, out4, result := rv_run(&w, again)
		testing.expectf(t, code4 == 1 && out4.cleanup_failed, "release %d exits zero", k)
		testing.expect(t, result.accepted && result.revision == clean.revision && result.digest == clean.digest)
		testing.expect(t, w.count.calls == observed && w.starts == starts)
	}
}
