#+test
package runstore

import fc "../flowcore"
import rs "../runstate"
import "core:sys/posix"
import "core:testing"

@(test)
cleanup_requires_valid_selected_and_rejects_unsafe_pending :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','l','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 selected := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if selected < 0 {testing.expect(t, false); return}
 defer posix.close(selected)
 pending, r := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, r == .None) {return}
 posix.close(posix.FD(pending))
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.Corrupt)
 _, exists := named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 _, staged := stage_initial(i32(selected), h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 owner: Owner
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid, &owner, 1, 7), Reason.Ownership_Lost)
 _, exists = named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.None)
 _, exists = named_metadata(i32(dir), "pending")
 testing.expect(t, !exists)
 testing.expect(t, posix.symlinkat("missing", dir, "pending") == .OK)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.Policy)
 _, exists = named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
}

@(test)
cleanup_preserves_pending_when_selected_name_is_replaced :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','l','s','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "held", {})
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 selected := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, selected >= 0) {return}
 defer posix.close(selected)
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 _, staged := stage_initial(i32(selected), h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 pending, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(pending))
 if !testing.expect(t, posix.renameat(dir, "journal", dir, "held") == .OK) {return}
 if !testing.expect(t, posix.symlinkat("held", dir, "journal") == .OK) {return}
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.Ownership_Lost)
 testing.expect(t, private_named_binding(i32(dir), pending, "pending", .Image, meta.device, meta.uid))
 if !testing.expect(t, posix.unlinkat(dir, "journal", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(dir, "held", dir, "journal") == .OK) {return}
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.None)
 _, exists := named_metadata(i32(dir), "pending")
 testing.expect(t, !exists)
}

@(test)
cleanup_preserves_unsafe_staging_and_selected_journal :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','l','t','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "pending", {})
 defer posix.unlinkat(dir, "alias", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 selected := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, selected >= 0) {return}
 defer posix.close(selected)
 h := rs.Header{identity = {run_id = 8, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 _, staged := stage_initial(i32(selected), h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 pending, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(pending))
 testing.expect(t, posix.linkat(dir, "pending", dir, "alias", {}) == .OK)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.Policy)
 _, exists := named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
 testing.expect(t, posix.unlinkat(dir, "alias", {}) == .OK)
 testing.expect(t, posix.ftruncate(posix.FD(pending), posix.off_t(MAX_IMAGE_BYTES + 1)) == .OK)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.Policy)
 _, exists = named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
 _, _, selected_reason := validate_selected(i32(dir), i32(selected), meta.device, meta.uid, 0, {})
 testing.expect_value(t, selected_reason, Reason.None)
 testing.expect(t, posix.ftruncate(posix.FD(pending), 0) == .OK)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid), Reason.None)
 _, exists = named_metadata(i32(dir), "pending")
 testing.expect(t, !exists)
}

// The pinned pending descriptor is released after the unlink. A failed release
// is IO before anything is staged, and an earlier refusal keeps its reason.
@(test)
cleanup_reports_a_failed_release_of_the_pinned_pending :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','l','r','-','X','X','X','X','X','X',0}
 if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 selected := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, selected >= 0) {return}
 defer posix.close(selected)
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 _, staged := stage_initial(i32(selected), h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 pending, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 posix.close(posix.FD(pending))

 // An owner that does not hold the run is refused first; the release still runs.
 fault: Release_Count
 owner: Owner
 late_arm(&owner, &fault, 1)
 testing.expect_value(t, cleanup_pending(i32(dir), i32(selected), meta.device, meta.uid, &owner, 1, 9), Reason.Ownership_Lost)
 testing.expect_value(t, fault.calls, 1)
 _, exists := named_metadata(i32(dir), "pending")
 testing.expect(t, exists)
}

// A whole append over a stale pending file: the failed release selects nothing
// and leaves the journal alone, and a fresh attempt succeeds.
@(test)
a_failed_stale_pending_release_stops_the_append :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','l','a','-','X','X','X','X','X','X',0}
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
 defer close(&owner, token)
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity}
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect_value(t, created.status.reason, Reason.None) {return}
 dir, opened := open_run_directory(&owner, token, 7)
 if !testing.expect_value(t, opened.reason, Reason.None) {return}
 defer posix.close(posix.FD(dir))
 stale, reason := create_pending(dir, owner.root_device, owner.root_uid)
 if !testing.expect(t, reason == .None) {return}
 posix.close(posix.FD(stale))

 command := rs.Command{event = {op = .Reserve}}
 decision := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, command, b)
 if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
 fault: Release_Count
 late_arm(&owner, &fault, 1)
 refused, next := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, decision.record, nil, nil, b)
 testing.expect(t, refused.status.reason == .IO && next == {} && b.revision == 0)
 _, exists := named_metadata(dir, "pending")
 testing.expect(t, !exists, "the unlink happened before the release")
 _, summary, read := committed(i32(root), 7)
 testing.expect(t, read.reason == .None && summary.revision == 1 && summary.digest == stamp.digest)

 owner.release_probe = {}
 decision = rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, command, b)
 appended, successor := append(&owner, token, stamp, a, binding, {now_ms = 1}, command, decision.record, nil, nil, b)
 testing.expect(t, appended.status.reason == .None && successor.revision == 2 && !owner.cleanup_failed)
}
