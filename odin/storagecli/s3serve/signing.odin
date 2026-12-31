package s3serve

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:time"
import sigv4 "../../../vendor/soko/odin/sigv4"

SIGNING_MAGIC :: "NKFS1"
ACCESS_LEN :: 32
SECRET_LEN :: 64
SIGNING_LEN :: len(SIGNING_MAGIC) + ACCESS_LEN + SECRET_LEN + 1
REGION :: "us-east-1"
SKEW_SECONDS :: 60
SIGNATURE_LEN :: 64
SIGNING_SCRATCH_MAX :: 1 << 20

wipe :: proc(data: []u8) {
	if len(data) != 0 {
		mem.zero_explicit(raw_data(data), len(data))
	}
}

lower_hex :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		switch c {
		case '0'..='9', 'a'..='f':
		case: return false
		}
	}
	return true
}

nonzero_hex :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if c != '0' {return true}
	}
	return false
}

// Credentials borrow the caller's private frame for the lifetime of the mount.
credentials :: proc(frame: []u8) -> (sigv4.Credentials, bool) {
	if len(frame) != SIGNING_LEN || string(frame[:len(SIGNING_MAGIC)]) != SIGNING_MAGIC ||
	   frame[SIGNING_LEN-1] != '\n' {
		return {}, false
	}
	id := string(frame[len(SIGNING_MAGIC):len(SIGNING_MAGIC)+ACCESS_LEN])
	secret := string(frame[len(SIGNING_MAGIC)+ACCESS_LEN:SIGNING_LEN-1])
	if !lower_hex(id) || !lower_hex(secret) || !nonzero_hex(id) || !nonzero_hex(secret) {
		return {}, false
	}
	return {access_key_id = id, secret_access_key = secret}, true
}

// Fixed-width UTC digits. A second-round rendering also rejects any calendar
// normalization before it can reach the signer.
timestamp :: proc(s: string) -> (i64, bool) {
	if len(s) != 16 || s[8] != 'T' || s[15] != 'Z' {
		return 0, false
	}
	for c, i in transmute([]u8)s {
		if i != 8 && i != 15 && (c < '0' || c > '9') {
			return 0, false
		}
	}
	digits :: proc(s: string) -> int {
		n := 0
		for c in transmute([]u8)s {n = n*10 + int(c-'0')}
		return n
	}
	t, ok := time.components_to_time(
		digits(s[:4]), digits(s[4:6]), digits(s[6:8]),
		digits(s[9:11]), digits(s[11:13]), digits(s[13:15]),
	)
	if !ok {return 0, false}
	sec := time.to_unix_seconds(t)
	canonical, err := sigv4.format_timestamp(sec)
	return sec, err == .None && equal(string(canonical[:]), s)
}

equal :: proc(a, b: string) -> bool {
	return len(a) == len(b) && crypto.compare_constant_time(transmute([]u8)a, transmute([]u8)b) == 1
}

// Reject an invalid date, payload mode or scope before waiting for the body.
// The credential ID and exact Authorization are checked against the signer.
signing_head :: proc(head: Head, now_ns, begin_ns, end_ns: i64) -> (i64, bool) {
	date := head.fields[.Date]
	sec, ok := timestamp(date)
	now := now_ns / 1_000_000_000
	if !ok || sec < now-SKEW_SECONDS || sec > now+SKEW_SECONDS ||
	   sec < begin_ns/1_000_000_000 || sec > (end_ns-1)/1_000_000_000 {
		return 0, false
	}
	hash := head.fields[.Hash]
	if len(hash) != 64 || !lower_hex(hash) {
		return 0, false
	}
	auth := head.fields[.Authorization]
	start :: sigv4.ALGORITHM + " Credential="
	scope :: "/" + REGION + "/s3/aws4_request, SignedHeaders="
	mandatory :: "host;x-amz-content-sha256;x-amz-date"
	signed := mandatory if .Type not_in head.present else "content-type;" + mandatory
	sig :: ", Signature="
	at := len(start) + ACCESS_LEN
	if len(auth) != at+1+8+len(scope)+len(signed)+len(sig)+SIGNATURE_LEN ||
	   !strings.has_prefix(auth, start) || !lower_hex(auth[len(start):at]) || auth[at] != '/' ||
	   auth[at+1:at+9] != date[:8] {
		return 0, false
	}
	at += 9
	if auth[at:at+len(scope)] != scope {
		return 0, false
	}
	at += len(scope)
	return sec, auth[at:at+len(signed)] == signed &&
		strings.has_prefix(auth[at+len(signed):], sig) &&
		lower_hex(auth[len(auth)-SIGNATURE_LEN:])
}

Signatures :: struct {
	used: [CONNECTION_MAX][SIGNATURE_LEN]u8,
	count: int,
}

// Soko uses the caller's allocator for the signing work and owned result.
// A private arena lets us wipe all of its heap scratch in one operation.
authenticate :: proc(
	head: Head, body: []u8, creds: sigv4.Credentials, sec: i64,
	scratch: []u8, seen: ^Signatures,
) -> int {
	defer wipe(scratch)
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	allocator := mem.arena_allocator(&arena)
	fields := [2]sigv4.Header{{"host", head.fields[.Host]}, {"content-type", head.fields[.Type]}}
	count := 2 if .Type in head.present else 1
	signed, err := sigv4.sign_request(
		{method = head.method, uri = head.target, headers = fields[:count]},
		creds, REGION, sigv4.payload_body(body), sec, allocator,
	)
	if err != .None {
		return 503
	}
	defer sigv4.signed_head_destroy(&signed)

	matched := 0
	for h in signed.headers {
		switch h.name {
		case "authorization": if equal(h.value, head.fields[.Authorization]) {matched += 1}
		case "x-amz-content-sha256": if equal(h.value, head.fields[.Hash]) {matched += 1}
		case "x-amz-date": if equal(h.value, head.fields[.Date]) {matched += 1}
		}
	}
	if matched != 3 {
		return 403
	}
	auth := head.fields[.Authorization]
	sig := auth[len(auth)-SIGNATURE_LEN:]
	for i in 0 ..< seen.count {
		if equal(sig, string(seen.used[i][:])) {
			return 403
		}
	}
	if seen.count == CONNECTION_MAX {
		return 503
	}
	copy(seen.used[seen.count][:], sig)
	seen.count += 1
	return 0
}
