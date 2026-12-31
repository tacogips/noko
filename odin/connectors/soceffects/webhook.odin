package soc_effects

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import secret "../secret"

MAX_WEBHOOK :: 1024 * 1024

// Checks the exact received raw bytes before any JSON decoding. Threads and
// Instagram own their separate webhook schemas, policy and output.
verify_webhook_body :: proc(body: []u8, signature: string, key: secret.Secret) -> bool {
	prefix :: "sha256="
	if len(body) > MAX_WEBHOOK || len(signature) != len(prefix) + 64 ||
	   !strings.has_prefix(signature, prefix) || key == nil {return false}
	supplied: Digest
	for &byte, i in supplied {
		hi := unhex(signature[len(prefix) + 2*i])
		lo := unhex(signature[len(prefix) + 2*i + 1])
		if hi < 0 || lo < 0 {return false}
		byte = u8(16*hi + lo)
	}
	mac: hmac.Context
	defer mem.zero_explicit(&mac, size_of(mac))
	hmac.init(&mac, .SHA256, transmute([]u8)secret.expose(key))
	hmac.update(&mac, body)
	expected: Digest
	defer mem.zero_explicit(&expected, size_of(expected))
	hmac.final(&mac, expected[:])
	return crypto.compare_constant_time(expected[:], supplied[:]) == 1
}

// On success the raw challenge borrows the caller's protected input.
webhook_challenge :: proc(mode, challenge: string, expected, provided: secret.Secret) -> (string, bool) {
	if mode != "subscribe" || expected == nil || provided == nil || challenge == "" ||
	   len(challenge) > MAX_CURSOR || !utf8.valid_string(challenge) {return "", false}
	left, right := secret.expose(expected), secret.expose(provided)
	if len(left) != len(right) ||
	   crypto.compare_constant_time(transmute([]u8)left, transmute([]u8)right) != 1 {return "", false}
	return challenge, true
}
