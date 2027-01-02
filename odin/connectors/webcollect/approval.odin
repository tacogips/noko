package webcollect

import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

APPROVAL_LIMIT :: 8192

Approval :: struct {
	url, method, body_sha256, key, action, route, model: string,
	revision, expires: u64,
}

Approval_Phase :: enum u8 { Invalid, Mutation, Model_Scope, Model_Reserve, Model_Finish }

Approval_Ticket :: struct {
	home_dev, home_ino, dir_dev, dir_ino, file_dev, file_ino: u64,
	reserved: bool,
}

// A decimal u64 with no sign, fractional part or overflow.
decimal_u64 :: proc(text: string) -> (n: u64, ok: bool) {
	if text == "" || (len(text) > 1 && text[0] == '0') {return 0, false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

body_sha256 :: proc(text: string) -> (encoded: [64]u8) {
	h: sha2.Context_256
	digest: [32]u8
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)text)
	sha2.final(&h, digest[:])
	hex := "0123456789abcdef"
	for byte, i in digest {encoded[2*i], encoded[2*i+1] = hex[byte >> 4], hex[byte & 15]}
	return
}

// Reject lone surrogate escapes before the standard decoder can replace them.
strict_json_string :: proc(token: json.Token) -> bool {
	if token.kind != .String || len(token.text) < 2 || token.text[0] != '"' {return false}
	s := token.text[1:len(token.text)-1]
	surrogate :: proc(s: string) -> int {
		if len(s) < 6 || s[:2] != "\\u" || (s[2] != 'd' && s[2] != 'D') {return 0}
		switch s[3] {
		case '8'..='9', 'a'..='b', 'A'..='B': return 1
		case 'c'..='f', 'C'..='F': return 2
		}
		return 0
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] < ' ' {return false}
		if s[i] != '\\' {continue}
		if i + 1 >= len(s) {return false}
		switch surrogate(s[i:]) {
		case 1:
			if surrogate(s[i+6:]) != 2 {return false}
			i += 11
		case 2: return false
		case: i += 1
		}
	}
	return true
}

@(private)
approval_matches :: proc(bytes: []u8, want: Approval, phase: Approval_Phase) -> bool {
	text := string(bytes)
	if !utf8.valid_string(text) || strings.has_prefix(text, "\xef\xbb\xbf") {return false}
	scratch: [APPROVAL_LIMIT * 2]u8
	arena: mem.Arena
	mem.arena_init(&arena, scratch[:])
	allocator := mem.arena_allocator(&arena)
	t := json.make_tokenizer(text, .JSON, true)
	root, err := json.get_token(&t)
	if err != nil || root.kind != .Open_Brace {return false}
	mutation := phase == .Mutation
	model_keys := [?]string{"version", "url", "expires", "key", "action", "revision", "route", "model"}
	mutation_keys := [?]string{"version", "url", "expires", "method", "body_sha256"}
	keys := mutation_keys[:] if mutation else model_keys[:]
	seen: u16
	for i in 0..<len(keys) {
		if i != 0 {
			comma, e := json.get_token(&t)
			if e != nil || comma.kind != .Comma {return false}
		}
		k, e := json.get_token(&t)
		if e != nil || !strict_json_string(k) {return false}
		index := -1
		for key, j in keys {if k.text[1:len(k.text)-1] == key {index = j; break}}
		if index < 0 {return false}
		bit := u16(1) << u16(index)
		if seen & bit != 0 {return false}
		seen |= bit
		colon, ce := json.get_token(&t)
		v, ve := json.get_token(&t)
		if ce != nil || colon.kind != .Colon || ve != nil {return false}
		key := keys[index]
		if key == "version" || key == "expires" || key == "revision" {
			if v.kind != .Integer {return false}
			n, ok := decimal_u64(v.text)
			if !ok {return false}
			switch key {
			case "version": if n != 1 {return false}
			case "expires":
				now := time.to_unix_seconds(time.now())
				if now < 0 || n <= u64(now) || n > u64(max(i64)) {return false}
			case "revision": if n != want.revision {return false}
			}
			continue
		}
		if !strict_json_string(v) {return false}
		val, decode := json.unquote_string(v, .JSON, allocator)
		if decode != nil {return false}
		if val == "" || !utf8.valid_string(val) {return false}
		for r in val {if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}}
		switch key {
		case "url": if val != want.url {return false}
		case "method": if val != want.method {return false}
		case "body_sha256": if val != want.body_sha256 {return false}
		case "key": if val != want.key {return false}
		case "action": if val != want.action {return false}
		case "route": if val != want.route {return false}
		case "model": if phase != .Model_Scope && val != want.model {return false}
		}
	}
	close, closing := json.get_token(&t)
	end, ended := json.get_token(&t)
	return closing == nil && close.kind == .Close_Brace && ended == .EOF && end.offset == len(text)
}
