#+test
package runstore

import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(test)
append_early_rejection_wipes_only_distinct_scratch :: proc(t: ^testing.T) {
 current, scratch := new(rs.Workspace), new(rs.Workspace)
 defer free(current); defer free(scratch)
 current.revision = 7
 scratch.revision = 9
 result, successor := append(nil, 0, {}, current, {}, {}, rs.Command{event = {op = .Recover}}, {}, nil, nil, scratch)
 testing.expect(t, result.status.reason == .Invalid && successor == (Stamp{}) && scratch.revision == 0 && current.revision == 7)
 scratch.revision = 9
 result, successor = append(nil, 0, {}, current, {}, {}, {}, {}, nil, nil, scratch)
 testing.expect(t, result.status.reason != .None && successor == (Stamp{}) && scratch.revision == 0 && current.revision == 7)
 result, successor = append(nil, 0, {}, current, {}, {}, {}, {}, nil, nil, current)
 testing.expect(t, result.status.reason != .None && successor == (Stamp{}) && current.revision == 7)
 owner := Owner{workspace = scratch}
 scratch.revision = 9
 result, successor = append(&owner, 0, {}, current, {}, {}, {}, {}, nil, nil, scratch)
 testing.expect(t, result.status.reason != .None && successor == (Stamp{}) && scratch.revision == 9 && current.revision == 7)
}

// The protected result must match the decision bytes before publication.
@(test)
append_transition_rejects_unavailable_and_changed_agent_results :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left"],"concurrency":1}}}]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 8, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 if !testing.expect(t, rs.create(a, plan, h)) {return}
 current, scratch := a, b
 spare := new(rs.Workspace)
 defer free(spare)
 inline := Binding{plan = plan, identity = h.identity}
 for i in 0..<5 {
  cmd := rs.Command{event = {op = .Reserve}}
  if i % 3 != 0 {
   cmd.key = current.active[0].key
   if i % 3 == 1 {cmd.op = .Dispatch} else {cmd.op, cmd.outcome = .Complete, .Success}
  }
  d := rs.prepare(current, plan, h.identity, current.revision, {}, cmd, scratch)
  if !testing.expect(t, d.status == .Prepared) {return}
  // Reserve, Dispatch and the literal's completion need no payload: no result
  // buffer is reserved or wiped.
  result_bytes_wiped = 0
  testing.expect_value(t, validate_append_transition(current, inline, {}, cmd, d.record, nil, nil, spare), Reason.None)
  testing.expect_value(t, result_bytes_wiped, 0)
  current, scratch = scratch, current
 }
 cmd := rs.Command{event = {op = .Complete, key = current.active[0].key, outcome = .Success}, payload = transmute([]u8)string("yes")}
 d := rs.prepare(current, plan, h.identity, current.revision, {}, cmd, scratch)
 if !testing.expect(t, d.status == .Prepared) {return}
 binding := Binding{plan = plan, identity = h.identity}
 before := current.revision
 for mode in 0..=4 {
  fixture := Replay_Result_Fixture{mode = mode}
  result_bytes_wiped = 0
  reason := validate_append_transition(current, binding, {}, cmd, d.record, replay_result_fixture, &fixture, scratch)
  want := Reason.Bad_Result
  if mode == 0 {want = .None}
  if mode == 1 {want = .Missing_Result}
  testing.expect_value(t, reason, want)
  testing.expect_value(t, result_bytes_wiped, fc.MAX_RESULT_BYTES)
  testing.expect_value(t, fixture.calls, 1)
  testing.expect(t, current.revision == before)
  if mode == 0 {testing.expect(t, scratch.revision == before + 1)} else {testing.expect(t, scratch.revision == 0 && scratch.header.identity.run_id == 0)}
 }
 reason := validate_append_transition(current, binding, {}, cmd, d.record, nil, nil, scratch)
 testing.expect(t, reason == .Missing_Result && scratch.revision == 0 && current.revision == before)

 // A reader that fills part of the buffer and then fails: all of it is wiped.
 partial :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
  (^int)(ctx)^ = len(dst)
  copy(dst, "ye")
  return 2, .IO
 }
 exposed := 0
 result_bytes_wiped = 0
 reason = validate_append_transition(current, binding, {}, cmd, d.record, partial, &exposed, scratch)
 testing.expect(t, reason == .IO && scratch.revision == 0 && current.revision == before)
 testing.expect(t, exposed == fc.MAX_RESULT_BYTES && result_bytes_wiped == exposed)
}
