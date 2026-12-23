package providertransport

import "core:mem"

// Wire frames between the session owner and the private trust child
// (docs/migration/noko-transport-trust.md). Fixed width big-endian fields,
// checked sums and bounded storage. The pair carries one request and one
// reply, both bound to one generation, destination and auth attempt. No
// pointer, callback, request byte or key ever crosses it.

TRUST_MAGIC :: u32(0x4e545231) // "NTR1"
TRUST_VERSION :: u8(1)
TRUST_KIND_REQUEST :: u8(1)
TRUST_KIND_REPLY :: u8(2)

TRUST_MAX_CERTS :: 16
TRUST_MAX_DER :: 1 << 20

// magic, version, kind, generation, destination, attempt
TRUST_ID_BYTES :: 4 + 1 + 1 + 8 + 1 + 4
TRUST_REQUEST_HEAD :: TRUST_ID_BYTES + 2
TRUST_REQUEST_MAX :: TRUST_REQUEST_HEAD + TRUST_MAX_CERTS * 4 + TRUST_MAX_DER
TRUST_REPLY_BYTES :: TRUST_ID_BYTES + 1

Trust_Id :: struct {
	generation:  u64,
	dest:        Destination,
	attempt:     u32,
}

// Closed verdict codes. Anything else is malformed.
Trust_Verdict :: enum u8 {
	Trusted = 1,
	Denied  = 2,
	Failed  = 3, // the child could not decide
}

@(private)
put_u32 :: proc "contextless" (b: []u8, v: u32) {
	b[0], b[1], b[2], b[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
}

@(private)
get_u32 :: proc "contextless" (b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

@(private)
put_id :: proc "contextless" (b: []u8, kind: u8, id: Trust_Id) {
	put_u32(b[0:], TRUST_MAGIC)
	b[4] = TRUST_VERSION
	b[5] = kind
	put_u32(b[6:], u32(id.generation >> 32))
	put_u32(b[10:], u32(id.generation))
	b[14] = u8(id.dest)
	put_u32(b[15:], id.attempt)
}

// Parses and checks the common identity. A wrong kind, version or magic fails.
@(private)
get_id :: proc "contextless" (b: []u8, kind: u8) -> (id: Trust_Id, ok: bool) {
	if len(b) < TRUST_ID_BYTES || get_u32(b) != TRUST_MAGIC || b[4] != TRUST_VERSION || b[5] != kind { return {}, false }
	id.generation = u64(get_u32(b[6:])) << 32 | u64(get_u32(b[10:]))
	id.dest = Destination(b[14])
	id.attempt = get_u32(b[15:])
	if id.dest == .None || id.dest > .Cursor_Api { return {}, false }
	return id, true
}

// Size of the request for these certificates, or false when a bound is hit.
trust_request_size :: proc "contextless" (certs: [][]u8) -> (n: int, ok: bool) {
	if len(certs) == 0 || len(certs) > TRUST_MAX_CERTS { return 0, false }
	total := 0
	for c in certs {
		if len(c) == 0 || len(c) > TRUST_MAX_DER - total { return 0, false }
		total += len(c)
	}
	return TRUST_REQUEST_HEAD + 4 * len(certs) + total, true
}

// Encodes the leaf-first chain into buf of exactly trust_request_size bytes.
trust_request_encode :: proc "contextless" (buf: []u8, id: Trust_Id, certs: [][]u8) -> bool {
	n, ok := trust_request_size(certs)
	if !ok || len(buf) != n || id.dest == .None { return false }
	put_id(buf, TRUST_KIND_REQUEST, id)
	buf[TRUST_ID_BYTES] = u8(len(certs) >> 8)
	buf[TRUST_ID_BYTES + 1] = u8(len(certs))
	at := TRUST_REQUEST_HEAD
	for c in certs {
		put_u32(buf[at:], u32(len(c)))
		at += 4
		copy(buf[at:], c)
		at += len(c)
	}
	return at == n
}

// Allocates and encodes one request. Fails on a bound, on allocation or on a
// bad identity. The caller wipes and frees with the same allocator.
trust_request_make :: proc(id: Trust_Id, certs: [][]u8, allocator: mem.Allocator) -> (buf: []u8, ok: bool, alloc_failed: bool) {
	n, sized := trust_request_size(certs)
	if !sized { return nil, false, false }
	b, err := make([]u8, n, allocator)
	if err != nil { return nil, false, true }
	if !trust_request_encode(b, id, certs) {
		trust_request_free(b, allocator)
		return nil, false, false
	}
	return b, true, false
}

trust_request_free :: proc(buf: []u8, allocator: mem.Allocator) {
	mem.zero_explicit(raw_data(buf), len(buf))
	delete(buf, allocator)
}

// Decodes exactly one request. The certificate slices alias data. Extra bytes,
// truncation, an empty or oversized chain and a zero length all fail.
trust_request_decode :: proc(data: []u8, certs: ^[TRUST_MAX_CERTS][]u8) -> (id: Trust_Id, count: int, ok: bool) {
	if len(data) < TRUST_REQUEST_HEAD || len(data) > TRUST_REQUEST_MAX { return {}, 0, false }
	idok: bool
	id, idok = get_id(data, TRUST_KIND_REQUEST)
	if !idok { return {}, 0, false }
	count = int(data[TRUST_ID_BYTES]) << 8 | int(data[TRUST_ID_BYTES + 1])
	if count == 0 || count > TRUST_MAX_CERTS { return {}, 0, false }
	at := TRUST_REQUEST_HEAD
	total := 0
	for i in 0 ..< count {
		if len(data) - at < 4 { return {}, 0, false }
		l := int(get_u32(data[at:]))
		at += 4
		if l == 0 || l > TRUST_MAX_DER - total || l > len(data) - at { return {}, 0, false }
		certs[i] = data[at:at + l]
		at += l
		total += l
	}
	if at != len(data) { return {}, 0, false }
	return id, count, true
}

trust_reply_encode :: proc "contextless" (buf: ^[TRUST_REPLY_BYTES]u8, id: Trust_Id, v: Trust_Verdict) {
	put_id(buf[:], TRUST_KIND_REPLY, id)
	buf[TRUST_ID_BYTES] = u8(v)
}

// The reply must be exactly one frame for the expected identity.
trust_reply_decode :: proc "contextless" (data: []u8, want: Trust_Id) -> (v: Trust_Verdict, ok: bool) {
	if len(data) != TRUST_REPLY_BYTES { return .Failed, false }
	id, idok := get_id(data, TRUST_KIND_REPLY)
	if !idok || id != want { return .Failed, false }
	v = Trust_Verdict(data[TRUST_ID_BYTES])
	if v != .Trusted && v != .Denied && v != .Failed { return .Failed, false }
	return v, true
}
