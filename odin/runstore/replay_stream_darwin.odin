package runstore

import rs "../runstate"
import fr "../flowrun"
import "core:mem"

// Streaming replay context for rs.rebuild. The reader verifies each frame's
// chain envelope as it is supplied and records the precise failure reason;
// rs.rebuild owns the create/apply fold and its all-or-nothing publication.
@(private)
Replay_Stream_Ctx :: struct {
	fd: i32,
	size: u64,
	transfer: Transfer,
	plan: ^fr.Plan,
	header: rs.Header,
	final_revision: u64,
	next_rev: u64,
	prior: Digest,
	reader: Result_Reader,
	rctx: rawptr,
	cancel: Cancel_Check,
	cancel_ctx: rawptr,
	reason: Reason,
	buffer: [fr.MAX_TEXT_BYTES]u8,
}

@(private)
replay_stream_read :: proc(ctx: rawptr) -> (record: rs.Record, payload: []u8, status: rs.Read_Status) {
	c := cast(^Replay_Stream_Ctx)ctx
	if c.reason != .None {return {}, nil, .Failed}
	if c.cancel != nil && c.cancel(c.cancel_ctx) {c.reason = .Cancelled; return {}, nil, .Failed}
	if c.next_rev > c.final_revision {return {}, nil, .End}
	frame: [FRAME_BYTES]u8
	offset := u64(HEADER_BYTES)+(c.next_rev-2)*FRAME_BYTES
	if _, r := transfer_all_checked(c.fd, frame[:], offset, false, c.transfer); r != .None {c.reason = r; return {}, nil, .Failed}
	next, good := verify_frame_envelope(frame[:], c.prior)
	if !good {c.reason = .Corrupt; return {}, nil, .Failed}
	rec, decoded := read_record_body(frame[14:1056])
	if !decoded || rec.identity != c.header.identity || rec.expected != c.next_rev-1 || rec.revision != c.next_rev || !canonical_record_slots(rec, c.header, c.next_rev) {c.reason = .Corrupt; return {}, nil, .Failed}
	c.prior = next
	c.next_rev += 1
	if rec.event.op == .Complete && rec.event.outcome == .Success && fr.plan_node_kind(c.plan, rec.event.key.ticket.step) == .Agent {
		if rec.closed_count != 1 || rec.closed[0].ticket != rec.event.key.ticket || rec.closed[0].attempt != rec.event.key.attempt || rec.closed[0].disposition != .Success || rec.closed[0].output.size > len(c.buffer) {c.reason = .Corrupt; return {}, nil, .Failed}
		if c.reader == nil {c.reason = .Missing_Result; return {}, nil, .Failed}
		mem.zero_explicit(raw_data(c.buffer[:]), len(c.buffer))
		n, rstatus := c.reader(c.rctx, rec.event.key, rec.closed[0].output, c.buffer[:])
		if rstatus != .None {c.reason = rstatus; return {}, nil, .Failed}
		if n < 0 || n != int(rec.closed[0].output.size) || n > len(c.buffer) {c.reason = .Bad_Result; return {}, nil, .Failed}
		payload = c.buffer[:n]
		if !fr.text_valid(payload) || hash_bytes(payload) != rec.closed[0].output.hash {c.reason = .Bad_Result; return {}, nil, .Failed}
	}
	return rec, payload, .Next
}

// Replay the pinned image with bounded memory. The caller must verify the
// descriptor, its name and its size before and after this operation.
@(private)
replay_stream :: proc(fd: i32, size: u64, expected: rs.Header, plan: ^fr.Plan, checkpoint_revision: u64, checkpoint: Digest, transfer: Transfer, read_result: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, seed: ^rs.Seed = nil) -> (head: ^rs.Workspace, summary: Summary, reason: Reason) {
 if a == nil || b == nil || a == b {return nil, {}, .Invalid}
 defer if reason != .None {
  mem.zero_explicit(a, size_of(rs.Workspace))
  mem.zero_explicit(b, size_of(rs.Workspace))
 }
 header, info, validation := validate_stream_prefixes_checked(fd, size, checkpoint_revision, checkpoint, 0, nil, 0, nil, transfer, cancel, cancel_ctx)
 if validation != .None {return nil, {}, validation}
 if header != expected {return nil, {}, .Identity_Mismatch}
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return nil, {}, r}
 reread, ok := decode_header(hbytes[:])
 if !ok || reread != header {return nil, {}, .Corrupt}
 prior: Digest
 copy(prior[:], hbytes[112:])
 stream := Replay_Stream_Ctx{
	fd = fd, size = size, transfer = transfer, plan = plan, header = header,
	final_revision = info.revision, next_rev = 2, prior = prior,
	reader = read_result, rctx = ctx, cancel = cancel, cancel_ctx = cancel_ctx,
 }
 defer mem.zero_explicit(raw_data(stream.buffer[:]), len(stream.buffer))
 candidate: ^rs.Workspace
 replay_ok: bool
 if seed == nil {
  candidate, replay_ok = rs.rebuild(a, b, plan, header, expected.identity, info.revision, replay_stream_read, &stream)
 } else {
  candidate, replay_ok = rs.rebuild_derived(a, b, plan, header, seed^, expected.identity, info.revision, replay_stream_read, &stream)
 }
 if !replay_ok {
  if stream.reason != .None {return nil, {}, stream.reason}
  return nil, {}, .Corrupt
 }
 if cancel != nil && cancel(cancel_ctx) {return nil, {}, .Cancelled}
 if stream.prior != info.digest {return nil, {}, .Corrupt}
 // Recheck the seal after callbacks and replay before exposing the head.
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return nil, {}, r}
 revision, digest, good := decode_seal(seal[:], size)
 if !good || revision != info.revision || digest != stream.prior {return nil, {}, .Corrupt}
 other := b if candidate == a else a
 mem.zero_explicit(other, size_of(rs.Workspace))
 return candidate, info, .None
}
