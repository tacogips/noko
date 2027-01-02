package authlocal

// Strict decoding and encoding of the historical version 2 credential file.
// All memory comes from the caller arena. A malformed credential entry refuses
// the whole file.

import au ".."
import json "../strictjson"
import "core:encoding/base64"
import "core:mem"
import "core:slice"
import "core:strings"

// Unpadded base64url of `data` in the arena.
@(private)
key_text :: proc(data: []u8, allocator: mem.Allocator) -> (string, bool) {
	table: [64]u8
	copy(table[:], "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
	text, err := base64.encode(data, table, allocator)
	if err != nil {return "", false}
	return strings.trim_right(text, "="), true
}

// The inverse of key_text for a key of exactly len(out) bytes. A re-encoding
// that differs from `text` refuses padding and nonzero spare bits.
@(private)
key_bytes :: proc(text: string, out: []u8, allocator: mem.Allocator) -> bool {
	if len(text) != (len(out) * 4 + 2) / 3 {return false}
	value: u32
	bits, n := 0, 0
	for i in 0 ..< len(text) {
		digit: u32
		switch c := text[i]; c {
		case 'A' ..= 'Z':
			digit = u32(c - 'A')
		case 'a' ..= 'z':
			digit = u32(c - 'a') + 26
		case '0' ..= '9':
			digit = u32(c - '0') + 52
		case '-':
			digit = 62
		case '_':
			digit = 63
		case:
			return false
		}
		value = (value << 6 | digit) & 0xFFFFFF
		bits += 6
		if bits >= 8 {
			bits -= 8
			if n >= len(out) {return false}
			out[n] = u8(value >> u32(bits))
			n += 1
		}
	}
	if n != len(out) {return false}
	again, ok := key_text(out, allocator)
	return ok && again == text
}

@(private)
decode_count :: proc(node: json.Node) -> (u32, bool) {
	if node.kind != .Number || len(node.text) == 0 || len(node.text) > 10 {return 0, false}
	value: u64
	for i in 0 ..< len(node.text) {
		if node.text[i] < '0' || node.text[i] > '9' {return 0, false}
		value = value * 10 + u64(node.text[i] - '0')
	}
	if value > u64(max(u32)) {return 0, false}
	return u32(value), true
}

@(private)
decode_credential :: proc(node: json.Node, user: au.Id, allocator: mem.Allocator) -> (out: au.Credential, ok: bool) {
	if !json.only(node, {"id", "key", "revoked", "signCount", "backupEligible"}) {return {}, false}
	id := json.text_member(node, "id") or_return
	key := json.member(node, "key") or_return
	revoked := json.member(node, "revoked") or_return
	count := json.member(node, "signCount") or_return
	eligible := json.member(node, "backupEligible") or_return
	if !au.valid_credential_id(id) || revoked.kind != .Bool || eligible.kind != .Bool {return {}, false}
	if !json.only(key, {"credId", "alg", "publicKey"}) {return {}, false}
	cred_id := json.text_member(key, "credId") or_return
	alg := json.member(key, "alg") or_return
	public := json.text_member(key, "publicKey") or_return
	if cred_id != id || alg.kind != .Number {return {}, false}
	length := 0
	switch alg.text {
	case "-7":
		out.alg, length = .Es256, au.MAX_PUBLIC_KEY_BYTES
	case "-8":
		out.alg, length = .Ed25519, au.ED25519_KEY_BYTES
	case:
		return {}, false
	}
	if !key_bytes(public, out.public_key[:length], allocator) {return {}, false}
	out.public_key_len = u8(length)
	if !au.valid_credential_key(out) {return {}, false}
	out.sign_count = decode_count(count) or_return
	out.id, out.user = id, user
	out.revoked, out.backup_eligible = revoked.flag, eligible.flag
	return out, true
}

// Decode `bytes` into `state`. The origin is checked before the version.
@(private)
decode :: proc(bytes: []u8, origin: string, state: ^au.State, allocator: mem.Allocator) -> Error {
	root, ok := json.parse(string(bytes), allocator)
	if !ok || root.kind != .Object {return .Unavailable}

	stored, has_origin := json.text_member(root, "origin")
	version, has_version := json.member(root, "version")
	if !has_origin || !has_version {return .Unavailable}
	if stored != origin {return .Origin_Mismatch}
	if version.kind != .Number || version.text != "2" {return .Unavailable}
	if !json.only(root, {"version", "origin", "users", "invitations"}) {return .Unavailable}

	rows, has_rows := json.member(root, "users")
	if !has_rows || rows.kind != .Array {return .Unavailable}
	for item in rows.items {
		if !json.only(item, {"id", "name", "enabled", "credentials"}) {return .Unavailable}
		id_text, has_id := json.text_member(item, "id")
		name, has_name := json.text_member(item, "name")
		enabled, has_enabled := json.member(item, "enabled")
		credentials, has_credentials := json.member(item, "credentials")
		if !has_id || !has_name || !has_enabled || !has_credentials {return .Unavailable}
		id, id_ok := au.parse_id(id_text)
		if !id_ok || enabled.kind != .Bool {return .Unavailable}
		if credentials.kind != .Array || len(credentials.items) > au.MAX_CREDENTIALS {return .Unavailable}
		for entry in credentials.items {
			credential, credential_ok := decode_credential(entry, id, allocator)
			if !credential_ok {return .Unavailable}
			if _, err := append(&state.credentials, credential); err != nil {return .Unavailable}
		}
		if _, err := append(&state.users, au.User{id, name, enabled.flag}); err != nil {return .Unavailable}
	}

	invitations, has_invitations := json.member(root, "invitations")
	if has_invitations {
		if invitations.kind != .Object {return .Unavailable}
		for digest_text, i in invitations.keys {
			item := invitations.items[i]
			if !json.only(item, {"userId", "expiresAt"}) {return .Unavailable}
			id_text, has_id := json.text_member(item, "userId")
			time_text, has_time := json.text_member(item, "expiresAt")
			if !has_id || !has_time || !au.valid_digest(digest_text) {return .Unavailable}
			id, id_ok := au.parse_id(id_text)
			expires, time_ok := au.parse_time(time_text)
			if !id_ok || !time_ok {return .Unavailable}
			invitation := au.Invitation{user = id, expires = expires}
			copy(invitation.digest[:], digest_text)
			if _, err := append(&state.invitations, invitation); err != nil {return .Unavailable}
		}
	}
	if !au.valid_state(state) {return .Unavailable}
	return .None
}

// Append the records of one user.
@(private)
encode_credentials :: proc(b: ^strings.Builder, state: ^au.State, user: au.Id, allocator: mem.Allocator) -> Error {
	written := 0
	for credential in state.credentials {
		if credential.user != user {continue}
		// The slack above the limit holds at least one more whole record.
		if strings.builder_len(b^) > FILE_LIMIT {return .Capacity}
		if !au.valid_credential_id(credential.id) || !au.valid_credential_key(credential) {return .Unavailable}
		key := credential.public_key
		public, encoded := key_text(key[:int(credential.public_key_len)], allocator)
		if !encoded {return .Unavailable}
		if written > 0 {strings.write_byte(b, ',')}
		written += 1
		strings.write_string(b, `{"id":"`)
		strings.write_string(b, credential.id)
		strings.write_string(b, `","key":{"credId":"`)
		strings.write_string(b, credential.id)
		strings.write_string(b, `","alg":`)
		strings.write_int(b, int(credential.alg))
		strings.write_string(b, `,"publicKey":"`)
		strings.write_string(b, public)
		strings.write_string(b, `"},"revoked":`)
		strings.write_string(b, "true" if credential.revoked else "false")
		strings.write_string(b, `,"signCount":`)
		strings.write_u64(b, u64(credential.sign_count))
		strings.write_string(b, `,"backupEligible":`)
		strings.write_string(b, "true" if credential.backup_eligible else "false")
		strings.write_byte(b, '}')
	}
	return .None
}

// Encode a validated state. Invitations are ordered by digest.
@(private)
encode :: proc(state: ^au.State, origin: string, allocator: mem.Allocator) -> (out: []u8, err: Error) {
	if !au.valid_state(state) {return nil, .Unavailable}
	// Fixed buffer, so growth failure cannot silently truncate the file.
	buffer, alloc_err := make([]u8, FILE_LIMIT + SLACK, allocator)
	if alloc_err != nil {return nil, .Unavailable}
	b := strings.builder_from_bytes(buffer)
	strings.write_string(&b, `{"version":2,"origin":`)
	au.write_json_string(&b, origin)
	strings.write_string(&b, `,"users":[`)
	for user, i in state.users {
		if strings.builder_len(b) > FILE_LIMIT {return nil, .Capacity}
		if i > 0 {strings.write_byte(&b, ',')}
		id := au.format_id(user.id)
		strings.write_string(&b, `{"id":"`)
		strings.write_string(&b, string(id[:]))
		strings.write_string(&b, `","name":`)
		au.write_json_string(&b, user.name)
		strings.write_string(&b, `,"enabled":`)
		strings.write_string(&b, "true" if user.enabled else "false")
		strings.write_string(&b, `,"credentials":[`)
		encode_credentials(&b, state, user.id, allocator) or_return
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, `],"invitations":{`)
	slice.sort_by(state.invitations[:], proc(a, b: au.Invitation) -> bool {
		left, right := a.digest, b.digest
		return string(left[:]) < string(right[:])
	})
	for item, i in state.invitations {
		if strings.builder_len(b) > FILE_LIMIT {return nil, .Capacity}
		if i > 0 {strings.write_byte(&b, ',')}
		digest := item.digest
		id := au.format_id(item.user)
		au.write_json_string(&b, string(digest[:]))
		strings.write_string(&b, `:{"userId":"`)
		strings.write_string(&b, string(id[:]))
		strings.write_string(&b, `","expiresAt":"`)
		au.write_time(&b, item.expires, "Z")
		strings.write_string(&b, `"}`)
	}
	strings.write_string(&b, "}}")
	if strings.builder_len(b) > FILE_LIMIT {return nil, .Capacity}
	return b.buf[:], .None
}
