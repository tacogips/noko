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

@(private)
header_magic :: proc "contextless" (c: Contract) -> string {return "NOKORUN2" if c == .V2 else "NOKORUN1"}
@(private)
frame_magic :: proc "contextless" (c: Contract) -> string {return "NOKOREC2" if c == .V2 else "NOKOREC1"}
@(private)
seal_magic :: proc "contextless" (c: Contract) -> string {return "NOKOEND2" if c == .V2 else "NOKOEND1"}
@(private)
wire_version :: proc "contextless" (c: Contract) -> u64 {return 2 if c == .V2 else 1}
@(private)
contract_known :: proc "contextless" (c: Contract) -> bool {return c == .V1 || c == .V2}

// The only supported (contract, image mode, monitored) rows. Every other
// combination, including unknown enum values, is refused.
@(private)
format_valid :: proc "contextless" (contract: Contract, mode: Image_Mode, monitored: bool, commands := false) -> bool {
	switch contract {
	case .V1:
		if commands {return mode == .Normal && !monitored}
		return mode == .Normal || (mode == .Window && !monitored)
	case .V2: return mode == .Normal && !monitored && !commands
	}
	return false
}

// Encode only validated metadata of a normal image. The default is the exact
// version-one layout. A version two header is never monitored.
encode_header :: proc (h: rs.Header, contract := Contract.V1) -> (out: [HEADER_BYTES]u8, ok: bool) {
	if h.watch != .Off || !format_valid(contract, .Normal, h.monitored, h.commands) {return {}, false}
	version := wire_version(contract)
	if h.monitored {version = HEADER_VERSION_MONITORED}
	if h.commands {version = HEADER_VERSION_COMMAND}
	if h.dynamic_items {version = HEADER_VERSION_DYNAMIC}
	return encode_header_wire(h, header_magic(contract), version)
}

// The version is part of the hashed header bytes. The caller names the version
// one image version, one of the two in window_image.odin. A monitored header is
// a normal image written as HEADER_VERSION_MONITORED and is never a window image.
@(private)
encode_header_version :: proc (h: rs.Header, version: u16) -> (out: [HEADER_BYTES]u8, ok: bool) {
	if version == IMAGE_VERSION_NORMAL {return encode_header(h)}
	if version != IMAGE_VERSION_WINDOW || h.monitored || h.commands || h.watch != .Off {return {}, false}
	return encode_header_wire(h, header_magic(.V1), u64(version))
}

@(private)
encode_header_wire :: proc (h: rs.Header, magic: string, wire: u64, frame_bytes := FRAME_BYTES) -> (out: [HEADER_BYTES]u8, ok: bool) {
	// The normal and window headers cannot preserve a prompt repair receipt.
	if !rs.header_valid(h) || h.prompt_retry {return {}, false}
	copy(out[0:8], transmute([]u8)magic)
	put_le(out[8:10], wire)
	put_le(out[10:12], u64(frame_bytes))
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

// Accept only a version-one header without a command step: versions 1 and 2.
// No partial header escapes on failure.
decode_header :: proc (bytes: []u8) -> (h: rs.Header, ok: bool) {
	header, contract, valid := decode_header_any(bytes)
	if !valid || contract != .V1 || header.commands {return {}, false}
	return header, true
}

// Accept either contract of a non-window image and report which one the hashed
// bytes declare. No partial header escapes on failure.
decode_header_any :: proc (bytes: []u8) -> (h: rs.Header, contract: Contract, ok: bool) {
	header, found, mode, valid := decode_header_row(bytes)
	if !valid || mode != .Normal {return {}, {}, false}
	return header, found, true
}

// The one full-row header decoder. The V1 tag admits the normal, monitored,
// window and command versions. The V2 tag admits only version 2 and is never monitored.
@(private)
decode_header_row :: proc (bytes: []u8) -> (h: rs.Header, contract: Contract, mode: Image_Mode, ok: bool) {
	if len(bytes) != HEADER_BYTES || get_le(bytes[10:12]) != FRAME_BYTES {return {}, {}, {}, false}
	switch string(bytes[:8]) {
	case "NOKORUN1": contract = .V1
	case "NOKORUN2": contract = .V2
	case: return {}, {}, {}, false
	}
	version := get_le(bytes[8:10])
	switch {
	case version == wire_version(contract):
	case contract == .V1 && version == HEADER_VERSION_MONITORED: h.monitored = true
	case contract == .V1 && version == u64(IMAGE_VERSION_WINDOW): mode = .Window
	case contract == .V1 && version == HEADER_VERSION_COMMAND: h.commands = true
	case contract == .V1 && version == HEADER_VERSION_DYNAMIC: h.commands, h.dynamic_items = true, true
	case: return {}, {}, {}, false
	}
	digest := hash_bytes(bytes[:112])
	for b, i in digest {if b != bytes[112+i] {return {}, {}, {}, false}}
	read_header_body(bytes, &h)
	if !rs.header_valid(h) {return {}, {}, {}, false}
	return h, contract, mode, true
}

@(private)
read_header_body :: proc "contextless" (bytes: []u8, h: ^rs.Header) {
	h.identity.run_id = get_le(bytes[12:20])
	copy(h.identity.definition[:], bytes[20:52])
	copy(h.identity.policy[:], bytes[52:84])
	h.limit = u32(get_le(bytes[84:88]))
	h.start_ms = get_le(bytes[88:96])
	h.deadline_ms = get_le(bytes[96:104])
	h.stall_ms = get_le(bytes[104:112])
}

encode_seal :: proc (revision: u64, digest: Digest, contract := Contract.V1) -> (out: [SEAL_BYTES]u8, ok: bool) {
	if _, valid := image_size(revision); !valid || !contract_known(contract) {return {}, false}
	copy(out[0:8], transmute([]u8)seal_magic(contract))
	put_le(out[8:16], revision)
	for b, i in digest {out[16+i] = b}
	hash := hash_bytes(out[:48])
	copy(out[48:80], hash[:])
	return out, true
}

decode_seal :: proc (bytes: []u8, physical_size: u64, contract := Contract.V1) -> (revision: u64, digest: Digest, ok: bool) {
	if len(bytes) != SEAL_BYTES {return 0, {}, false}
	rev := get_le(bytes[8:16])
	expected_size, valid := image_size(rev)
	if !valid || physical_size != expected_size {return 0, {}, false}
	return decode_seal_body(bytes, contract)
}

@(private)
decode_seal_body :: proc(bytes: []u8, contract: Contract) -> (u64, Digest, bool) {
	if len(bytes) != SEAL_BYTES || !contract_known(contract) || string(bytes[:8]) != seal_magic(contract) {
		return 0, {}, false
	}
	hash := hash_bytes(bytes[:48])
	for b, i in hash {if b != bytes[48+i] {return 0, {}, false}}
	digest: Digest
	copy(digest[:], bytes[16:48])
	return get_le(bytes[8:16]), digest, true
}

// Check the envelope and chain digest before any record body is interpreted.
// Semantic validation and replay remain mandatory after this check.
verify_frame_envelope :: proc (frame: []u8, previous: Digest, contract := Contract.V1) -> (digest: Digest, ok: bool) {
	if !contract_known(contract) {return {}, false}
	return verify_frame_wire(frame, previous, frame_magic(contract), wire_version(contract))
}

// Window frames carry the version of their header under the version one tag.
@(private)
verify_frame_version :: proc (frame: []u8, previous: Digest, version: u16) -> (digest: Digest, ok: bool) {
	if version != IMAGE_VERSION_NORMAL && version != IMAGE_VERSION_WINDOW {return {}, false}
	return verify_frame_wire(frame, previous, frame_magic(.V1), u64(version))
}

// Digest input that a read block already holds in one piece: the previous
// frame's stored digest, then this frame's digested bytes.
@(private)
CHAINED_BYTES :: size_of(Digest)+1056

// One frame's envelope and chain digest. `chained`, when given, is the
// CHAINED_BYTES that end where the frame's digest begins, so that both parts
// reach the hash in one update. Its first 32 bytes must equal `previous`, which
// the caller computed and verified itself.
@(private)
verify_frame_wire :: proc (frame: []u8, previous: Digest, magic: string, version: u64, chained: []u8 = nil) -> (digest: Digest, ok: bool) {
	when ODIN_TEST {frame_checks += 1}
	if len(frame) != FRAME_BYTES || string(frame[:8]) != magic ||
	   get_le(frame[8:10]) != version || get_le(frame[10:12]) != 1042 ||
	   get_le(frame[12:14]) != 0 {return {}, false}
	prior := previous
	if chained != nil && (len(chained) != CHAINED_BYTES || string(chained[:size_of(Digest)]) != string(prior[:])) {return {}, false}
	when ODIN_TEST {
		frame_hash_intervals += 1
		start := cost_start()
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	if chained != nil {
		hash_frame_input(&ctx, chained)
	} else {
		hash_frame_input(&ctx, prior[:])
		hash_frame_input(&ctx, frame[:1056])
	}
	sha2.final(&ctx, digest[:])
	when ODIN_TEST {cost_add(&frame_hash_ns, start)}
	for b, i in digest {if b != frame[1056+i] {return {}, false}}
	return digest, true
}

@(private)
hash_frame_input :: proc (ctx: ^sha2.Context_256, data: []u8) {
	when ODIN_TEST {
		frame_inputs += 1
		frame_input_bytes += len(data)
	}
	sha2.update(ctx, data)
}

// This constructs only the envelope. Callers must first establish that the
// body is the canonical encoding of a validated runstate record.
@(private)
encode_frame_envelope :: proc (body: []u8, previous: Digest, contract := Contract.V1) -> (frame: [FRAME_BYTES]u8, digest: Digest, ok: bool) {
	if !contract_known(contract) {return {}, {}, false}
	return encode_frame_wire(body, previous, frame_magic(contract), wire_version(contract))
}

@(private)
encode_frame_version :: proc (body: []u8, previous: Digest, version: u16) -> (frame: [FRAME_BYTES]u8, digest: Digest, ok: bool) {
	if version != IMAGE_VERSION_NORMAL && version != IMAGE_VERSION_WINDOW {return {}, {}, false}
	return encode_frame_wire(body, previous, frame_magic(.V1), u64(version))
}

@(private)
encode_frame_wire :: proc (body: []u8, previous: Digest, magic: string, version: u64) -> (frame: [FRAME_BYTES]u8, digest: Digest, ok: bool) {
	if len(body) != 1042 {return {}, {}, false}
	copy(frame[:8], transmute([]u8)magic)
	put_le(frame[8:10], version)
	put_le(frame[10:12], 1042)
	copy(frame[14:1056], body)
	when ODIN_TEST {
		frame_encodes += 1
		start := cost_start()
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prior := previous
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, frame[:1056])
	sha2.final(&ctx, digest[:])
	when ODIN_TEST {cost_add(&frame_encode_ns, start)}
	copy(frame[1056:], digest[:])
	return frame, digest, true
}
