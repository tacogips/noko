// The record format: one line per field in a fixed order and nothing else.
//
//   noko-credential 2, generation, state, login, service, account, subject,
//   scopes, client-id, client-private, expires-at, access, refresh, end
//
// login is 32 lower case hex digits. A record of version 1 has no login line and
// is read with the zero login. Bound version 1 uses the version-2 fields with
// a mandatory policy line before end and a nonzero login.
package connector_auth

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import secret "../secret"

MAX_RECORD :: 96 * 1024

// The last generation that a record can hold; nothing is written after it.
@(private)
MAX_GENERATION :: u64(max(i64))

@(private)
FORMAT :: "noko-credential "

@(private)
BOUND_FORMAT :: "noko-bound-credential"

@(private)
Record :: struct {
	generation: u64,
	state:      State,
	login:      Login,
	grant:      Grant, // strings and secrets owned by this record
}

@(private)
record_destroy :: proc(r: ^Record, allocator := context.allocator) {
	delete(r.grant.subject, allocator)
	delete(r.grant.scopes, allocator)
	delete(r.grant.client_id, allocator)
	policy_destroy(r.grant.policy, allocator)
	secret.destroy(&r.grant.access)
	secret.destroy(&r.grant.refresh_key)
	secret.destroy(&r.grant.client_private)
	r^ = {}
}

// Only an owned copy from decode or describe is passed here.
@(private)
policy_destroy :: proc(policy: string, allocator: mem.Allocator) {
	if len(policy) == 0 {return}
	mem.zero_explicit(raw_data(policy), len(policy))
	delete(policy, allocator)
}

@(private)
text_ok :: proc(s: string) -> bool {
	if len(s) > secret.MAX_BYTES || !utf8.valid_string(s) {return false}
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	return true
}

// Empty is allowed; anything else must be printable ASCII without spaces.
@(private)
token_ok :: proc(s: secret.Secret) -> bool {
	value := secret.expose(s)
	return len(value) <= secret.MAX_BYTES && secret.visible(value)
}

@(private)
grant_ok :: proc(g: ^Grant) -> bool {
	return (g.policy == "" || (g.subject != "" && text_ok(g.policy))) &&
	       text_ok(g.subject) && text_ok(g.scopes) && text_ok(g.client_id) && token_ok(g.access) &&
	       token_ok(g.refresh_key) && token_ok(g.client_private) && g.expires_at >= 0
}

// Writes the record into buf and returns the used part; false when too large.
@(private)
encode :: proc(storage: []u8, service, account: string, generation: u64, state: State, login: Login, g: ^Grant) -> ([]u8, bool) {
	buf := storage[:min(len(storage), MAX_RECORD)]
	if !grant_ok(g) || (g.policy != "" && (login == {} || !bound_service(service))) {return nil, false}
	n := 0
	ok := true
	put :: proc(buf: []u8, n: ^int, ok: ^bool, parts: ..string) {
		for p in parts {
			if len(p) > len(buf) - n^ {
				ok^ = false
				return
			}
			n^ += copy(buf[n^:], p)
		}
	}
	number, expiry: [24]u8
	state_name := state == .Active ? "active" : state == .Rejected ? "rejected" : "revoked"
	hex: [32]u8
	digits := "0123456789abcdef"
	for b, i in login {
		hex[2 * i], hex[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	header := g.policy == "" ? FORMAT + "2" : BOUND_FORMAT + " 1"
	put(buf, &n, &ok, header, "\ngeneration ", strconv.write_uint(number[:], generation, 10))
	put(buf, &n, &ok, "\nstate ", state_name, "\nlogin ", string(hex[:]), "\nservice ", service, "\naccount ", account)
	put(buf, &n, &ok, "\nsubject ", g.subject, "\nscopes ", g.scopes, "\nclient-id ", g.client_id)
	put(buf, &n, &ok, "\nclient-private ", secret.expose(g.client_private))
	put(buf, &n, &ok, "\nexpires-at ", strconv.write_int(expiry[:], g.expires_at, 10))
	put(buf, &n, &ok, "\naccess ", secret.expose(g.access), "\nrefresh ", secret.expose(g.refresh_key))
	if g.policy != "" {put(buf, &n, &ok, "\npolicy ", g.policy)}
	put(buf, &n, &ok, "\nend\n")
	return buf[:n], ok
}

@(private)
line :: proc(rest: ^string, key: string) -> (string, bool) {
	end := strings.index_byte(rest^, '\n')
	if end < 0 {return "", false}
	text := rest^[:end]
	rest^ = rest^[end + 1:]
	if len(text) < len(key) + 1 || text[:len(key)] != key || text[len(key)] != ' ' {return "", false}
	return text[len(key) + 1:], true
}

@(private)
unsigned :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 19 || (len(s) > 1 && s[0] == '0') {return 0, false}
	v: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + u64(s[i] - '0')
	}
	return v, v <= MAX_GENERATION
}

@(private)
take_secret :: proc(value: string, out: ^secret.Secret, allocator: mem.Allocator) -> Status {
	if value == "" {return .Ok}
	if !secret.visible(value) || len(value) > secret.MAX_BYTES {return .Corrupt}
	s, ok := secret.make_secret(value, allocator)
	if !ok {return .Memory}
	out^ = s
	return .Ok
}

@(private)
login_of :: proc(text: string) -> (login: Login, ok: bool) {
	if len(text) != 2 * len(login) {return {}, false}
	for i in 0 ..< len(text) {
		digit: u8
		switch c := text[i]; c {
		case '0' ..= '9': digit = c - '0'
		case 'a' ..= 'f': digit = c - 'a' + 10
		case:             return {}, false
		}
		login[i / 2] = login[i / 2] << 4 | digit
	}
	return login, true
}

// data must be a whole record for exactly this service and account.
@(private)
decode :: proc(data: []u8, service, account: string, allocator := context.allocator) -> (r: Record, st: Status) {
	if len(data) > MAX_RECORD {return {}, .Too_Large}
	rest := string(data)
	bound := strings.has_prefix(rest, BOUND_FORMAT + " ")
	format := bound ? BOUND_FORMAT : "noko-credential"
	version, vok := line(&rest, format)
	if !vok {return {}, .Corrupt}
	latest: u64 = bound ? 1 : 2
	if version != "1" && (bound || version != "2") {
		if v, ok := unsigned(version); ok && v > latest {return {}, .Too_New}
		return {}, .Corrupt
	}
	keys := [?]string{"generation", "state", "service", "account", "subject", "scopes", "client-id", "client-private", "expires-at", "access", "refresh"}
	values: [len(keys)]string
	login: Login
	for key, i in keys {
		ok: bool
		// The login line follows the state, from version 2 on.
		if i == 2 && (bound || version == "2") {
			text, found := line(&rest, "login")
			if !found {return {}, .Corrupt}
			login, ok = login_of(text)
			if !ok {return {}, .Corrupt}
		}
		values[i], ok = line(&rest, key)
		if !ok {return {}, .Corrupt}
	}
	policy: string
	if bound {
		found: bool
		policy, found = line(&rest, "policy")
		if !found || login == {} || !bound_service(service) || values[4] == "" ||
		   policy == "" || !text_ok(policy) {return {}, .Corrupt}
	}
	if rest != "end\n" {return {}, .Corrupt}
	generation, gok := unsigned(values[0])
	expires, eok := unsigned(values[8])
	if !gok || !eok || generation == 0 {return {}, .Corrupt}
	built: Record // the caller gets it whole or not at all
	switch values[1] {
	case "active":   built.state = .Active
	case "rejected": built.state = .Rejected
	case "revoked":  built.state = .Revoked
	case:            return {}, .Corrupt
	}
	if values[2] != service || values[3] != account {return {}, .Corrupt}
	for text in values[4:7] {
		if !text_ok(text) {return {}, .Corrupt}
	}
	built.generation = generation
	built.login = login
	built.grant.expires_at = i64(expires)
	published := false
	defer if !published {record_destroy(&built, allocator)}
	targets := [?]^string{&built.grant.subject, &built.grant.scopes, &built.grant.client_id, &built.grant.policy}
	texts := [?]string{values[4], values[5], values[6], policy}
	for target, i in targets {
		if texts[i] == "" {continue}
		copied, err := strings.clone(texts[i], allocator)
		if err != nil {return {}, .Memory}
		target^ = copied
	}
	secrets := [?]^secret.Secret{&built.grant.client_private, &built.grant.access, &built.grant.refresh_key}
	sources := [?]string{values[7], values[9], values[10]}
	for target, i in secrets {
		if code := take_secret(sources[i], target, allocator); code != .Ok {return {}, code}
	}
	// An active record without an access token could never be used.
	if built.state == .Active && built.grant.access == nil {return {}, .Corrupt}
	published = true
	return built, .Ok
}

@(private)
bound_service :: proc "contextless" (service: string) -> bool {
	return service == "wrike" || service == "resend" || service == "google" || social_service(service)
}


@(private)
social_service :: proc "contextless" (service: string) -> bool {
	return service == "x" || service == "thread" || service == "instagram" ||
	       service == "tiktok-business" || service == "meta-marketing"
}
