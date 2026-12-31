package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:time"


// Wire tags are fixed by design.md independent of Odin enum ordering. Fail
// compilation if a runstate/flowcore enum is ever reordered.
#assert(u8(rs.Operation.Reserve) == 0 && u8(rs.Operation.Dispatch) == 1 && u8(rs.Operation.Progress) == 2 && u8(rs.Operation.Complete) == 3 && u8(rs.Operation.Stop) == 4 && u8(rs.Operation.Poll) == 5 && u8(rs.Operation.Recover) == 6 && u8(rs.Operation.Park) == 7 && u8(rs.Operation.Answer_True) == 8 && u8(rs.Operation.Answer_False) == 9 && u8(rs.Operation.Reconcile) == 10 && u8(rs.Operation.Loss) == 11 && u8(rs.Operation.Replace_Reserve) == 12)
#assert(u8(rs.Outcome.None) == 0 && u8(rs.Outcome.Success) == 1 && u8(rs.Outcome.Failed) == 2 && u8(rs.Outcome.Internal) == 3 && u8(rs.Outcome.Out_Of_Memory) == 4 && u8(rs.Outcome.Cancelled) == 5 && u8(rs.Outcome.Timeout) == 6 && u8(rs.Outcome.Lost) == 7)
#assert(u8(rs.Stop_Reason.None) == 0 && u8(rs.Stop_Reason.Cancel) == 1 && u8(rs.Stop_Reason.Clock_Lost) == 2 && u8(rs.Stop_Reason.Internal) == 3 && u8(rs.Stop_Reason.Out_Of_Memory) == 4 && u8(rs.Stop_Reason.Exhausted) == 5)
#assert(u8(rs.Cause.None) == 0 && u8(rs.Cause.Succeeded) == 1 && u8(rs.Cause.Failed) == 2 && u8(rs.Cause.Step_Limit) == 3 && u8(rs.Cause.Timeout) == 4 && u8(rs.Cause.Cancelled) == 5 && u8(rs.Cause.Stalled) == 6 && u8(rs.Cause.Ambiguous) == 7 && u8(rs.Cause.Exhausted) == 8 && u8(rs.Cause.Internal) == 9 && u8(rs.Cause.Out_Of_Memory) == 10)
#assert(u8(rs.Disposition.Absent) == 0 && u8(rs.Disposition.Success) == 1 && u8(rs.Disposition.Failure) == 2 && u8(rs.Disposition.Unlaunched) == 3 && u8(rs.Disposition.Uncertain) == 4)
#assert(u8(fc.Route_Kind.Sink) == 0 && u8(fc.Route_Kind.Local) == 1 && u8(fc.Route_Kind.Fanout) == 2)

// Fixed-width components of the v1 record body. These functions only map
// bytes; callers must validate all record semantics through runstate replay.
@(private)
write_identity :: proc "contextless" (dst: []u8, v: rs.Identity) {
	put_le(dst[:8], v.run_id)
	for b, i in v.definition {dst[8+i] = b}
	for b, i in v.policy {dst[40+i] = b}
}

@(private)
read_identity :: proc "contextless" (src: []u8) -> (v: rs.Identity) {
	v.run_id = get_le(src[:8])
	copy(v.definition[:], src[8:40])
	copy(v.policy[:], src[40:72])
	return
}

@(private)
write_ticket :: proc "contextless" (dst: []u8, v: fc.Ticket) {
	put_le(dst[:8], v.run_id)
	put_le(dst[8:12], u64(v.serial))
	put_le(dst[12:16], u64(v.step))
	put_le(dst[16:20], u64(v.wave))
	put_le(dst[20:24], u64(v.item))
}

@(private)
read_ticket :: proc "contextless" (src: []u8) -> fc.Ticket {
	return {run_id = get_le(src[:8]), serial = u32(get_le(src[8:12])),
		step = u32(get_le(src[12:16])), wave = u32(get_le(src[16:20])),
		item = u32(get_le(src[20:24]))}
}

@(private)
write_key :: proc "contextless" (dst: []u8, v: rs.Key) {
	write_identity(dst[:72], v.identity)
	write_ticket(dst[72:96], v.ticket)
	put_le(dst[96:104], v.attempt)
}

@(private)
read_key :: proc "contextless" (src: []u8) -> rs.Key {
	return {identity = read_identity(src[:72]), ticket = read_ticket(src[72:96]),
		attempt = get_le(src[96:104])}
}

@(private)
write_ref :: proc "contextless" (dst: []u8, v: rs.Ref) {
	put_le(dst[:4], u64(v.size))
	for b, i in v.hash {dst[4+i] = b}
}

@(private)
read_ref :: proc "contextless" (src: []u8) -> (v: rs.Ref) {
	v.size = u32(get_le(src[:4]))
	copy(v.hash[:], src[4:36])
	return
}


// Receipt and terminal mappings are byte-level primitives only. A caller must
// check tags and canonical unused fields before exposing decoded records.
@(private)
write_receipt :: proc "contextless" (dst: []u8, v: rs.Receipt) {
	write_ticket(dst[:24], v.ticket)
	put_le(dst[24:32], v.attempt)
	put_le(dst[32:40], v.revision)
	dst[40] = u8(v.disposition)
	write_ref(dst[41:77], v.output)
	dst[77] = u8(v.failure)
}

@(private)
read_receipt :: proc "contextless" (src: []u8) -> (v: rs.Receipt, ok: bool) {
	if len(src) != 78 || src[40] > u8(rs.Disposition.Uncertain) || src[77] > u8(rs.Cause.Out_Of_Memory) {return {}, false}
	v.ticket = read_ticket(src[:24])
	v.attempt = get_le(src[24:32])
	v.revision = get_le(src[32:40])
	v.disposition = rs.Disposition(src[40])
	v.output = read_ref(src[41:77])
	v.failure = rs.Cause(src[77])
	return v, true
}

@(private)
write_terminal :: proc "contextless" (dst: []u8, v: rs.Terminal) {
	write_identity(dst[:72], v.identity)
	put_le(dst[72:80], v.revision)
	dst[80] = u8(v.cause)
	write_key(dst[81:185], v.decisive)
	put_le(dst[185:189], u64(v.used))
	put_le(dst[189:197], v.highest_attempt)
	write_ref(dst[197:233], v.sink)
	write_key(dst[233:337], v.uncertain[0])
	write_key(dst[337:441], v.uncertain[1])
	put_le(dst[441:445], u64(v.uncertain_count))
}

@(private)
read_terminal :: proc "contextless" (src: []u8) -> (v: rs.Terminal, ok: bool) {
	if len(src) != 445 || src[80] > u8(rs.Cause.Out_Of_Memory) || get_le(src[441:445]) > 2 {return {}, false}
	v.identity = read_identity(src[:72])
	v.revision = get_le(src[72:80])
	v.cause = rs.Cause(src[80])
	v.decisive = read_key(src[81:185])
	v.used = u32(get_le(src[185:189]))
	v.highest_attempt = get_le(src[189:197])
	v.sink = read_ref(src[197:233])
	v.uncertain[0] = read_key(src[233:337])
	v.uncertain[1] = read_key(src[337:441])
	v.uncertain_count = u32(get_le(src[441:445]))
	return v, true
}

// Serialize the fixed body. This is not an admission or semantic validator.
@(private)
write_record_body :: proc "contextless" (v: rs.Record) -> (out: [1042]u8) {
	write_identity(out[0:72], v.identity)
	put_le(out[72:80], v.expected)
	put_le(out[80:88], v.revision)
	put_le(out[88:96], v.now_ms)
	out[96] = u8(v.event.op)
	write_key(out[97:201], v.event.key)
	out[201], out[202] = u8(v.event.outcome), u8(v.event.reason)
	write_key(out[203:307], v.issued[0])
	write_key(out[307:411], v.issued[1])
	put_le(out[411:415], u64(v.issued_count))
	write_receipt(out[415:493], v.closed[0])
	write_receipt(out[493:571], v.closed[1])
	put_le(out[571:575], u64(v.closed_count))
	if v.has_route {out[575] = 1}
	out[576] = u8(v.route.kind)
	put_le(out[577:581], u64(v.route.next))
	put_le(out[581:585], u64(v.route.worker))
	put_le(out[585:589], u64(v.route.join))
	put_le(out[589:593], u64(v.route.n))
	put_le(out[593:597], u64(v.route.c))
	write_terminal(out[597:1042], v.terminal)
	return
}

// Bodies decoded and frames checked by this thread, for the cost tests.
when ODIN_TEST {
	@(private, thread_local)
	record_decodes: int
	@(private, thread_local)
	frame_checks: int
	@(private, thread_local)
	frame_inputs: int // digest input updates of the frames checked
	@(private, thread_local)
	frame_input_bytes: int // bytes those updates hashed
	@(private, thread_local)
	frame_hash_intervals: int // verification hashes timed whole
	@(private, thread_local)
	frame_hash_ns: i64 // time from initialization through finalization of those
	@(private, thread_local)
	frame_encodes: int // frame digests computed to encode
	@(private, thread_local)
	frame_encode_ns: i64 // and their time, the same way
	@(private, thread_local)
	full_flushes: int // F_FULLFSYNC requests
	@(private, thread_local)
	full_flush_ns: i64
	// Bytes image transfers actually moved, short transfers counted as they go.
	@(private, thread_local)
	transfer_read_bytes: int
	@(private, thread_local)
	transfer_write_bytes: int
}

// The clock of the cost counters. Only a test build reads it; elsewhere both
// are empty and nothing here is a production clock.
@(private)
cost_start :: proc "contextless" () -> (start: time.Tick) {
	when ODIN_TEST {start = time.tick_now()}
	return
}

@(private)
cost_add :: proc "contextless" (total: ^i64, start: time.Tick) {
	when ODIN_TEST {total^ += i64(time.tick_since(start))}
}

// Checks byte tags and slot counts; production replay must still check the
// record's semantic and canonical constraints before accepting it.
@(private)
read_record_body :: proc "contextless" (src: []u8, contract := Contract.V1, watch := false) -> (v: rs.Record, ok: bool) {
	when ODIN_TEST {record_decodes += 1}
	// Version one histories keep tags 0 to 9 and the monitored tag 12. Tags 10
	// and 11 are version two only, and version two never carries tag 12.
	if !contract_known(contract) {return {}, false}
	tag := src[96] if len(src) == 1042 else 0
	known := tag <= u8(rs.Operation.Answer_False) ||
		(contract == .V2 && (tag == u8(rs.Operation.Reconcile) || tag == u8(rs.Operation.Loss))) ||
		(contract == .V1 && (tag == u8(rs.Operation.Replace_Reserve) ||
	                      (watch && tag == u8(rs.Operation.Watch_Meta))))
	if len(src) != 1042 || !known ||

	   src[201] > u8(rs.Outcome.Lost) || (src[202] > u8(rs.Stop_Reason.Exhausted) && (!watch || src[202] != u8(rs.Stop_Reason.Watch_Budget))) ||
	   get_le(src[411:415]) > 2 || get_le(src[571:575]) > 2 ||
	   src[575] > 1 || src[576] > u8(fc.Route_Kind.Fanout) {return {}, false}
	v.identity = read_identity(src[:72])
	v.expected, v.revision, v.now_ms = get_le(src[72:80]), get_le(src[80:88]), get_le(src[88:96])
	v.event = {op = rs.Operation(src[96]), key = read_key(src[97:201]), outcome = rs.Outcome(src[201]), reason = rs.Stop_Reason(src[202])}
	v.issued[0], v.issued[1] = read_key(src[203:307]), read_key(src[307:411])
	v.issued_count = u32(get_le(src[411:415]))
	valid: bool
	v.closed[0], valid = read_receipt(src[415:493]); if !valid {return {}, false}
	v.closed[1], valid = read_receipt(src[493:571]); if !valid {return {}, false}
	v.closed_count = u32(get_le(src[571:575]))
	v.has_route = src[575] == 1
	v.route = {kind = fc.Route_Kind(src[576]), next = u32(get_le(src[577:581])), worker = u32(get_le(src[581:585])), join = u32(get_le(src[585:589])), n = u32(get_le(src[589:593])), c = u32(get_le(src[593:597]))}
	v.terminal, valid = read_terminal(src[597:1042]); if !valid {return {}, false}
	return v, true
}
