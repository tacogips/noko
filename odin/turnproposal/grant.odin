package turnproposal

import "core:crypto/sha2"
import "core:strings"
import "core:unicode/utf8"

MAX_MESSAGE :: 4096
MAX_ID :: 128
FORMAT :: "turn-update-v1"
ORIGIN :: "turn-update-v1"
ID_PREFIX :: "turn-update-v1:"
Digest :: [32]u8

// Inline decoded fields remain valid until their owning Grant goes out of scope.
Grant :: struct {
	id, authority: [16]u8,
	expires, version, revision: i64,
	workflow, node: [MAX_ID]u8,
	workflow_len, node_len: int,
	text: [MAX_MESSAGE / 2]u8,
	text_len: int,
}

hex_encode :: proc(dst: []u8, src: []u8) -> bool {
	if len(dst) % 2 != 0 || len(dst) / 2 != len(src) {return false}
	alphabet := "0123456789abcdef"
	for b, i in src {
		dst[i * 2], dst[i * 2 + 1] = alphabet[b >> 4], alphabet[b & 15]
	}
	return true
}

@(private)
hex_nibble :: proc(b: u8) -> (u8, bool) {
	switch b {
	case '0' ..= '9': return b - '0', true
	case 'a' ..= 'f': return b - 'a' + 10, true
	}
	return 0, false
}

hex_decode :: proc(dst: []u8, src: string) -> bool {
	if len(src) % 2 != 0 || len(src) / 2 != len(dst) {return false}
	for &b, i in dst {
		hi, hi_ok := hex_nibble(src[2 * i])
		lo, lo_ok := hex_nibble(src[2 * i + 1])
		if !hi_ok || !lo_ok {return false}
		b = hi << 4 | lo
	}
	return true
}

positive_counter :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || text[0] == '0' {return 0, false}
	value: u64
	for b in transmute([]u8)text {
		if b < '0' || b > '9' {return 0, false}
		digit := u64(b - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = 10 * value + digit
	}
	return value, true
}

positive :: proc(text: string) -> (i64, bool) {
	value, ok := positive_counter(text)
	if !ok || value > u64(max(i64)) {return 0,false}
	return i64(value),true
}

@(private)
identifier :: proc(bytes: []u8) -> bool {
	if len(bytes) == 0 || len(bytes) > MAX_ID {return false}
	for b, i in bytes {
		alnum := b >= 'A' && b <= 'Z' || b >= 'a' && b <= 'z' || b >= '0' && b <= '9'
		if !alnum && (i == 0 || b != '.' && b != '_' && b != '-') {return false}
		if b == '.' && i > 0 && bytes[i - 1] == '.' {return false}
	}
	return true
}

@(private)
literal :: proc(bytes: []u8) -> bool {
	if len(bytes) == 0 || !utf8.valid_string(string(bytes)) || strings.trim_space(string(bytes)) == "" {return false}
	for b in bytes {if b == 0 {return false}}
	return true
}

@(private)
append_hex :: proc(dst: []u8, at: ^int, bytes: []u8) -> bool {
	if len(dst) - at^ < 1 || len(bytes) > (len(dst) - at^ - 1) / 2 {return false}
	dst[at^] = ' '
	at^ += 1
	end := at^ + len(bytes) * 2
	if !hex_encode(dst[at^:end], bytes) {return false}
	at^ = end
	return true
}

@(private)
append_positive :: proc(dst: []u8, at: ^int, value: i64) -> bool {
	digits: [19]u8
	start := len(digits)
	n := value
	if n <= 0 {return false}
	for n > 0 {
		start -= 1
		digits[start] = u8(n % 10) + '0'
		n /= 10
	}
	if len(dst) - at^ < 1 + len(digits) - start {return false}
	dst[at^] = ' '
	at^ += 1
	at^ += copy(dst[at^:], digits[start:])
	return true
}

encode :: proc(buf: []u8, g: ^Grant) -> (string, bool) {
	if len(buf) < len(FORMAT) || g.id == {} || g.authority == {} {return "", false}
	if g.workflow_len < 1 || g.workflow_len > len(g.workflow) ||
	   g.node_len < 1 || g.node_len > len(g.node) ||
	   g.text_len < 1 || g.text_len > len(g.text) {return "", false}
	workflow, node, text := g.workflow[:g.workflow_len], g.node[:g.node_len], g.text[:g.text_len]
	if !identifier(workflow) || !identifier(node) || !literal(text) {return "", false}
	at := copy(buf, FORMAT)
	if !append_hex(buf, &at, g.id[:]) || !append_positive(buf, &at, g.expires) ||
	   !append_hex(buf, &at, g.authority[:]) || !append_hex(buf, &at, workflow) ||
	   !append_positive(buf, &at, g.version) || !append_positive(buf, &at, g.revision) ||
	   !append_hex(buf, &at, node) || !append_hex(buf, &at, text) || at > MAX_MESSAGE {
		return "", false
	}
	return string(buf[:at]), true
}

decode :: proc(message: string) -> (Grant, bool) {
	if len(message) == 0 || len(message) > MAX_MESSAGE {return {}, false}
	fields: [9]string
	start, count := 0, 0
	for i in 0 ..= len(message) {
		if i < len(message) && message[i] != ' ' {continue}
		if start == i || count == len(fields) {return {}, false}
		fields[count] = message[start:i]
		count += 1
		start = i + 1
	}
	if count != len(fields) || fields[0] != FORMAT {return {}, false}
	grant: Grant
	grant.workflow_len, grant.node_len, grant.text_len = len(fields[4]) / 2, len(fields[7]) / 2, len(fields[8]) / 2
	if grant.workflow_len > len(grant.workflow) || grant.node_len > len(grant.node) || grant.text_len > len(grant.text) {return {}, false}
	if !hex_decode(grant.id[:], fields[1]) || !hex_decode(grant.authority[:], fields[3]) ||
	   !hex_decode(grant.workflow[:grant.workflow_len], fields[4]) ||
	   !hex_decode(grant.node[:grant.node_len], fields[7]) ||
	   !hex_decode(grant.text[:grant.text_len], fields[8]) {return {}, false}
	expiry, expiry_ok := positive(fields[2])
	version, version_ok := positive(fields[5])
	revision, revision_ok := positive(fields[6])
	if !expiry_ok || !version_ok || !revision_ok {return {}, false}
	grant.expires, grant.version, grant.revision = expiry, version, revision
	canonical: [MAX_MESSAGE]u8
	encoded, ok := encode(canonical[:], &grant)
	return grant if ok && encoded == message else Grant{}, ok && encoded == message
}

message_digest :: proc(message: string) -> Digest {
	hash := digest_begin("noko.turn.message.v1")
	digest_text(&hash, message)
	return digest_end(&hash)
}

Digest_Builder :: sha2.Context_256

digest_begin :: proc(domain: string) -> (hash: Digest_Builder) {
	sha2.init_256(&hash)
	digest_text(&hash, domain)
	return
}

digest_number :: proc(hash: ^Digest_Builder, number: u64) {
	bytes: [8]u8
	for &b, i in bytes {b = u8(number >> u64(56 - 8 * i))}
	sha2.update(hash, bytes[:])
}

digest_bytes :: proc(hash: ^Digest_Builder, bytes: []u8) {
	digest_number(hash, u64(len(bytes)))
	sha2.update(hash, bytes)
}

digest_text :: proc(hash: ^Digest_Builder, text: string) {
	digest_bytes(hash, transmute([]u8)text)
}

digest_end :: proc(hash: ^Digest_Builder) -> (out: Digest) {
	sha2.final(hash, out[:])
	return
}

id_valid :: proc(id: string) -> bool {
	if len(id) != len(ID_PREFIX) + 64 || id[:len(ID_PREFIX)] != ID_PREFIX {return false}
	bytes: Digest
	return hex_decode(bytes[:], id[len(ID_PREFIX):]) && bytes != {}
}

// The host uses the canonical bytes both for persisted exact comparison and
// for hashing. A failed append is sticky and cannot emit a partial authority.
Wire :: struct {
	bytes: []u8,
	used: int,
	failed: bool,
}

wire_number :: proc(w: ^Wire, n: u64) {
	if w.failed || len(w.bytes) - w.used < 8 {w.failed = true; return}
	for i in 0 ..< 8 {
		w.bytes[w.used + i] = u8(n >> u64(56 - i * 8))
	}
	w.used += 8
}

wire_bytes :: proc(w: ^Wire, bytes: []u8) {
	wire_number(w,u64(len(bytes)))
	if w.failed || len(w.bytes) - w.used < len(bytes) {w.failed = true; return}
	w.used += copy(w.bytes[w.used:],bytes)
}

wire_text :: proc(w: ^Wire, text: string) {
	wire_bytes(w,transmute([]u8)text)
}

Wire_Reader :: struct {
	bytes: []u8,
	at: int,
	failed: bool,
}

read_number :: proc(w: ^Wire_Reader) -> (value: u64) {
	if w.failed || len(w.bytes) - w.at < 8 {w.failed = true; return 0}
	for b in w.bytes[w.at:w.at + 8] {value = (value << 8) | u64(b)}
	w.at += 8
	return
}

read_bytes :: proc(w: ^Wire_Reader) -> []u8 {
	size := read_number(w)
	if w.failed || size > u64(len(w.bytes) - w.at) {w.failed = true; return nil}
	start := w.at
	w.at += int(size)
	return w.bytes[start:w.at]
}

preview_digest :: proc(text: string) -> Digest {
	hash := digest_begin("noko.turn.preview.v1")
	digest_text(&hash,text)
	return digest_end(&hash)
}
