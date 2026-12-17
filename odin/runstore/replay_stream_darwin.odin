package runstore

import rs "../runstate"
import fr "../flowrun"
import "core:mem"

// Replay the pinned image with bounded memory. The caller must verify the
// descriptor, its name and its size before and after this operation.
@(private)
replay_stream :: proc(fd: i32, size: u64, expected: rs.Header, plan: ^fr.Plan, checkpoint_revision: u64, checkpoint: Digest, transfer: Transfer, read_result: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (head: ^rs.Workspace, summary: Summary, reason: Reason) {
 if a == nil || b == nil || a == b {return nil, {}, .Invalid}
 defer if reason != .None {
  mem.zero_explicit(a, size_of(rs.Workspace))
  mem.zero_explicit(b, size_of(rs.Workspace))
 }
 header, info, validation := validate_stream_prefixes_checked(fd, size, checkpoint_revision, checkpoint, 0, nil, 0, nil, transfer, cancel, cancel_ctx)
 if validation != .None {return nil, {}, validation}
 if header != expected {return nil, {}, .Identity_Mismatch}
 if !rs.create(a, plan, header) {return nil, {}, .Invalid}
 current, scratch := a, b
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return nil, {}, r}
 reread, ok := decode_header(hbytes[:])
 if !ok || reread != header {return nil, {}, .Corrupt}
 prior: Digest
 copy(prior[:], hbytes[112:])
 frame: [FRAME_BYTES]u8
 buffer: [fr.MAX_TEXT_BYTES]u8
 defer mem.zero_explicit(raw_data(buffer[:]), len(buffer))
 for rev in u64(2)..=info.revision {
  if cancel != nil && cancel(cancel_ctx) {return nil, {}, .Cancelled}
  offset := u64(HEADER_BYTES)+(rev-2)*FRAME_BYTES
  if _, r := transfer_all_checked(fd, frame[:], offset, false, transfer); r != .None {return nil, {}, r}
  next, good := verify_frame_envelope(frame[:], prior)
  if !good {return nil, {}, .Corrupt}
  record, decoded := read_record_body(frame[14:1056])
  if !decoded || record.identity != header.identity || record.expected != rev-1 || record.revision != rev || !canonical_record_slots(record) {return nil, {}, .Corrupt}
  payload: []u8
  if record.event.op == .Complete && record.event.outcome == .Success {
   key := record.event.key
   _, live := rs.worker_slot(current.header, &current.scheduler, current.active[:current.active_n], key, .Dispatched)
   if !live {return nil, {}, .Corrupt}
   if fr.plan_node_kind(plan, key.ticket.step) == .Agent {
    if record.closed_count != 1 || record.closed[0].ticket != key.ticket || record.closed[0].attempt != key.attempt || record.closed[0].disposition != .Success || record.closed[0].output.size > len(buffer) {return nil, {}, .Corrupt}
    if read_result == nil {return nil, {}, .Missing_Result}
    mem.zero_explicit(raw_data(buffer[:]), len(buffer))
    n, status := read_result(ctx, key, record.closed[0].output, buffer[:])
    if status != .None {return nil, {}, status}
    if n < 0 || n != int(record.closed[0].output.size) || n > len(buffer) {return nil, {}, .Bad_Result}
    payload = buffer[:n]
   }
  }
  if !rs.apply_record(current, plan, record, payload, scratch) {return nil, {}, .Corrupt}
  prior = next
  current, scratch = scratch, current
 }
 if cancel != nil && cancel(cancel_ctx) {return nil, {}, .Cancelled}
 if prior != info.digest {return nil, {}, .Corrupt}
 // Recheck the seal after callbacks and replay before exposing the head.
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return nil, {}, r}
 revision, digest, good := decode_seal(seal[:], size)
 if !good || revision != info.revision || digest != prior {return nil, {}, .Corrupt}
 mem.zero_explicit(scratch, size_of(rs.Workspace))
 return current, info, .None
}
