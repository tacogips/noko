package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"

// Validate a proposed transition twice: first against the host's exact input,
// then through the same record replay used during recovery. The caller must
// separately verify ownership, selected head, binding and durable result staging.
// Scratch is unpublished and cleared on failure.
@(private)
validate_candidate :: proc(current: ^rs.Workspace, plan: ^fc.Plan, sample: rs.Sample, command: rs.Command, record: rs.Record, scratch: ^rs.Workspace) -> (ok: bool) {
 if current == nil || scratch == nil || current == scratch || plan == nil {return false}
 defer if !ok {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 return validate_candidate_inner(current, plan, sample, command, record, scratch)
}

@(private)
validate_candidate_inner :: proc(current: ^rs.Workspace, plan: ^fc.Plan, sample: rs.Sample, command: rs.Command, record: rs.Record, scratch: ^rs.Workspace) -> (ok: bool) {
 decision := rs.prepare(current, plan, record.identity, record.expected, sample, command, scratch)
 if decision.status != .Prepared || decision.record != record {return false}
 payload: []u8
 _, needed, shaped := rs.record_payload(plan, current.header, record)
 if !shaped {return false}
 if needed || record.event.op == .Complete && record.event.outcome == .Success {
  key := record.event.key
  _, live := rs.worker_slot(current.header, &current.scheduler, current.active[:current.active_n], key, .Dispatched)
  if !live {return false}
  if needed {payload = command.payload}
 }
 return rs.apply_record(current, plan, record, payload, scratch)
}
