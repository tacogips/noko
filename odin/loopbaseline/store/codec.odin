#+build darwin
// Canonical bytes of one stored baseline row. All integers are big endian.
// The digest covers the key, generation, presence and payload, so a changed
// column is refused and never read as an absent row.
package loopbaselinestore

import "core:crypto/sha2"
import lb ".."
import lv "../../loopviews"

@(private)
GATE_BYTES :: 9
@(private)
PREFIX_BYTES :: 8 + 8 + 32 + 16 + 32 + 4 + 4 + 4
@(private)
PAYLOAD_MAX :: PREFIX_BYTES + lb.MAX_GATES * GATE_BYTES + 1 + 4 + lb.MAX_NOTE

@(private)
put_u32 :: proc(out: []u8, at: ^int, v: u32) {
	for i in 0 ..< 4 { out[at^ + i] = u8(v >> uint(24 - 8 * i)) }
	at^ += 4
}

@(private)
put_u64 :: proc(out: []u8, at: ^int, v: u64) {
	for i in 0 ..< 8 { out[at^ + i] = u8(v >> uint(56 - 8 * i)) }
	at^ += 8
}

@(private)
put_bytes :: proc(out: []u8, at: ^int, v: []u8) {
	at^ += copy(out[at^:], v)
}

@(private)
get_u32 :: proc(data: []u8, at: ^int) -> (v: u32) {
	for i in 0 ..< 4 { v = v << 8 | u32(data[at^ + i]) }
	at^ += 4
	return
}

@(private)
get_u64 :: proc(data: []u8, at: ^int) -> (v: u64) {
	for i in 0 ..< 8 { v = v << 8 | u64(data[at^ + i]) }
	at^ += 8
	return
}

@(private)
get_bytes :: proc(data: []u8, at: ^int, out: []u8) {
	at^ += copy(out, data[at^:])
}

// Encode a present row. The caller has validated the evidence and note.
@(private)
encode_payload :: proc(row: ^lb.Row, out: ^[PAYLOAD_MAX]u8) -> int {
	e := &row.evidence
	buf := out[:]
	at := 0
	put_u64(buf, &at, e.id)
	put_u64(buf, &at, e.revision)
	put_bytes(buf, &at, e.contract.definition[:])
	for step in e.contract.steps { put_u32(buf, &at, step) }
	put_bytes(buf, &at, e.contract.verifier[:])
	put_u32(buf, &at, e.contract.max_visits)
	put_u32(buf, &at, e.contract.max_equal)
	put_u32(buf, &at, u32(e.n_gates))
	for gate in e.gates[:e.n_gates] {
		put_u32(buf, &at, gate.step)
		put_u32(buf, &at, gate.execution)
		buf[at] = u8(gate.decision)
		at += 1
	}
	buf[at] = 1 if row.note.present else 0
	at += 1
	text := lb.note_text(&row.note)
	put_u32(buf, &at, u32(len(text)))
	put_bytes(buf, &at, transmute([]u8)text)
	return at
}

// Strict inverse of encode_payload. Every length is checked before use.
@(private)
decode_payload :: proc(data: []u8, row: ^lb.Row) -> bool {
	if len(data) < PREFIX_BYTES + 5 || len(data) > PAYLOAD_MAX { return false }
	e := &row.evidence
	at := 0
	e.id = get_u64(data, &at)
	e.revision = get_u64(data, &at)
	get_bytes(data, &at, e.contract.definition[:])
	for &step in e.contract.steps { step = get_u32(data, &at) }
	get_bytes(data, &at, e.contract.verifier[:])
	e.contract.max_visits = get_u32(data, &at)
	e.contract.max_equal = get_u32(data, &at)
	n := get_u32(data, &at)
	if n < 1 || n > lb.MAX_GATES || len(data) - at < int(n) * GATE_BYTES + 5 { return false }
	e.n_gates = int(n)
	for &gate in e.gates[:e.n_gates] {
		gate.step = get_u32(data, &at)
		gate.execution = get_u32(data, &at)
		if data[at] > u8(lv.Decision.Accepted) { return false }
		gate.decision = lv.Decision(data[at])
		at += 1
	}
	flag := data[at]
	at += 1
	length := get_u32(data, &at)
	if flag > 1 || length > lb.MAX_NOTE || len(data) - at != int(length) || (flag == 0 && length != 0) { return false }
	if flag == 1 && !lb.note_set(&row.note, string(data[at:])) { return false }
	return lb.evidence_valid(e)
}

@(private)
row_digest :: proc(definition: [32]u8, generation: u64, present: bool, payload: []u8) -> (digest: [32]u8) {
	key := definition
	head: [9]u8
	at := 0
	put_u64(head[:], &at, generation)
	head[8] = 1 if present else 0
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, key[:])
	sha2.update(&ctx, head[:])
	sha2.update(&ctx, payload)
	sha2.final(&ctx, digest[:])
	return
}
