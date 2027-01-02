package directrun

// Bounded value grammar and variable precedence. Strings are borrowed.

import "core:crypto/sha2"
import "core:unicode/utf8"

MAX_BINDINGS :: 64
MAX_DEPENDENCIES :: 64
MAX_RAW_BYTES :: 1 << 20
MAX_TIMEOUT_MS :: 86_399_000
MAX_STEP_BUDGET :: 256
MAX_ROOT_BYTES :: 1023
MAX_ID_BYTES :: 128

Snapshot_Key :: struct {
	authority: [16]u8,
	id:        string,
	sequence:  i64,
}

// Catalog ID grammar.
id_valid :: proc "contextless" (id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_ID_BYTES {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
		if c == '.' && i > 0 && id[i - 1] == '.' {return false}
	}
	return true
}

@(private)
nibble :: proc "contextless" (c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

// Unsigned ASCII decimal in 1..=limit. The multiply is guarded before it runs.
bounded_decimal :: proc "contextless" (s: string, limit: u64) -> (u64, bool) {
	if len(s) == 0 {return 0, false}
	n: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if d > limit || n > (limit - d) / 10 {return 0, false}
		n = n * 10 + d
	}
	return n, n > 0
}

// AUTHORITY/ID/SEQ in its one canonical spelling.
parse_snapshot :: proc "contextless" (s: string) -> (key: Snapshot_Key, ok: bool) {
	if len(s) < 36 || s[32] != '/' {return {}, false}
	for i in 0 ..< 16 {
		hi, hok := nibble(s[2 * i])
		lo, lok := nibble(s[2 * i + 1])
		if !hok || !lok {return {}, false}
		key.authority[i] = hi * 16 + lo
	}
	if key.authority == ([16]u8{}) {return {}, false}
	rest := s[33:]
	slash := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '/' {
			slash = i
			break
		}
	}
	if slash <= 0 || slash + 1 >= len(rest) || !id_valid(rest[:slash]) {return {}, false}
	digits := rest[slash + 1:]
	if digits[0] == '0' {return {}, false}
	sequence, sok := bounded_decimal(digits, u64(max(i64)))
	if !sok {return {}, false}
	key.id, key.sequence = rest[:slash], i64(sequence)
	return key, true
}

// Absolute, bounded, without empty, dot or dot-dot parts and without a
// trailing slash.
root_spelling_ok :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > MAX_ROOT_BYTES || s[0] != '/' || !utf8.valid_string(s) {return false}
	start := 1
	for i in 1 ..= len(s) {
		if i < len(s) && s[i] != '/' {
			if s[i] == 0 {return false}
			continue
		}
		part := s[start:i]
		if len(part) == 0 || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

Pair :: struct {
	name, value: string,
}

// Merged run variables. A later source replaces an earlier name.
Variables :: struct {
	pairs: [MAX_BINDINGS]Pair,
	n:     int,
}

merge_binding :: proc "contextless" (v: ^Variables, name, value: string) -> bool {
	for i in 0 ..< v.n {
		if v.pairs[i].name == name {
			v.pairs[i].value = value
			return true
		}
	}
	if v.n >= MAX_BINDINGS {return false}
	v.pairs[v.n] = {name, value}
	v.n += 1
	return true
}

// Adds one raw source to the combined total. The remaining space is compared
// in int, so nothing wraps.
add_raw :: proc "contextless" (total, size: int) -> (int, bool) {
	if total < 0 || total > MAX_RAW_BYTES || size < 0 || size > MAX_RAW_BYTES - total {return total, false}
	return total + size, true
}

// KEY=VALUE with a nonempty key and valid UTF-8 without NUL.
split_var :: proc(s: string) -> (name, value: string, ok: bool) {
	if !utf8.valid_string(s) {return "", "", false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return "", "", false}
	}
	for i in 0 ..< len(s) {
		if s[i] == '=' {
			if i == 0 {return "", "", false}
			return s[:i], s[i + 1:], true
		}
	}
	return "", "", false
}

CALL_DOMAIN :: "noko-workflow-call-v1"

// One immutable workflow revision of a call.
Identity :: struct {
	key:                Snapshot_Key,
	revision, instance: Digest,
}

@(private)
frame :: proc(h: ^sha2.Context_256, data: []u8) {
	n := u64(len(data))
	length: [8]u8
	for i in 0 ..< 8 {length[i] = u8(n >> u64(56 - 8 * i))}
	sha2.update(h, length[:])
	sha2.update(h, data)
}

@(private)
frame_identity :: proc(h: ^sha2.Context_256, id: Identity) {
	authority, revision, instance := id.key.authority, id.revision, id.instance
	number: [8]u8
	for i in 0 ..< 8 {number[i] = u8(u64(id.key.sequence) >> u64(56 - 8 * i))}
	frame(h, authority[:])
	frame(h, transmute([]u8)id.key.id)
	frame(h, number[:])
	frame(h, revision[:])
	frame(h, instance[:])
}

// input is the length framed digest of bindings, dependencies and the typed
// message. Caller and target positions are not interchangeable.
call_fingerprint :: proc(caller, target: Identity, input: Digest) -> (out: Digest) {
	h: sha2.Context_256
	sha2.init_256(&h)
	domain := CALL_DOMAIN
	digest := input
	frame(&h, transmute([]u8)domain)
	frame_identity(&h, caller)
	frame_identity(&h, target)
	frame(&h, digest[:])
	sha2.final(&h, out[:])
	return
}
