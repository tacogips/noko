package runstore

import rs "../runstate"
import fr "../flowrun"
import "core:mem"

// Private replay primitive. The caller supplies a verified immutable binding and
// two unpublished, distinct workspaces. A result reader fills a bounded buffer;
// neither its contents nor a partially replayed workspace confer launch rights.
@(private)
Result_Reader :: #type proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason)

@(private)
replay_image :: proc(data: []u8, expected: rs.Header, plan: ^fr.Plan, checkpoint_revision: u64, checkpoint: Digest, read_result: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace) -> (head: ^rs.Workspace, summary: Summary, reason: Reason) {
 if a == nil || b == nil || a == b {return nil, {}, .Invalid}
 defer if reason != .None {
  mem.zero_explicit(a, size_of(rs.Workspace))
  mem.zero_explicit(b, size_of(rs.Workspace))
 }
 header, info, valid := validate_image_envelope(data, checkpoint_revision, checkpoint)
 if !valid {return nil, {}, .Corrupt}
 if header != expected {return nil, {}, .Identity_Mismatch}
 if !rs.create(a, plan, header) {return nil, {}, .Invalid}
 current, scratch := a, b
 buffer: [fr.MAX_TEXT_BYTES]u8
 defer mem.zero_explicit(raw_data(buffer[:]), len(buffer))
 for rev in u64(2)..=info.revision {
  offset := HEADER_BYTES + int(rev-2)*FRAME_BYTES
  record, decoded := read_record_body(data[offset+14:offset+1056])
  if !decoded {return nil, {}, .Corrupt}
  payload: []u8
  if record.event.op == .Complete && record.event.outcome == .Success {
   key := record.event.key
   _, live := rs.worker_slot(current.header, &current.scheduler, current.active[:current.active_n], key, .Dispatched)
   if !live {return nil, {}, .Corrupt}
   if fr.plan_node_kind(plan, key.ticket.step) == .Agent {
    if record.closed_count != 1 || record.closed[0].ticket != key.ticket || record.closed[0].attempt != key.attempt || record.closed[0].disposition != .Success || record.closed[0].output.size > len(buffer) {return nil, {}, .Corrupt}
    if read_result == nil {return nil, {}, .Missing_Result}
    // Never expose bytes from an earlier result to a subsequent reader.
    mem.zero_explicit(raw_data(buffer[:]), len(buffer))
    n, status := read_result(ctx, key, record.closed[0].output, buffer[:])
    if status != .None {return nil, {}, status}
    if n < 0 || n != int(record.closed[0].output.size) || n > len(buffer) {return nil, {}, .Bad_Result}
    payload = buffer[:n]
   }
  }
  if !rs.apply_record(current, plan, record, payload, scratch) {return nil, {}, .Corrupt}
  current, scratch = scratch, current
 }
 mem.zero_explicit(scratch, size_of(rs.Workspace))
 return current, info, .None
}
