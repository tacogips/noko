package runstore

import "core:crypto/sha2"
import "core:mem"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

// Tagged review journal format. Header, frame and seal use their own magic so
// the version one decoders and every ordinary operation reject a review image
// before any effect, and this decoder rejects an ordinary image the same way.
// Every decode re-encodes the value and requires identical bytes, so no
// noncanonical field survives. Replay recomputes each successor through
// runstate and never trusts a stored decision flag.

REVIEW_HEADER_BYTES :: 216
REVIEW_BODY_BYTES :: 1049
REVIEW_FRAME_BYTES :: 1095
REVIEW_PAYLOAD_BYTES :: 292
REVIEW_MAX_IMAGE_BYTES :: REVIEW_HEADER_BYTES + SEAL_BYTES + (rs.MAX_REVISION-1)*REVIEW_FRAME_BYTES

// The frame is magic, version, body length and reserved bytes, then the body
// and the chain digest. The payload is a fixed layout of the evidence.
#assert(REVIEW_FRAME_BYTES == 14 + REVIEW_BODY_BYTES + 32)
#assert(REVIEW_PAYLOAD_BYTES == 8 + 104 + 8 + 8 + 164)

#assert(u8(rs.Review_Op.Claim) == 0 && u8(rs.Review_Op.Reserve) == 1 && u8(rs.Review_Op.Dispatch) == 2 && u8(rs.Review_Op.Progress) == 3 && u8(rs.Review_Op.Complete) == 4 && u8(rs.Review_Op.Stop) == 5 && u8(rs.Review_Op.Poll) == 6 && u8(rs.Review_Op.Recover) == 7 && u8(rs.Review_Op.Invalidate) == 8 && u8(rs.Review_Op.Skip) == 9)
#assert(u8(rs.Review_Stop.None) == 0 && u8(rs.Review_Stop.Cap) == 1 && u8(rs.Review_Stop.Repeat) == 2 && u8(rs.Review_Stop.Tree_Changed) == 3)
#assert(u8(fc.Review_Role.Verify) == 0 && u8(fc.Review_Role.Review) == 1 && u8(fc.Review_Role.Repair) == 2 && u8(fc.Review_Role.Accept) == 3)
#assert(u8(fc.Review_Verdict.Invalid) == 0 && u8(fc.Review_Verdict.Passed) == 1 && u8(fc.Review_Verdict.Rejected) == 2 && u8(fc.Review_Verdict.Repaired) == 3 && u8(fc.Review_Verdict.Accepted) == 4)

Journal_Kind :: enum u8 {Unknown, Ordinary, Review}

// classify_journal reads only the leading magic. A host must route a Review
// journal to review operations and refuse every ordinary operation on it.
classify_journal :: proc(data: []u8) -> Journal_Kind {
	if len(data) < 8 {return .Unknown}
	switch string(data[:8]) {
	case "NOKORUN1": return .Ordinary
	case "NOKORVW1", "NOKORVW2": return .Review
	}
	return .Unknown
}

Review_Summary :: struct {
	identity: rs.Identity,
	revision: u64,
	digest: Digest,
	terminal: rs.Terminal,
	claim: u64,
}

@(private)
Review_Wire :: struct {
	buf: []u8,
	pos: int,
}

@(private)
rvw_u8 :: proc "contextless" (w: ^Review_Wire, v: u8) {
	w.buf[w.pos] = v
	w.pos += 1
}

@(private)
rvw_le :: proc "contextless" (w: ^Review_Wire, n: int, v: u64) {
	put_le(w.buf[w.pos:w.pos+n], v)
	w.pos += n
}

@(private)
rvw_digest :: proc "contextless" (w: ^Review_Wire, d: [32]u8) {
	for b in d {rvw_u8(w, b)}
}

@(private)
rvw_key :: proc "contextless" (w: ^Review_Wire, k: rs.Key) {
	write_key(w.buf[w.pos:w.pos+104], k)
	w.pos += 104
}

@(private)
rvw_ref :: proc "contextless" (w: ^Review_Wire, v: rs.Ref) {
	write_ref(w.buf[w.pos:w.pos+36], v)
	w.pos += 36
}

@(private)
rvw_evidence :: proc "contextless" (w: ^Review_Wire, e: rs.Review_Evidence) {
	rvw_digest(w, e.input)
	rvw_digest(w, e.tree)
	rvw_digest(w, e.proof)
	rvw_digest(w, e.findings)
	rvw_ref(w, e.findings_ref)
}

@(private)
rvw_bool :: proc "contextless" (w: ^Review_Wire, v: bool) {
	rvw_u8(w, 1 if v else 0)
}

@(private)
Review_Rd :: struct {
	src: []u8,
	pos: int,
	bad: bool,
}

@(private)
rvr_u8 :: proc "contextless" (r: ^Review_Rd) -> u8 {
	v := r.src[r.pos]
	r.pos += 1
	return v
}

@(private)
rvr_le :: proc "contextless" (r: ^Review_Rd, n: int) -> u64 {
	v := get_le(r.src[r.pos:r.pos+n])
	r.pos += n
	return v
}

@(private)
rvr_digest :: proc "contextless" (r: ^Review_Rd) -> (d: [32]u8) {
	copy(d[:], r.src[r.pos:r.pos+32])
	r.pos += 32
	return
}

@(private)
rvr_key :: proc "contextless" (r: ^Review_Rd) -> rs.Key {
	k := read_key(r.src[r.pos:r.pos+104])
	r.pos += 104
	return k
}

@(private)
rvr_ref :: proc "contextless" (r: ^Review_Rd) -> rs.Ref {
	v := read_ref(r.src[r.pos:r.pos+36])
	r.pos += 36
	return v
}

@(private)
rvr_evidence :: proc "contextless" (r: ^Review_Rd) -> (e: rs.Review_Evidence) {
	e.input = rvr_digest(r)
	e.tree = rvr_digest(r)
	e.proof = rvr_digest(r)
	e.findings = rvr_digest(r)
	e.findings_ref = rvr_ref(r)
	return
}

@(private)
rvr_bool :: proc "contextless" (r: ^Review_Rd) -> bool {
	v := rvr_u8(r)
	if v > 1 {r.bad = true}
	return v == 1
}

// The fixed body of one review record. This only maps bytes.
@(private)
write_review_body :: proc "contextless" (v: rs.Review_Record) -> (out: [REVIEW_BODY_BYTES]u8) {
	w := Review_Wire{buf = out[:]}
	write_identity(w.buf[w.pos:w.pos+72], v.identity)
	w.pos += 72
	rvw_le(&w, 8, v.expected)
	rvw_le(&w, 8, v.revision)
	rvw_le(&w, 8, v.now_ms)
	rvw_u8(&w, u8(v.event.op))
	rvw_key(&w, v.event.key)
	rvw_le(&w, 8, v.event.claim)
	rvw_le(&w, 8, v.event.content)
	rvw_u8(&w, u8(v.event.outcome))
	rvw_u8(&w, u8(v.event.reason))
	rvw_u8(&w, u8(v.event.verdict))
	rvw_evidence(&w, v.evidence)
	rvw_key(&w, v.issued)
	rvw_bool(&w, v.has_issued)
	write_receipt(w.buf[w.pos:w.pos+78], v.closed)
	w.pos += 78
	rvw_bool(&w, v.has_closed)
	rvw_le(&w, 8, v.closed_claim)
	rvw_le(&w, 8, v.claim)
	rvw_le(&w, 8, v.content)
	rvw_u8(&w, u8(v.pending))
	rvw_le(&w, 4, u64(v.visits))
	rvw_le(&w, 4, u64(v.streak))
	rvw_bool(&w, v.verified)
	rvw_bool(&w, v.approved)
	rvw_u8(&w, u8(v.stop))
	write_terminal(w.buf[w.pos:w.pos+445], v.terminal)
	w.pos += 445
	return
}

// Reject unknown tags and booleans before building a value. Canonical form is
// established by the caller through a byte for byte re-encode.
@(private)
read_review_body :: proc "contextless" (src: []u8) -> (v: rs.Review_Record, ok: bool) {
	if len(src) != REVIEW_BODY_BYTES {return {}, false}
	r := Review_Rd{src = src}
	v.identity = read_identity(src[:72])
	r.pos = 72
	v.expected = rvr_le(&r, 8)
	v.revision = rvr_le(&r, 8)
	v.now_ms = rvr_le(&r, 8)
	op := rvr_u8(&r)
	v.event.key = rvr_key(&r)
	v.event.claim = rvr_le(&r, 8)
	v.event.content = rvr_le(&r, 8)
	outcome := rvr_u8(&r)
	reason := rvr_u8(&r)
	verdict := rvr_u8(&r)
	if op > u8(rs.Review_Op.Skip) || outcome > u8(rs.Outcome.Lost) ||
	   reason > u8(rs.Stop_Reason.Exhausted) || verdict > u8(fc.Review_Verdict.Accepted) {return {}, false}
	v.event.op, v.event.outcome = rs.Review_Op(op), rs.Outcome(outcome)
	v.event.reason, v.event.verdict = rs.Stop_Reason(reason), fc.Review_Verdict(verdict)
	v.evidence = rvr_evidence(&r)
	v.issued = rvr_key(&r)
	v.has_issued = rvr_bool(&r)
	closed, closed_ok := read_receipt(src[r.pos:r.pos+78])
	if !closed_ok {return {}, false}
	v.closed = closed
	r.pos += 78
	v.has_closed = rvr_bool(&r)
	v.closed_claim = rvr_le(&r, 8)
	v.claim = rvr_le(&r, 8)
	v.content = rvr_le(&r, 8)
	pending := rvr_u8(&r)
	v.visits = u32(rvr_le(&r, 4))
	v.streak = u32(rvr_le(&r, 4))
	v.verified = rvr_bool(&r)
	v.approved = rvr_bool(&r)
	stop := rvr_u8(&r)
	if pending > u8(fc.Review_Role.Accept) || stop > u8(rs.Review_Stop.Tree_Changed) || r.bad {return {}, false}
	v.pending, v.stop = fc.Review_Role(pending), rs.Review_Stop(stop)
	terminal, terminal_ok := read_terminal(src[r.pos:r.pos+445])
	if !terminal_ok {return {}, false}
	v.terminal = terminal
	r.pos += 445
	return v, r.pos == REVIEW_BODY_BYTES
}

@(private)
review_chain :: proc(previous: Digest, prefix: []u8) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, prefix)
	sha2.final(&ctx, digest[:])
	return
}

// Typed journals use their own header, frame, payload and seal versions with the
// same sizes. A typed frame packs the active gate, the answering gate and the
// rejection destination into one byte under the chain digest. Legacy bytes are
// unchanged.
@(private)
review_pack_gates :: proc "contextless" (r: rs.Review_Record) -> (packed: u8, ok: bool) {
	gate, destination := r.evidence.gate, r.evidence.destination
	if r.target > .Implementation || gate > .Implementation || destination > .Implementation {return 0, false}
	if r.target == .Invalid && (gate != .Invalid || destination != .Invalid) {return 0, false}
	return u8(r.target) | u8(gate) << 2 | u8(destination) << 4, true
}

@(private)
review_unpack_gates :: proc "contextless" (r: ^rs.Review_Record, packed: u8) -> bool {
	if packed == 0 {return true}
	active, gate, destination := packed & 3, (packed >> 2) & 3, (packed >> 4) & 3
	if packed >> 6 != 0 || active == 0 || active > 2 || gate > 2 || destination > 2 {return false}
	r.target = rp.Target(active)
	r.evidence.gate = rp.Target(gate)
	r.evidence.destination = rp.Target(destination)
	return true
}

// Encode the header of a review journal. The bound identity, ordered role
// steps, contract digest, convergence limits and workspace identity are all
// part of the digest, so a different binding is a different journal.
encode_review_header :: proc(h: rs.Review_Header) -> (out: [REVIEW_HEADER_BYTES]u8, ok: bool) {
	if !rs.review_header_valid(h) {return {}, false}
	typed := h.initial != .Invalid
	magic := "NOKORVW2" if typed else "NOKORVW1"
	version: u64 = 2 if typed else 1
	copy(out[0:8], transmute([]u8)magic)
	put_le(out[8:10], version)
	put_le(out[10:12], REVIEW_FRAME_BYTES)
	put_le(out[12:20], h.base.identity.run_id)
	for b, i in h.base.identity.definition {out[20+i] = b}
	for b, i in h.base.identity.policy {out[52+i] = b}
	put_le(out[84:88], u64(h.base.limit))
	put_le(out[88:96], h.base.start_ms)
	put_le(out[96:104], h.base.deadline_ms)
	put_le(out[104:112], h.base.stall_ms)
	for step, i in h.steps {put_le(out[112+4*i:116+4*i], u64(step))}
	for b, i in h.contract {out[128+i] = b}
	put_le(out[160:164], u64(h.max_visits))
	// The limit is four, so a typed header has room for the initial gate here.
	if typed {out[162] = u8(h.initial)}
	put_le(out[164:168], u64(h.max_equal))
	put_le(out[168:176], h.device)
	put_le(out[176:184], h.inode)
	digest := hash_bytes(out[:184])
	copy(out[184:216], digest[:])
	return out, true
}

decode_review_header :: proc(bytes: []u8) -> (h: rs.Review_Header, ok: bool) {
	if len(bytes) != REVIEW_HEADER_BYTES {return {}, false}
	typed := string(bytes[:8]) == "NOKORVW2"
	if !typed && string(bytes[:8]) != "NOKORVW1" {return {}, false}
	version: u64 = 2 if typed else 1
	if get_le(bytes[8:10]) != version || get_le(bytes[10:12]) != REVIEW_FRAME_BYTES {return {}, false}
	digest := hash_bytes(bytes[:184])
	for b, i in digest {if b != bytes[184+i] {return {}, false}}
	h.base.identity.run_id = get_le(bytes[12:20])
	copy(h.base.identity.definition[:], bytes[20:52])
	copy(h.base.identity.policy[:], bytes[52:84])
	h.base.limit = u32(get_le(bytes[84:88]))
	h.base.start_ms = get_le(bytes[88:96])
	h.base.deadline_ms = get_le(bytes[96:104])
	h.base.stall_ms = get_le(bytes[104:112])
	for i in 0..<4 {h.steps[i] = u32(get_le(bytes[112+4*i:116+4*i]))}
	copy(h.contract[:], bytes[128:160])
	if typed {
		h.max_visits = u32(get_le(bytes[160:162]))
		h.initial = rp.Target(bytes[162])
	} else {
		h.max_visits = u32(get_le(bytes[160:164]))
	}
	h.max_equal = u32(get_le(bytes[164:168]))
	h.device = get_le(bytes[168:176])
	h.inode = get_le(bytes[176:184])
	if !rs.review_header_valid(h) {return {}, false}
	// The width fields above are narrower than their wire slots would allow.
	again, again_ok := encode_review_header(h)
	if !again_ok {return {}, false}
	for b, i in again {if b != bytes[i] {return {}, false}}
	return h, true
}

review_image_size :: proc "contextless" (revision: u64) -> (u64, bool) {
	if revision == 0 || revision > rs.MAX_REVISION {return 0, false}
	return REVIEW_HEADER_BYTES + SEAL_BYTES + (revision-1)*REVIEW_FRAME_BYTES, true
}

encode_review_seal :: proc(revision: u64, digest: Digest, typed := false) -> (out: [SEAL_BYTES]u8, ok: bool) {
	if _, valid := review_image_size(revision); !valid {return {}, false}
	magic := "NOKORVE2" if typed else "NOKORVE1"
	copy(out[0:8], transmute([]u8)magic)
	put_le(out[8:16], revision)
	for b, i in digest {out[16+i] = b}
	hash := hash_bytes(out[:48])
	copy(out[48:80], hash[:])
	return out, true
}

decode_review_seal :: proc(bytes: []u8, physical_size: u64, typed := false) -> (revision: u64, digest: Digest, ok: bool) {
	magic := "NOKORVE2" if typed else "NOKORVE1"
	if len(bytes) != SEAL_BYTES || string(bytes[:8]) != magic {return 0, {}, false}
	r := get_le(bytes[8:16])
	expected_size, valid := review_image_size(r)
	if !valid || physical_size != expected_size {return 0, {}, false}
	hash := hash_bytes(bytes[:48])
	for b, i in hash {if b != bytes[48+i] {return 0, {}, false}}
	copy(digest[:], bytes[16:48])
	return r, digest, true
}

// Frame one record. The record must survive a decode, so a value with an
// unknown tag or a flag other than zero or one never becomes bytes.
encode_review_frame :: proc(record: rs.Review_Record, previous: Digest) -> (frame: [REVIEW_FRAME_BYTES]u8, digest: Digest, ok: bool) {
	body := write_review_body(record)
	gates, packed := review_pack_gates(record)
	if !packed {return {}, {}, false}
	back, valid := read_review_body(body[:])
	if !valid || !review_unpack_gates(&back, gates) || back != record {return {}, {}, false}
	magic := "NOKORVR2" if gates != 0 else "NOKORVR1"
	version: u64 = 2 if gates != 0 else 1
	copy(frame[:8], transmute([]u8)magic)
	put_le(frame[8:10], version)
	put_le(frame[10:12], REVIEW_BODY_BYTES)
	frame[12] = gates
	copy(frame[14:14+REVIEW_BODY_BYTES], body[:])
	digest = review_chain(previous, frame[:14+REVIEW_BODY_BYTES])
	copy(frame[14+REVIEW_BODY_BYTES:], digest[:])
	return frame, digest, true
}

// Check the envelope, the chain digest and the canonical body bytes. Semantic
// validation still needs a runstate replay of the whole image.
decode_review_frame :: proc(frame: []u8, previous: Digest) -> (record: rs.Review_Record, digest: Digest, ok: bool) {
	if len(frame) != REVIEW_FRAME_BYTES {return {}, {}, false}
	typed := string(frame[:8]) == "NOKORVR2"
	if !typed && string(frame[:8]) != "NOKORVR1" {return {}, {}, false}
	version: u64 = 2 if typed else 1
	if get_le(frame[8:10]) != version || get_le(frame[10:12]) != REVIEW_BODY_BYTES ||
	   (frame[12] != 0) != typed || frame[13] != 0 {return {}, {}, false}
	digest = review_chain(previous, frame[:14+REVIEW_BODY_BYTES])
	for b, i in digest {if b != frame[14+REVIEW_BODY_BYTES+i] {return {}, {}, false}}
	body := frame[14:14+REVIEW_BODY_BYTES]
	record, ok = read_review_body(body)
	if !ok || !review_unpack_gates(&record, frame[12]) {return {}, {}, false}
	again := write_review_body(record)
	for b, i in again {if b != body[i] {return {}, {}, false}}
	return record, digest, true
}

// Build a complete candidate image of the committed records. The caller owns
// the bytes. Nothing is written when any record is not canonical.
encode_review_image :: proc(h: rs.Review_Header, records: []rs.Review_Record, allocator := context.allocator) -> (image: []u8, ok: bool) {
	if len(records) >= rs.MAX_REVISION {return nil, false}
	revision := u64(len(records)) + 1
	size, valid := review_image_size(revision)
	head, head_ok := encode_review_header(h)
	if !valid || !head_ok {return nil, false}
	buffer, err := make([]u8, int(size), allocator)
	if err != nil {return nil, false}
	copy(buffer[:REVIEW_HEADER_BYTES], head[:])
	digest: Digest
	copy(digest[:], head[184:216])
	for record, i in records {
		frame, next, framed := encode_review_frame(record, digest)
		if !framed {
			delete(buffer, allocator)
			return nil, false
		}
		copy(buffer[REVIEW_HEADER_BYTES+i*REVIEW_FRAME_BYTES:], frame[:])
		digest = next
	}
	seal, sealed := encode_review_seal(revision, digest, h.initial != .Invalid)
	if !sealed {
		delete(buffer, allocator)
		return nil, false
	}
	copy(buffer[int(size)-SEAL_BYTES:], seal[:])
	return buffer, true
}

// Validate the bounded envelope and chain of an immutable review image. The
// result is not usable until the replay below accepts every record.
@(private)
validate_review_envelope :: proc(data: []u8) -> (header: rs.Review_Header, summary: Review_Summary, ok: bool) {
	if len(data) < REVIEW_HEADER_BYTES+SEAL_BYTES || len(data) > REVIEW_MAX_IMAGE_BYTES {return {}, {}, false}
	h, valid := decode_review_header(data[:REVIEW_HEADER_BYTES])
	if !valid {return {}, {}, false}
	typed := h.initial != .Invalid
	revision, sealed, seal_valid := decode_review_seal(data[len(data)-SEAL_BYTES:], u64(len(data)), typed)
	if !seal_valid {return {}, {}, false}
	digest: Digest
	copy(digest[:], data[184:216])
	terminal := false
	terminal_metadata: rs.Terminal
	claim := u64(1)
	for rev in u64(2)..=revision {
		offset := REVIEW_HEADER_BYTES + int(rev-2)*REVIEW_FRAME_BYTES
		record, next, good := decode_review_frame(data[offset:offset+REVIEW_FRAME_BYTES], digest)
		if !good || record.identity != h.base.identity || record.expected != rev-1 || record.revision != rev {return {}, {}, false}
		if terminal || (record.target != .Invalid) != typed {return {}, {}, false}
		if record.terminal.cause != .None {
			terminal = true
			terminal_metadata = record.terminal
		}
		claim = record.claim
		digest = next
	}
	if digest != sealed {return {}, {}, false}
	if revision == rs.MAX_REVISION && !terminal {return {}, {}, false}
	return h, {identity = h.base.identity, revision = revision, digest = digest, terminal = terminal_metadata, claim = claim}, true
}

// The bounded durable payload of one successful role. It binds the dispatch
// attempt, role, verdict, durable claim, content revision and every evidence
// identifier. It never carries reviewer text, prompts, grants or child logs.
encode_review_payload :: proc "contextless" (
	role: fc.Review_Role, verdict: fc.Review_Verdict, key: rs.Key, claim, content: u64, e: rs.Review_Evidence,
) -> (out: [REVIEW_PAYLOAD_BYTES]u8) {
	w := Review_Wire{buf = out[:]}
	rvw_u8(&w, 'N')
	rvw_u8(&w, 'R')
	rvw_u8(&w, 'P')
	rvw_u8(&w, u8(2) if e.gate != .Invalid else u8(1))
	rvw_u8(&w, u8(role))
	rvw_u8(&w, u8(verdict))
	// Both are zero in a legacy payload.
	rvw_u8(&w, u8(e.gate))
	rvw_u8(&w, u8(e.destination))
	rvw_key(&w, key)
	rvw_le(&w, 8, claim)
	rvw_le(&w, 8, content)
	rvw_evidence(&w, e)
	return
}

// The reference a host stores in the receipt for a payload.
review_payload_ref :: proc(payload: []u8) -> rs.Ref {
	return {size = u32(len(payload)), hash = hash_bytes(payload)}
}

@(private)
Review_Replay_Ctx :: struct {
	data: []u8,
	final_revision, next_rev: u64,
	reader: Result_Reader,
	rctx: rawptr,
	reason: Reason,
	payload: [REVIEW_PAYLOAD_BYTES]u8,
	set: [rp.MAX_TARGETED_SET_BYTES]u8,
	findings: ^Review_Finding_Collector, // nil unless findings are demanded
}

@(private)
review_check_payload :: proc(c: ^Review_Replay_Ctx, current: ^rs.Review_Workspace, rec: rs.Review_Record) -> Reason {
	key := rec.event.key
	closed := rec.closed
	if !rec.has_closed || closed.disposition != .Success || closed.ticket != key.ticket ||
	   closed.attempt != key.attempt || closed.output.size != REVIEW_PAYLOAD_BYTES {return .Corrupt}
	if c.reader == nil {return .Missing_Result}
	mem.zero_explicit(raw_data(c.payload[:]), len(c.payload))
	n, status := c.reader(c.rctx, key, closed.output, c.payload[:])
	if status != .None {return status}
	if n != REVIEW_PAYLOAD_BYTES || hash_bytes(c.payload[:]) != closed.output.hash {return .Bad_Result}
	want := encode_review_payload(current.gate.pending, rec.event.verdict, key, rec.event.claim, rec.event.content, rec.evidence)
	if c.payload != want {return .Bad_Result}
	if rec.event.verdict != .Rejected {return .None}
	ref := rec.evidence.findings_ref
	typed := rec.evidence.gate != .Invalid
	limit := rp.MAX_TARGETED_SET_BYTES if typed else rp.MAX_SET_BYTES
	if ref.size < 1 || int(ref.size) > limit {return .Corrupt}
	mem.zero_explicit(raw_data(c.set[:]), len(c.set))
	m, set_status := c.reader(c.rctx, key, ref, c.set[:])
	if set_status != .None {return set_status}
	if m < 0 || m != int(ref.size) || hash_bytes(c.set[:m]) != ref.hash {return .Bad_Result}
	digest: rp.Digest
	canonical: bool
	if typed {
		_, digest, canonical = rp.tagged_set_valid(c.set[:m], rec.evidence.destination)
	} else {
		digest, canonical = rp.set_valid(c.set[:m])
	}
	if !canonical || digest != rec.evidence.findings {return .Bad_Result}
	if c.findings == nil {return .None}
	// The canonical set follows the destination tag of a typed blob.
	return review_findings_add(c.findings, rec.revision, key.ticket, c.set[(1 if typed else 0):m])
}

@(private)
review_replay_read :: proc(ctx: rawptr, current: ^rs.Review_Workspace) -> (record: rs.Review_Record, status: rs.Read_Status) {
	c := cast(^Review_Replay_Ctx)ctx
	if c.reason != .None {return {}, .Failed}
	if c.next_rev > c.final_revision {return {}, .End}
	offset := REVIEW_HEADER_BYTES + int(c.next_rev-2)*REVIEW_FRAME_BYTES
	if offset+REVIEW_FRAME_BYTES > len(c.data) {c.reason = .Corrupt; return {}, .Failed}
	rec, decoded := read_review_body(c.data[offset+14:offset+14+REVIEW_BODY_BYTES])
	if !decoded || !review_unpack_gates(&rec, c.data[offset+12]) {c.reason = .Corrupt; return {}, .Failed}
	c.next_rev += 1
	if rec.event.op == .Complete && rec.event.outcome == .Success {
		reason := review_check_payload(c, current, rec)
		if reason != .None {c.reason = reason; return {}, .Failed}
	}
	return rec, .Next
}

// Replay a selected review image into one of two distinct unpublished
// workspaces. The reader resolves each stored payload and finding set by
// reference. Neither the head nor any outstanding Dispatched record grants
// launch rights. The caller must route only classified review images here.
review_replay_image :: proc(
	data: []u8, expected: rs.Review_Header, plan: ^fc.Plan, reader: Result_Reader, ctx: rawptr,
	a, b: ^rs.Review_Workspace, findings: ^Review_Finding_Collector = nil,
) -> (head: ^rs.Review_Workspace, summary: Review_Summary, reason: Reason) {
	review_findings_release(findings)
	if a == nil || b == nil || a == b {return nil, {}, .Invalid}
	defer if reason != .None {
		// Rows of a refused replay are never exposed. The cause survives.
		if findings != nil {
			exhausted := findings.exhausted
			review_findings_release(findings)
			findings.exhausted = exhausted
		}
		mem.zero_explicit(a, size_of(rs.Review_Workspace))
		mem.zero_explicit(b, size_of(rs.Review_Workspace))
	}
	header, info, valid := validate_review_envelope(data)
	if !valid {return nil, {}, .Corrupt}
	if header != expected {return nil, {}, .Identity_Mismatch}
	stream := new(Review_Replay_Ctx)
	if stream == nil {return nil, {}, .IO}
	defer {
		mem.zero_explicit(stream, size_of(Review_Replay_Ctx))
		free(stream)
	}
	stream^ = {data = data, final_revision = info.revision, next_rev = 2, reader = reader, rctx = ctx, findings = findings}
	candidate, replay_ok := rs.review_rebuild(a, b, plan, header, expected.base.identity, info.revision, review_replay_read, stream)
	if !replay_ok {
		if stream.reason != .None {return nil, {}, stream.reason}
		return nil, {}, .Corrupt
	}
	other := b if candidate == a else a
	mem.zero_explicit(other, size_of(rs.Review_Workspace))
	info.claim = candidate.conv.claim
	return candidate, info, .None
}
