package runstore

// Version two family journal. One selected parent journal embeds the child
// history. The magic, version, frame size and seal differ from version one,
// so neither reader can interpret the other's file. Existing codecs, layouts
// and limits stay unchanged.

import "core:crypto/sha2"
import rs "../runstate"
import fc "../flowcore"

FAMILY_VERSION :: 2
FAMILY_POLICY_VERSION :: 1
FAMILY_HEADER_BYTES :: 288
FAMILY_BODY_BYTES :: 2430
FAMILY_FRAME_BYTES :: 2476
FAMILY_MAX_IMAGE_BYTES :: 10139588

@(private)
FAMILY_LINK_BYTES :: 242

#assert(rs.MAX_REVISION == 4096)
#assert(FAMILY_MAX_IMAGE_BYTES == FAMILY_HEADER_BYTES + SEAL_BYTES + 4095*FAMILY_FRAME_BYTES)
#assert(FAMILY_FRAME_BYTES == 14 + FAMILY_BODY_BYTES + 32)
#assert(FAMILY_BODY_BYTES == 104 + FAMILY_LINK_BYTES + 2*1042)
#assert(u8(rs.Family_Op.Parent) == 0 && u8(rs.Family_Op.Reserve_Call) == 1 && u8(rs.Family_Op.Start_Child) == 2 && u8(rs.Family_Op.Child) == 3 && u8(rs.Family_Op.Publish_Call) == 4 && u8(rs.Family_Op.Stop) == 5)
#assert(u8(rs.Link_Phase.None) == 0 && u8(rs.Link_Phase.Reserved) == 1 && u8(rs.Link_Phase.Started) == 2 && u8(rs.Link_Phase.Settled) == 3 && u8(rs.Link_Phase.Consumed) == 4)

// Pins that the host binds into the header and the policy digests. The store
// directory identity and boot stop a copied or swapped store from being reused.
Family_Pins :: struct {
	device, inode, boot: u64,
	policy_version, parent_length, child_length: u32,
}

// The checked header of a family journal.
Family_Image_Header :: struct {
	family: rs.Family_Header,
	pins: Family_Pins,
}

// Both plans are compiled once by the host and stay immutable for the cursor.
Family_Plans :: struct {
	parent, child: ^fc.Plan,
}

@(private)
Policy_Writer :: struct {
	buf: [512]u8,
	n: int,
}

@(private)
policy_put :: proc "contextless" (w: ^Policy_Writer, data: []u8) {
	copy(w.buf[w.n:], data)
	w.n += len(data)
}

@(private)
policy_u64 :: proc "contextless" (w: ^Policy_Writer, value: u64) {
	put_le(w.buf[w.n:w.n+8], value)
	w.n += 8
}

// Domain separated policy digest. It covers every pin except the two policy
// digests themselves, so a changed pin changes both member identities.
family_policy :: proc(header: rs.Family_Header, pins: Family_Pins, child: bool) -> Digest {
	w: Policy_Writer
	h := header
	policy_put(&w, transmute([]u8)string("noko.runfamily.policy.v1"))
	role := u64(1)
	if child {role = 2}
	policy_u64(&w, role)
	policy_u64(&w, h.root.identity.run_id)
	policy_put(&w, h.root.identity.definition[:])
	policy_put(&w, h.child_definition[:])
	policy_u64(&w, u64(h.root.limit))
	policy_u64(&w, h.root.start_ms)
	policy_u64(&w, h.root.deadline_ms)
	policy_u64(&w, u64(h.input.size))
	policy_put(&w, h.input.hash[:])
	policy_u64(&w, u64(h.call_step))
	policy_u64(&w, pins.device)
	policy_u64(&w, pins.inode)
	policy_u64(&w, pins.boot)
	policy_u64(&w, u64(pins.policy_version))
	policy_u64(&w, u64(pins.parent_length))
	policy_u64(&w, u64(pins.child_length))
	return hash_bytes(w.buf[:w.n])
}

// Fill both policy digests from the other pins. The host calls this once.
family_bind_policy :: proc(h: ^rs.Family_Header, pins: Family_Pins) {
	h.root.identity.policy = family_policy(h^, pins, false)
	h.child_policy = family_policy(h^, pins, true)
}

family_pins_valid :: proc "contextless" (p: Family_Pins) -> bool {
	return p.device != 0 && p.inode != 0 && p.policy_version == FAMILY_POLICY_VERSION &&
	       p.parent_length > 0 && p.child_length > 0
}

family_image_header_valid :: proc(h: Family_Image_Header) -> bool {
	return rs.family_header_valid(h.family) && family_pins_valid(h.pins) &&
	       h.family.root.identity.policy == family_policy(h.family, h.pins, false) &&
	       h.family.child_policy == family_policy(h.family, h.pins, true)
}

family_image_size :: proc "contextless" (revision: u64) -> (u64, bool) {
	if revision == 0 || revision > rs.MAX_REVISION {return 0, false}
	return FAMILY_HEADER_BYTES + SEAL_BYTES + (revision-1)*FAMILY_FRAME_BYTES, true
}

encode_family_header :: proc(h: Family_Image_Header) -> (out: [FAMILY_HEADER_BYTES]u8, ok: bool) {
	if !family_image_header_valid(h) {return {}, false}
	f := h.family
	root := f.root
	copy(out[0:8], transmute([]u8)string("NOKOFAM1"))
	put_le(out[8:10], FAMILY_VERSION)
	put_le(out[10:12], FAMILY_FRAME_BYTES)
	put_le(out[12:20], root.identity.run_id)
	copy(out[20:52], root.identity.definition[:])
	copy(out[52:84], root.identity.policy[:])
	put_le(out[84:88], u64(root.limit))
	put_le(out[88:96], root.start_ms)
	put_le(out[96:104], root.deadline_ms)
	copy(out[112:144], f.child_definition[:])
	copy(out[144:176], f.child_policy[:])
	put_le(out[176:180], u64(f.input.size))
	copy(out[180:212], f.input.hash[:])
	put_le(out[212:216], u64(f.call_step))
	put_le(out[216:224], h.pins.device)
	put_le(out[224:232], h.pins.inode)
	put_le(out[232:240], h.pins.boot)
	put_le(out[240:244], u64(h.pins.policy_version))
	put_le(out[244:248], u64(h.pins.parent_length))
	put_le(out[248:252], u64(h.pins.child_length))
	digest := hash_bytes(out[:256])
	copy(out[256:288], digest[:])
	return out, true
}

// A known version-one magic or another family version is Unsupported and never
// falls back. Every other defect is Corrupt. No partial header escapes.
decode_family_header :: proc(bytes: []u8) -> (h: Family_Image_Header, reason: Reason) {
	if len(bytes) != FAMILY_HEADER_BYTES {return {}, .Corrupt}
	if string(bytes[:8]) == "NOKORUN1" {return {}, .Unsupported}
	if string(bytes[:8]) != "NOKOFAM1" {return {}, .Corrupt}
	if get_le(bytes[8:10]) != FAMILY_VERSION {return {}, .Unsupported}
	digest := hash_bytes(bytes[:256])
	for b, i in digest {if b != bytes[256+i] {return {}, .Corrupt}}
	if get_le(bytes[10:12]) != FAMILY_FRAME_BYTES || get_le(bytes[104:112]) != 0 || get_le(bytes[252:256]) != 0 {return {}, .Corrupt}
	h.family.root.identity.run_id = get_le(bytes[12:20])
	copy(h.family.root.identity.definition[:], bytes[20:52])
	copy(h.family.root.identity.policy[:], bytes[52:84])
	h.family.root.limit = u32(get_le(bytes[84:88]))
	h.family.root.start_ms = get_le(bytes[88:96])
	h.family.root.deadline_ms = get_le(bytes[96:104])
	copy(h.family.child_definition[:], bytes[112:144])
	copy(h.family.child_policy[:], bytes[144:176])
	h.family.input.size = u32(get_le(bytes[176:180]))
	copy(h.family.input.hash[:], bytes[180:212])
	h.family.call_step = u32(get_le(bytes[212:216]))
	h.pins.device = get_le(bytes[216:224])
	h.pins.inode = get_le(bytes[224:232])
	h.pins.boot = get_le(bytes[232:240])
	h.pins.policy_version = u32(get_le(bytes[240:244]))
	h.pins.parent_length = u32(get_le(bytes[244:248]))
	h.pins.child_length = u32(get_le(bytes[248:252]))
	if !family_image_header_valid(h) {return {}, .Corrupt}
	return h, .None
}

encode_family_seal :: proc(revision: u64, digest: Digest) -> (out: [SEAL_BYTES]u8, ok: bool) {
	if _, valid := family_image_size(revision); !valid {return {}, false}
	copy(out[0:8], transmute([]u8)string("NOKOFEN1"))
	put_le(out[8:16], revision)
	for b, i in digest {out[16+i] = b}
	hash := hash_bytes(out[:48])
	copy(out[48:80], hash[:])
	return out, true
}

decode_family_seal :: proc(bytes: []u8, physical_size: u64) -> (revision: u64, digest: Digest, ok: bool) {
	if len(bytes) != SEAL_BYTES || string(bytes[:8]) != "NOKOFEN1" {return 0, {}, false}
	r := get_le(bytes[8:16])
	expected_size, valid := family_image_size(r)
	if !valid || physical_size != expected_size {return 0, {}, false}
	hash := hash_bytes(bytes[:48])
	for b, i in hash {if b != bytes[48+i] {return 0, {}, false}}
	copy(digest[:], bytes[16:48])
	return r, digest, true
}

verify_family_frame_envelope :: proc(frame: []u8, previous: Digest) -> (digest: Digest, ok: bool) {
	if len(frame) != FAMILY_FRAME_BYTES || string(frame[:8]) != "NOKOFRC1" ||
	   get_le(frame[8:10]) != FAMILY_VERSION || get_le(frame[10:12]) != FAMILY_BODY_BYTES ||
	   get_le(frame[12:14]) != 0 {return {}, false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:FAMILY_FRAME_BYTES-32])
	sha2.final(&ctx, digest[:])
	for b, i in digest {if b != frame[FAMILY_FRAME_BYTES-32+i] {return {}, false}}
	return digest, true
}

// Constructs only the envelope of an already canonical body.
@(private)
encode_family_frame :: proc(body: []u8, previous: Digest) -> (frame: [FAMILY_FRAME_BYTES]u8, digest: Digest, ok: bool) {
	if len(body) != FAMILY_BODY_BYTES {return {}, {}, false}
	copy(frame[:8], transmute([]u8)string("NOKOFRC1"))
	put_le(frame[8:10], FAMILY_VERSION)
	put_le(frame[10:12], FAMILY_BODY_BYTES)
	copy(frame[14:14+FAMILY_BODY_BYTES], body)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:FAMILY_FRAME_BYTES-32])
	sha2.final(&ctx, digest[:])
	copy(frame[FAMILY_FRAME_BYTES-32:], digest[:])
	return frame, digest, true
}

@(private)
write_link :: proc "contextless" (dst: []u8, v: rs.Link) {
	dst[0] = u8(v.phase)
	put_le(dst[1:5], u64(v.ordinal))
	write_key(dst[5:109], v.key)
	write_identity(dst[109:181], v.child)
	put_le(dst[181:189], v.reserved)
	put_le(dst[189:197], v.started)
	put_le(dst[197:205], v.settled)
	write_ref(dst[205:241], v.sink)
	dst[241] = u8(v.cause)
}

@(private)
read_link :: proc "contextless" (src: []u8) -> (v: rs.Link, ok: bool) {
	if len(src) != FAMILY_LINK_BYTES || src[0] > u8(rs.Link_Phase.Consumed) || src[241] > u8(rs.Cause.Out_Of_Memory) {return {}, false}
	v.phase = rs.Link_Phase(src[0])
	v.ordinal = u32(get_le(src[1:5]))
	v.key = read_key(src[5:109])
	v.child = read_identity(src[109:181])
	v.reserved = get_le(src[181:189])
	v.started = get_le(src[189:197])
	v.settled = get_le(src[197:205])
	v.sink = read_ref(src[205:241])
	v.cause = rs.Cause(src[241])
	return v, true
}

// Serialize the fixed family body. This is not a semantic validator.
@(private)
write_family_body :: proc "contextless" (v: rs.Family_Record) -> (out: [FAMILY_BODY_BYTES]u8) {
	write_identity(out[0:72], v.identity)
	put_le(out[72:80], v.expected)
	put_le(out[80:88], v.revision)
	put_le(out[88:96], v.now_ms)
	out[96] = u8(v.op)
	if v.has_parent {out[97] = 1}
	if v.has_child {out[98] = 1}
	put_le(out[100:104], u64(v.charged))
	write_link(out[104:104+FAMILY_LINK_BYTES], v.link)
	parent := write_record_body(v.parent)
	child := write_record_body(v.child)
	copy(out[346:1388], parent[:])
	copy(out[1388:2430], child[:])
	return
}

// Checks tags and the canonical empty form of an unused member record.
@(private)
read_family_body :: proc "contextless" (src: []u8) -> (v: rs.Family_Record, ok: bool) {
	if len(src) != FAMILY_BODY_BYTES || src[96] > u8(rs.Family_Op.Stop) || src[97] > 1 || src[98] > 1 || src[99] != 0 {return {}, false}
	v.identity = read_identity(src[0:72])
	v.expected, v.revision, v.now_ms = get_le(src[72:80]), get_le(src[80:88]), get_le(src[88:96])
	v.op = rs.Family_Op(src[96])
	v.has_parent, v.has_child = src[97] == 1, src[98] == 1
	v.charged = u32(get_le(src[100:104]))
	link, link_ok := read_link(src[104:104+FAMILY_LINK_BYTES])
	if !link_ok {return {}, false}
	v.link = link
	parent_record, parent_ok := read_record_body(src[346:1388])
	if !parent_ok {return {}, false}
	child_record, child_ok := read_record_body(src[1388:2430])
	if !child_ok {return {}, false}
	v.parent, v.child = parent_record, child_record
	if (!v.has_parent && v.parent != (rs.Record{})) || (!v.has_child && v.child != (rs.Record{})) {return {}, false}
	return v, true
}

// Envelope level fold of one journal. It owns the link chain, the member
// revision chains and the charge. Replay through the public family decisions
// remains mandatory for the full semantics.
@(private)
Family_Fold :: struct {
	parent_rev, child_rev: u64,
	charged: u32,
	link: rs.Link,
	terminal: rs.Terminal,
	done: bool,
}

@(private)
family_fold_start :: proc "contextless" () -> Family_Fold {
	return {parent_rev = 1}
}

// A final stop at the last revision names an exhausted family. The member
// record carries the marker at its own, smaller revision, so check the rest of
// its canonical form with the marker removed.
@(private)
member_slots_ok :: proc "contextless" (r: rs.Record, h: rs.Header, family_rev: u64) -> bool {
	q := r
	if q.event.reason == .Exhausted {
		if family_rev != rs.MAX_REVISION {return false}
		q.event = {op = .Poll}
	}
	if !canonical_record_slots(q, h, r.revision) {return false}
	return r.terminal.cause == .None || canonical_terminal(r.terminal, h, r.revision)
}

@(private)
family_fold_record :: proc(f: ^Family_Fold, h: rs.Family_Header, r: rs.Family_Record, rev: u64) -> bool {
	if f.done || rev < 2 || r.identity != h.root.identity || r.expected != rev-1 || r.revision != rev {return false}
	ch := rs.family_child_header(h)
	if r.charged < f.charged || r.charged-f.charged > 2 || r.charged > h.root.limit {return false}
	parent_end := r.has_parent && r.parent.terminal.cause != .None
	switch r.op {
	case .Parent, .Reserve_Call, .Publish_Call:
		if !r.has_parent || r.has_child {return false}
	case .Start_Child:
		if r.has_child || (r.has_parent && !parent_end) {return false}
	case .Child:
		if !r.has_parent && !r.has_child {return false}
		if r.has_parent && !parent_end {return false}
	case .Stop:
		if !r.has_parent || !parent_end {return false}
	}
	if r.has_child && f.child_rev == 0 {return false}
	if r.has_parent {
		p := r.parent
		if p.identity != h.root.identity || p.expected != f.parent_rev || p.revision != f.parent_rev+1 || !member_slots_ok(p, h.root, rev) {return false}
		f.parent_rev = p.revision
	}
	if r.has_child {
		c := r.child
		if c.identity != ch.identity || c.expected != f.child_rev || c.revision != f.child_rev+1 || !member_slots_ok(c, ch, rev) {return false}
		if parent_end && c.terminal.cause == .None {return false}
		f.child_rev = c.revision
	}
	prev := f.link
	want := prev
	issued: u32
	switch r.op {
	case .Parent:
		issued = r.parent.issued_count
		if r.link != prev {return false}
	case .Stop:
		if r.link != prev {return false}
	case .Reserve_Call:
		l := r.link
		if prev.phase != .None || l.phase != .Reserved || l.key == (rs.Key{}) || l.child != ch.identity || l.ordinal != 1 ||
		   l.reserved != rev || l.started != 0 || l.settled != 0 || l.sink != (rs.Ref{}) || l.cause != .None {return false}
	case .Start_Child:
		if r.has_parent {
			if r.link != prev {return false}
		} else {
			want.phase, want.started = .Started, rev
			if prev.phase != .Reserved || r.link != want {return false}
			issued = 1
			f.child_rev = 1
		}
	case .Child:
		if r.has_parent {
			if r.link != prev {return false}
		} else {
			if prev.phase != .Started {return false}
			issued = r.child.issued_count
			if r.child.terminal.cause != .None {
				want.phase, want.settled = .Settled, rev
				want.sink, want.cause = r.child.terminal.sink, r.child.terminal.cause
			}
			if r.link != want {return false}
		}
	case .Publish_Call:
		want.phase = .Consumed
		if prev.phase != .Settled || r.link != want {return false}
	}
	if r.charged != f.charged+issued {return false}
	f.charged, f.link = r.charged, r.link
	if parent_end {f.done, f.terminal = true, r.parent.terminal}
	return true
}
