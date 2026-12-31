package webauth

// WebAuthn registration and assertion checks. Signatures and public keys are
// judged only by the Odin core cryptography packages. Allocations come from the
// caller allocator, which should be an arena.

import au "../authusers"
import json "../authusers/strictjson"
import "core:crypto/ecdsa"
import "core:crypto/ed25519"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"

FLAG_USER_PRESENT :: 0x01
FLAG_USER_VERIFIED :: 0x04
FLAG_BACKUP_ELIGIBLE :: 0x08
FLAG_BACKUP_STATE :: 0x10
FLAG_ATTESTED_DATA :: 0x40
FLAG_EXTENSION_DATA :: 0x80

@(private)
AUTH_DATA_HEADER :: 37 // rpIdHash, flags, counter
@(private)
ATTESTED_ID_OFFSET :: 55 // header, AAGUID, ID length

// COSE key labels and values.
@(private)
COSE_KTY :: 1
@(private)
COSE_ALG :: 3
@(private)
COSE_CRV :: -1
@(private)
COSE_X :: -2
@(private)
COSE_Y :: -3
@(private)
COSE_KTY_OKP :: 1
@(private)
COSE_KTY_EC2 :: 2
@(private)
COSE_CRV_P256 :: 1
@(private)
COSE_CRV_ED25519 :: 6
@(private)
P256_COORDINATE_BYTES :: 32

Registration_Input :: struct {
	type, id:           string,
	raw_id:             []u8,
	client_data_json:   []u8,
	attestation_object: []u8,
	origin:             string,
	challenge:          [CHALLENGE_BYTES]u8,
}

Assertion_Input :: struct {
	type, id:           string,
	raw_id:             []u8,
	client_data_json:   []u8,
	authenticator_data: []u8,
	signature:          []u8,
	user_handle:        []u8,
	origin:             string,
	challenge:          [CHALLENGE_BYTES]u8,
}

// The relying party ID of an admitted canonical origin is its host.
rp_id_of :: proc(origin: string) -> string {
	rest := origin
	if at := strings.index(rest, "://"); at >= 0 {rest = rest[at + 3:]}
	if colon := strings.index_byte(rest, ':'); colon >= 0 {rest = rest[:colon]}
	return rest
}

@(private)
sha256_of :: proc(data: []u8) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, sum[:])
	return
}

@(private)
check_credential_id :: proc(type, id: string, raw_id: []u8) -> Error {
	if type != "public-key" || len(raw_id) == 0 || len(raw_id) > au.MAX_CREDENTIAL_ID_BYTES {return .Unauthorized}
	buffer: [au.MAX_CREDENTIAL_ID_TEXT]u8
	text, ok := base64url_encode(buffer[:], raw_id)
	if !ok || text != id {return .Unauthorized}
	return .None
}

@(private)
check_client_data :: proc(
	data: []u8,
	kind, origin: string,
	challenge: [CHALLENGE_BYTES]u8,
	allocator: mem.Allocator,
) -> Error {
	if len(data) > MAX_CLIENT_DATA_BYTES {return .Invalid_Request}
	root, ok := json.parse(string(data), allocator)
	if !ok || root.kind != .Object {return .Unauthorized}
	secret := challenge
	buffer: [TOKEN_BYTES]u8
	expected, encoded := base64url_encode(buffer[:], secret[:])
	type, has_type := json.text_member(root, "type")
	sent, has_challenge := json.text_member(root, "challenge")
	from, has_origin := json.text_member(root, "origin")
	if !encoded || !has_type || !has_challenge || !has_origin {return .Unauthorized}
	if type != kind || sent != expected || from != origin {return .Unauthorized}
	if cross, present := json.member(root, "crossOrigin"); present {
		if cross.kind != .Null && (cross.kind != .Bool || cross.flag) {return .Unauthorized}
	}
	if _, present := json.member(root, "topOrigin"); present {return .Unauthorized}
	return .None
}

// Check the platform's original signed client data before transporting it.
assertion_client_data :: proc(input: Assertion_Input, allocator: mem.Allocator) -> Error {
	return check_client_data(input.client_data_json, "webauthn.get", input.origin, input.challenge, allocator)
}

@(private)
Auth_Header :: struct {
	flags:   u8,
	counter: u32,
}

@(private)
check_auth_header :: proc(data: []u8, origin: string, attested: bool) -> (out: Auth_Header, err: Error) {
	if len(data) < AUTH_DATA_HEADER {return {}, .Invalid_Request}
	expected := sha256_of(transmute([]u8)rp_id_of(origin))
	if string(data[:32]) != string(expected[:]) {return {}, .Unauthorized}
	out.flags = data[32]
	required := u8(FLAG_USER_PRESENT | FLAG_USER_VERIFIED)
	if out.flags & required != required {return {}, .Unauthorized}
	if out.flags & FLAG_BACKUP_STATE != 0 && out.flags & FLAG_BACKUP_ELIGIBLE == 0 {return {}, .Unauthorized}
	if (out.flags & FLAG_ATTESTED_DATA != 0) != attested {return {}, .Invalid_Request}
	for b in data[33:AUTH_DATA_HEADER] {out.counter = out.counter << 8 | u32(b)}
	return out, .None
}

// Only an extension map may follow, and only when its flag is set.
@(private)
check_tail :: proc(tail: []u8, flags: u8, allocator: mem.Allocator) -> Error {
	rest := tail
	if flags & FLAG_EXTENSION_DATA != 0 {
		value, after, ok := cbor_decode(rest, allocator)
		if !ok || value.kind != .Map {return .Invalid_Request}
		rest = after
	}
	if len(rest) != 0 {return .Invalid_Request}
	return .None
}

@(private)
cose_number :: proc(key: Cbor, label: i64) -> (i64, bool) {
	value, found := cbor_int_member(key, label)
	if !found {return 0, false}
	return cbor_int(value)
}

@(private)
cose_coordinate :: proc(key: Cbor, label: i64) -> ([]u8, bool) {
	value, found := cbor_int_member(key, label)
	if !found || value.kind != .Bytes || len(value.bytes) != P256_COORDINATE_BYTES {return nil, false}
	return value.bytes, true
}

// ES256 and Ed25519 keys only. The point is validated by the core packages.
@(private)
cose_key :: proc(key: Cbor, out: ^au.Credential) -> bool {
	if key.kind != .Map {return false}
	kty := cose_number(key, COSE_KTY) or_return
	alg := cose_number(key, COSE_ALG) or_return
	crv := cose_number(key, COSE_CRV) or_return
	x := cose_coordinate(key, COSE_X) or_return
	switch {
	case alg == i64(au.Key_Algorithm.Es256) && kty == COSE_KTY_EC2 && crv == COSE_CRV_P256 && len(key.keys) == 5:
		y := cose_coordinate(key, COSE_Y) or_return
		out.alg = .Es256
		out.public_key[0] = au.SEC1_UNCOMPRESSED
		copy(out.public_key[1:], x)
		copy(out.public_key[1 + P256_COORDINATE_BYTES:], y)
		out.public_key_len = au.MAX_PUBLIC_KEY_BYTES
		public: ecdsa.Public_Key
		return ecdsa.public_key_set_bytes(&public, .SECP256R1, out.public_key[:])
	case alg == i64(au.Key_Algorithm.Ed25519) && kty == COSE_KTY_OKP && crv == COSE_CRV_ED25519 && len(key.keys) == 4:
		out.alg = .Ed25519
		copy(out.public_key[:au.ED25519_KEY_BYTES], x)
		out.public_key_len = au.ED25519_KEY_BYTES
		public: ed25519.Public_Key
		return ed25519.public_key_set_bytes(&public, out.public_key[:au.ED25519_KEY_BYTES])
	}
	return false
}

// A new credential from a "none" attestation. The ID borrows input.id.
verify_registration :: proc(input: Registration_Input, allocator: mem.Allocator) -> (out: au.Credential, err: Error) {
	check_credential_id(input.type, input.id, input.raw_id) or_return
	check_client_data(input.client_data_json, "webauthn.create", input.origin, input.challenge, allocator) or_return
	if len(input.attestation_object) > MAX_AUTHENTICATOR_BYTES {return {}, .Invalid_Request}
	object, after, ok := cbor_decode(input.attestation_object, allocator)
	if !ok || object.kind != .Map || len(after) != 0 || len(object.keys) != 3 {return {}, .Invalid_Request}
	format, has_format := cbor_text_member(object, "fmt")
	statement, has_statement := cbor_text_member(object, "attStmt")
	data, has_data := cbor_text_member(object, "authData")
	if !has_format || !has_statement || !has_data {return {}, .Invalid_Request}
	if format.kind != .Text || string(format.bytes) != "none" {return {}, .Unauthorized}
	if statement.kind != .Map || len(statement.keys) != 0 {return {}, .Unauthorized}
	if data.kind != .Bytes || len(data.bytes) < ATTESTED_ID_OFFSET {return {}, .Invalid_Request}
	header := check_auth_header(data.bytes, input.origin, true) or_return
	length := int(data.bytes[53]) << 8 | int(data.bytes[54])
	if length > len(data.bytes) - ATTESTED_ID_OFFSET {return {}, .Invalid_Request}
	end := ATTESTED_ID_OFFSET + length
	if string(data.bytes[ATTESTED_ID_OFFSET:end]) != string(input.raw_id) {return {}, .Unauthorized}
	key, tail, key_ok := cbor_decode(data.bytes[end:], allocator)
	if !key_ok {return {}, .Invalid_Request}
	if !cose_key(key, &out) {return {}, .Unauthorized}
	check_tail(tail, header.flags, allocator) or_return
	out.id = input.id
	out.sign_count = header.counter
	out.backup_eligible = header.flags & FLAG_BACKUP_ELIGIBLE != 0
	return out, .None
}

@(private)
signature_valid :: proc(stored: au.Credential, message, signature: []u8) -> bool {
	key := stored.public_key
	switch stored.alg {
	case .Es256:
		public: ecdsa.Public_Key
		if !ecdsa.public_key_set_bytes(&public, .SECP256R1, key[:int(stored.public_key_len)]) {return false}
		return ecdsa.verify_asn1(&public, .SHA256, message, signature)
	case .Ed25519:
		public: ed25519.Public_Key
		if !ed25519.public_key_set_bytes(&public, key[:int(stored.public_key_len)]) {return false}
		return ed25519.verify(&public, message, signature)
	case .None:
	}
	return false
}

// Verify one assertion against the stored record. Returns the new counter.
verify_assertion :: proc(
	input: Assertion_Input,
	stored: au.Credential,
	allocator: mem.Allocator,
) -> (
	sign_count: u32,
	backup_eligible: bool,
	err: Error,
) {
	check_credential_id(input.type, input.id, input.raw_id) or_return
	if input.id != stored.id {return 0, false, .Unauthorized}
	owner := stored.user
	if string(input.user_handle) != string(owner[:]) {return 0, false, .Unauthorized}
	assertion_client_data(input, allocator) or_return
	if len(input.authenticator_data) > MAX_AUTHENTICATOR_BYTES || len(input.signature) > MAX_SIGNATURE_BYTES {
		return 0, false, .Invalid_Request
	}
	header := check_auth_header(input.authenticator_data, input.origin, false) or_return
	check_tail(input.authenticator_data[AUTH_DATA_HEADER:], header.flags, allocator) or_return

	client_hash := sha256_of(input.client_data_json)
	message, alloc_err := make([]u8, len(input.authenticator_data) + len(client_hash), allocator)
	if alloc_err != nil {return 0, false, .Unavailable}
	copy(message, input.authenticator_data)
	copy(message[len(input.authenticator_data):], client_hash[:])
	if !signature_valid(stored, message, input.signature) {return 0, false, .Unauthorized}

	eligible := header.flags & FLAG_BACKUP_ELIGIBLE != 0
	if !sign_count_admit(stored.sign_count, header.counter, stored.backup_eligible, eligible) {
		return 0, false, .Unauthorized
	}
	return header.counter, eligible, .None
}
