// The pure parts of the authorization code flow: PKCE, percent encoding, the
// callback request head, the token answer and the replace rule.
package connector_google

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import auth "../auth"
import secret "../secret"

// base64url(sha256(verifier)) without padding.
challenge_of :: proc(verifier: string, out: ^[43]u8) {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, verifier, digest[:])
	_, _ = base64.encode_into_buf(out[:], digest[:], base64.ENC_URL_TABLE, {.No_Padding})
	mem.zero_explicit(&digest, size_of(digest))
}

// Parses one JSON document into an arena over one buffer that is zeroed on
// close. Values that stay must be copied out before.
@(private)
Json :: struct {
	buffer:    []u8,
	arena:     mem.Arena,
	no_memory: bool,
}

@(private)
JSON_ARENA :: 512 * 1024

@(private)
json_open :: proc(j: ^Json, data: []u8) -> (json.Object, bool) {
	buffer, err := make([]u8, JSON_ARENA)
	if err != nil {
		j.no_memory = true
		return nil, false
	}
	j.buffer = buffer
	mem.arena_init(&j.arena, buffer)
	value, jerr := json.parse(data, .JSON, true, mem.arena_allocator(&j.arena))
	if jerr != .None {return nil, false}
	object, is_object := value.(json.Object)
	return object, is_object
}

@(private)
json_close :: proc(j: ^Json) {
	if j.buffer == nil {return}
	mem.zero_explicit(raw_data(j.buffer), len(j.buffer))
	delete(j.buffer)
	j.buffer = nil
}

@(private)
unreserved :: proc "contextless" (c: u8) -> bool {
	switch c {
	case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
		return true
	}
	return false
}

// A bounded writer: a form or URL that does not fit fails as a whole.
Writer :: struct {
	buffer: []u8,
	n:      int,
	full:   bool,
}

put :: proc(w: ^Writer, text: string) {
	if w.full || len(text) > len(w.buffer) - w.n {
		w.full = true
		return
	}
	w.n += copy(w.buffer[w.n:], text)
}

// Percent encoding of RFC 3986.
put_encoded :: proc(w: ^Writer, text: string) {
	digits := "0123456789ABCDEF"
	for i in 0 ..< len(text) {
		c := text[i]
		if unreserved(c) {
			put(w, text[i:i + 1])
			continue
		}
		escape := [3]u8{'%', digits[c >> 4], digits[c & 15]}
		put(w, string(escape[:]))
	}
}

// name=value, with "&" before it unless it is first.
put_field :: proc(w: ^Writer, name, value: string, first := false) {
	if !first {put(w, "&")}
	put(w, name)
	put(w, "=")
	put_encoded(w, value)
}

Callback_Kind :: enum u8 {
	Not_Ours,
	Invalid,
	Code,
	Refused,
}

Callback :: struct {
	kind:  Callback_Kind,
	value: string, // the code or the error name, borrowed from head
}

@(private)
MAX_VALUE :: 8192

@(private)
hex_value :: proc "contextless" (c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

// Decodes a query value in place; "+" is a space.
@(private)
decode_value :: proc(text: []u8) -> (string, bool) {
	n := 0
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		switch c {
		case '+':
			c = ' '
		case '%':
			if i + 2 >= len(text) {return "", false}
			hi, lo := hex_value(text[i + 1]), hex_value(text[i + 2])
			if hi < 0 || lo < 0 {return "", false}
			c = u8(hi << 4 | lo)
			i += 2
		}
		text[n] = c
		n += 1
	}
	return string(text[:n]), true
}

@(private)
printable :: proc(value: string, spaces: bool) -> bool {
	if len(value) > MAX_VALUE {return false}
	for i in 0 ..< len(value) {
		c := value[i]
		if c == ' ' && spaces {continue}
		if c < 0x21 || c > 0x7e {return false}
	}
	return true
}

@(private)
state_equal :: proc(got, want: string) -> bool {
	when MUTANT == "state_unchecked" {
		return true
	}
	return len(got) == len(want) && crypto.compare_constant_time(transmute([]u8)got, transmute([]u8)want) == 1
}

// One request head. Valid only with the exact path, one state equal to ours,
// iss absent or Google's, and exactly one of code and error.
callback_parse :: proc(head: []u8, path, state: string) -> Callback {
	invalid := Callback{kind = .Invalid}
	text := string(head)
	line_end := strings.index(text, "\r\n")
	if line_end < 0 {return invalid}
	line := text[:line_end]
	first := strings.index_byte(line, ' ')
	if first < 0 {return invalid}
	last := strings.last_index_byte(line, ' ')
	if last <= first {return invalid}
	method, target, version := line[:first], line[first + 1:last], line[last + 1:]
	if strings.index_byte(target, ' ') >= 0 {return invalid}
	question := strings.index_byte(target, '?')
	found := target if question < 0 else target[:question]
	if found != path {return {kind = .Not_Ours}}
	if method != "GET" || (version != "HTTP/1.1" && version != "HTTP/1.0") {return invalid}
	if question < 0 {return invalid}

	query := head[first + 1 + question + 1:last]
	got_state, code, refusal, issuer: string
	states, codes, errors, issuers := 0, 0, 0, 0
	for start := 0; start <= len(query); {
		end := start
		for end < len(query) && query[end] != '&' {end += 1}
		pair := query[start:end]
		start = end + 1
		if len(pair) == 0 {continue}
		equals := 0
		for equals < len(pair) && pair[equals] != '=' {equals += 1}
		if equals == len(pair) {return invalid}
		name, name_ok := decode_value(pair[:equals])
		value, value_ok := decode_value(pair[equals + 1:])
		if !name_ok || !value_ok || !printable(value, name == "scope") {return invalid}
		switch name {
		case "state":
			states += 1
			got_state = value
		case "code":
			codes += 1
			code = value
		case "error":
			errors += 1
			refusal = value
		case "iss":
			issuers += 1
			issuer = value
		}
	}
	if states != 1 || codes > 1 || errors > 1 || issuers > 1 {return invalid}
	if !state_equal(got_state, state) {return invalid}
	if issuers == 1 && issuer != "https://accounts.google.com" {return invalid}
	if codes + errors != 1 {return invalid}
	if codes == 1 {
		if code == "" {return invalid}
		return {kind = .Code, value = code}
	}
	if refusal == "" {return invalid}
	return {kind = .Refused, value = refusal}
}

Tokens :: struct {
	access, refresh_key: secret.Secret, // owned
	expires_in:          i64,
	scopes:              string, // owned
}

Token_Result :: enum u8 {
	Ok,
	Grant_Refused,
	Client_Refused,
	Service_Failed,
	Bad_Response,
	Memory,
}

MAX_EXPIRES_IN :: 31_536_000

tokens_destroy :: proc(t: ^Tokens) {
	secret.destroy(&t.access)
	secret.destroy(&t.refresh_key)
	delete(t.scopes)
	t^ = {}
}

@(private)
token_member :: proc(o: json.Object, name: string) -> (string, bool) {
	value, ok := text_member(o, name)
	if !ok || value == "" || len(value) > secret.MAX_BYTES || !secret.visible(value) {return "", false}
	return value, true
}

// The answer of the token endpoint. A sign-in also needs refresh_token and
// scope. out is filled only for Ok.
token_parse :: proc(status: int, body: []u8, sign_in: bool, out: ^Tokens, exact_refresh_scope := "", match_scope_set := false) -> Token_Result {
	out^ = {}
	if status != 200 && status != 400 && status != 401 {return .Service_Failed}
	doc: Json
	root, ok := json_open(&doc, body)
	defer json_close(&doc)
	if !ok && doc.no_memory {return .Memory}
	if status != 200 {
		if !ok {return .Service_Failed}
		error_name, _ := text_member(root, "error")
		switch error_name {
		case "invalid_grant":
			return .Grant_Refused
		case "invalid_client", "unauthorized_client", "deleted_client":
			return .Client_Refused
		}
		return .Service_Failed
	}
	if !ok {return .Bad_Response}
	access, access_ok := token_member(root, "access_token")
	if !access_ok {return .Bad_Response}
	expires, expires_ok := root["expires_in"]
	seconds, is_integer := expires.(json.Integer)
	if !expires_ok || !is_integer || seconds < 1 || seconds > MAX_EXPIRES_IN {return .Bad_Response}
	if _, present := root["token_type"]; present {
		kind, kind_ok := text_member(root, "token_type")
		if !kind_ok || !strings.equal_fold(kind, "Bearer") {return .Bad_Response}
	}
	refresh_key := ""
	if _, present := root["refresh_token"]; present || sign_in {
		refresh_ok: bool
		refresh_key, refresh_ok = token_member(root, "refresh_token")
		if !refresh_ok {return .Bad_Response}
	}
	scope := ""
	_, present_scope := root["scope"]
	if sign_in || exact_refresh_scope != "" && present_scope {
		scope_ok: bool
		scope, scope_ok = text_member(root, "scope")
		if !scope_ok || len(scope) > secret.MAX_BYTES {return .Bad_Response}
		if exact_refresh_scope != "" && scope != exact_refresh_scope &&
		   (!match_scope_set || !same_refresh_scopes(exact_refresh_scope, scope)) {return .Bad_Response}
		for i in 0 ..< len(scope) {
			if scope[i] < 0x20 || scope[i] > 0x7e {return .Bad_Response}
		}
	}
	made: bool
	if out.access, made = secret.make_secret(access); !made {return .Memory}
	if refresh_key != "" {
		if out.refresh_key, made = secret.make_secret(refresh_key); !made {
			tokens_destroy(out)
			return .Memory
		}
	}
	err: runtime.Allocator_Error
	if out.scopes, err = strings.clone(scope); err != nil {
		tokens_destroy(out)
		return .Memory
	}
	out.expires_in = i64(seconds)
	return .Ok
}

// The opted-in workflow caller has already checked the exact stored scope
// set. A server may reorder the words but may not add, drop or duplicate one.
@(private)
same_refresh_scopes :: proc(expected, supplied: string) -> bool {
	if len(expected) != len(supplied) {return false}
	left, right := expected, supplied
	for word in strings.split_iterator(&left, " ") {
		if word == "" || !has_scope(supplied, word) {return false}
	}
	for word in strings.split_iterator(&right, " ") {
		if word == "" || !has_scope(expected, word) {return false}
	}
	return true
}

// What a sign-in saw of the record when it began.
Seen :: struct {
	state:      auth.State,
	generation: u64,
	login:      auth.Login,
	scopes:     string,
}

// True when storing now replaces nothing that the sign-in did not see: still no
// record, the unchanged record of a known login, or a later generation of that
// login after a refresh or rejection. All cases require the original scopes.
may_replace :: proc(seen, now: Seen) -> bool {
	if !auth.same_sign_in({seen.state, seen.generation, seen.login}, {now.state, now.generation, now.login}) {return false}
	if seen.scopes != now.scopes {return false}
	if seen.state == now.state && seen.generation == now.generation {return true}
	held :: proc(s: auth.State) -> bool {return s == .Active || s == .Rejected}
	return held(seen.state) && held(now.state) && now.generation > seen.generation
}
