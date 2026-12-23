package runstore

// Header version 3 of the prompt repair opt-in. Every selected frame owns one
// fixed-size receipt inside the journal commitment. Version 1 and 2 bytes and
// readers are untouched: their decoders refuse version 3. This file is pure. It
// owns no IO and never imports recovery or an admission policy. The host
// composes those and compares the complete receipt on every replay.

import rs "../runstate"
import "core:crypto/sha2"

HEADER_VERSION_PROMPT :: 3
PROMPT_MAX_REVISION :: 512
PROMPT_BODY_BYTES :: 1042
PROMPT_RECEIPT_BYTES :: 2048
PROMPT_ENVELOPE_BYTES :: 14
PROMPT_DIGEST_OFFSET :: PROMPT_ENVELOPE_BYTES + PROMPT_BODY_BYTES + PROMPT_RECEIPT_BYTES
PROMPT_FRAME_BYTES :: PROMPT_DIGEST_OFFSET + 32
PROMPT_FRAME_MAGIC :: "NOKOPRC1"
PROMPT_RECEIPT_MAGIC :: "NOKOPRR1"

#assert(PROMPT_FRAME_BYTES == 3136)

// Recovery request tags as stored. The host asserts they match recovery.Op.
PROMPT_OP_NONE :: 0
PROMPT_OP_CLAIM :: 1
PROMPT_OP_RETRY :: 2
PROMPT_OP_START :: 3
PROMPT_OP_PROGRESS :: 5
PROMPT_OP_COMPLETE :: 8

// Effects tags as stored. The host asserts they match recovery.Effects_State.
PROMPT_EFFECTS_UNKNOWN :: 0
PROMPT_EFFECTS_NONE :: 1
PROMPT_EFFECTS_RECONCILED :: 2

Prompt_Kind :: enum u8 {
	Carry, // engine unchanged, no request and no debit
	Init, // first agent reservation creates the engine
	Request, // one recovery request advances the engine
	Park, // Prompt_Reject with its rejection evidence
	Repair, // Prompt_Retry with intent and the one charge
}

Prompt_Rejection :: enum u8 {None, Local_Overflow, Provider_Refusal}

Prompt_Auth :: struct {
	request: u64,
	key: rs.Key,
	input_rev: u64,
	route: u32,
	revision, grant_ref, charge_ref: u64,
	units, limit: u32,
}

Prompt_Request :: struct {
	id: u64,
	op: u8,
	key, parent: rs.Key,
	seq, input_rev, final_bytes: u64,
	outcome, progress: u8,
	auth: Prompt_Auth,
}

Prompt_Effect :: struct {
	kind, mode: u8,
	key: rs.Key,
	input_rev, final_bytes: u64,
}

// Facts the host observed. Commitments, counts and closed codes only. No prompt,
// reply, path, credential or grant string has a field here.
Prompt_Observed :: struct {
	body, assembly, frame: Digest,
	input_rev, frame_bytes: u64,
	stop_refused, terminal_evidence, exited, joined, retired, cleanup_done: bool,
	effects: u8,
	retry_id, retry_head: u64,
	consent, owner_ok, revoked, cancelled, expired: bool,
	boot: [16]u8,
	supplied_grant: Digest,
	renewal: u32,
}

Prompt_Links :: struct {
	identity: rs.Identity,
	revision: u64,
	journal_previous, receipt_previous, record: Digest,
}

Prompt_Receipt :: struct {
	using links: Prompt_Links,
	using observed: Prompt_Observed,
	kind: Prompt_Kind,
	op: rs.Operation,
	cancel: bool,
	now_ms: u64,
	key: rs.Key, // engine attempt that owns this receipt
	engine_before, engine_after, engine_head: u64,
	image_size: u32,
	image, request_digest: Digest,
	request: Prompt_Request,
	status, reason: u8,
	effect: Prompt_Effect,
	launches, charge: u32,
	rejection: Prompt_Rejection,
	parked_revision: u64,
	parent, successor: rs.Key,
	intent: Digest,
	limit: u32,
	scheduler_used, monitor_charged, grant_ref, charge_ref: u64,
}

// Values sealed by the host binding. manifest anchors the receipt chain.
Prompt_Anchor :: struct {
	manifest: Digest,
	final_limit: u64,
	step_ceiling, max_replacements: u32,
}

// The checked history of one selected prefix. It is derived, never stored.
Prompt_Chain :: struct {
	anchor: Prompt_Anchor,
	header_limit: u32,
	revision: u64,
	journal, receipt: Digest,
	engine, engine_head: u64,
	image_size: u32,
	image: Digest,
	first: rs.Key,
	claimed, overflow, started: bool,
	body, assembly: Digest,
	input_rev, frame_bytes, initial_grant_ref, initial_charge_ref: u64,
	parked, retried, dispatched: bool,
	rejection: Prompt_Rejection,
	parked_revision: u64,
	parent, successor: rs.Key,
	retry_id, retry_head: u64,
	intent, retry_body, retry_assembly, retry_frame: Digest,
	retry_input_rev, retry_frame_bytes, retry_grant_ref, retry_charge_ref: u64,
	retry_limit: u32,
	charged: u64,
}

Prompt_Chain_Reason :: enum u8 {
	None, Bound, Link, Identity, Record, Request, Shape, Engine, Charge, Phase,
}

@(private)
Prompt_Cursor :: struct {
	buf: []u8,
	pos: int,
	write, bad: bool,
}

@(private)
pc_u64 :: proc(c: ^Prompt_Cursor, v: ^u64) {
	if c.write {put_le(c.buf[c.pos:c.pos + 8], v^)} else {v^ = get_le(c.buf[c.pos:c.pos + 8])}
	c.pos += 8
}

@(private)
pc_u32 :: proc(c: ^Prompt_Cursor, v: ^u32) {
	if c.write {put_le(c.buf[c.pos:c.pos + 4], u64(v^))} else {v^ = u32(get_le(c.buf[c.pos:c.pos + 4]))}
	c.pos += 4
}

@(private)
pc_u8 :: proc(c: ^Prompt_Cursor, v: ^u8) {
	if c.write {c.buf[c.pos] = v^} else {v^ = c.buf[c.pos]}
	c.pos += 1
}

@(private)
pc_bool :: proc(c: ^Prompt_Cursor, v: ^bool) {
	x := u8(v^ ? 1 : 0)
	pc_u8(c, &x)
	if !c.write {
		if x > 1 {c.bad = true}
		v^ = x == 1
	}
}

@(private)
pc_bytes :: proc(c: ^Prompt_Cursor, v: []u8) {
	if c.write {copy(c.buf[c.pos:c.pos + len(v)], v)} else {copy(v, c.buf[c.pos:c.pos + len(v)])}
	c.pos += len(v)
}

@(private)
pc_key :: proc(c: ^Prompt_Cursor, v: ^rs.Key) {
	if c.write {write_key(c.buf[c.pos:c.pos + 104], v^)} else {v^ = read_key(c.buf[c.pos:c.pos + 104])}
	c.pos += 104
}

@(private)
pc_request :: proc(c: ^Prompt_Cursor, r: ^Prompt_Request) {
	pc_u64(c, &r.id)
	pc_u8(c, &r.op)
	pc_key(c, &r.key)
	pc_key(c, &r.parent)
	pc_u64(c, &r.seq)
	pc_u64(c, &r.input_rev)
	pc_u64(c, &r.final_bytes)
	pc_u8(c, &r.outcome)
	pc_u8(c, &r.progress)
	pc_u64(c, &r.auth.request)
	pc_key(c, &r.auth.key)
	pc_u64(c, &r.auth.input_rev)
	pc_u32(c, &r.auth.route)
	pc_u64(c, &r.auth.revision)
	pc_u64(c, &r.auth.grant_ref)
	pc_u64(c, &r.auth.charge_ref)
	pc_u32(c, &r.auth.units)
	pc_u32(c, &r.auth.limit)
}

// One function for both directions pins the field order and offsets.
@(private)
pc_receipt :: proc(c: ^Prompt_Cursor, r: ^Prompt_Receipt) {
	if c.write {write_identity(c.buf[c.pos:c.pos + 72], r.identity)} else {r.identity = read_identity(c.buf[c.pos:c.pos + 72])}
	c.pos += 72
	pc_u64(c, &r.revision)
	pc_bytes(c, r.journal_previous[:])
	pc_bytes(c, r.receipt_previous[:])
	pc_bytes(c, r.record[:])
	kind := u8(r.kind)
	pc_u8(c, &kind)
	op := u8(r.op)
	pc_u8(c, &op)
	rejection := u8(r.rejection)
	pc_u8(c, &rejection)
	if !c.write {
		if kind > u8(Prompt_Kind.Repair) || rejection > u8(Prompt_Rejection.Provider_Refusal) ||
		   !rs.operation_known(rs.Operation(op)) {c.bad = true}
		r.kind = Prompt_Kind(kind)
		r.op = rs.Operation(op)
		r.rejection = Prompt_Rejection(rejection)
	}
	pc_bool(c, &r.cancel)
	pc_u64(c, &r.now_ms)
	pc_key(c, &r.key)
	pc_u64(c, &r.engine_before)
	pc_u64(c, &r.engine_after)
	pc_u64(c, &r.engine_head)
	pc_u32(c, &r.image_size)
	pc_bytes(c, r.image[:])
	pc_bytes(c, r.request_digest[:])
	pc_request(c, &r.request)
	pc_u8(c, &r.status)
	pc_u8(c, &r.reason)
	pc_u8(c, &r.effect.kind)
	pc_u8(c, &r.effect.mode)
	pc_key(c, &r.effect.key)
	pc_u64(c, &r.effect.input_rev)
	pc_u64(c, &r.effect.final_bytes)
	pc_u32(c, &r.launches)
	pc_u32(c, &r.charge)
	pc_bytes(c, r.body[:])
	pc_bytes(c, r.assembly[:])
	pc_bytes(c, r.frame[:])
	pc_u64(c, &r.input_rev)
	pc_u64(c, &r.frame_bytes)
	pc_bool(c, &r.stop_refused)
	pc_bool(c, &r.terminal_evidence)
	pc_bool(c, &r.exited)
	pc_bool(c, &r.joined)
	pc_bool(c, &r.retired)
	pc_bool(c, &r.cleanup_done)
	pc_u8(c, &r.effects)
	pc_u64(c, &r.retry_id)
	pc_u64(c, &r.retry_head)
	pc_bool(c, &r.consent)
	pc_bool(c, &r.owner_ok)
	pc_bool(c, &r.revoked)
	pc_bool(c, &r.cancelled)
	pc_bool(c, &r.expired)
	pc_bytes(c, r.boot[:])
	pc_bytes(c, r.supplied_grant[:])
	pc_u32(c, &r.renewal)
	pc_u64(c, &r.parked_revision)
	pc_key(c, &r.parent)
	pc_key(c, &r.successor)
	pc_bytes(c, r.intent[:])
	pc_u32(c, &r.limit)
	pc_u64(c, &r.scheduler_used)
	pc_u64(c, &r.monitor_charged)
	pc_u64(c, &r.grant_ref)
	pc_u64(c, &r.charge_ref)
}

prompt_receipt_encode :: proc(r: Prompt_Receipt) -> (out: [PROMPT_RECEIPT_BYTES]u8) {
	copy(out[:8], PROMPT_RECEIPT_MAGIC)
	put_le(out[8:10], 1)
	value := r
	c := Prompt_Cursor{buf = out[:], pos = 10, write = true}
	pc_receipt(&c, &value)
	return
}

// Only the exact canonical bytes decode. Unused padding must be zero.
prompt_receipt_decode :: proc(bytes: []u8) -> (r: Prompt_Receipt, ok: bool) {
	if len(bytes) != PROMPT_RECEIPT_BYTES || string(bytes[:8]) != PROMPT_RECEIPT_MAGIC || get_le(bytes[8:10]) != 1 {
		return {}, false
	}
	c := Prompt_Cursor{buf = bytes, pos = 10}
	pc_receipt(&c, &r)
	if c.bad {return {}, false}
	again := prompt_receipt_encode(r)
	for b, i in again {
		if b != bytes[i] {return {}, false}
	}
	return r, true
}

prompt_request_digest :: proc(request: Prompt_Request) -> Digest {
	buf: [512]u8
	value := request
	c := Prompt_Cursor{buf = buf[:], write = true}
	pc_request(&c, &value)
	return hash_bytes(buf[:c.pos])
}

encode_prompt_header :: proc(h: rs.Header) -> (out: [HEADER_BYTES]u8, ok: bool) {
	if !rs.header_valid(h) || !h.monitored || !h.prompt_retry {return {}, false}
	copy(out[0:8], "NOKORUN1")
	put_le(out[8:10], HEADER_VERSION_PROMPT)
	put_le(out[10:12], PROMPT_FRAME_BYTES)
	put_le(out[12:20], h.identity.run_id)
	for b, i in h.identity.definition {out[20 + i] = b}
	for b, i in h.identity.policy {out[52 + i] = b}
	put_le(out[84:88], u64(h.limit))
	put_le(out[88:96], h.start_ms)
	put_le(out[96:104], h.deadline_ms)
	put_le(out[104:112], h.stall_ms)
	digest := hash_bytes(out[:112])
	copy(out[112:144], digest[:])
	return out, true
}

decode_prompt_header :: proc(bytes: []u8) -> (h: rs.Header, ok: bool) {
	if len(bytes) != HEADER_BYTES || string(bytes[:8]) != "NOKORUN1" ||
	   get_le(bytes[8:10]) != HEADER_VERSION_PROMPT || get_le(bytes[10:12]) != PROMPT_FRAME_BYTES {
		return {}, false
	}
	digest := hash_bytes(bytes[:112])
	for b, i in digest {
		if b != bytes[112 + i] {return {}, false}
	}
	h.identity.run_id = get_le(bytes[12:20])
	copy(h.identity.definition[:], bytes[20:52])
	copy(h.identity.policy[:], bytes[52:84])
	h.limit = u32(get_le(bytes[84:88]))
	h.start_ms = get_le(bytes[88:96])
	h.deadline_ms = get_le(bytes[96:104])
	h.stall_ms = get_le(bytes[104:112])
	h.monitored = true
	h.prompt_retry = true
	if !rs.header_valid(h) {return {}, false}
	return h, true
}

prompt_image_size :: proc "contextless" (revision: u64) -> (u64, bool) {
	if revision == 0 || revision > PROMPT_MAX_REVISION {return 0, false}
	return HEADER_BYTES + SEAL_BYTES + (revision - 1) * PROMPT_FRAME_BYTES, true
}

@(private)
decode_prompt_seal :: proc(bytes: []u8, physical_size: u64) -> (revision: u64, digest: Digest, ok: bool) {
	if len(bytes) != SEAL_BYTES || string(bytes[:8]) != "NOKOEND1" {return 0, {}, false}
	r := get_le(bytes[8:16])
	size, valid := prompt_image_size(r)
	if !valid || physical_size != size {return 0, {}, false}
	hash := hash_bytes(bytes[:48])
	for b, i in hash {
		if b != bytes[48 + i] {return 0, {}, false}
	}
	copy(digest[:], bytes[16:48])
	return r, digest, true
}

@(private)
prompt_frame_digest :: proc(frame: []u8, previous: Digest) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:PROMPT_DIGEST_OFFSET])
	sha2.final(&ctx, digest[:])
	return
}

@(private)
encode_prompt_frame :: proc(body: [PROMPT_BODY_BYTES]u8, receipt: Prompt_Receipt, previous: Digest) -> (frame: [PROMPT_FRAME_BYTES]u8, digest: Digest) {
	copy(frame[:8], PROMPT_FRAME_MAGIC)
	put_le(frame[8:10], 1)
	put_le(frame[10:12], PROMPT_BODY_BYTES + PROMPT_RECEIPT_BYTES)
	raw := body
	copy(frame[PROMPT_ENVELOPE_BYTES:PROMPT_ENVELOPE_BYTES + PROMPT_BODY_BYTES], raw[:])
	encoded := prompt_receipt_encode(receipt)
	copy(frame[PROMPT_ENVELOPE_BYTES + PROMPT_BODY_BYTES:PROMPT_DIGEST_OFFSET], encoded[:])
	digest = prompt_frame_digest(frame[:], previous)
	copy(frame[PROMPT_DIGEST_OFFSET:], digest[:])
	return
}

@(private)
verify_prompt_frame :: proc(frame: []u8, previous: Digest) -> (digest: Digest, ok: bool) {
	if len(frame) != PROMPT_FRAME_BYTES || string(frame[:8]) != PROMPT_FRAME_MAGIC ||
	   get_le(frame[8:10]) != 1 || get_le(frame[10:12]) != PROMPT_BODY_BYTES + PROMPT_RECEIPT_BYTES ||
	   get_le(frame[12:14]) != 0 {return {}, false}
	digest = prompt_frame_digest(frame, previous)
	for b, i in digest {
		if b != frame[PROMPT_DIGEST_OFFSET + i] {return {}, false}
	}
	return digest, true
}

// Tags 13 and 14 decode under header version 3 only. Tag 12 is forbidden there.
@(private)
read_prompt_record_body :: proc(src: []u8) -> (v: rs.Record, ok: bool) {
	if len(src) != PROMPT_BODY_BYTES {return {}, false}
	tag := src[96]
	if tag == u8(rs.Operation.Replace_Reserve) {return {}, false}
	if tag != u8(rs.Operation.Prompt_Reject) && tag != u8(rs.Operation.Prompt_Retry) {
		return read_record_body(src)
	}
	patched: [PROMPT_BODY_BYTES]u8
	copy(patched[:], src)
	patched[96] = u8(rs.Operation.Dispatch)
	v, ok = read_record_body(patched[:])
	if !ok {return {}, false}
	v.event.op = rs.Operation(tag)
	return v, true
}

@(private)
canonical_prompt_record_slots :: proc(record: rs.Record, header: rs.Header, revision: u64) -> bool {
	if !header.prompt_retry {return false}
	#partial switch record.event.op {
	case .Replace_Reserve:
		return false
	case .Prompt_Reject, .Prompt_Retry:
		// Both events name one key and close nothing.
		want := u32(record.event.op == .Prompt_Retry ? 1 : 0)
		if record.closed_count != 0 || record.issued_count != want || record.has_route ||
		   record.terminal != (rs.Terminal{}) {return false}
		if want == 1 && (record.issued[0].ticket != record.event.key.ticket ||
		   record.issued[0].attempt <= record.event.key.attempt) {return false}
		shaped := record
		shaped.event.op = .Dispatch
		return canonical_record_slots(shaped, header, revision)
	}
	return canonical_record_slots(record, header, revision)
}

prompt_record_digest :: proc(record: rs.Record) -> Digest {
	body := write_record_body(record)
	return hash_bytes(body[:])
}

prompt_chain_start :: proc(header: rs.Header, anchor: Prompt_Anchor) -> (c: Prompt_Chain, ok: bool) {
	encoded, valid := encode_prompt_header(header)
	if !valid || anchor.manifest == (Digest{}) || anchor.final_limit == 0 ||
	   anchor.step_ceiling < header.limit {return {}, false}
	c = {anchor = anchor, header_limit = header.limit, revision = 1, receipt = anchor.manifest}
	copy(c.journal[:], encoded[112:144])
	return c, true
}

// The one charge rule. Below the immutable header limit L no renewal may be
// supplied and L is sealed. At or above it an explicit L < K <= C with U < K is
// required and K is sealed. Mirrors PromptReceipt.lean.
prompt_charge_ok :: proc "contextless" (used: u64, header_limit, ceiling, renewal, sealed: u32) -> bool {
	if used < u64(header_limit) {return renewal == 0 && sealed == header_limit}
	return renewal > header_limit && renewal <= ceiling && used < u64(renewal) && sealed == renewal
}

@(private)
prompt_engine_ok :: proc(c: Prompt_Chain, r: Prompt_Receipt) -> bool {
	if r.engine_before != c.engine || r.engine_head < c.engine_head {return false}
	advance: bool
	switch r.kind {
	case .Carry, .Repair:
		advance = false
	case .Init:
		if c.engine != 0 {return false}
		advance = true
	case .Request:
		if c.engine == 0 {return false}
		advance = true
	case .Park:
		if c.engine == 0 {return false}
		advance = r.rejection == .Provider_Refusal
	}
	if !advance {
		return r.engine_after == c.engine && r.engine_head == c.engine_head &&
		       r.image == c.image && r.image_size == c.image_size
	}
	return r.engine_after == c.engine + 1 && r.image != (Digest{}) && r.image_size > 0 &&
	       r.image_size <= MONITOR_IMAGE_MAX
}

// Check one selected receipt against the prior history. The history changes
// only on success. journal is the verified digest of this frame.
prompt_chain_accept :: proc(c: ^Prompt_Chain, record: rs.Record, r: Prompt_Receipt, journal: Digest) -> Prompt_Chain_Reason {
	if c == nil || c.revision == 0 || record.revision != c.revision + 1 || record.revision > PROMPT_MAX_REVISION {
		return .Bound
	}
	if r.journal_previous != c.journal || r.receipt_previous != c.receipt {return .Link}
	if r.identity != record.identity {return .Identity}
	if r.revision != record.revision || r.record != prompt_record_digest(record) || r.op != record.event.op ||
	   r.now_ms != record.now_ms {return .Record}
	requests := r.kind == .Request || (r.kind == .Park && r.rejection == .Provider_Refusal)
	if requests {
		if r.request.id == 0 || r.request_digest != prompt_request_digest(r.request) {return .Request}
	} else if r.request != {} || r.request_digest != (Digest{}) || r.status != 0 || r.reason != 0 || r.effect != {} {
		return .Request
	}
	if (record.event.op == .Prompt_Reject) != (r.kind == .Park) ||
	   (record.event.op == .Prompt_Retry) != (r.kind == .Repair) {return .Shape}
	if r.kind != .Park && r.rejection != .None {return .Shape}
	if !prompt_engine_ok(c^, r) {return .Engine}
	if r.charge != u32(r.kind == .Repair ? 1 : 0) {return .Charge}

	next := c^
	op := record.event.op
	// A successor or first dispatch can never be carried without its claim.
	if op == .Dispatch && r.kind != .Request &&
	   ((c.retried && record.event.key == c.successor) || (c.engine != 0 && record.event.key == c.first)) {
		return .Phase
	}
	switch r.kind {
	case .Carry:
	case .Init:
		if op != .Reserve || record.issued_count != 1 || r.key != record.issued[0] {return .Shape}
		next.first = r.key
	case .Request:
		if r.key != record.event.key || r.request.key != r.key {return .Shape}
		switch r.request.op {
		case PROMPT_OP_CLAIM:
			if op != .Dispatch || c.claimed || r.key != c.first || r.input_rev == 0 || r.frame_bytes == 0 ||
			   r.body == (Digest{}) || r.assembly == (Digest{}) || r.frame == (Digest{}) {return .Phase}
			over := r.frame_bytes > c.anchor.final_limit
			if over && (r.launches != 0 || r.request.auth != {} || r.effect != {}) {return .Shape}
			next.claimed = true
			next.overflow = over
			next.body, next.assembly = r.body, r.assembly
			next.input_rev, next.frame_bytes = r.input_rev, r.frame_bytes
			next.initial_grant_ref = r.request.auth.grant_ref
			next.initial_charge_ref = r.request.auth.charge_ref
		case PROMPT_OP_RETRY:
			if op != .Dispatch || !c.retried || c.dispatched || r.key != c.successor ||
			   r.request.parent != c.parent || r.request.auth.grant_ref != c.retry_grant_ref ||
			   r.request.auth.charge_ref != c.retry_charge_ref || r.request.auth.limit != c.retry_limit ||
			   r.body != c.retry_body || r.assembly != c.retry_assembly || r.frame != c.retry_frame ||
			   r.input_rev != c.retry_input_rev || r.frame_bytes != c.retry_frame_bytes {return .Phase}
			next.dispatched = true
			next.started = false
		case PROMPT_OP_START:
			if op != .Progress || c.started {return .Phase}
			next.started = true
		case PROMPT_OP_PROGRESS:
			if op != .Progress || !c.started {return .Phase}
		case PROMPT_OP_COMPLETE:
			if op != .Complete || !c.started {return .Phase}
		case:
			return .Request
		}
	case .Park:
		if !c.claimed || c.parked || record.event.key != c.first || r.key != c.first {return .Phase}
		switch r.rejection {
		case .None:
			return .Shape
		case .Local_Overflow:
			if !c.overflow || r.launches != 0 || r.stop_refused {return .Shape}
		case .Provider_Refusal:
			if c.overflow || !c.started || r.request.op != PROMPT_OP_COMPLETE || r.request.key != c.first ||
			   r.launches != 1 || !r.stop_refused || !r.terminal_evidence || !r.exited || !r.joined ||
			   !r.retired || !r.cleanup_done ||
			   (r.effects != PROMPT_EFFECTS_NONE && r.effects != PROMPT_EFFECTS_RECONCILED) {return .Shape}
		}
		next.parked = true
		next.rejection = r.rejection
		next.parent = record.event.key
		next.parked_revision = record.revision
	case .Repair:
		if !c.parked || c.retried || record.event.key != c.parent {return .Phase}
		if r.parent != c.parent || r.successor != record.issued[0] || r.key != r.successor ||
		   r.parked_revision != c.parked_revision {return .Shape}
		if r.retry_id == 0 || r.retry_head != record.expected || r.intent == (Digest{}) ||
		   r.supplied_grant == (Digest{}) || !r.consent || !r.owner_ok || r.revoked || r.cancelled ||
		   r.expired {return .Request}
		if r.body == c.body || r.assembly == c.assembly || r.input_rev == c.input_rev || r.input_rev == 0 ||
		   r.frame_bytes == 0 || r.frame_bytes >= c.frame_bytes || r.frame_bytes > c.anchor.final_limit ||
		   r.frame == (Digest{}) {return .Shape}
		if r.grant_ref == 0 || r.charge_ref == 0 || r.grant_ref == r.charge_ref ||
		   r.grant_ref == c.initial_grant_ref || r.grant_ref == c.initial_charge_ref ||
		   r.charge_ref == c.initial_grant_ref || r.charge_ref == c.initial_charge_ref {return .Request}
		if r.monitor_charged != c.charged || r.scheduler_used > max(u64) - r.monitor_charged ||
		   !prompt_charge_ok(r.scheduler_used + r.monitor_charged, c.header_limit, c.anchor.step_ceiling, r.renewal, r.limit) {
			return .Charge
		}
		next.retried = true
		next.successor = r.successor
		next.retry_id, next.retry_head = r.retry_id, r.retry_head
		next.intent = r.intent
		next.retry_body, next.retry_assembly, next.retry_frame = r.body, r.assembly, r.frame
		next.retry_input_rev, next.retry_frame_bytes = r.input_rev, r.frame_bytes
		next.retry_grant_ref, next.retry_charge_ref = r.grant_ref, r.charge_ref
		next.retry_limit = r.limit
		next.charged += 1
	}
	next.revision = record.revision
	next.journal = journal
	encoded := prompt_receipt_encode(r)
	next.receipt = hash_bytes(encoded[:])
	next.engine = r.engine_after
	next.engine_head = r.engine_head
	next.image = r.image
	next.image_size = r.image_size
	c^ = next
	return .None
}
