// An account: the endpoint rule, the two text fields of the store record, the
// key file of `login` and the read of one stored account. The record is the
// ordinary record of odin/connectors/auth; only its subject and scopes are
// this package's own.
package connector_s3

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sync"
import auth "../auth"
import secret "../secret"
import sigv4 "../../../vendor/soko/odin/sigv4"

@(private)
SUBJECT_HEAD :: "noko-s3 1 "
@(private)
TEXT_CAP :: 2048
@(private)
ARENA_BYTES :: 64 << 10

// Plain decimal: digits only, no sign, no leading zero, at most limit.
number :: proc "contextless" (s: string, limit: u64) -> (u64, bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return 0, false}
	v: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		d := u64(s[i] - '0')
		if d > limit || v > (limit - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// "https://host" and an optional base path. clean is text without one final
// slash; clean and host borrow text. There is no port, user, query, fragment or
// escape, so the signed authority is exactly the host.
endpoint_parse :: proc(text: string) -> (clean, host: string, ok: bool) {
	SCHEME :: "https://"
	if len(text) > MAX_ENDPOINT || !strings.has_prefix(text, SCHEME) {return "", "", false}
	body := strings.trim_suffix(text[len(SCHEME):], "/")
	slash := strings.index_byte(body, '/')
	host = slash < 0 ? body : body[:slash]
	path := slash < 0 ? "" : body[slash:]
	// A lower-case DNS name with a dot and a letter in its last label. A
	// spelling of an address has neither a letter nor, as "0x1f", a plain name.
	if !sigv4.valid_dns_host(host) {return "", "", false}
	dot := strings.last_index_byte(host, '.')
	if dot < 0 || strings.has_prefix(host[dot + 1:], "0x") {return "", "", false}
	letter := false
	for i in dot + 1 ..< len(host) {
		if host[i] >= 'a' && host[i] <= 'z' {letter = true}
	}
	if !letter {return "", "", false}
	for i in 0 ..< len(host) {
		if host[i] >= 'A' && host[i] <= 'Z' {return "", "", false}
	}
	for i in 0 ..< len(path) {
		c := path[i]
		if c != '/' && !sigv4.is_unreserved(c) {return "", "", false}
	}
	if len(path) > 0 {
		start := 1
		for i in 1 ..= len(path) {
			if i == len(path) || path[i] == '/' {
				segment := path[start:i]
				if segment == "" || segment == "." || segment == ".." {return "", "", false}
				start = i + 1
			}
		}
	}
	return text[:len(SCHEME) + len(body)], host, true
}

region_ok :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_REGION {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case:
			return false
		}
	}
	return true
}

key_id_ok :: proc(s: string) -> bool {
	return len(s) <= MAX_KEY_ID && sigv4.valid_scope_token(s)
}

secret_ok :: proc "contextless" (s: string) -> bool {
	return len(s) >= MIN_SECRET && len(s) <= MAX_SECRET && secret.visible(s)
}

account_ok :: proc(a: Account) -> bool {
	clean, _, ok := endpoint_parse(a.endpoint)
	return ok && clean == a.endpoint && region_ok(a.region) && key_id_ok(a.key_id) && sigv4.valid_bucket(a.bucket) &&
	       account_prefix_ok(a.prefix) && a.rights != {} && a.max_bytes >= 1 && a.max_bytes <= MAX_OBJECT
}

// A writer into a fixed buffer: one formatter for encode and for the check of
// decode.
@(private)
Line :: struct {
	buf: []u8,
	n:   int,
	bad: bool,
}

@(private)
line_put :: proc "contextless" (l: ^Line, parts: ..string) {
	for p in parts {
		if l.bad || len(p) > len(l.buf) - l.n {
			l.bad = true
			return
		}
		l.n += copy(l.buf[l.n:], p)
	}
}

@(private)
right_name :: proc "contextless" (r: Right) -> string {
	switch r {
	case .Read:
		return "read"
	case .Write:
		return "write"
	case .Delete:
		return "delete"
	}
	return ""
}

@(private)
subject_write :: proc "contextless" (l: ^Line, a: Account) {
	line_put(l, SUBJECT_HEAD, a.endpoint, " ", a.region, " ", a.key_id)
}

@(private)
scopes_write :: proc(l: ^Line, a: Account) {
	first := true
	for r in Right {
		if r not_in a.rights {continue}
		if !first {line_put(l, ",")}
		line_put(l, right_name(r))
		first = false
	}
	digits: [24]u8
	line_put(l, " ", strconv.write_int(digits[:], i64(a.max_bytes), 10), " ", a.bucket, " ", a.prefix)
}

// The two strings are owned by the caller.
account_encode :: proc(a: Account, allocator := context.allocator) -> (subject, scopes: string, st: Status) {
	if !account_ok(a) {return "", "", .Usage}
	subject_buf, scopes_buf: [TEXT_CAP]u8
	s := Line{buf = subject_buf[:]}
	c := Line{buf = scopes_buf[:]}
	subject_write(&s, a)
	scopes_write(&c, a)
	if s.bad || c.bad {return "", "", .Usage}
	first, ferr := strings.clone(string(subject_buf[:s.n]), allocator)
	if ferr != nil {return "", "", .Memory}
	second, serr := strings.clone(string(scopes_buf[:c.n]), allocator)
	if serr != nil {
		delete(first, allocator)
		return "", "", .Memory
	}
	return first, second, .Ok
}

// The part of rest before the next space, which is consumed.
@(private)
word :: proc "contextless" (rest: ^string) -> (string, bool) {
	for i in 0 ..< len(rest^) {
		if rest^[i] == ' ' {
			w := rest^[:i]
			rest^ = rest^[i + 1:]
			return w, true
		}
	}
	return "", false
}

// Accepts only what account_encode writes. The strings borrow the arguments.
account_decode :: proc(subject, scopes: string) -> (Account, bool) {
	a: Account
	if !strings.has_prefix(subject, SUBJECT_HEAD) {return {}, false}
	rest := subject[len(SUBJECT_HEAD):]
	ok: bool
	a.endpoint, ok = word(&rest)
	if !ok {return {}, false}
	a.region, ok = word(&rest)
	if !ok {return {}, false}
	a.key_id = rest

	rest = scopes
	rights, maximum: string
	rights, ok = word(&rest)
	if !ok {return {}, false}
	maximum, ok = word(&rest)
	if !ok {return {}, false}
	a.bucket, ok = word(&rest)
	if !ok {return {}, false}
	a.prefix = rest
	for r in Right {
		if strings.contains(rights, right_name(r)) {a.rights += {r}}
	}
	bytes, bytes_ok := number(maximum, MAX_OBJECT)
	if !bytes_ok {return {}, false}
	a.max_bytes = int(bytes)
	if !account_ok(a) {return {}, false}

	// Order, separators and spelling are settled by writing it again.
	subject_buf, scopes_buf: [TEXT_CAP]u8
	s := Line{buf = subject_buf[:]}
	c := Line{buf = scopes_buf[:]}
	subject_write(&s, a)
	scopes_write(&c, a)
	if s.bad || c.bad || string(subject_buf[:s.n]) != subject || string(scopes_buf[:c.n]) != scopes {return {}, false}
	return a, true
}

// The key file: {"version":1,"active":{"accessKeyId":...,"secretAccessKey":...}}
// and nothing else. key_id (by allocator) and private are owned by the caller.
// The parse tree holds the secret and lives in an arena that is zeroed.
credential_parse :: proc(data: []u8, allocator := context.allocator) -> (key_id: string, private: secret.Secret, st: Status) {
	if len(data) == 0 || len(data) > MAX_CREDENTIAL {return "", nil, .Bad_Credential}
	block, block_err := make([]u8, ARENA_BYTES, allocator)
	if block_err != nil {return "", nil, .Memory}
	defer {
		mem.zero_explicit(raw_data(block), len(block))
		delete(block, allocator)
	}
	arena: mem.Arena
	mem.arena_init(&arena, block)
	value, parse_err := json.parse(data, spec = .JSON, parse_integers = true, allocator = mem.arena_allocator(&arena))
	if parse_err != nil {return "", nil, .Bad_Credential}
	object, is_object := value.(json.Object)
	if !is_object || len(object) != 2 {return "", nil, .Bad_Credential}
	version, is_number := object["version"].(json.Integer)
	active, is_active := object["active"].(json.Object)
	if !is_number || version != 1 || !is_active || len(active) != 2 {return "", nil, .Bad_Credential}
	id, has_id := active["accessKeyId"].(json.String)
	key, has_key := active["secretAccessKey"].(json.String)
	if !has_id || !has_key || !key_id_ok(string(id)) || !secret_ok(string(key)) {return "", nil, .Bad_Credential}

	copied, copy_err := strings.clone(string(id), allocator)
	if copy_err != nil {return "", nil, .Memory}
	made, made_ok := secret.make_secret(string(key), allocator)
	if !made_ok {
		delete(copied, allocator)
		return "", nil, .Memory
	}
	return copied, made, .Ok
}

status_of :: proc(st: auth.Status) -> Status {
	switch st {
	case .Ok:
		return .Ok
	case .Absent, .Revoked, .Login_Required:
		return .No_Account
	case .Busy, .Conflict:
		return .Store_Busy
	case .Cancelled:
		return .Cancelled
	case .Unsupported:
		return .Unsupported
	case .Memory:
		return .Memory
	case .Ambiguous:
		return .Store_Uncertain
	case .Invalid, .Refresh_Failed, .Remote_Revoke_Failed, .Unsafe, .Corrupt, .Too_New, .Too_Large, .IO:
		return .Store_Failed
	}
	return .Store_Failed
}

// The secret and the limits of one record generation. account borrows summary.
@(private)
Opened :: struct {
	lease:   auth.Lease,
	summary: auth.Summary,
	account: Account,
}

@(private)
opened_destroy :: proc(o: ^Opened) {
	auth.lease_destroy(&o.lease)
	auth.summary_destroy(&o.summary)
	o^ = {}
}

// Fills out, which the caller destroys also after a failure.
@(private)
account_open :: proc(env: ^Env, name: string, out: ^Opened) -> Status {
	if env.store == nil || !env.store.open {return .No_Account}
	for _ in 0 ..< 2 {
		opened_destroy(out)
		lease, lease_st := auth.acquire(env.store, {
			service = SERVICE,
			account = name,
			ctx = env,
			now = proc(ctx: rawptr) -> i64 {
				e := (^Env)(ctx)
				return e.now(e.ctx)
			},
			// A record of this service never expires and has no refresh key.
			refresh = proc(_: rawptr, _: ^auth.Grant, _: ^auth.Refreshed) -> auth.Refresh_Result {return .Rejected},
			cancelled = proc(ctx: rawptr) -> bool {
				e := (^Env)(ctx)
				return e.cancel != nil && sync.atomic_load(&e.cancel.flag) != 0
			},
		})
		if lease_st != .Ok {return status_of(lease_st)}
		out.lease = lease
		summary, summary_st := auth.inspect(env.store, SERVICE, name)
		if summary_st != .Ok {return status_of(summary_st)}
		out.summary = summary
		// The two reads saw one record only when they name one generation.
		if summary.generation != lease.generation {continue}
		account, ok := account_decode(out.summary.subject, out.summary.scopes)
		if !ok {return .Store_Failed}
		out.account = account
		return .Ok
	}
	return .Store_Busy
}
