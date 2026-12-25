// The bytes of one request and one answer: the URL, the signature, the error
// code, Content-Range, a listing page and the cursor. No IO.
package connector_s3

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import secret "../secret"
import http "../../../vendor/odin-http-client/odin/http"
import s3xml "../../../vendor/soko/odin/s3xml"
import sigv4 "../../../vendor/soko/odin/sigv4"

@(private)
CREDENTIAL_PREFIX :: sigv4.ALGORITHM + " "
@(private)
CURSOR_PREFIX :: "s3.1."
@(private)
CURSOR_DOMAIN :: "noko-storage-s3-cursor-1"

@(private)
buffer_status :: proc(e: sigv4.Error) -> Status {
	if e == .None {return .Ok}
	if e == .Allocation {return .Memory}
	return .Too_Large
}

// endpoint "/" bucket ["/" key] ["?" query], with every byte of the key that is
// not unreserved or "/" escaped. This string is signed and sent. query is
// already encoded. The result is owned by the caller.
url_build :: proc(a: Account, host, key, query: string, allocator := context.allocator) -> (string, Status) {
	b: sigv4.Buf
	sigv4.buf_init(&b, allocator)
	defer sigv4.buf_destroy(&b)
	sigv4.buf_put_string(&b, a.endpoint)
	sigv4.buf_put_byte(&b, '/')
	sigv4.buf_put_string(&b, a.bucket)
	if key != "" {
		sigv4.buf_put_byte(&b, '/')
		sigv4.encode_into(&b, transmute([]u8)key, true)
	}
	if query != "" {
		sigv4.buf_put_byte(&b, '?')
		sigv4.buf_put_string(&b, query)
	}
	if st := buffer_status(b.err); st != .Ok {return "", st}
	if len(b.data) - len("https://") - len(host) > MAX_TARGET {return "", .Too_Large}
	url, err := strings.clone(sigv4.buf_string(&b), allocator)
	if err != nil {return "", .Memory}
	return url, .Ok
}

@(private)
query_value :: proc(b: ^sigv4.Buf, name, value: string) {
	sigv4.buf_put_string(b, name)
	sigv4.encode_into(b, transmute([]u8)value, false)
}

// The query of ListObjectsV2, owned by the caller.
list_query :: proc(prefix, delimiter, token: string, limit: int, allocator := context.allocator) -> (string, Status) {
	b: sigv4.Buf
	sigv4.buf_init(&b, allocator)
	defer sigv4.buf_destroy(&b)
	query_value(&b, "list-type=2&prefix=", prefix)
	digits: [20]u8
	sigv4.buf_put_string(&b, "&max-keys=")
	sigv4.buf_put_string(&b, sigv4.u64_decimal(u64(limit), &digits))
	if delimiter != "" {query_value(&b, "&delimiter=", delimiter)}
	if token != "" {query_value(&b, "&continuation-token=", token)}
	if st := buffer_status(b.err); st != .Ok {return "", st}
	query, err := strings.clone(sigv4.buf_string(&b), allocator)
	if err != nil {return "", .Memory}
	return query, .Ok
}

// The signed headers of one request. fields borrow head; credential is the
// Authorization value after the algorithm word. Do not copy.
@(private)
Signed :: struct {
	head:       sigv4.Signed_Head,
	credential: secret.Secret,
	fields:     [8]http.Field,
	count:      int,
}

@(private)
signed_destroy :: proc(s: ^Signed) {
	if s.head.headers != nil {sigv4.signed_head_destroy(&s.head)}
	secret.destroy(&s.credential)
	s^ = {}
}

@(private)
method_text :: proc "contextless" (m: http.Method) -> string {
	switch m {
	case .GET:
		return "GET"
	case .HEAD:
		return "HEAD"
	case .PUT:
		return "PUT"
	case .DELETE:
		return "DELETE"
	case .POST:
		return "POST"
	case .PATCH:
		return "PATCH"
	}
	return ""
}

// Fills out, which the caller destroys also after a failure. extra holds at
// most three headers (range, if-match, if-none-match).
@(private)
signed_make :: proc(
	out: ^Signed,
	method: http.Method,
	url: string,
	key_id, private_key, region: string,
	extra: []http.Field,
	body: []u8,
	now: i64,
	allocator := context.allocator,
) -> Status {
	headers: [3]sigv4.Header
	if len(extra) > len(headers) {return .Bad_Response}
	for f, i in extra {headers[i] = {name = f.name, value = f.value}}
	head, err := sigv4.sign_request(
		{method = method_text(method), uri = url, headers = headers[:len(extra)]},
		{access_key_id = key_id, secret_access_key = private_key},
		region,
		sigv4.payload_body(body),
		now,
		allocator,
	)
	if err == .Allocation {return .Memory}
	if err != .None {return .Bad_Response}
	out.head = head
	for h in out.head.headers {
		// The transport sends the authority of the URL that was signed.
		if sigv4.eq_fold(h.name, "host") {continue}
		if sigv4.eq_fold(h.name, "authorization") {
			if !strings.has_prefix(h.value, CREDENTIAL_PREFIX) {return .Bad_Response}
			// The transport takes a credential without spaces.
			packed: [1024]u8
			defer mem.zero_explicit(&packed, size_of(packed))
			n := 0
			for i in len(CREDENTIAL_PREFIX) ..< len(h.value) {
				if h.value[i] == ' ' {continue}
				if n == len(packed) {return .Bad_Response}
				packed[n] = h.value[i]
				n += 1
			}
			made, ok := secret.make_secret(string(packed[:n]), allocator)
			if !ok {return .Memory}
			out.credential = made
			continue
		}
		if out.count == len(out.fields) {return .Bad_Response}
		out.fields[out.count] = {h.name, h.value}
		out.count += 1
	}
	if out.credential == nil {return .Bad_Response}
	return .Ok
}

// The part of an error body that decides the status. Its text is not kept.
reason_of :: proc(status: int, body: []u8, allocator := context.allocator) -> Reason {
	if len(body) == 0 || status < 0 || status > int(max(u16)) {return .None}
	outcome := s3xml.parse_error(u16(status), string(body), allocator)
	defer s3xml.destroy_outcome(&outcome, allocator)
	if outcome.kind != .Service_Error {return .None}
	switch outcome.error.code {
	case "NoSuchBucket":
		return .No_Bucket
	case "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken", "InvalidToken", "RequestTimeTooSkewed":
		return .Bad_Key
	case "AuthorizationHeaderMalformed", "PermanentRedirect", "TemporaryRedirect":
		return .Wrong_Region
	}
	return .None
}

// "bytes first-last/total" and nothing else.
content_range :: proc(text: string) -> (first, last, total: u64, ok: bool) {
	UNIT :: "bytes "
	if !strings.has_prefix(text, UNIT) {return}
	rest := text[len(UNIT):]
	dash := strings.index_byte(rest, '-')
	slash := strings.index_byte(rest, '/')
	if dash < 0 || slash < dash {return}
	a, a_ok := number(rest[:dash], max(u64))
	b, b_ok := number(rest[dash + 1:slash], max(u64))
	c, c_ok := number(rest[slash + 1:], max(u64))
	if !a_ok || !b_ok || !c_ok {return}
	return a, b, c, true
}

// One row of a listing may be shown only if it could belong to it.
@(private)
row_ok :: proc(name, prefix: string) -> bool {
	return len(name) > 0 && len(name) <= MAX_NAME && strings.has_prefix(name, prefix)
}

// Parses and checks one page. On Ok the caller destroys page with
// s3xml.destroy_list_objects_v2 and the same allocator.
page_read :: proc(
	body: []u8,
	prefix: string,
	limit: int,
	sent_token: string,
	allocator := context.allocator,
) -> (page: s3xml.List_Objects_V2_Result, st: Status) {
	result, outcome := s3xml.parse_list_objects_v2(200, string(body), allocator)
	// A service error inside a 200 body is no listing either.
	if outcome.kind != .Success {
		memory := outcome.kind == .Local_Failure && outcome.failure == .Allocation
		s3xml.destroy_outcome(&outcome, allocator)
		return {}, memory ? .Memory : .Bad_Response
	}
	good := len(result.contents) <= limit && len(result.common_prefixes) <= limit - len(result.contents)
	for item in result.contents {
		good &&= row_ok(item.key, prefix) && (item.etag == "" || etag_ok(item.etag))
	}
	for common in result.common_prefixes {good &&= row_ok(common, prefix)}
	if result.is_truncated {
		token, has := result.next_continuation_token.?
		good &&= has && len(token) > 0 && len(token) <= MAX_TOKEN && token != sent_token
	}
	if !good {
		s3xml.destroy_list_objects_v2(&result, allocator)
		return {}, .Bad_Response
	}
	return result, .Ok
}

// Everything a cursor is bound to.
Binding :: struct {
	endpoint, region, bucket, account_prefix, list_prefix, delimiter: string,
	limit:                                                            int,
}

@(private)
digest_hex :: proc(b: Binding) -> (out: [64]u8) {
	ctx: hash.Context
	hash.init(&ctx, .SHA256)
	length: [8]u8
	big_endian :: proc "contextless" (out: ^[8]u8, v: u64) {
		for i in 0 ..< 8 {out[i] = u8(v >> u64(56 - 8 * i))}
	}
	for part in ([?]string{CURSOR_DOMAIN, b.endpoint, b.region, b.bucket, b.account_prefix, b.list_prefix, b.delimiter}) {
		big_endian(&length, u64(len(part)))
		hash.update(&ctx, length[:])
		hash.update(&ctx, transmute([]u8)part)
	}
	big_endian(&length, u64(b.limit))
	hash.update(&ctx, length[:])
	sum: [32]u8
	hash.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for x, i in sum {
		out[2 * i], out[2 * i + 1] = digits[x >> 4], digits[x & 15]
	}
	return
}

// "s3.1." digest "." token in hex. The result is owned by the caller.
cursor_seal :: proc(binding: Binding, token: string, allocator := context.allocator) -> (string, Status) {
	if len(token) == 0 || len(token) > MAX_TOKEN {return "", .Bad_Response}
	out, err := make([]u8, len(CURSOR_PREFIX) + 64 + 1 + 2 * len(token), allocator)
	if err != nil {return "", .Memory}
	digest := digest_hex(binding)
	n := copy(out, CURSOR_PREFIX)
	n += copy(out[n:], digest[:])
	out[n] = '.'
	n += 1
	digits := "0123456789abcdef"
	for i in 0 ..< len(token) {
		out[n], out[n + 1] = digits[token[i] >> 4], digits[token[i] & 15]
		n += 2
	}
	return string(out), .Ok
}

@(private)
lower_hex :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	}
	return 0, false
}

// The service's token of a cursor made for exactly this binding, owned by the
// caller.
cursor_open :: proc(binding: Binding, cursor: string, allocator := context.allocator) -> (string, Status) {
	HEAD :: len(CURSOR_PREFIX) + 64 + 1
	if len(cursor) < HEAD + 2 || len(cursor) > HEAD + 2 * MAX_TOKEN || (len(cursor) - HEAD) % 2 != 0 {
		return "", .Bad_Cursor
	}
	if !strings.has_prefix(cursor, CURSOR_PREFIX) || cursor[HEAD - 1] != '.' {return "", .Bad_Cursor}
	digest := digest_hex(binding)
	bound := cursor[len(CURSOR_PREFIX):HEAD - 1] == string(digest[:])
	if !bound && MUTANT != "cursor_unbound" {return "", .Bad_Cursor}
	out, err := make([]u8, (len(cursor) - HEAD) / 2, allocator)
	if err != nil {return "", .Memory}
	for i in 0 ..< len(out) {
		high, high_ok := lower_hex(cursor[HEAD + 2 * i])
		low, low_ok := lower_hex(cursor[HEAD + 2 * i + 1])
		if !high_ok || !low_ok {
			delete(out, allocator)
			return "", .Bad_Cursor
		}
		out[i] = high << 4 | low
	}
	return string(out), .Ok
}
