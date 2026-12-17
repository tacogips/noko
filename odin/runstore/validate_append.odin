package runstore

import rs "../runstate"
import fr "../flowrun"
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
 payload: []u8
 buffer: [fr.MAX_TEXT_BYTES]u8
 defer mem.zero_explicit(raw_data(buffer[:]), len(buffer))
 if record.event.op == .Complete && record.event.outcome == .Success {
  key := record.event.key
  _, live := rs.worker_slot(current.header, &current.scheduler, current.active[:current.active_n], key, .Dispatched)
  if !live {return .Invalid}
  if fr.plan_node_kind(binding.plan, key.ticket.step) == .Agent {
   if record.closed_count != 1 || record.closed[0].ticket != key.ticket || record.closed[0].attempt != key.attempt || record.closed[0].disposition != .Success || record.closed[0].output.size > len(buffer) {return .Invalid}
   if reader == nil {return .Missing_Result}
   n, status := reader(ctx, key, record.closed[0].output, buffer[:])
   if status != .None {return status}
   if n < 0 || n > len(buffer) || n != int(record.closed[0].output.size) || n != len(command.payload) {return .Bad_Result}
   for i in 0..<n {if buffer[i] != command.payload[i] {return .Bad_Result}}
   payload = buffer[:n]
  }
 }
 if !rs.apply_record(current, binding.plan, record, payload, scratch) {return .Invalid}
 return .None
}
