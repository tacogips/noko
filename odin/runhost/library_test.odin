#+test
#+build darwin
package runhost

// Typed library calls over real private stores with the native platform.
// Only literal steps run. No worker process is started.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

LIBRARY_CHAIN :: `{"format":"noko-local-v1","id":"t","entryStepId":"a","nodes":[{"id":"x","kind":"literal","text":"hi"},{"id":"y","kind":"pass"}],"steps":[{"id":"a","nodeId":"x"},{"id":"b","nodeId":"y"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

library_fixture_file :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	dir := fixture_store(t, buf, "/rh-libf-XXXXXX")
	path := strings.concatenate({dir, "/wf.json"}, context.temp_allocator)
	source := string(LIBRARY_CHAIN)
	testing.expect(t, os.write_entire_file(path, transmute([]u8)source) == nil)
	return path
}

library_create_request :: proc(root, file: string, id: u64) -> Create_Request {
	return {root = root, run_id = id, file = file, max_steps = 8, deadline_ms = 60000}
}

@(test)
library_route_admits_only_guarded_requests :: proc(t: ^testing.T) {
	ok := Library_Shape{well_formed = true}
	testing.expect_value(t, library_route(.Inspect, ok), Library_Route.Inspect)
	testing.expect_value(t, library_route(.Run, ok), Library_Route.Create)
	testing.expect_value(t, library_route(.Status, ok), Library_Route.Status)
	testing.expect_value(t, library_route(.Resume, ok), Library_Route.Resume)
	testing.expect_value(t, library_route(.Rerun, ok), Library_Route.Derive)
	for op in Library_Op {
		testing.expect_value(t, library_route(op, {}), Library_Route.Refuse)
		testing.expect_value(t, library_route(op, {well_formed = true, authority = .Invalid}), Library_Route.Refuse)
	}
	for op in ([]Library_Op{.Inspect, .Status}) {
		testing.expect_value(t, library_route(op, {well_formed = true, authority = .Valid}), Library_Route.Refuse)
		testing.expect(t, !library_mutates(library_route(op, ok)))
	}
	for op in ([]Library_Op{.Inspect, .Run, .Status}) {
		testing.expect_value(t, library_route(op, {well_formed = true, expected = u64(0)}), Library_Route.Refuse)
	}
	for op in ([]Library_Op{.Resume, .Rerun}) {
		for value in ([]u64{0, max(u64)}) {
			same := Library_Shape{well_formed = true, expected = value, observed = value}
			testing.expect(t, library_route(op, same) != .Refuse)
			other := Library_Shape{well_formed = true, expected = value, observed = value ~ 1}
			testing.expect_value(t, library_route(op, other), Library_Route.Refuse)
		}
	}
}

@(test)
library_bad_shapes_refuse_before_effects :: proc(t: ^testing.T) {
	out := new(Report)
	defer free(out)
	result: Derive_Outcome
	root := "/nonexistent-library-root"
	bad := []Create_Request{
		library_create_request("relative", "wf.json", 1),
		library_create_request(root, "wf.json", 0),
		library_create_request(root, "", 1),
		library_create_request(root, "w\x00f", 1),
		{root = root, run_id = 1, file = "wf.json", deadline_ms = 1},
		{root = root, run_id = 1, file = "wf.json", max_steps = max(u32), deadline_ms = 1},
		{root = root, run_id = 1, file = "wf.json", max_steps = 1, deadline_ms = max(u64)},
		{root = root, run_id = 1, file = "wf.json", max_steps = 1, deadline_ms = 1, grant = {model = "hidden"}},
		{root = root, run_id = 1, file = "wf.json", max_steps = 1, deadline_ms = 1, has_grant = true},
	}
	for req in bad {
		testing.expect_value(t, library_create(req, context.allocator, out), 2)
		testing.expect_value(t, report_code(out), "usage")
	}
	testing.expect_value(t, library_resume({root = root, run_id = 1, expected_revision = max(u64)}, context.allocator, out), 2)
	testing.expect_value(t, library_derive({root = root, parent = 3, child = 3, step_id = "a"}, nil, context.allocator, out, &result), 2)
	testing.expect_value(t, report_code(out), "usage")
}

@(test)
library_fence_leaves_parent_and_child_unaffected :: proc(t: ^testing.T) {
	store_buf, file_buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &store_buf, "/rh-lib-XXXXXX")
	file := library_fixture_file(t, &file_buf)
	out := new(Report)
	defer free(out)
	testing.expect_value(t, library_create(library_create_request(root, file, 11), context.allocator, out), 0)
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded)
	before, reason := session_read(root, 11)
	testing.expect_value(t, reason, st_none())
	testing.expect_value(t, out.view.revision, before.revision)

	testing.expect_value(t, library_resume({root = root, run_id = 11, expected_revision = u64(0)}, context.allocator, out), 1)
	testing.expect_value(t, report_code(out), "stale_revision")
	testing.expect_value(t, library_resume({root = root, run_id = 11, expected_revision = before.revision}, context.allocator, out), 0)
	testing.expect_value(t, out.view.revision, before.revision)

	result: Derive_Outcome
	derive := Derive_Request{root = root, parent = 11, child = 12, step_id = "a"}
	testing.expect_value(t, library_derive(derive, u64(0), context.allocator, out, &result), 1)
	testing.expect_value(t, report_code(out), "stale_revision")
	testing.expect(t, !result.published && derive_names_absent(t, root, 12))
	testing.expect_value(t, library_derive(derive, before.revision, context.allocator, out, &result), 0)
	testing.expect(t, result.published && result.parent == 11 && result.child == 12 && result.revision == before.revision)

	after, after_reason := session_read(root, 11)
	testing.expect_value(t, after_reason, st_none())
	testing.expect(t, after.revision == before.revision && after.chain == before.chain)
}

@(private = "file")
library_open_descriptors :: proc() -> (n: int) {
	for fd in 0 ..< 1024 {
		if posix.fcntl(posix.FD(fd), .GETFD) >= 0 {n += 1}
	}
	return
}

@(test)
library_allocation_failures_release_every_block :: proc(t: ^testing.T) {
	store_buf, file_buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &store_buf, "/rh-lib-XXXXXX")
	file := library_fixture_file(t, &file_buf)
	out := new(Report)
	defer free(out)
	testing.expect_value(t, library_create(library_create_request(root, file, 21), context.allocator, out), 0)
	before, reason := session_read(root, 21)
	testing.expect_value(t, reason, st_none())
	completed := false
	for at in 1 ..= 64 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		open := library_open_descriptors()
		code := library_resume({root = root, run_id = 21}, a, out)
		testing.expect_value(t, fa.live, 0)
		testing.expect_value(t, library_open_descriptors(), open)
		if fa.count < at {
			testing.expect_value(t, code, 0)
			completed = true
			break
		}
		testing.expect(t, code != 0 || out.kind == .View_Report)
	}
	testing.expect(t, completed, "the sweep must pass the last allocation")
	after, after_reason := session_read(root, 21)
	testing.expect_value(t, after_reason, st_none())
	testing.expect(t, after.revision == before.revision && after.chain == before.chain)
}
