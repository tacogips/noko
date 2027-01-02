package soc_effects

import "core:crypto/hash"
import "core:strings"
import "core:unicode/utf8"
import http "../../../vendor/odin-http-client/odin/http"
import transport "../transport"
import secret "../secret"

@(private)
frame :: proc(h: ^hash.Context, data: []u8) {
	n := u64le(len(data))
	hash.update(h, (cast(^[8]u8)&n)[:])
	hash.update(h, data)
}

@(private)
text_frame :: proc(h: ^hash.Context, value: string) {
	frame(h, transmute([]u8)value)
}

@(private)
number_frame :: proc(h: ^hash.Context, value: u64) {
	n := u64le(value)
	frame(h, (cast(^[8]u8)&n)[:])
}

@(private)
finish :: proc(h: ^hash.Context) -> Digest {
	digest: Digest
	hash.final(h, digest[:])
	return digest
}

@(private)
valid_access :: proc(access: Access) -> bool {
	return access.family >= .X && access.family <= .Meta_Marketing && access.operation != 0 &&
		access.owner != {} && access.rights != {} && access.generation != {}
}

// A family adapter must narrow these hosts to the exact one bound in policy.
host_allowed :: proc(family: Family, host: string) -> bool {
	switch family {
	case .Invalid: return false
	case .X: return host == "api.x.com" || host == "api.twitter.com"
	case .YouTube: return host == "www.googleapis.com"
	case .Thread: return host == "graph.threads.com"
	case .Instagram: return host == "graph.facebook.com" || host == "graph.instagram.com" || host == "rupload.facebook.com"
	case .TikTok_Business: return host == "business-api.tiktok.com"
	case .Google_Marketing:
		return host == "googleads.googleapis.com" || host == "adsense.googleapis.com" ||
			host == "admob.googleapis.com" || host == "analyticsdata.googleapis.com" ||
			host == "www.googleapis.com" || host == "searchconsole.googleapis.com"
	case .Google_Analytics:
		return host == "analyticsadmin.googleapis.com" || host == "analyticsdata.googleapis.com" ||
			host == "tagmanager.googleapis.com" || host == "www.googleapis.com"
	case .Meta_Marketing: return host == "graph.facebook.com"
	}
	return false
}

@(private)
safe_id :: proc(id: string) -> bool {
	if len(id) > MAX_ID || !utf8.valid_string(id) {return false}
	for byte in transmute([]u8)id {
		if byte <= 32 || byte == 127 {return false}
	}
	return true
}

@(private)
valid_target :: proc(target: string) -> bool {
	if len(target) == 0 || len(target) > MAX_TARGET || target[0] != '/' ||
	   strings.has_prefix(target, "//") {return false}
	part := target
	if query := strings.index_byte(part, '?'); query >= 0 {part = part[:query]}
	for len(part) > 0 {
		end := strings.index_byte(part, '/')
		if end < 0 {end = len(part)}
		if part[:end] == "." || part[:end] == ".." {return false}
		if end == len(part) {break}
		part = part[end+1:]
	}
	for index := 0; index < len(target); index += 1 {
		byte := target[index]
		if byte <= 32 || byte >= 127 || byte == '#' || byte == '\\' {return false}
		if byte == '%' {
			if index > len(target) - 3 {return false}
			a, b := unhex(target[index+1]), unhex(target[index+2])
			if a < 0 || b < 0 {return false}
			decoded := a * 16 + b
			if decoded < 32 || decoded == 127 || decoded == 92 {return false}
			index += 2
		}
	}
	return true
}

@(private)
unhex :: proc(b: u8) -> int {
	if b >= '0' && b <= '9' {return int(b - '0')}
	if b >= 'a' && b <= 'f' {return int(b - 'a') + 10}
	if b >= 'A' && b <= 'F' {return int(b - 'A') + 10}
	return -1
}

// Commits exact method, target, ordered headers, length and content. A lease
// value is never hashed here; the plan commits to its generation separately.
wire_digest :: proc(wire: ^Wire) -> (Digest, bool) {
	if wire == nil || !valid_target(wire.target) || wire.method < .GET || wire.method > .PATCH ||
	   len(wire.authority) == 0 || len(wire.authority) > 253 || !safe_id(wire.correlation) ||
	   len(wire.headers) > 32 {return {}, false}
	limits := wire.limits
	body_limit: u64 = 64 * 1024 * 1024
	if wire.streamed {
		if wire.method != .GET || wire.file != nil || len(wire.body) != 0 {return {}, false}
		body_limit = 1024 * 1024 * 1024
	}
	if wire.transient_attempts > 3 || limits.redirects != 0 || limits.attempts < 0 || limits.attempts > 1 ||
	   limits.body > body_limit || limits.error_body > 64 * 1024 ||
	   limits.connect < 0 || limits.head < 0 || limits.idle < 0 ||
	   limits.total < 0 || limits.total > transport.MAX_TOTAL {return {}, false}
	if (wire.x_upload != .Invalid || wire.authority == X_LEGACY_UPLOAD_HOST) &&
	   !x_legacy_upload_credential(wire) {return {}, false}
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.social.wire.v2.x-upload" if wire.x_upload != .Invalid else "noko.social.wire.v1")
	if wire.x_upload != .Invalid {number_frame(&h, u64(wire.x_upload))}
	number_frame(&h, u64(wire.method))
	text_frame(&h, wire.authority)
	text_frame(&h, wire.target)
	if wire.sealed_target != nil {
		target := secret.expose(wire.sealed_target)
		query := strings.index_byte(target, '?')
		if query < 0 || target[:query] != wire.target || !transport.signed_origin_form(target) {
			return {}, false
		}
		number_frame(&h, 1)
		text_frame(&h, target)
	} else {number_frame(&h, 0)}
	text_frame(&h, wire.correlation)
	number_frame(&h, u64(len(wire.headers)))
	for field, i in wire.headers {
		if len(field.value) > MAX_TARGET || !http.is_token(field.name) ||
		   !http.valid_field_value(field.value) {return {}, false}
		for previous in wire.headers[:i] {
			if http.eq_fold(previous.name, field.name) {return {}, false}
		}
		for name in ([]string{"host", "authorization", "proxy-authorization", "cookie", "content-length",
			"transfer-encoding", "connection", "idempotency-key", "developer-token", "access-token"}) {
			if http.eq_fold(name, field.name) {return {}, false}
		}
		text_frame(&h, field.name)
		text_frame(&h, field.value)
	}
	if credential, present := wire.credential.?; present {
		if credential.host != wire.authority {return {}, false}
		switch credential.header {
		case "Authorization":
			if credential.prefix != "Bearer " && credential.prefix != "OAuth " {return {}, false}
		case "Access-Token":
			if credential.prefix != "" {return {}, false}
		case: return {}, false
		}
		number_frame(&h, 1)
		text_frame(&h, credential.header)
		text_frame(&h, credential.prefix)
	} else {number_frame(&h, 0)}
	if auxiliary, present := wire.developer_token.?; present {
		if wire.authority != "googleads.googleapis.com" || auxiliary.host != wire.authority ||
		   auxiliary.header != "developer-token" || auxiliary.prefix != "" {return {}, false}
		number_frame(&h, 1)
	} else {number_frame(&h, 0)}
	number_frame(&h, u64(wire.streamed))
	number_frame(&h, u64(wire.transient_attempts))
	number_frame(&h, limits.body)
	number_frame(&h, limits.error_body)
	number_frame(&h, u64(limits.connect))
	number_frame(&h, u64(limits.head))
	number_frame(&h, u64(limits.idle))
	number_frame(&h, u64(limits.total))
	if f := wire.file; f != nil {
		if len(wire.prefix) > 64 * 1024 || len(wire.suffix) > 64 * 1024 || !f.open || f.digest == {} || wire.body != nil || wire.region.offset > f.length ||
		   wire.region.length == 0 || wire.region.length > f.length - wire.region.offset {return {}, false}
		number_frame(&h, 1)
		frame(&h, f.identity[:])
		frame(&h, f.digest[:])
		number_frame(&h, f.length)
		number_frame(&h, wire.region.offset)
		number_frame(&h, wire.region.length)
		frame(&h, wire.prefix)
		frame(&h, wire.suffix)
	} else {
		if wire.region != {} || wire.prefix != nil || wire.suffix != nil || len(wire.body) > 64 * 1024 * 1024 {return {}, false}
		number_frame(&h, 0)
		frame(&h, wire.body)
	}
	return finish(&h), true
}

// YouTube 308 replies must acknowledge exactly the most recent submitted end.
upload_ack :: proc(status: int, range_value: string, range_count: int,
                    region: Region, file_length: u64) -> (u64, bool) {
	if region.offset >= file_length || region.length == 0 ||
	   region.length >= file_length - region.offset || status != 308 || range_count != 1 {return 0, false}
	prefix :: "bytes=0-"
	if !strings.has_prefix(range_value, prefix) {return 0, false}
	suffix := range_value[len(prefix):]
	if len(suffix) == 0 || (len(suffix) > 1 && suffix[0] == '0') {return 0, false}
	end: u64
	for byte in transmute([]u8)suffix {
		if byte < '0' || byte > '9' {return 0, false}
		digit := u64(byte - '0')
		if end > (max(u64) - digit) / 10 {return 0, false}
		end = end * 10 + digit
	}
	expected := region.offset + region.length
	if end != expected - 1 {return 0, false}
	return expected, true
}

upload_region :: proc(total, offset, chunk: u64) -> (Region, bool) {
	if total == 0 || offset >= total || chunk == 0 || offset % chunk != 0 {return {}, false}
	return {offset, min(total - offset, chunk)}, true
}

// Parses a provider-issued upload URL without allowing any change of
// authority, explicit port, userinfo, fragment or method. The returned target
// borrows location. Families must also match the provider's session ID.
upload_target :: proc(family: Family, location, expected_path: string) -> (string, bool) {
	prefix: string
	#partial switch family {
	case .YouTube: prefix = "https://www.googleapis.com"
	case .Instagram: prefix = "https://rupload.facebook.com"
	case: return "", false
	}
	if !strings.has_prefix(location, prefix) {return "", false}
	target := location[len(prefix):]
	if !valid_target(target) {return "", false}
	query := strings.index_byte(target, '?')
	if family == .Instagram {
		if query >= 0 || target != expected_path {return "", false}
		return target, true
	}
	if expected_path != "/upload/youtube/v3/videos" || query < 0 || target[:query] != expected_path ||
	   query + 1 == len(target) {return "", false}
	return target, true
}

ATTEMPT_DOMAIN :: string("noko.social.attempt.v1")
ATTEMPT_BYTES :: 11 * 8 + len(ATTEMPT_DOMAIN) + 3 * 8 + 6 * len(Digest{}) + len(Intent_ID{})

@(private)
valid_attempt :: proc(a: Attempt) -> bool {
	return a.family >= .X && a.family <= .Meta_Marketing && a.operation != 0 &&
		a.ordinal > 0 && a.ordinal <= MAX_PHASES && a.intent != {} &&
		a.owner != {} && a.generation != {} && a.plan != {} && a.wire != {} && a.tag != {}
}

// Write A atomically with respect to a short or invalid caller buffer.
attempt_encode :: proc(out: []u8, attempt: Attempt) -> (int, bool) {
	if len(out) < ATTEMPT_BYTES || !valid_attempt(attempt) {return 0, false}
	a := attempt
	family, operation, ordinal := u64le(a.family), u64le(a.operation), u64le(a.ordinal)
	fields := [?][]u8{
		transmute([]u8)ATTEMPT_DOMAIN,
		(cast(^[8]u8)&family)[:], (cast(^[8]u8)&operation)[:],
		a.owner[:], a.generation[:], a.intent[:], (cast(^[8]u8)&ordinal)[:],
		a.launch[:], a.plan[:], a.wire[:], a.tag[:],
	}
	at := 0
	for field in fields {
		n := u64le(len(field))
		at += copy(out[at:], (cast(^[8]u8)&n)[:])
		at += copy(out[at:], field)
	}
	return at, true
}

// Read an exact A from the broker's signed decision tuple.
attempt_decode :: proc(encoded: []u8) -> (Attempt, bool) {
	if len(encoded) != ATTEMPT_BYTES {return {}, false}
	domain: [len(ATTEMPT_DOMAIN)]u8
	a: Attempt
	family, operation, ordinal: u64le
	fields := [?][]u8{
		domain[:], (cast(^[8]u8)&family)[:], (cast(^[8]u8)&operation)[:],
		a.owner[:], a.generation[:], a.intent[:], (cast(^[8]u8)&ordinal)[:],
		a.launch[:], a.plan[:], a.wire[:], a.tag[:],
	}
	at := 0
	for field in fields {
		n: u64le
		copy((cast(^[8]u8)&n)[:], encoded[at:at+8])
		if n != u64le(len(field)) {return {}, false}
		at += 8
		at += copy(field, encoded[at:at+len(field)])
	}
	if string(domain[:]) != ATTEMPT_DOMAIN || family > u64le(Family.Meta_Marketing) ||
	   operation > u64le(max(u16)) || ordinal > MAX_PHASES {return {}, false}
	a.family, a.operation, a.ordinal = Family(family), u16(operation), u32(ordinal)
	if !valid_attempt(a) {return {}, false}
	return a, true
}

attempt_digest :: proc(attempt: Attempt) -> Digest {
	encoded: [ATTEMPT_BYTES]u8
	n, ok := attempt_encode(encoded[:], attempt)
	if !ok {return {}}
	h: hash.Context
	hash.init(&h, .SHA256)
	hash.update(&h, encoded[:n])
	return finish(&h)
}

// Only final statuses have an evidence digest. The broker authenticates
// audit custody and the shared executor recomputes E before publication.
decision_evidence :: proc(attempt: Digest, status: Decision_Status, audit: Digest) -> Digest {
	if attempt == {} || audit == {} || (status != .Effect && status != .No_Effect) {return {}}
	attempt, audit := attempt, audit
	h: hash.Context
	hash.init(&h, .SHA256)
	text_frame(&h, "noko.meta.evidence.v1")
	frame(&h, attempt[:])
	text_frame(&h, "effect" if status == .Effect else "noEffect")
	frame(&h, audit[:])
	return finish(&h)
}
