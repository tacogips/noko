#+test
#+build darwin
package webhost

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import we "../webeditor"

@(private)
RECEIPT_TEST_LABEL :: "r0123456789abcdef0123456789abcdef"
@(private)
RECEIPT_TEST_POST :: "/api/v1/workflow-editor/recorded-launches/" + RECEIPT_TEST_LABEL
@(private)
RECEIPT_TEST_GET :: "/api/v1/workflow-editor/receipts/" + RECEIPT_TEST_LABEL

@(private)
receipt_fixture_remove :: proc(p: ^Project) {
	fd := open_dir(p.fd, "team", false)
	if fd >= 0 {
		name: [32]u8
		for slot in 0 ..< we.RECEIPT_SLOTS {
			for seal in ([2]bool{false, true}) {
				_ = posix.unlinkat(posix.FD(fd), receipt_filename(&name, slot, seal), {})
			}
		}
		_ = posix.unlinkat(posix.FD(fd), RECEIPT_STAGE, {})
		close_fd(fd)
	}
	project_remove(p)
}

@(private)
receipt_copy_fixture :: proc(t: ^testing.T, e: ^Editor) -> string {
	_ = call(t, e, "POST", COPY_PATH, strings.concatenate({`{"expectedRevision":"`,
	         revision_of(t, e, "source"), `"}`}, context.temp_allocator), 200)
	return strings.concatenate({`{"sourceId":"demo","expectedRevision":"`, revision_of(t, e, "copy"),
	                            `"}`}, context.temp_allocator)
}

@(private)
receipt_cut_case :: proc(t: ^testing.T, cut: Receipt_Cut, want: int, state: string, issues, evaluations: int) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 50, context.allocator)
	if !testing.expect(t, ok) {return}
	body := receipt_copy_fixture(t, e)
	receipt_test_issues, receipt_test_evaluations = 0, 0
	receipt_test_cut = cut
	defer receipt_test_cut = .None
	reply := call(t, e, "POST", RECEIPT_TEST_POST, body, want)
	if cut == .Intent_Renamed {testing.expect(t, field(reply, "error") == "publication_uncertain")}
	for editor_advance(e) {}
	testing.expect_value(t, receipt_test_issues, issues)
	testing.expect_value(t, receipt_test_evaluations, evaluations)
	if want == 503 {testing.expect_value(t, e.registry.count, 0)}
	receipt_test_cut = .None
	editor_close(e)

	e, ok = editor_open({root, true}, "team", 51, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	if state == "" {
		_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 404)
		_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 202)
		testing.expect_value(t, receipt_test_issues, 0)
		return
	}
	for _ in 0 ..< 2 {
		read := call(t, e, "GET", RECEIPT_TEST_GET, "", 200)
		testing.expect_value(t, field(read, "state"), state)
		if cut == .Issue_Synced || cut == .Evaluated || cut == .Terminal_Renamed || cut == .Seal_Staged {
			testing.expect(t, strings.contains(read, `"outcome":"pending"`))
		}
	}
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 409)
	testing.expect(t, !editor_advance(e))
	testing.expect_value(t, e.registry.count, 0)
	testing.expect_value(t, receipt_test_issues, issues)
	testing.expect_value(t, receipt_test_evaluations, evaluations)
}

@(private)
receipt_abandon_case :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 55, context.allocator)
	if !testing.expect(t, ok) {return}
	body := receipt_copy_fixture(t, e)
	receipt_test_issues, receipt_test_evaluations = 0, 0
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 202)
	// Release memory for the test process without an owner stop or registry drain.
	run := &e.runs[0]
	receipt_release(e, run)
	fr.plan_release(&run.plan)
	allocator := e.allocator
	free(e.registry, allocator)
	free(e, allocator)
	e, ok = editor_open({root, true}, "team", 56, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	read := call(t, e, "GET", RECEIPT_TEST_GET, "", 200)
	testing.expect_value(t, field(read, "state"), "uncertain")
	testing.expect(t, strings.contains(read, `"executions":[]`))
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 409)
	testing.expect(t, !editor_advance(e))
	testing.expect_value(t, receipt_test_issues, 0)
	testing.expect_value(t, receipt_test_evaluations, 0)
}

@(private)
receipt_cancel_case :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 60, context.allocator)
	if !testing.expect(t, ok) {return}
	body := receipt_copy_fixture(t, e)
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 202)
	second_post :: "/api/v1/workflow-editor/recorded-launches/r11111111111111111111111111111111"
	second_get :: "/api/v1/workflow-editor/receipts/r11111111111111111111111111111111"
	_ = call(t, e, "POST", second_post, body, 202)
	testing.expect_value(t, field(call(t, e, "GET", RECEIPT_TEST_GET, "", 200), "state"), "accepted")
	holder, locked := editor_lock(e)
	if testing.expect(t, locked == .Ok) {
		receipt_test_issues = 0
		testing.expect(t, editor_advance(e))
		testing.expect_value(t, receipt_test_issues, 0)
		close_fd(holder)
	}
	testing.expect(t, editor_advance(e))
	testing.expect(t, editor_cancel(e, e.registry.sessions[0].session))
	testing.expect(t, !we.settle(e.registry, {60, 0, 1}, true, true))
	testing.expect_value(t, field(call(t, e, "GET", RECEIPT_TEST_GET, "", 200), "state"), "cancelled")
	testing.expect_value(t, field(call(t, e, "GET", second_get, "", 200), "state"), "running")
	editor_close(e)
	e, ok = editor_open({root, false}, "team", 61, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	testing.expect_value(t, field(call(t, e, "GET", second_get, "", 200), "state"), "cancelled")
}

@(private)
Receipt_Refusal :: struct {
	allocator: mem.Allocator,
	at, calls: int,
}

@(private)
receipt_refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                     old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Receipt_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.at {return nil, .Out_Of_Memory}
	}
	return r.allocator.procedure(r.allocator.data, mode, size, alignment, old, old_size, loc)
}

@(private)
receipt_allocator_case :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 70, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	body := receipt_copy_fixture(t, e)
	allocator := e.allocator
	// All allocations owned by the operation, including the reply reserve,
	// use the same backing allocator and fail at one successive call.
	complete := false
	for at in 1 ..= 160 {
		refusal := Receipt_Refusal{allocator = allocator, at = at}
		local := mem.Allocator{receipt_refuse, &refusal}
		out := strings.builder_make(local)
		e.allocator = local
		route := we.match("POST", RECEIPT_TEST_POST)
		status := editor_operate(e, &route, "team", transmute([]u8)body, &out)
		strings.builder_destroy(&out)
		if status == .Accepted {
			testing.expect(t, refusal.calls < at)
			// The accepted plan keeps local's allocator data until release.
			for editor_advance(e) {}
			e.allocator = allocator
			complete = true
			break
		}
		e.allocator = allocator
		testing.expect_value(t, status, we.Status.Unavailable)
		testing.expect_value(t, e.registry.count, 0)
	}
	if !testing.expect(t, complete) {return}
	for at in 1 ..= 3 {
		refusal := Receipt_Refusal{allocator = allocator, at = at}
		local := mem.Allocator{receipt_refuse, &refusal}
		out := strings.builder_make(local)
		e.allocator = local
		route := we.match("GET", RECEIPT_TEST_GET)
		status := editor_operate(e, &route, "team", nil, &out)
		e.allocator = allocator
		testing.expect_value(t, status, we.Status.Unavailable if at < 3 else we.Status.Ok)
		if at < 3 {testing.expect(t, strings.builder_len(out) == 0)}
		strings.builder_destroy(&out)
	}
}

@(private)
receipt_capacity_case :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 80, context.allocator)
	if !testing.expect(t, ok) {return}
	body := receipt_copy_fixture(t, e)
	e.registry.capacity = 0
	receipt_test_issues, receipt_test_evaluations = 0, 0
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 503)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 404)
	testing.expect(t, !editor_advance(e))
	fd, locked := editor_lock(e)
	if !testing.expect(t, locked == .Ok) {
		editor_close(e)
		return
	}
	owner, err := new(Receipt_Owner, context.allocator)
	if !testing.expect(t, err == nil) {
		close_fd(fd)
		editor_close(e)
		return
	}
	defer free(owner, context.allocator)
	owner.snapshot = {profile = we.small("team"), source = we.small("demo"), device = e.device, inode = e.inode}
	for &byte in owner.snapshot.revision {byte = 'a'}
	for slot in 0 ..< we.RECEIPT_SLOTS {
		label := fmt.tprintf("r%032x", slot)
		owner.snapshot.label = we.small(label)
		owner.snapshot.slot = u8(slot)
		testing.expect_value(t, receipt_publish_snapshot(e, fd, owner, true), we.Status.Ok)
	}
	close_fd(fd)
	editor_close(e)
	e, ok = editor_open({root, true}, "team", 81, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 503)
	testing.expect(t, !editor_advance(e))
	testing.expect_value(t, receipt_test_issues, 0)
	testing.expect_value(t, receipt_test_evaluations, 0)
	testing.expect_value(t, e.registry.count, 0)
}

@(private)
receipt_corruption_case :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer receipt_fixture_remove(&p)
	e, ok := editor_open({root, true}, "team", 90, context.allocator)
	if !testing.expect(t, ok) {return}
	defer editor_close(e)
	body := receipt_copy_fixture(t, e)
	_ = call(t, e, "POST", RECEIPT_TEST_POST, body, 202)
	for editor_advance(e) {}
	project := open_project(root, "team")
	if !testing.expect(t, project >= 0) {return}
	defer close_fd(project)
	rec_buf, alias_buf: [32]u8
	rec := receipt_filename(&rec_buf, 0, false)
	alias := receipt_filename(&alias_buf, 1, false)
	file := i32(posix.openat(posix.FD(project), rec, {.WRONLY, .NOFOLLOW, .CLOEXEC}, {}))
	if !testing.expect(t, file >= 0) {return}
	defer close_fd(file)
	testing.expect(t, posix.fchmod(posix.FD(file), transmute(posix.mode_t)u16(0o644)) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
	testing.expect(t, posix.fchmod(posix.FD(file), transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect(t, posix.linkat(posix.FD(project), rec, posix.FD(project), alias, {}) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
	testing.expect(t, posix.unlinkat(posix.FD(project), alias, {}) == .OK)
	testing.expect(t, posix.symlinkat(rec, posix.FD(project), alias) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
	testing.expect(t, posix.unlinkat(posix.FD(project), alias, {}) == .OK)
	testing.expect(t, posix.renameat(posix.FD(project), rec, posix.FD(project), alias) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
	testing.expect(t, posix.renameat(posix.FD(project), alias, posix.FD(project), rec) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 200)
	testing.expect(t, posix.ftruncate(posix.FD(file), we.RECEIPT_LIMIT + 1) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
	testing.expect(t, posix.ftruncate(posix.FD(file), 1) == .OK)
	_ = call(t, e, "GET", RECEIPT_TEST_GET, "", 500)
}

@(private)
editor_receipt_cases :: proc(t: ^testing.T) {
	defer {
		receipt_test_cut = .None
		receipt_test_issues, receipt_test_evaluations = 0, 0
	}
	receipt_cut_case(t, .Intent_Staged, 503, "", 0, 0)
	receipt_cut_case(t, .Intent_Renamed, 503, "uncertain", 0, 0)
	receipt_cut_case(t, .Issue_Synced, 202, "uncertain", 1, 0)
	receipt_cut_case(t, .Evaluated, 202, "uncertain", 1, 1)
	receipt_cut_case(t, .Terminal_Renamed, 202, "uncertain", 2, 2)
	receipt_cut_case(t, .Seal_Staged, 202, "uncertain", 2, 2)
	receipt_cut_case(t, .Seal_Renamed, 202, "succeeded", 2, 2)
	receipt_cut_case(t, .None, 202, "succeeded", 2, 2)
	receipt_abandon_case(t)
	receipt_cancel_case(t)
	receipt_allocator_case(t)
	receipt_capacity_case(t)
	receipt_corruption_case(t)
}
