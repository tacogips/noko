#+test
package runstore

import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(test)
candidate_requires_exact_prepared_and_replayable_record :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 testing.expect(t, rs.create(a, plan, h))
 command := rs.Command{event = {op = .Reserve}}
 decision := rs.prepare(a, plan, h.identity, 1, {}, command, b)
 testing.expect_value(t, decision.status, rs.Status.Prepared)
 testing.expect(t, validate_candidate(a, plan, {}, command, decision.record, b))
 testing.expect(t, b.revision == 2 && a.revision == 1)
 bad := decision.record
 bad.now_ms = 9
 testing.expect(t, !validate_candidate(a, plan, {}, command, bad, b))
 testing.expect(t, b.revision == 0 && b.header.identity.run_id == 0 && a.revision == 1)
 testing.expect(t, !validate_candidate(a, plan, {}, command, decision.record, a))
 testing.expect(t, a.revision == 1)
}

// A candidate is bound to both the host inputs and every recorded field.
@(test)
candidate_rejects_changed_inputs_and_record_fields :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 current, scratch := new(rs.Workspace), new(rs.Workspace)
 defer free(current); defer free(scratch)
 testing.expect(t, rs.create(current, plan, h))
 command := rs.Command{event = {op = .Reserve}}
 decision := rs.prepare(current, plan, h.identity, 1, {}, command, scratch)
 testing.expect_value(t, decision.status, rs.Status.Prepared)
 for mode in 0..<6 {
  record := decision.record
  sample: rs.Sample
  input := command
  switch mode {
  case 0: record.identity.run_id += 1
  case 1: record.expected += 1
  case 2: record.revision += 1
  case 3: record.issued_count = 0
  case 4: sample.now_ms = 1
  case 5: input.event.op = .Poll
  }
  testing.expect(t, rs.create(scratch, plan, h))
  testing.expect(t, !validate_candidate(current, plan, sample, input, record, scratch))
  testing.expect(t, scratch.revision == 0 && scratch.header.identity.run_id == 0 && scratch.active_n == 0)
  testing.expect(t, current.revision == 1 && current.header.identity == h.identity && current.active_n == 0)
 }
 testing.expect(t, validate_candidate(current, plan, {}, command, decision.record, scratch))
 testing.expect(t, scratch.revision == 2 && scratch.active_n == 1 && current.revision == 1)
}

// Invalid pointers must never publish a candidate or damage the current head.
@(test)
candidate_rejects_missing_dependencies_without_mutation :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 current, scratch := new(rs.Workspace), new(rs.Workspace)
 defer free(current); defer free(scratch)
 testing.expect(t, rs.create(current, plan, h))
 command := rs.Command{event = {op = .Reserve}}
 decision := rs.prepare(current, plan, h.identity, 1, {}, command, scratch)
 testing.expect_value(t, decision.status, rs.Status.Prepared)
 testing.expect(t, !validate_candidate(nil, plan, {}, command, decision.record, scratch))
 testing.expect(t, !validate_candidate(current, nil, {}, command, decision.record, scratch))
 testing.expect(t, !validate_candidate(current, plan, {}, command, decision.record, nil))
 testing.expect(t, !validate_candidate(current, plan, {}, command, decision.record, current))
 testing.expect(t, current.revision == 1 && current.header.identity == h.identity && current.active_n == 0)
 testing.expect(t, validate_candidate(current, plan, {}, command, decision.record, scratch))
 testing.expect(t, scratch.revision == 2 && scratch.active_n == 1)
}
