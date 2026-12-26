package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"

// Private replay primitive. The caller supplies a verified immutable binding and
// two unpublished, distinct workspaces. A result reader fills a bounded buffer;
// neither its contents nor a partially replayed workspace confer launch rights.
Result_Reader :: #type proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason)

// Bytes of the replay buffer cleared before reads and at the end, for the cost
// test.
when ODIN_TEST {
 @(private, thread_local)
 replay_bytes_cleared: int
 @(private, thread_local)
 replay_bytes_final: int
}

// The part of the reused buffer that one reader sees: exactly the reference's
// size, which the caller bounded, zeroed so nothing of an earlier result shows.
@(private)
replay_exposed :: proc(buffer: []u8, size: int) -> []u8 {
	dst := buffer[:size]
	mem.zero_explicit(raw_data(dst), len(dst))
	when ODIN_TEST {replay_bytes_cleared += len(dst)}
	return dst
}

// The whole buffer is wiped on every exit of a replay.
@(private)
replay_wipe :: proc(buffer: []u8) {
	mem.zero_explicit(raw_data(buffer), len(buffer))
	when ODIN_TEST {replay_bytes_final += len(buffer)}
}

@(private)
Replay_Image_Ctx :: struct {
	data: []u8,
	plan: ^fc.Plan,
	header: rs.Header,
	contract: Contract,
	final_revision: u64,
	next_rev: u64,
	reader: Result_Reader,
	rctx: rawptr,
	reason: Reason,
	buffer: [fc.MAX_RESULT_BYTES]u8,
}

@(private)
replay_image_read :: proc(ctx: rawptr) -> (record: rs.Record, payload: []u8, status: rs.Read_Status) {
	c := cast(^Replay_Image_Ctx)ctx
	if c.reason != .None {return {}, nil, .Failed}
	if c.next_rev > c.final_revision {return {}, nil, .End}
	offset := HEADER_BYTES + int(c.next_rev-2)*FRAME_BYTES
	if offset+FRAME_BYTES > len(c.data) {c.reason = .Corrupt; return {}, nil, .Failed}
	rec, decoded := read_record_body(c.data[offset+14:offset+1056], c.contract)
	if !decoded {c.reason = .Corrupt; return {}, nil, .Failed}
	c.next_rev += 1
	ref, needed, shaped := rs.record_payload(c.plan, c.header, rec)
	if !shaped {c.reason = .Corrupt; return {}, nil, .Failed}
	if needed {
		if ref.size > len(c.buffer) {c.reason = .Corrupt; return {}, nil, .Failed}
		if c.reader == nil {c.reason = .Missing_Result; return {}, nil, .Failed}
		dst := replay_exposed(c.buffer[:], int(ref.size))
		n, rstatus := c.reader(c.rctx, rec.event.key, ref, dst)
		if rstatus != .None {c.reason = rstatus; return {}, nil, .Failed}
		if n != len(dst) {c.reason = .Bad_Result; return {}, nil, .Failed}
		payload = dst
		if !replay_text_ok(c.plan, rec, payload) || hash_bytes(payload) != ref.hash {c.reason = .Bad_Result; return {}, nil, .Failed}
	}
	return rec, payload, .Next
}

@(private)
replay_image :: proc(data: []u8, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, read_result: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, seed: ^rs.Seed = nil) -> (head: ^rs.Workspace, summary: Summary, reason: Reason) {
 if a == nil || b == nil || a == b {return nil, {}, .Invalid}
 defer if reason != .None {
  mem.zero_explicit(a, size_of(rs.Workspace))
  mem.zero_explicit(b, size_of(rs.Workspace))
 }
 header, info, valid := validate_image_envelope(data, checkpoint_revision, checkpoint)
 if !valid {return nil, {}, .Corrupt}
 if header != expected {return nil, {}, .Identity_Mismatch}
 // The in-memory reader has no window fold. Use the streaming window entry.
 if info.mode == .Window {return nil, {}, .Unsupported}
 stream := Replay_Image_Ctx{
	data = data, plan = plan, header = header, contract = info.contract, final_revision = info.revision,
	next_rev = 2, reader = read_result, rctx = ctx,
 }
 defer replay_wipe(stream.buffer[:])
 candidate: ^rs.Workspace
 replay_ok: bool
 if info.contract == .V2 {
  if seed != nil {return nil, {}, .Invalid}
  candidate, replay_ok = rs.rebuild_v2(a, b, plan, header, expected.identity, info.revision, replay_image_read, &stream)
 } else if seed == nil {
  candidate, replay_ok = rs.rebuild(a, b, plan, header, expected.identity, info.revision, replay_image_read, &stream)
 } else {
  candidate, replay_ok = rs.rebuild_derived(a, b, plan, header, seed^, expected.identity, info.revision, replay_image_read, &stream)
 }
 if !replay_ok {
  if stream.reason != .None {return nil, {}, stream.reason}
  return nil, {}, .Corrupt
 }
 other := b if candidate == a else a
 mem.zero_explicit(other, size_of(rs.Workspace))
 return candidate, info, .None
}

// A success text obeys the limit of its kind and wave; failure evidence is one text.
@(private)
replay_text_ok :: proc(plan: ^fc.Plan, record: rs.Record, payload: []u8) -> bool {
	if record.event.outcome != .Success {return fc.text_valid(payload)}
	ticket := record.event.key.ticket
	return fc.result_valid(fc.plan_node_kind(plan, ticket.step), ticket.wave, payload)
}
