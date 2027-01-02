#+test
package runstore

import "core:sys/posix"
import "core:testing"
import rs "../runstate"
import fc "../flowcore"

// Store level tests of a window image. The two callbacks stand in for the
// runstate window fold. They only keep the revision chain, because the store
// owns the structure, the version and publication, never the semantics.

@(private)
Window_Probe :: struct {
 validated, folded: int,
}

@(private)
window_probe_validate :: proc(ctx: rawptr, current: ^rs.Workspace, record: rs.Record, scratch: ^rs.Workspace) -> Reason {
 probe := cast(^Window_Probe)ctx
 probe.validated += 1
 scratch^ = current^
 scratch.revision = record.revision
 return .None
}

@(private)
window_probe_fold :: proc(ctx: rawptr, a, b: ^rs.Workspace, plan: ^fc.Plan, header: rs.Header, expected: rs.Identity, revision: u64, read: rs.Read_Record, read_ctx: rawptr) -> (^rs.Workspace, bool) {
 probe := cast(^Window_Probe)ctx
 a^ = {}
 a.header, a.revision = header, 1
 for a.revision < revision {
  r, payload, status := read(read_ctx)
  if status != .Next || len(payload) != 0 || r.revision != a.revision+1 {return nil, false}
  a.revision = r.revision
  probe.folded += 1
 }
 _, extra, end := read(read_ctx)
 if end != .End || len(extra) != 0 {return nil, false}
 b.revision = 0
 return a, true
}

// The rename never happens, as after a crash before selection.
@(private)
window_select_none :: proc "contextless" (dir, pinned: i32) -> Reason {return .IO}

// The rename happens and the barrier then fails, as after a crash after selection.
@(private)
window_select_after_rename :: proc "contextless" (dir, pinned: i32) -> Reason {
 posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal")
 return .IO
}

@(private)
window_reserve :: proc(h: rs.Header, revision: u64, first, second: rs.Key) -> rs.Record {
 r := rs.Record{identity = h.identity, expected = revision-1, revision = revision, event = {op = .Reserve}, issued_count = 2}
 r.issued[0], r.issued[1] = first, second
 return r
}

@(test)
window_image_publishes_selects_and_reopens :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, meta, ok := coverage_root(t, &owner, &token, "wnd")
 if !ok {return}
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 32, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity, mode = .Window}
 normal := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None && stamp.revision == 1) {return}
 first, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && first.mode == .Window && first.revision == 1)
 // The ordinary append never writes into a window image.
 plain, plain_stamp := append(&owner, token, stamp, a, binding, {now_ms = 1}, rs.Command{event = {op = .Reserve}}, rs.Record{identity = h.identity, expected = 1, revision = 2}, nil, nil, b)
 testing.expect(t, plain.status.reason == .Invalid && plain_stamp == (Stamp{}) && !owner.poisoned)
 probe := Window_Probe{}
 route := win_route(h, 2, 9, 2)
 saved, s2 := window_append(&owner, token, stamp, a, binding, {op = .Complete, outcome = .Success}, route, window_probe_validate, &probe, b)
 if !testing.expect(t, saved.status.reason == .None && s2.revision == 2 && probe.validated == 1) {return}
 reserve := window_reserve(h, 3, win_key(h, 2, WIN_WORKER, 1, 0, 3), win_key(h, 3, WIN_WORKER, 1, 1, 4))
 saved3, s3 := window_append(&owner, token, s2, b, binding, {op = .Reserve}, reserve, window_probe_validate, &probe, a)
 if !testing.expect(t, saved3.status.reason == .None && s3.revision == 3) {return}
 // A key at or past the pinned count never reaches the journal.
 past := win_dispatch(h, 4, win_key(h, 4, WIN_WORKER, 1, 9, 5))
 denied, denied_stamp := window_append(&owner, token, s3, a, binding, {op = .Dispatch}, past, window_probe_validate, &probe, b)
 testing.expect(t, denied.status.reason == .Invalid && denied_stamp == (Stamp{}) && !owner.poisoned)
 last := win_dispatch(h, 4, win_key(h, 4, WIN_WORKER, 1, 8, 5))
 saved4, s4 := window_append(&owner, token, s3, a, binding, {op = .Dispatch}, last, window_probe_validate, &probe, b)
 if !testing.expect(t, saved4.status.reason == .None && s4.revision == 4) {return}
 // Fences of the ordinary path still apply.
 refused, _ := window_append(&owner, token, s4, b, binding, {op = .Recover}, rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Recover}}, window_probe_validate, &probe, a)
 testing.expect(t, refused.status.reason == .Invalid)
 refused, _ = window_append(&owner, token, s4, b, binding, {op = .Poll}, rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Poll}}, nil, nil, a)
 testing.expect(t, refused.status.reason == .Invalid)
 // Selected summary and the grant-free committed read report the version.
 summary, selected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, selected.reason == .None && summary.mode == .Window && summary.revision == 4 && summary.digest == s4.digest)
 _, read_summary, read_status := committed(i32(root), 7)
 testing.expect(t, read_status.reason == .None && read_summary == summary)
 testing.expect(t, close(&owner, token).reason == .None)
 owner = {}
 token2, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None && token2 != 0) {return}
 defer close(&owner, token2)
 // Each entry refuses a mismatched mode before it exposes any workspace.
 _, _, status := rebuild(&owner, token2, h, normal, 0, {}, nil, nil, a, b)
 testing.expect_value(t, status.reason, Reason.Identity_Mismatch)
 _, _, status = window_rebuild(&owner, token2, h, normal, 0, {}, nil, nil, a, b, window_probe_fold, &probe)
 testing.expect_value(t, status.reason, Reason.Invalid)
 _, _, status = window_rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b, nil, nil)
 testing.expect_value(t, status.reason, Reason.Invalid)
 _, _, status = rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b)
 testing.expect_value(t, status.reason, Reason.Invalid)
 _, replay_status := committed_replay_status(root, h, plan, summary, a, b, nil, nil)
 testing.expect_value(t, replay_status, Reason.Unsupported)
 // The reopened head is exactly the selected prefix.
 probe.folded = 0
 head, reopened, head_status := window_rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b, window_probe_fold, &probe)
 if !testing.expect(t, head_status.reason == .None && head != nil && head.revision == 4 && probe.folded == 3 && reopened.digest == s4.digest) {return}
 testing.expect(t, owner.recovery_required && owner.workspace == head)
 scratch := b if head == a else a
 // The ordinary recovery refuses a window binding and never touches the fence.
 legacy, _ := recover(&owner, token2, reopened, head, binding, {now_ms = 2}, scratch)
 testing.expect(t, legacy.status.reason == .Invalid && owner.recovery_required)
 // Nothing to replace releases the fence without a write.
 idle, idle_stamp := window_recover_idle(&owner, token2, reopened, head, binding)
 testing.expect(t, idle.status.reason == .None && idle.outcome == .Idle && idle_stamp == reopened && !owner.recovery_required)
 // Only recovery or a terminal stop/poll record may replace attempts.
 owner.recovery_required = true
 bad_op, bad_stamp := window_recover(&owner, token2, reopened, head, binding, rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Reserve}}, window_probe_validate, &probe, scratch)
 testing.expect(t, bad_op.status.reason == .Invalid && bad_stamp == (Stamp{}) && owner.recovery_required)
 bad_stop, _ := window_recover(&owner, token2, reopened, head, binding, rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Stop}}, window_probe_validate, &probe, scratch)
 testing.expect(t, bad_stop.status.reason == .Invalid && owner.recovery_required)
 // A replacement record commits through the same publication and then releases it.
 replace := rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Recover}}
 recovered, recovered_stamp := window_recover(&owner, token2, reopened, head, binding, replace, window_probe_validate, &probe, scratch)
 testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Committed && recovered_stamp.revision == 5 && !owner.recovery_required)
 final, finalized := inspect(&owner, token2, h.identity, 0, {})
 testing.expect(t, finalized.reason == .None && final.mode == .Window && final.revision == 5)
}

// Reads the replay entry of the grant-free export for a window image and
// reports the reason only.
@(private)
committed_replay_status :: proc(root: posix.FD, h: rs.Header, plan: ^fc.Plan, summary: Summary, a, b: ^rs.Workspace, window: Window_Replay, window_ctx: rawptr) -> (^rs.Workspace, Reason) {
 head, _, status := committed_replay(i32(root), h, plan, summary.revision, summary.digest, nil, nil, a, b, nil, nil, window, window_ctx)
 return head, status.reason
}

@(test)
window_image_crash_cuts_resolve_and_reopen :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, meta, ok := coverage_root(t, &owner, &token, "wcs")
 if !ok {return}
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 32, deadline_ms = 100}
 binding := Binding{plan = plan, identity = h.identity, mode = .Window}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, binding, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 probe := Window_Probe{}
 route := win_route(h, 2, 254, 2)
 event := rs.Command{event = {op = .Complete, outcome = .Success}}
 // Cut before the rename. Nothing is selected and the previous head reopens.
 failed, _ := append_internal(&owner, token, stamp, a, binding, {}, event, route, nil, nil, b, false, nil, nil, window_select_none, window_probe_validate, &probe)
 testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 2 && owner.poisoned)
 testing.expect(t, close(&owner, token).reason == .None)
 owner = {}
 token2, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None && token2 != 0) {return}
 outcome, resolved := resolve(&owner, token2, h.identity, 1, stamp.digest, 2, failed.digest)
 testing.expect(t, resolved.reason == .None && outcome == .Not_Selected)
 head, reopened, status := window_rebuild(&owner, token2, h, binding, 0, {}, nil, nil, a, b, window_probe_fold, &probe)
 if !testing.expect(t, status.reason == .None && head != nil && head.revision == 1 && reopened.digest == stamp.digest) {return}
 scratch := b if head == a else a
 idle, _ := window_recover_idle(&owner, token2, reopened, head, binding)
 testing.expect(t, idle.status.reason == .None && idle.outcome == .Idle)
 // Cut after the rename and before acknowledgement. The record is selected.
 again, _ := append_internal(&owner, token2, reopened, head, binding, {}, event, route, nil, nil, scratch, false, nil, nil, window_select_after_rename, window_probe_validate, &probe)
 testing.expect(t, again.status.reason == .Unknown_Commit && again.revision == 2 && owner.poisoned)
 testing.expect(t, close(&owner, token2).reason == .None)
 owner = {}
 token3, acquired3 := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, acquired3.reason == .None && token3 != 0) {return}
 defer close(&owner, token3)
 outcome, resolved = resolve(&owner, token3, h.identity, 1, stamp.digest, 2, again.digest)
 testing.expect(t, resolved.reason == .None && outcome == .Selected)
 probe.folded = 0
 head, reopened, status = window_rebuild(&owner, token3, h, binding, 0, {}, nil, nil, a, b, window_probe_fold, &probe)
 testing.expect(t, status.reason == .None && head != nil && head.revision == 2 && probe.folded == 1 && reopened.digest == again.digest)
 summary, inspected := inspect(&owner, token3, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && summary.mode == .Window && summary.revision == 2)
}

@(test)
window_binding_must_match_the_selected_version :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "wmx")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 32, deadline_ms = 100}
 normal := Binding{plan = plan, identity = h.identity}
 window := Binding{plan = plan, identity = h.identity, mode = .Window}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 created, stamp := create(&owner, token, h, normal, a)
 if !testing.expect(t, created.status.reason == .None) {return}
 first, inspected := inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, inspected.reason == .None && first.mode == .Normal)
 // A window binding never writes into a normal image.
 probe := Window_Probe{}
 route := win_route(h, 2, 2, 2)
 denied, denied_stamp := window_append(&owner, token, stamp, a, window, {op = .Complete, outcome = .Success}, route, window_probe_validate, &probe, b)
 testing.expect(t, denied.status.reason == .Identity_Mismatch && denied_stamp == (Stamp{}) && probe.validated == 0 && !owner.poisoned)
 // Nor does a normal image reopen through a window fold.
 _, _, status := window_rebuild(&owner, token, h, window, 0, {}, nil, nil, a, b, window_probe_fold, &probe)
 testing.expect_value(t, status.reason, Reason.Identity_Mismatch)
 head, _, status2 := rebuild(&owner, token, h, normal, 0, {}, nil, nil, a, b)
 testing.expect(t, status2.reason == .None && head != nil && head.revision == 1)
}
