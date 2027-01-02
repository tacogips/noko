#+test
#+build darwin
package runhost

// Failed releases of a session and its prompt host. Every injected release still
// closes its descriptor, once. Nothing here starts a process.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
CR_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
CR_PARK_PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
CR_LIMIT :: 200

// count counts the checked releases; release fail_at (one based) reports failure.
@(private = "file")
Cr_Ctx :: struct {
	cap: Cap2,
	text: string, // the file every snapshot returns
	count: st.Release_Count,
}

@(private = "file")
cr_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return cap2_write(&(^Cr_Ctx)(ctx).cap, stream, data)
}

@(private = "file")
cr_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	text := (^Cr_Ctx)(ctx).text
	buf, err := make([]u8, len(text), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, text)
	return {status = .Ok, bytes = buf, backing = buf}
}

// Open descriptors on root or anything below it, descriptor zero included.
@(private)
cr_open_under :: proc(root: string) -> (n: int) {
	for fd in i32(0) ..< 1024 {
		path: [1024]u8
		if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {continue}
		if strings.has_prefix(string(cstring(&path[0])), root) {n += 1}
	}
	return
}

// One request through the direct and the rendered exit, which must agree.
@(private = "file")
cr_execute :: proc(t: ^testing.T, c: ^Cr_Ctx, req: Request, platform: Platform, fail_at: int, out: ^Report, loc := #caller_location) -> int {
	c.cap.out_n, c.cap.err_n, c.count = 0, 0, {fail_at = fail_at}
	code := execute(req, platform, context.allocator, out)
	testing.expect_value(t, render_report(out, platform, context.allocator), code, loc = loc)
	return code
}

@(private = "file")
cr_stdout :: proc(c: ^Cr_Ctx) -> string {return string(c.cap.out_buf[:c.cap.out_n])}

@(private = "file")
cr_stderr :: proc(c: ^Cr_Ctx) -> string {return string(c.cap.err_buf[:c.cap.err_n])}

@(private = "file")
cr_saved_output :: proc(c: ^Cr_Ctx, a := context.allocator) -> (string, bool) {
	source := cr_stdout(c)
	if len(source) == 0 {return "", false}
	saved, err := strings.clone(source, a)
	if err != nil || len(saved) != len(source) {return "", false}
	return saved, true
}

@(private = "file")
cr_plain_platform :: proc(c: ^Cr_Ctx) -> Platform {
	return {
		ctx = c, write = cr_write, snapshot = cr_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		release_probe = {count = &c.count},
	}
}

@(private = "file")
cr_committed :: proc(t: ^testing.T, root: string, revision: u64) -> st.Summary {
	fd, _, _, walk := walk_root(root)
	if !testing.expect_value(t, walk, st.Reason.None) {return {}}
	defer testing.expect_value(t, posix.close(posix.FD(fd)), posix.result.OK)
	_, summary, read := st.committed(fd, 5)
	if revision == 0 {
		testing.expect_value(t, read.reason, st.Reason.Incomplete)
		testing.expect_value(t, summary, st.Summary{})
	} else {
		testing.expect_value(t, read.reason, st.Reason.None)
		testing.expect_value(t, summary.revision, revision)
	}
	return summary
}

@(test)
a_failed_release_turns_a_clean_status_and_run_nonzero :: proc(t: ^testing.T) {
	fixture_context_refusals(t, Cr_Ctx)
	c, out, ready := fixture_context_report(Cr_Ctx)
	if !testing.expect(t, ready) {return}
	defer free(c)
	defer free(out)
	c.text = CR_PLAN
	platform := cr_plain_platform(c)

	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-clr-run-XXXXXX")
	run, kind := parse_request("run", {"--store", root, "--run-id", "5", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	if !testing.expect_value(t, cr_execute(t, c, run, platform, 0, out), 0) {return}
	releases := c.count.calls
	if !testing.expect_value(t, releases, 19) {return}
	testing.expect(t, c.cap.err_n == 0 && !out.cleanup_failed && out.kind == .View_Report)
	testing.expect_value(t, cr_open_under(root), 0)
	head := cr_committed(t, root, 4)
	testing.expect(t, head.terminal.cause == .Succeeded && head.digest != (st.Digest{}))
	f := Fixture_Alloc{backing = context.allocator, fail_at = 1}
	a := mem.Allocator{fixture_allocate, &f}
	refused, saved := cr_saved_output(c, a)
	testing.expect(t, !saved && refused == "" && f.calls == 1 && f.live == 0 && f.bad == 0)
	if saved {delete(refused, a)}
	clean_run, clean_run_ok := cr_saved_output(c)
	if !testing.expect(t, clean_run_ok) {return}
	defer delete(clean_run)

	status, skind := parse_request("status", {"--store", root, "--run-id", "5"})
	if !testing.expect_value(t, skind, Parse_Kind.Ok) {return}
	if !testing.expect_value(t, cr_execute(t, c, status, platform, 0, out), 0) {return}
	clean, clean_ok := cr_saved_output(c)
	if !testing.expect(t, clean_ok) {return}
	defer delete(clean)
	testing.expect(t, len(clean) != 0 && c.cap.err_n == 0 && !out.cleanup_failed && out.kind == .View_Report)
	testing.expect_value(t, cr_open_under(root), 0)
	testing.expect_value(t, cr_committed(t, root, 4), head)
	// Lock and owner root, then the host and root of the session.
	if !testing.expect_value(t, c.count.calls, 4) {return}
	for k in 1 ..= 4 {
		testing.expectf(t, cr_execute(t, c, status, platform, k, out) == 1, "status release %d exits zero", k)
		testing.expect(t, out.cleanup_failed && out.kind == .View_Report)
		testing.expect_value(t, cr_stdout(c), clean)
		testing.expect_value(t, cr_stderr(c), "noko: workflow status: cleanup_failed\n")
		testing.expect_value(t, c.count.calls, 4)
		testing.expect_value(t, cr_open_under(root), 0)
		testing.expect_value(t, cr_committed(t, root, 4), head)
	}

	// Writer releases precede selection. The other releases leave a confirmed result.
	for k in 1 ..= releases {
		other: [posix.PATH_MAX + 1]u8
		fresh := fixture_store(t, &other, "/rh-clr-flt-XXXXXX")
		again, akind := parse_request("run", {"--store", fresh, "--run-id", "5", "wf.json"})
		if !testing.expect_value(t, akind, Parse_Kind.Ok) {return}
		testing.expectf(t, cr_execute(t, c, again, platform, k, out) == 1, "run release %d exits zero", k)
		writer_revision := -1
		switch k {
		case 1: writer_revision = 0
		case 4: writer_revision = 1
		case 8: writer_revision = 2
		case 12: writer_revision = 3
		}
		if writer_revision >= 0 {
			testing.expect(t, !out.cleanup_failed && out.kind == .Error)
			testing.expect_value(t, cr_stdout(c), "")
			testing.expect_value(t, cr_stderr(c), "noko: workflow run: io_sync\n")
			testing.expect_value(t, c.count.calls, 6 + 4*writer_revision)
			cr_committed(t, fresh, u64(writer_revision))
		} else {
			testing.expect(t, out.cleanup_failed && out.kind == .View_Report)
			testing.expect_value(t, cr_stdout(c), clean_run)
			testing.expect_value(t, cr_stderr(c), "noko: workflow run: cleanup_failed\n")
			testing.expect_value(t, c.count.calls, releases)
			fault_head := cr_committed(t, fresh, 4)
			testing.expect_value(t, fault_head, head)
		}
		testing.expect_value(t, cr_open_under(fresh), 0)
	}
}

// A failed close of a parent directory returns no root and releases the child.
@(test)
root_walk_releases_the_child_when_a_parent_does_not_close :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-clr-walk-XXXXXX")
	components := strings.count(root, "/")
	if !testing.expect(t, components > 2) {return}
	c, ctx_err := new(Cr_Ctx)
	if !testing.expect(t, ctx_err == nil && c != nil) {return}
	defer free(c)

	fd, device, inode, reason := walk_root_releasing(root, {count = &c.count})
	testing.expect(t, reason == .None && fd >= 0 && device != 0 && inode != 0)
	// One release per parent. The returned root stays open.
	testing.expect_value(t, c.count.calls, components)
	testing.expect_value(t, cr_open_under(root), 1)
	posix.close(posix.FD(fd))

	for k in ([3]int{1, 2, components}) {
		c.count = {fail_at = k}
		fd, device, inode, reason = walk_root_releasing(root, {count = &c.count})
		testing.expect(t, reason == .IO && fd == -1 && device == 0 && inode == 0)
		// The failed parent is not closed again; the held child is.
		testing.expect_value(t, c.count.calls, k + 1)
		testing.expect_value(t, cr_open_under(root), 0)
	}
}

// The grant of the typed resume, so creation and repair commit to the same one.
@(private = "file")
cr_resume_request :: proc(t: ^testing.T, root: string, head: u64, model: string) -> (Request, bool) {
	buf: [21]u8
	revision := fmt.bprintf(buf[:], "%d", head)
	if !testing.expect(t, head > 0 && len(revision) > 0 && len(revision) < len(buf)) {return {}, false}
	req, kind := parse_request("resume", {
		"--store", root, "--run-id", "7", "--retry-prompt", "/synthetic/replacement", "--retry-id", "1",
		"--if-revision", revision, "--authorize-launch", "--claude", "/synthetic/agent",
			"--workdir", "/synthetic/work", "--home", "/synthetic/work/home", "--model", model,
	})
	return req, testing.expect_value(t, kind, Parse_Kind.Ok)
}

@(private = "file")
cr_step :: proc(t: ^testing.T, h: ^Prompt_Host, event: rs.Event, facts: st.Prompt_Observed = {}) -> (Prompt_Result, bool) {
	out := prompt_host_step(h, {event = event}, h.head.last_ms, false, facts)
	ok := testing.expect(t, out.reason == .None && out.status == .Prepared && out.deny == .None)
	return out, ok
}

// A version five run parked on a local overflow of its sole agent attempt, and
// repaired when repair is set. head is the revision the repair was asked at.
@(private = "file")
cr_parked :: proc(t: ^testing.T, root: string, grant: fr.Grant, repair: bool) -> (head: u64, ok: bool) {
	clock, clocked := now_of({})
	boot, booted := boot_of({})
	testing.expect(t, clocked && booted) or_return
	cfg := Prompt_Config{
		stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4,
		deadline_ms = 600000, prompt_limit = CR_LIMIT,
	}
	source := string(CR_PARK_PLAN)
	h, reason := prompt_host_create(root, transmute([]u8)source, 7, boot, clock, grant, cfg, context.allocator)
	testing.expect(t, reason == .None && h != nil) or_return
	defer testing.expect(t, prompt_host_close_checked(h))
	seed := cr_step(t, h, {op = .Reserve}) or_return
	key := seed.record.issued[0]
	cr_step(t, h, {op = .Dispatch, key = key}) or_return
	cr_step(t, h, {op = .Complete, key = key, outcome = .Success}) or_return
	agent := cr_step(t, h, {op = .Reserve}) or_return
	parent := agent.record.issued[0]
	text: [2 * CR_LIMIT]u8
	for &b in text {b = 'x'}
	facts, _, measured := prompt_measure(.None, string(text[:]), nil)
	testing.expect(t, measured) or_return
	cr_step(t, h, {op = .Dispatch, key = parent}, facts) or_return
	cr_step(t, h, {op = .Prompt_Reject, key = parent}) or_return
	head = prompt_host_view(h).revision
	if repair {
		request := Prompt_Repair{
			id = 1, head = head, text = "ok", consent = true, boot = h.policy.boot,
			now_ms = h.head.last_ms, grant = grant,
		}
		class, out := prompt_host_repair(h, request)
		testing.expect(t, class == .Fresh && out.reason == .None && out.deny == .None) or_return
	}
	return head, true
}

@(private = "file")
cr_revision :: proc(t: ^testing.T, root: string, grant: fr.Grant) -> u64 {
	supplied := grant
	h, reason := prompt_host_open(root, 7, context.allocator, &supplied)
	if !testing.expect(t, reason == .None && h != nil) {return 0}
	defer testing.expect(t, prompt_host_close_checked(h))
	return prompt_host_view(h).revision
}

// The explicit resume hands the run to the prompt host. Repeats and a failure
// after the attach leave no descriptor; a failed handoff close stops before any
// owner is opened.
@(test)
prompt_resume_releases_the_first_owner_and_root_before_the_repair :: proc(t: ^testing.T) {
	c, out, ready := fixture_context_report(Cr_Ctx)
	if !testing.expect(t, ready) {return}
	defer free(c)
	defer free(out)
	c.text = "ok"
	platform := Platform{ctx = c, write = cr_write, snapshot = cr_snapshot, release_probe = {count = &c.count}}

	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-clr-dup-XXXXXX")
	model, configured := fixture_model(t, root)
	if !configured {return}
	probe, probed := cr_resume_request(t, root, 1, model)
	if !probed {return}
	head, parked := cr_parked(t, root, probe.grant, true)
	if !parked {return}
	req, parsed := cr_resume_request(t, root, head, model)
	if !parsed {return}
	repaired := cr_revision(t, root, req.grant)
	if !testing.expect(t, repaired != 0) {return}
	for _ in 0 ..< 2 {
		_ = cr_execute(t, c, req, platform, 0, out)
		testing.expect(t, out.kind == .View_Report && !out.cleanup_failed)
		testing.expect_value(t, out.view.revision, repaired)
		// Four of the first owner and directories, four of the prompt host.
		testing.expect_value(t, c.count.calls, 8)
		testing.expect_value(t, cr_open_under(root), 0)
	}
	// A conflicting repeat fails after the host was attached.
	c.text = "no"
	testing.expect_value(t, cr_execute(t, c, req, platform, 0, out), 1)
	testing.expect_value(t, report_code(out), "retry_conflict")
	testing.expect_value(t, c.count.calls, 8)
	testing.expect_value(t, cr_open_under(root), 0)
	testing.expect_value(t, cr_revision(t, root, req.grant), repaired)

	// An unrepaired run: any failed handoff close means no repair.
	c.text = "ok"
	other: [posix.PATH_MAX + 1]u8
	fresh := fixture_store(t, &other, "/rh-clr-off-XXXXXX")
	open_head, waiting := cr_parked(t, fresh, probe.grant, false)
	if !waiting {return}
	again, reparsed := cr_resume_request(t, fresh, open_head, model)
	if !reparsed {return}
	for k in 1 ..= 4 {
		testing.expect_value(t, cr_execute(t, c, again, platform, k, out), 1)
		testing.expect_value(t, report_code(out), "io_acquire")
		testing.expect_value(t, c.count.calls, 4)
		testing.expect_value(t, cr_open_under(fresh), 0)
		testing.expect_value(t, cr_revision(t, fresh, again.grant), open_head)
	}
}

@(test)
prompt_status_and_attached_session_report_their_host_releases :: proc(t: ^testing.T) {
	c, out, ready := fixture_context_report(Cr_Ctx)
	if !testing.expect(t, ready) {return}
	defer free(c)
	defer free(out)
	c.text = "ok"
	platform := Platform{ctx = c, write = cr_write, snapshot = cr_snapshot, release_probe = {count = &c.count}}

	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-clr-v5-XXXXXX")
	model, configured := fixture_model(t, root)
	if !configured {return}
	probe, probed := cr_resume_request(t, root, 1, model)
	if !probed {return}
	head, parked := cr_parked(t, root, probe.grant, true)
	if !parked {return}
	status, kind := parse_request("status", {"--store", root, "--run-id", "7"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}

	if !testing.expect_value(t, cr_execute(t, c, status, platform, 0, out), 0) {return}
	clean, clean_ok := cr_saved_output(c)
	if !testing.expect(t, clean_ok) {return}
	defer delete(clean)
	// The first owner (2), the prompt host (4), the session directories (2).
	if !testing.expect_value(t, c.count.calls, 8) {return}
	for k in 1 ..= 8 {
		testing.expectf(t, cr_execute(t, c, status, platform, k, out) == 1, "release %d exits zero", k)
		if k <= 2 {
			// The session owner goes before the prompt host is opened.
			testing.expect_value(t, report_code(out), "io_acquire")
			testing.expect_value(t, c.count.calls, 4)
		} else {
			testing.expect(t, out.cleanup_failed && out.kind == .View_Report)
			testing.expect_value(t, cr_stdout(c), clean)
			testing.expect_value(t, c.count.calls, 8)
		}
		testing.expect_value(t, cr_open_under(root), 0)
	}

	req, parsed := cr_resume_request(t, root, head, model)
	if !parsed {return}
	_ = cr_execute(t, c, req, platform, 0, out)
	attached, attached_ok := cr_saved_output(c)
	if !testing.expect(t, attached_ok) {return}
	defer delete(attached)
	for k in 5 ..= 8 {
		testing.expect_value(t, cr_execute(t, c, req, platform, k, out), 1)
		testing.expect(t, out.cleanup_failed && out.kind == .View_Report)
		testing.expect_value(t, cr_stdout(c), attached)
		testing.expect_value(t, c.count.calls, 8)
		testing.expect_value(t, cr_open_under(root), 0)
	}

	// A snapshot verification borrows both directories and closes neither.
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st.Reason.None) {return}
	defer posix.close(posix.FD(root_fd))
	nbuf: [18]u8
	host_fd, opened := open_named_dir(root_fd, prompt_dir_name(&nbuf, 7))
	if !testing.expect_value(t, opened, st.Reason.None) {return}
	defer posix.close(posix.FD(host_fd))
	testing.expect_value(t, prompt_snapshot_verify(root_fd, host_fd, device, 7, context.allocator), st.Reason.None)
	testing.expect_value(t, cr_open_under(root), 2)
}
