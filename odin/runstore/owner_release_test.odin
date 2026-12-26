#+test
package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:sys/posix"
import "core:testing"

// Arms the owner's probe: release fail_at from here on is reported as failed,
// after its real close. lifetime: count is in the test frame, which outlives the
// owner.
late_arm :: proc(owner: ^Owner, count: ^Release_Count, fail_at: int) {
	count^ = {fail_at = fail_at}
	owner.release_probe = {count = count}
}

@(private = "file")
LATE_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

// A clean create releases the writer, the pinned candidate and the directory, a
// clean append the writer, the pin, the source image and the directory. All but
// the writer come after the selection.
@(private = "file")
CREATE_RELEASES :: 3
@(private = "file")
APPEND_RELEASES :: 4

@(private = "file")
late_case :: proc(t: ^testing.T, plan: ^fc.Plan, create_fail, append_fail: int) {
	path := [18]u8{'.','r','a','v','e','n','/','o','w','r','-','X','X','X','X','X','X',0}
	if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
	defer posix.rmdir(cstring(&path[0]))
	root := posix.open(cstring(&path[0]), {.DIRECTORY})
	if !testing.expect(t, root >= 0) {return}
	defer posix.close(root)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.unlinkat(root, "0000000000000007/journal", {})
	defer posix.unlinkat(root, "0000000000000007/pending", {})
	meta, ok := fd_metadata(i32(root))
	if !testing.expect(t, ok) {return}
	owner: Owner
	token, status := acquire(&owner, i32(root), meta.device, meta.inode)
	if !testing.expect_value(t, status.reason, Reason.None) {return}
	defer if owner.live {close(&owner, token)}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	binding := Binding{plan = plan, identity = h.identity}

	fault: Release_Count
	late_arm(&owner, &fault, create_fail)
	created, stamp := create(&owner, token, h, binding, a)
	if !testing.expect_value(t, created.status.reason, Reason.None) {return}
	testing.expect_value(t, fault.calls, CREATE_RELEASES)
	testing.expect_value(t, owner.cleanup_failed, create_fail != 0)

	late_arm(&owner, &fault, append_fail)
	command := rs.Command{event = {op = .Reserve}}
	decision := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, command, b)
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	appended, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, decision.record, nil, nil, b)
	if !testing.expect_value(t, appended.status.reason, Reason.None) {return}
	testing.expect_value(t, fault.calls, APPEND_RELEASES)
	testing.expect(t, next.revision == 2 && next.digest == appended.digest && b.revision == 2)
	_, summary, read := committed(i32(root), 7)
	testing.expect(t, read.reason == .None && summary.revision == 2 && summary.digest == appended.digest)

	// A later clean operation does not clear it.
	owner.release_probe = {}
	_, inspected := inspect(&owner, token, h.identity, 2, appended.digest)
	testing.expect_value(t, inspected.reason, Reason.None)
	want := Reason.IO if create_fail != 0 || append_fail != 0 else Reason.None
	testing.expect_value(t, close(&owner, token).reason, want)

	owner = {}
	token, status = acquire(&owner, i32(root), meta.device, meta.inode)
	testing.expect_value(t, status.reason, Reason.None)
	testing.expect_value(t, close(&owner, token).reason, Reason.None)
}

@(test)
late_close_failures_keep_the_commit_and_reach_owner_close :: proc(t: ^testing.T) {
	json := LATE_PLAN
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	late_case(t, plan, 0, 0)
	// Call one is the writer, which refuses the write instead.
	for k in 2 ..= CREATE_RELEASES {late_case(t, plan, k, 0)}
	for k in 2 ..= APPEND_RELEASES {late_case(t, plan, 0, k)}
}

// The owner releases its lock and then its root; either failure is IO.
@(test)
owner_close_reports_each_of_its_releases :: proc(t: ^testing.T) {
	path := [18]u8{'.','r','a','v','e','n','/','o','w','c','-','X','X','X','X','X','X',0}
	if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
	defer posix.rmdir(cstring(&path[0]))
	root := posix.open(cstring(&path[0]), {.DIRECTORY})
	if !testing.expect(t, root >= 0) {return}
	defer posix.close(root)
	defer posix.unlinkat(root, "owner.lock", {})
	meta, ok := fd_metadata(i32(root))
	if !testing.expect(t, ok) {return}
	for k in 0 ..= 2 {
		owner: Owner
		token, status := acquire(&owner, i32(root), meta.device, meta.inode)
		if !testing.expect_value(t, status.reason, Reason.None) {return}
		fault: Release_Count
		late_arm(&owner, &fault, k)
		testing.expect_value(t, close(&owner, token).reason, Reason.IO if k != 0 else Reason.None)
		testing.expect_value(t, fault.calls, 2)
		testing.expect(t, owner.lock_fd == -1 && owner.root_fd == -1 && !owner.live)
	}
}
