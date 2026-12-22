package runstore

import "core:crypto/sha2"
import rs "../runstate"

@(private)
put_le :: proc "contextless" (dst: []u8, value: u64) {
	for i in 0..<len(dst) {dst[i] = u8((value >> uint(8*i)) & 255)}
}

@(private)
get_le :: proc "contextless" (src: []u8) -> u64 {
	v: u64
	for b, i in src {v |= u64(b) << uint(8*i)}
	return v
}

@(private)
hash_bytes :: proc (data: []u8) -> Digest {
	ctx: sha2.Context_256
	result: Digest
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, result[:])
	return result
}

// Encode only validated metadata in the exact version-one wire layout.
encode_header :: proc (h: rs.Header) -> (out: [HEADER_BYTES]u8, ok: bool) {
	return encode_header_version(h, IMAGE_VERSION_NORMAL)
}

// The version is part of the hashed header bytes. The caller names the image
// version, one of the two in window_image.odin. A monitored header is a normal
// image written as HEADER_VERSION_MONITORED and is never a window image.
@(private)
encode_header_version :: proc (h: rs.Header, version: u16) -> (out: [HEADER_BYTES]u8, ok: bool) {
	if !rs.header_valid(h) {return {}, false}
	if version != IMAGE_VERSION_NORMAL && version != IMAGE_VERSION_WINDOW {return {}, false}
	if h.monitored && version != IMAGE_VERSION_NORMAL {return {}, false}
	copy(out[0:8], transmute([]u8)string("NOKORUN1"))
	wire := u64(version)
	if h.monitored {wire = HEADER_VERSION_MONITORED}
	put_le(out[8:10], wire)
	put_le(out[10:12], FRAME_BYTES)
	put_le(out[12:20], h.identity.run_id)
	for b, i in h.identity.definition {out[20+i] = b}
	for b, i in h.identity.policy {out[52+i] = b}
	put_le(out[84:88], u64(h.limit))
	put_le(out[88:96], h.start_ms)
	put_le(out[96:104], h.deadline_ms)
	put_le(out[104:112], h.stall_ms)
	digest := hash_bytes(out[:112])
	copy(out[112:144], digest[:])
	return out, true
}

// No partial header escapes on failure.
decode_header :: proc (bytes: []u8) -> (h: rs.Header, ok: bool) {
	if len(bytes) != HEADER_BYTES || get_le(bytes[8:10]) == u64(IMAGE_VERSION_WINDOW) {return {}, false}
	return decode_header_any(bytes)
}

// Accepts exactly the known versions. Callers read the version separately.
@(private)
decode_header_any :: proc (bytes: []u8) -> (h: rs.Header, ok: bool) {
	if len(bytes) != HEADER_BYTES || string(bytes[:8]) != "NOKORUN1" ||
	   (get_le(bytes[8:10]) != u64(IMAGE_VERSION_NORMAL) && get_le(bytes[8:10]) != HEADER_VERSION_MONITORED &&
	    get_le(bytes[8:10]) != u64(IMAGE_VERSION_WINDOW)) ||
	   get_le(bytes[10:12]) != FRAME_BYTES {return {}, false}
	digest := hash_bytes(bytes[:112])
	for b, i in digest {if b != bytes[112+i] {return {}, false}}
	h.identity.run_id = get_le(bytes[12:20])
	copy(h.identity.definition[:], bytes[20:52])
	copy(h.identity.policy[:], bytes[52:84])
	h.limit = u32(get_le(bytes[84:88]))
	h.start_ms = get_le(bytes[88:96])
	h.deadline_ms = get_le(bytes[96:104])
	h.stall_ms = get_le(bytes[104:112])
	h.monitored = get_le(bytes[8:10]) == HEADER_VERSION_MONITORED
	if !rs.header_valid(h) {return {}, false}
	return h, true
}

encode_seal :: proc (revision: u64, digest: Digest) -> (out: [SEAL_BYTES]u8, ok: bool) {
	if _, valid := image_size(revision); !valid {return {}, false}
	copy(out[0:8], transmute([]u8)string("NOKOEND1"))
	put_le(out[8:16], revision)
	for b, i in digest {out[16+i] = b}
	hash := hash_bytes(out[:48])
	copy(out[48:80], hash[:])
	return out, true
}

decode_seal :: proc (bytes: []u8, physical_size: u64) -> (revision: u64, digest: Digest, ok: bool) {
	if len(bytes) != SEAL_BYTES || string(bytes[:8]) != "NOKOEND1" {return 0, {}, false}
	r := get_le(bytes[8:16])
	expected_size, valid := image_size(r)
	if !valid || physical_size != expected_size {return 0, {}, false}
	hash := hash_bytes(bytes[:48])
	for b, i in hash {if b != bytes[48+i] {return 0, {}, false}}
	copy(digest[:], bytes[16:48])
	return r, digest, true
}

// Check the envelope and chain digest before any record body is interpreted.
// Semantic validation and replay remain mandatory after this check.
verify_frame_envelope :: proc (frame: []u8, previous: Digest) -> (digest: Digest, ok: bool) {
	return verify_frame_version(frame, previous, IMAGE_VERSION_NORMAL)
}

// The frame version must equal the header version of the same image.
@(private)
verify_frame_version :: proc (frame: []u8, previous: Digest, version: u16) -> (digest: Digest, ok: bool) {
	if len(frame) != FRAME_BYTES || string(frame[:8]) != "NOKOREC1" ||
	   get_le(frame[8:10]) != u64(version) || get_le(frame[10:12]) != 1042 ||
	   get_le(frame[12:14]) != 0 {return {}, false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:1056])
	sha2.final(&ctx, digest[:])
	for b, i in digest {if b != frame[1056+i] {return {}, false}}
	return digest, true
}

// This constructs only the envelope. Callers must first establish that the
// body is the canonical encoding of a validated runstate record.
@(private)
encode_frame_envelope :: proc (body: []u8, previous: Digest, version: u16 = IMAGE_VERSION_NORMAL) -> (frame: [FRAME_BYTES]u8, digest: Digest, ok: bool) {
	if len(body) != 1042 || (version != IMAGE_VERSION_NORMAL && version != IMAGE_VERSION_WINDOW) {return {}, {}, false}
	copy(frame[:8], transmute([]u8)string("NOKOREC1"))
	put_le(frame[8:10], u64(version))
	put_le(frame[10:12], 1042)
	copy(frame[14:1056], body)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:1056])
	sha2.final(&ctx, digest[:])
	copy(frame[1056:], digest[:])
	return frame, digest, true
}
