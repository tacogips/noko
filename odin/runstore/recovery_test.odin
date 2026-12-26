#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:testing"

@(test)
rebuild_early_failure_clears_unpublished_buffers :: proc(t: ^testing.T) {
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 a.revision = 7
 b.revision = 9
 owner := Owner{workspace = a}
 head, stamp, status := rebuild(&owner, 0, {}, {}, 0, {}, nil, nil, a, b)
 testing.expect(t, status.reason != .None && head == nil && stamp == (Stamp{}))
 testing.expect(t, a.revision == 7 && b.revision == 0 && owner.workspace == a)
 b.revision = 9
 head, stamp, status = rebuild(nil, 0, {}, {}, 0, {}, nil, nil, b, b)
 testing.expect(t, status.reason != .None && head == nil && stamp == (Stamp{}) && b.revision == 0)
 // Both independent provisional buffers must be wiped, including sensitive
 // state outside the revision field, even when no owner was supplied.
 a.revision = 7; a.header.identity.run_id = 123; a.active_n = 1
 b.revision = 9; b.header.identity.run_id = 456; b.active_n = 1
 head, stamp, status = rebuild(nil, 0, {}, {}, 0, {}, nil, nil, a, b)
 testing.expect(t, status.reason != .None && head == nil && stamp == (Stamp{}))
 testing.expect(t, a.revision == 0 && a.header.identity.run_id == 0 && a.active_n == 0)
 testing.expect(t, b.revision == 0 && b.header.identity.run_id == 0 && b.active_n == 0)
}

@(test)
recovery_early_failure_clears_only_distinct_scratch :: proc(t: ^testing.T) {
 current, scratch := new(rs.Workspace), new(rs.Workspace)
 defer free(current); defer free(scratch)
 current.revision = 7
 scratch.revision = 99
 scratch.header.identity.run_id = 123
 scratch.active_n = 1
 result, stamp := recover(nil, 0, {}, current, {}, {}, scratch)
 testing.expect(t, result.status.reason != .None && stamp.cursor == 0)
 testing.expect(t, scratch.revision == 0 && scratch.header.identity.run_id == 0 && scratch.active_n == 0 && current.revision == 7)
 result, _ = recover(nil, 0, {}, current, {}, {}, current)
 testing.expect(t, result.status.reason != .None && current.revision == 7)
 owner := Owner{workspace = scratch}
 scratch.revision = 42
 result, _ = recover(&owner, 0, {}, current, {}, {}, scratch)
 testing.expect(t, result.status.reason != .None && scratch.revision == 42 && current.revision == 7)
 scratch.revision = 99
 result, stamp = recover(nil, 0, {}, nil, {}, {}, scratch)
 testing.expect(t, result.status.reason != .None && stamp == (Stamp{}) && scratch.revision == 0)
}

@(test)
recovery_proposal_fences_reserved_and_dispatched_work :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 2, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 if !testing.expect(t, rs.create(a, plan, h)) {return}
 binding := Binding{plan = plan, identity = h.identity}
 b.revision = 99
 wrong := binding
 wrong.identity.run_id += 1
 _, bad_reason := prepare_recovery(a, wrong, {now_ms = 1}, b)
 testing.expect(t, bad_reason == .Identity_Mismatch && b.revision == 0 && a.revision == 1)
 b.revision = 99
 bad_reason = validate_append_transition(a, wrong, {now_ms = 1}, {}, {}, nil, nil, b)
 testing.expect(t, bad_reason == .Invalid && b.revision == 0 && a.revision == 1)
 d, reason := prepare_recovery(a, binding, {now_ms = 1}, b)
 testing.expect(t, reason == .None && d.status == .Idle && b.revision == 0)
 reserved := rs.prepare(a, plan, h.identity, a.revision, {now_ms = 1}, {event = {op = .Reserve}}, b)
 if !testing.expect(t, reserved.status == .Prepared) {return}
 a, b = b, a
 old := a.active[0].key
 d, reason = prepare_recovery(a, binding, {now_ms = 2}, b)
 testing.expect(t, reason == .None && d.status == .Prepared && b.active[0].key.attempt > old.attempt && a.active[0].key == old)
 dispatch := rs.prepare(a, plan, h.identity, a.revision, {now_ms = 2}, {event = {op = .Dispatch, key = old}}, b)
 if !testing.expect(t, dispatch.status == .Prepared) {return}
 a, b = b, a
 d, reason = prepare_recovery(a, binding, {now_ms = 3}, b)
 testing.expect(t, reason == .None && d.status == .Prepared && b.terminal.cause == .Ambiguous && a.terminal.cause == .None)
}

@(test)
recovery_rejects_terminal_head_and_wipes_scratch :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 2, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 if !testing.expect(t, rs.create(a, plan, h)) {return}
 stopped := rs.prepare(a, plan, h.identity, a.revision, {now_ms = 1}, {event = {op = .Stop, reason = .Cancel}}, b)
 if !testing.expect(t, stopped.status == .Prepared) {return}
 a, b = b, a
 revision, cause := a.revision, a.terminal.cause
 d, reason := prepare_recovery(a, {plan = plan, identity = h.identity}, {now_ms = 2}, b)
 testing.expect(t, reason == .Frozen && d.status != .Prepared)
 testing.expect(t, a.revision == revision && a.terminal.cause == cause)
 testing.expect(t, b.revision == 0 && b.header.identity.run_id == 0 && b.active_n == 0)
}
