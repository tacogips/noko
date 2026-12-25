package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"

// Streaming replay context for rs.rebuild. The reader verifies each frame's
// chain envelope as it is supplied and records the precise failure reason;
// rs.rebuild owns the create/apply fold and its all-or-nothing publication.
@(private)
Replay_Stream_Ctx :: struct {
	fd: i32,
	size: u64,
	transfer: Transfer,
	plan: ^fc.Plan,
	header: rs.Header,
	contract: Contract,
	mode: Image_Mode,
	pin: Window_Pin,
	final_revision: u64,
	next_rev: u64,
	prior: Digest,
	reader: Result_Reader,
	rctx: rawptr,
	cancel: Cancel_Check,
	cancel_ctx: rawptr,
	reason: Reason,
	buffer: [fc.MAX_RESULT_BYTES]u8,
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
	next, rec, good := scan_frame(frame[:], c.prior, c.header, c.next_rev, c.contract, c.mode, &c.pin)
	if !good {c.reason = .Corrupt; return {}, nil, .Failed}
	c.prior = next
	c.next_rev += 1
	// The decisive closure of a canonical overflow carries the evidence.
	// Otherwise record_payload names the reference.
	at, overflow := 0, false
	if c.mode == .Window && rec.event.op == .Complete && rec.event.outcome == .Success && fc.plan_node_kind(c.plan, rec.event.key.ticket.step) == .Agent {
		at, overflow = window_overflow_closure(rec, c.header, rec.revision, c.pin)
	}
	evidence: rs.Ref
	needed := overflow
	if overflow {
		evidence = rec.closed[at].output
	} else {
		shaped: bool
		evidence, needed, shaped = rs.record_payload(c.plan, c.header, rec)
		if !shaped {c.reason = .Corrupt; return {}, nil, .Failed}
	}
	if needed {
		if evidence.size == 0 || evidence.size > len(c.buffer) {c.reason = .Corrupt; return {}, nil, .Failed}
		if c.reader == nil {c.reason = .Missing_Result; return {}, nil, .Failed}
		mem.zero_explicit(raw_data(c.buffer[:]), len(c.buffer))
		n, rstatus := c.reader(c.rctx, rec.event.key, evidence, c.buffer[:])
		if rstatus != .None {c.reason = rstatus; return {}, nil, .Failed}
		if n < 0 || n != int(evidence.size) || n > len(c.buffer) {c.reason = .Bad_Result; return {}, nil, .Failed}
		payload = c.buffer[:n]
		text_good := fc.text_valid(payload) if overflow else replay_text_ok(c.plan, rec, payload)
		if !text_good || hash_bytes(payload) != evidence.hash {c.reason = .Bad_Result; return {}, nil, .Failed}
	}
	return rec, payload, .Next
}

// Replay the pinned image with bounded memory. The caller must verify the
// descriptor, its name and its size before and after this operation.
@(private)
replay_stream :: proc(fd: i32, size: u64, expected: rs.Header, plan: ^fc.Plan, checkpoint_revision: u64, checkpoint: Digest, transfer: Transfer, read_result: Result_Reader, ctx: rawptr, a, b: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, seed: ^rs.Seed = nil, window: Window_Replay = nil, window_ctx: rawptr = nil) -> (head: ^rs.Workspace, summary: Summary, reason: Reason) {
 if a == nil || b == nil || a == b {return nil, {}, .Invalid}
 defer if reason != .None {
  mem.zero_explicit(a, size_of(rs.Workspace))
  mem.zero_explicit(b, size_of(rs.Workspace))
 }
 header, info, validation := validate_stream_prefixes_checked(fd, size, checkpoint_revision, checkpoint, 0, nil, 0, nil, transfer, cancel, cancel_ctx)
 if validation != .None {return nil, {}, validation}
 if header != expected {return nil, {}, .Identity_Mismatch}
 // A window image is never folded by the normal runstate rules, and a normal
 // image never by a window fold. The caller must pick the matching entry.
 if info.mode == .Window && window == nil {return nil, {}, .Unsupported}
 if info.mode == .Normal && window != nil {return nil, {}, .Invalid}
 if seed != nil && (window != nil || header.monitored) {return nil, {}, .Invalid}
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return nil, {}, r}
 reread, contract, mode, ok := decode_header_row(hbytes[:])
 if !ok || reread != header || contract != info.contract || mode != info.mode {return nil, {}, .Corrupt}
 prior: Digest
 copy(prior[:], hbytes[112:])
 stream := Replay_Stream_Ctx{
	fd = fd, size = size, transfer = transfer, plan = plan, header = header,
	contract = contract, mode = mode, pin = window_pin_start(mode),
	final_revision = info.revision, next_rev = 2, prior = prior,
	reader = read_result, rctx = ctx, cancel = cancel, cancel_ctx = cancel_ctx,
 }
 defer mem.zero_explicit(raw_data(stream.buffer[:]), len(stream.buffer))
 // The hashed header selects the replay contract. A version two journal
 // replays with an open dispatch kept pending and never frozen Ambiguous.
 candidate: ^rs.Workspace
 replay_ok: bool
 if mode == .Window {
  candidate, replay_ok = window(window_ctx, a, b, plan, header, expected.identity, info.revision, replay_stream_read, &stream)
 } else if contract == .V2 {
  if seed != nil {return nil, {}, .Invalid}
  candidate, replay_ok = rs.rebuild_v2(a, b, plan, header, expected.identity, info.revision, replay_stream_read, &stream)
 } else if seed == nil {
  candidate, replay_ok = rs.rebuild(a, b, plan, header, expected.identity, info.revision, replay_stream_read, &stream)
 } else {
  candidate, replay_ok = rs.rebuild_derived(a, b, plan, header, seed^, expected.identity, info.revision, replay_stream_read, &stream)
 }
 if replay_ok && candidate != a && candidate != b {replay_ok = false}
 if !replay_ok {
  if stream.reason != .None {return nil, {}, stream.reason}
  return nil, {}, .Corrupt
 }
 if cancel != nil && cancel(cancel_ctx) {return nil, {}, .Cancelled}
 if stream.prior != info.digest {return nil, {}, .Corrupt}
 // Recheck the seal after callbacks and replay before exposing the head.
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return nil, {}, r}
 revision, digest, good := decode_seal(seal[:], size, contract)
 if !good || revision != info.revision || digest != stream.prior {return nil, {}, .Corrupt}
 other := b if candidate == a else a
 mem.zero_explicit(other, size_of(rs.Workspace))
 return candidate, info, .None
}
