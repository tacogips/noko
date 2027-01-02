package taskattempt

// One walker reads and writes every field, so encode, decode and the source
// digest share one field order.

import "core:crypto/sha2"
import "core:mem"

SOURCE_MAGIC :: "NKTAS001"

// The longest digested source: the magic, seven texts, eight numbers, the
// content digest, two flags and three full lists. 4108 bytes.
SOURCE_WIRE_MAX :: len(SOURCE_MAGIC) + 7 * (1 + MAX_ID) + 8 * 8 + size_of(Digest) + 2 + 3 * (1 + MAX_LIST * (1 + MAX_ID))

// bad latches: after the first refused, failed or partial step nothing more is
// read or written, and neither side of the walk may be used.
Wire :: struct {
	writing: bool,
	out:     [dynamic]u8,
	input:   []u8,
	at:      int,
	bad:     bool,
}

wire_bytes :: proc(w: ^Wire, b: []u8) {
	if w.bad {return}
	if w.writing {
		// A growth that fails appends only what fits.
		n, err := append(&w.out, ..b)
		if err != nil || n != len(b) {w.bad = true}
		return
	}
	if len(b) > len(w.input) - w.at {
		w.bad = true
		return
	}
	copy(b, w.input[w.at:w.at + len(b)])
	w.at += len(b)
}

wire_u8 :: proc(w: ^Wire, v: ^u8) {
	one := [1]u8{v^}
	wire_bytes(w, one[:])
	v^ = one[0]
}

wire_u64 :: proc(w: ^Wire, v: ^u64) {
	le: [8]u8
	for i in 0 ..< 8 {le[i] = u8(v^ >> (8 * u64(i)))}
	wire_bytes(w, le[:])
	if !w.writing {
		x: u64
		for i in 0 ..< 8 {x |= u64(le[i]) << (8 * u64(i))}
		v^ = x
	}
}

wire_bool :: proc(w: ^Wire, v: ^bool) {
	x := u8(1 if v^ else 0)
	wire_u8(w, &x)
	if x > 1 {w.bad = true}
	v^ = x == 1
}

wire_text :: proc(w: ^Wire, t: ^Text) {
	wire_u8(w, &t.n)
	if int(t.n) > MAX_ID {
		w.bad = true
		// A decoded length is cleared so that no caller slices by it.
		if !w.writing {t.n = 0}
		return
	}
	wire_bytes(w, t.b[:int(t.n)])
}

wire_list :: proc(w: ^Wire, l: ^List) {
	wire_u8(w, &l.n)
	if int(l.n) > MAX_LIST {
		w.bad = true
		if !w.writing {l.n = 0}
		return
	}
	for i in 0 ..< int(l.n) {wire_text(w, &l.at[i])}
}

// Every source field except the digest itself.
wire_source_body :: proc(w: ^Wire, s: ^Source) {
	wire_text(w, &s.topic)
	wire_u64(w, &s.task)
	wire_u64(w, &s.revision)
	wire_u64(w, &s.edit_version)
	wire_bytes(w, s.content[:])
	wire_u64(w, &s.device)
	wire_u64(w, &s.inode)
	wire_text(w, &s.handover)
	wire_text(w, &s.source_attempt)
	wire_text(w, &s.source_session)
	wire_u64(w, &s.generation)
	wire_u64(w, &s.fence)
	wire_u64(w, &s.superseded)
	wire_text(w, &s.workflow)
	wire_text(w, &s.resume_step)
	wire_text(w, &s.outcome)
	wire_bool(w, &s.open_claim)
	wire_bool(w, &s.live_lease)
	wire_list(w, &s.required)
	wire_list(w, &s.deliverables)
	wire_list(w, &s.prior)
}

wire_record :: proc(w: ^Wire, r: ^Record) {
	wire_source_body(w, &r.source)
	wire_bytes(w, r.source.digest[:])
	wire_text(w, &r.attempt)
	wire_text(w, &r.session)
	wire_text(w, &r.decision)
	wire_text(w, &r.actor)
	wire_text(w, &r.host)
	wire_u64(w, &r.hops)
	wire_u64(w, &r.generation)
	wire_u64(w, &r.fence)
	phase := u8(r.phase)
	wire_u8(w, &phase)
	if phase > u8(Phase.Settled) {
		w.bad = true
		phase = 0
	}
	if !w.writing {r.phase = Phase(phase)}
	wire_u64(w, &r.reserved_ms)
	wire_u64(w, &r.authorized_ms)
	wire_u64(w, &r.expiry_ms)
	wire_bytes(w, r.verifier[:])
	wire_bytes(w, r.receipt.verifier[:])
	wire_u64(w, &r.receipt.old_fence)
	wire_u64(w, &r.receipt.expiry_ms)
	wire_u64(w, &r.receipt.successor)
	wire_u64(w, &r.receipt.revision)
	wire_u8(w, &r.receipt.disposition)
	wire_bytes(w, r.receipt.payload[:])
	wire_u64(w, &r.receipt.settled_ms)
}

sha256 :: proc(data: []u8) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, d[:])
	return
}

// The digest of the source written into buf, which SOURCE_WIRE_MAX bytes always
// hold. false for a length out of bounds or a short buf, with a zero digest that
// stands for nothing and is never compared. Allocates nothing.
source_digest_checked :: proc(s: Source, buf: []u8) -> (Digest, bool) {
	copy_of := s
	w := Wire{writing = true, out = mem.buffer_from_slice(buf)}
	magic: [len(SOURCE_MAGIC)]u8
	copy(magic[:], SOURCE_MAGIC)
	wire_bytes(&w, magic[:])
	wire_source_body(&w, &copy_of)
	if w.bad {return {}, false}
	return sha256(w.out[:]), true
}

// Zero for a source whose lengths are out of bounds; source_valid refuses it.
source_digest :: proc(s: Source) -> Digest {
	buf: [SOURCE_WIRE_MAX]u8
	digest, _ := source_digest_checked(s, buf[:])
	return digest
}
