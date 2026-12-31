package serviceclient

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import au "../authusers"
import lw "../localweb"
import wa "../webauth"
import wd "../webdevice"

@(private)
decode_account_status :: proc(raw, origin, user: string, verified: ^bool = nil) -> bool {
	if len(raw) > 2048 || !utf8.valid_string(raw) {return false}
	t := json.make_tokenizer(raw, .JSON)
	if !expect_token(&t, .Open_Brace) {return false}
	left: u32 = 15
	scratch: [USER_MAX * 6 + 16]u8
	defer mem.zero_explicit(&scratch, size_of(scratch))
	status, actual_user: string
	user_is_null := false
	for left != 0 {
		switch member(&t, {"status", "user", "method", "origin"}, &left) {
		case 0:
			status = plain_token(&t)
			if status != "signed-out" && status != "signed-in" {return false}
		case 1:
			peek := t
			if expect_token(&peek, .Null) {
				t = peek
				user_is_null = true
			} else {
				actual_user = read_user(&t, scratch[:])
				if actual_user == "" {return false}
			}
		case 2: if plain_token(&t) != "passkey" {return false}
		case 3: if plain_token(&t) != origin {return false}
		case: return false
		}
	}
	if !end_object(&t) || user_is_null != (status == "signed-out") {return false}
	if verified != nil {verified^ = true}
	return actual_user == user
}

@(private)
read_user :: proc(t: ^json.Tokenizer, scratch: []u8) -> string {
	u, err := json.get_token(t)
	if err != nil || u.kind != .String || !json.is_valid_string_literal(u.text, .JSON) {return ""}
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	name, issue := json.unquote_string(u, .JSON, mem.arena_allocator(&arena))
	if issue != nil || !au.valid_name(name) {return ""}
	return name
}

@(private)
end_object :: proc(t: ^json.Tokenizer) -> bool {
	return expect_token(t, .Close_Brace) && expect_token(t, .EOF)
}

@(private)
status_object :: proc(raw, state: string) -> bool {
	t := json.make_tokenizer(raw, .JSON)
	left: u32 = 1
	return expect_token(&t, .Open_Brace) && member(&t, {"status"}, &left) == 0 &&
	       plain_token(&t) == state && end_object(&t)
}

@(private)
account_refusal :: proc(raw, code: string) -> bool {
	if len(raw) > 256 {return false}
	t := json.make_tokenizer(raw, .JSON)
	root, fields: u32 = 1, 3
	if !expect_token(&t, .Open_Brace) || member(&t, {"error"}, &root) != 0 ||
	   !expect_token(&t, .Open_Brace) {return false}
	for fields != 0 {
		if member(&t, {"code", "message"}, &fields) < 0 || plain_token(&t) != code {return false}
	}
	return expect_token(&t, .Close_Brace) && end_object(&t)
}

@(private)
decode_issued :: proc(reply: Account_Reply, origin: string, passkey: bool, out: ^Human) -> bool {
	if reply.status != 200 || len(reply.body) > 1024 || !utf8.valid_string(reply.body) {return false}
	t := json.make_tokenizer(reply.body, .JSON)
	if !expect_token(&t, .Open_Brace) {return false}
	token, user: string
	scratch: [USER_MAX * 6 + 16]u8
	defer mem.zero_explicit(&scratch, size_of(scratch))
	if passkey {
		left: u32 = 1
		if member(&t, {"user"}, &left) != 0 {return false}
		user = read_user(&t, scratch[:])
		prefix :: "noko_session="
		if reply.cookies != 1 || !strings.has_prefix(reply.cookie, prefix) || len(reply.cookie) < len(prefix) + 43 {return false}
		token = reply.cookie[len(prefix):len(prefix)+43]
		if !cookie_exact(reply.cookie, token, origin, false) {return false}
	} else {
		if reply.cookies != 0 {return false}
		left: u32 = 7
		for left != 0 {
			switch member(&t, {"status", "user", "token"}, &left) {
			case 0: if plain_token(&t) != "authorized" {return false}
			case 1: user = read_user(&t, scratch[:])
			case 2: token = plain_token(&t)
			case: return false
			}
		}
	}
	if user == "" || !au.valid_digest(token) || !end_object(&t) {return false}
	out^ = {}
	copy(out.user[:], user)
	copy(out.token[:], token)
	return true
}

@(private)
cookie_exact :: proc(value, token, origin: string, clear: bool) -> bool {
	buf: [256]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	expected, ok := lw.format_set_cookie(buf[:], token, origin, clear)
	return ok && value == expected
}

@(private)
Device_Challenge :: struct {
	code: [wd.CODE_LEN]u8,
	id, secret: [wd.TOKEN_LEN]u8,
}

@(private)
decode_device_start :: proc(raw: string, port: u16, out: ^Device_Challenge) -> bool {
	if len(raw) > 1024 || !utf8.valid_string(raw) {return false}
	t := json.make_tokenizer(raw, .JSON)
	if !expect_token(&t, .Open_Brace) {return false}
	left: u32 = 15
	code, id, secret, url: string
	for left != 0 {
		switch member(&t, {"code", "deviceID", "deviceSecret", "verificationURL"}, &left) {
		case 0: code = plain_token(&t)
		case 1: id = plain_token(&t)
		case 2: secret = plain_token(&t)
		case 3: url = plain_token(&t)
		case: return false
		}
	}
	if len(code) != wd.CODE_LEN || !au.valid_digest(id) || !au.valid_digest(secret) || !end_object(&t) {return false}
	for c in code {
		if !strings.contains_rune("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_", c) {return false}
	}
	host, expected: [128]u8
	b := strings.builder_from_bytes(host[:])
	strings.write_string(&b, "http://127.0.0.1:")
	strings.write_uint(&b, uint(port))
	defer mem.zero_explicit(&expected, size_of(expected))
	if url != wd.verification_url(expected[:], strings.to_string(b), id) {return false}
	copy(out.code[:], code)
	copy(out.id[:], id)
	copy(out.secret[:], secret)
	return true
}

@(private)
decode_options :: proc(raw, origin: string, since: time.Tick, out: ^Passkey_Request, ceremony: ^[43]u8) -> bool {
	if len(raw) > 2048 || !utf8.valid_string(raw) {return false}
	t := json.make_tokenizer(raw, .JSON, parse_integers = true)
	if !expect_token(&t, .Open_Brace) {return false}
	root: u32 = 3
	for root != 0 {
		switch member(&t, {"ceremonyID", "publicKey"}, &root) {
		case 0:
			token := plain_token(&t)
			if !au.valid_digest(token) {return false}
			copy(ceremony[:], token)
		case 1:
			if !expect_token(&t, .Open_Brace) {return false}
			left: u32 = 31
			for left != 0 {
				switch member(&t, {"allowCredentials", "challenge", "rpId", "timeout", "userVerification"}, &left) {
				case 0:
					if !expect_token(&t, .Open_Bracket) || !expect_token(&t, .Close_Bracket) {return false}
				case 1:
					n, ok := wa.base64url_decode(out.challenge[:], plain_token(&t))
					if !ok || n != len(out.challenge) {return false}
				case 2: if plain_token(&t) != wa.rp_id_of(origin) {return false}
				case 3:
					token, err := json.get_token(&t)
					if err != nil || token.kind != .Integer {return false}
					ms, ok := decimal(token.text, 300_000)
					if !ok {return false}
					out.deadline = time.tick_add(since, time.Duration(ms) * time.Millisecond)
				case 4: if plain_token(&t) != "required" {return false}
				case: return false
				}
			}
			if !expect_token(&t, .Close_Brace) {return false}
		case: return false
		}
	}
	if !end_object(&t) {return false}
	out.origin, _ = au.parse_origin(origin)
	return time.tick_diff(time.tick_now(), out.deadline) > 0
}
