// Package authenticator is a synthetic software authenticator for local tests.
// Every key is derived from a public fixed seed, so it protects nothing.
// Signatures come from the Odin core cryptography packages.
package authenticator

import "core:crypto/ecdsa"
import "core:crypto/ed25519"
import "core:crypto/sha2"
import "core:strings"
import au "../../../odin/authusers"
import wa "../../../odin/webauth"

ID_BYTES :: 16
PRESENT_AND_VERIFIED :: u8(wa.FLAG_USER_PRESENT | wa.FLAG_USER_VERIFIED)

Key :: struct {
	alg:  au.Key_Algorithm,
	seed: u8, // 1 ..= 127
}

Registration :: struct {
	raw_id:      []u8,
	client_data: []u8,
	attestation: []u8,
}

Assertion :: struct {
	raw_id:             []u8,
	client_data:        []u8,
	authenticator_data: []u8,
	signature:          []u8,
}

@(private)
filled :: proc(value: u8) -> (out: [32]u8) {
	for &b in out {b = value}
	return
}

credential_id :: proc(key: Key, allocator := context.allocator) -> []u8 {
	out := make([]u8, ID_BYTES, allocator)
	for &b, i in out {b = key.seed ~ u8(i * 7 + 1)}
	return out
}

@(private)
sha256 :: proc(data: []u8) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, sum[:])
	return
}

@(private)
cbor_head :: proc(out: ^[dynamic]u8, major: u8, value: int) {
	switch {
	case value < 24:
		append(out, major << 5 | u8(value))
	case value < 256:
		append(out, major << 5 | 24, u8(value))
	case:
		append(out, major << 5 | 25, u8(value >> 8), u8(value))
	}
}

@(private)
cbor_int :: proc(out: ^[dynamic]u8, value: int) {
	if value >= 0 {
		cbor_head(out, 0, value)
	} else {
		cbor_head(out, 1, -1 - value)
	}
}

@(private)
cbor_bytes :: proc(out: ^[dynamic]u8, data: []u8) {
	cbor_head(out, 2, len(data))
	append(out, ..data)
}

@(private)
cbor_text :: proc(out: ^[dynamic]u8, text: string) {
	cbor_head(out, 3, len(text))
	append(out, ..transmute([]u8)text)
}

@(private)
client_data :: proc(kind, origin: string, challenge: []u8, allocator := context.allocator) -> []u8 {
	encoded := make([]u8, wa.base64url_length(len(challenge)), allocator)
	text, _ := wa.base64url_encode(encoded, challenge)
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"`)
	strings.write_string(&b, kind)
	strings.write_string(&b, `","challenge":"`)
	strings.write_string(&b, text)
	strings.write_string(&b, `","origin":"`)
	strings.write_string(&b, origin)
	strings.write_string(&b, `","crossOrigin":false}`)
	return b.buf[:]
}

@(private)
header :: proc(out: ^[dynamic]u8, origin: string, flags: u8, counter: u32) {
	hash := sha256(transmute([]u8)wa.rp_id_of(origin))
	append(out, ..hash[:])
	append(out, flags, u8(counter >> 24), u8(counter >> 16), u8(counter >> 8), u8(counter))
}

@(private)
cose_public_key :: proc(out: ^[dynamic]u8, key: Key) {
	secret := filled(key.seed)
	#partial switch key.alg {
	case .Es256:
		private: ecdsa.Private_Key
		public: ecdsa.Public_Key
		point: [au.MAX_PUBLIC_KEY_BYTES]u8
		assert(ecdsa.private_key_set_bytes(&private, .SECP256R1, secret[:]))
		ecdsa.public_key_set_priv(&public, &private)
		ecdsa.public_key_bytes(&public, point[:])
		cbor_head(out, 5, 5)
		cbor_int(out, 1)
		cbor_int(out, 2)
		cbor_int(out, 3)
		cbor_int(out, int(au.Key_Algorithm.Es256))
		cbor_int(out, -1)
		cbor_int(out, 1)
		cbor_int(out, -2)
		cbor_bytes(out, point[1:33])
		cbor_int(out, -3)
		cbor_bytes(out, point[33:])
	case .Ed25519:
		private: ed25519.Private_Key
		public: ed25519.Public_Key
		point: [au.ED25519_KEY_BYTES]u8
		assert(ed25519.private_key_set_bytes(&private, secret[:]))
		ed25519.public_key_set_priv(&public, &private)
		ed25519.public_key_bytes(&public, point[:])
		cbor_head(out, 5, 4)
		cbor_int(out, 1)
		cbor_int(out, 1)
		cbor_int(out, 3)
		cbor_int(out, int(au.Key_Algorithm.Ed25519))
		cbor_int(out, -1)
		cbor_int(out, 6)
		cbor_int(out, -2)
		cbor_bytes(out, point[:])
	case:
		assert(false, "unsupported synthetic algorithm")
	}
}

register :: proc(
	key: Key,
	origin: string,
	challenge: []u8,
	counter: u32,
	flags := PRESENT_AND_VERIFIED,
	format := "none",
	allocator := context.allocator,
) -> (
	out: Registration,
) {
	context.allocator = allocator
	out.raw_id = credential_id(key)
	out.client_data = client_data("webauthn.create", origin, challenge)

	data: [dynamic]u8
	header(&data, origin, flags | wa.FLAG_ATTESTED_DATA, counter)
	aaguid: [16]u8
	append(&data, ..aaguid[:])
	append(&data, 0, u8(len(out.raw_id)))
	append(&data, ..out.raw_id)
	cose_public_key(&data, key)

	object: [dynamic]u8
	cbor_head(&object, 5, 3)
	cbor_text(&object, "fmt")
	cbor_text(&object, format)
	cbor_text(&object, "attStmt")
	cbor_head(&object, 5, 0)
	cbor_text(&object, "authData")
	cbor_bytes(&object, data[:])
	out.attestation = object[:]
	return
}

assert_login :: proc(
	key: Key,
	origin: string,
	challenge: []u8,
	counter: u32,
	flags := PRESENT_AND_VERIFIED,
	allocator := context.allocator,
) -> (
	out: Assertion,
) {
	context.allocator = allocator
	out.raw_id = credential_id(key)
	out.client_data = client_data("webauthn.get", origin, challenge)
	data: [dynamic]u8
	header(&data, origin, flags, counter)
	out.authenticator_data = data[:]

	message: [dynamic]u8
	defer delete(message)
	append(&message, ..out.authenticator_data)
	hash := sha256(out.client_data)
	append(&message, ..hash[:])

	secret := filled(key.seed)
	#partial switch key.alg {
	case .Es256:
		private: ecdsa.Private_Key
		assert(ecdsa.private_key_set_bytes(&private, .SECP256R1, secret[:]))
		signature, signed := ecdsa.sign_asn1(&private, .SHA256, message[:], allocator)
		assert(signed)
		out.signature = signature
	case .Ed25519:
		private: ed25519.Private_Key
		assert(ed25519.private_key_set_bytes(&private, secret[:]))
		signature := make([]u8, 64)
		ed25519.sign(&private, message[:], signature)
		out.signature = signature
	case:
		assert(false, "unsupported synthetic algorithm")
	}
	return
}
