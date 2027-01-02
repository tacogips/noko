package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"

// Validate the host's decision against the committed workspace. For agent
// success, read back the protected result and compare it to the exact bytes
// supplied for the decision before applying the canonical record again.
// This helper does not authorize filesystem publication.
@(private)
validate_append_transition :: proc(current: ^rs.Workspace, binding: Binding, sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace) -> (reason: Reason) {
 if current == nil || scratch == nil || current == scratch {return .Invalid}
 defer if reason != .None {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if binding.plan == nil || binding.identity != current.header.identity {return .Invalid}
 if record.identity != binding.identity {return .Identity_Mismatch}
 if record.expected != current.revision {return .Stale}
 if current.terminal.cause != .None {return .Frozen}
 if current.revision >= rs.MAX_REVISION {return .Limit}
 decision := rs.prepare(current, binding.plan, binding.identity, current.revision, sample, command, scratch)
 if decision.status != .Prepared || decision.record != record {return .Invalid}
 ref, needed, shaped := rs.record_payload(binding.plan, current.header, record)
 if !shaped {return .Invalid}
 if needed || record.event.op == .Complete && record.event.outcome == .Success {
  _, live := rs.worker_slot(current.header, &current.scheduler, current.active[:current.active_n], record.event.key, .Dispatched)
  if !live {return .Invalid}
 }
 // Only a record that needs its payload reserves and wipes a result buffer.
 if needed {return apply_read_back(current, binding.plan, record, ref, command.payload, reader, ctx, scratch)}
 if !rs.apply_record(current, binding.plan, record, nil, scratch) {return .Invalid}
 return .None
}

// Bytes of result buffers wiped by this thread, for the cost test.
when ODIN_TEST {
 @(private, thread_local)
 result_bytes_wiped: int
}

// Read the protected result back, compare it with the decision bytes and apply
// the record once. The whole buffer the reader saw is wiped on every return.
@(private)
apply_read_back :: #force_no_inline proc(current: ^rs.Workspace, plan: ^fc.Plan, record: rs.Record, ref: rs.Ref, expected: []u8, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace) -> Reason {
 buffer: [fc.MAX_RESULT_BYTES]u8
 defer {
  mem.zero_explicit(raw_data(buffer[:]), len(buffer))
  when ODIN_TEST {result_bytes_wiped += len(buffer)}
 }
 if ref.size > len(buffer) {return .Invalid}
 if reader == nil {return .Missing_Result}
 n, status := reader(ctx, record.event.key, ref, buffer[:])
 if status != .None {return status}
 if n < 0 || n > len(buffer) || n != int(ref.size) || n != len(expected) {return .Bad_Result}
 for i in 0..<n {if buffer[i] != expected[i] {return .Bad_Result}}
 if !rs.apply_record(current, plan, record, buffer[:n], scratch) {return .Invalid}
 return .None
}
