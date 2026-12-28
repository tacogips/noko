package research

import "core:crypto/sha2"
import "core:strconv"
import "core:strings"

RUN_PROJECTION_BYTES :: 32768
RUN_KEY_BYTES :: len("run:v1:") + 20 + 1 + 20 + 1 + 64 + 1 + 64

Run_Stamp :: struct {
	id, inode, revision: u64,
	head, binding: [32]u8,
	size: int,
}

// The root is trusted host input. The buffer belongs to the caller.
Run_Reader :: proc(root: string, id: u64, buffer: []u8) -> (Run_Stamp, bool)

positive_decimal :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' {return 0, false}
	value: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = 10 * value + digit
	}
	return value, true
}

run_hex_valid :: proc(text: string) -> bool {
	if len(text) != 64 {return false}
	for c in transmute([]u8)text {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {return false}
	}
	return true
}

run_hex :: proc(digest: [32]u8, out: ^[64]u8) -> string {
	digits := "0123456789abcdef"
	for b, i in digest {
		out[2*i], out[2*i+1] = digits[b >> 4], digits[b & 15]
	}
	return string(out[:])
}

run_key_valid :: proc(key: string) -> bool {
	if !strings.has_prefix(key, "run:v1:") || len(key) > RUN_KEY_BYTES {return false}
	rest := key[len("run:v1:"):]
	for _ in 0..<2 {
		n := strings.index_byte(rest, ':')
		if n < 0 {return false}
		if _, ok := positive_decimal(rest[:n]); !ok {return false}
		rest = rest[n+1:]
	}
	return len(rest) == 129 && rest[64] == ':' && run_hex_valid(rest[:64]) && run_hex_valid(rest[65:])
}

// Length frames are UTF-8 byte counts encoded as big-endian u64.
run_key :: proc(owner: u64, topic: string, root: Policy_Identity, stamp: Run_Stamp,
                projection: string, out: ^[RUN_KEY_BYTES]u8) -> string {
	if owner == 0 || root.inode == 0 || stamp.id == 0 || stamp.revision == 0 ||
	   len(projection) == 0 || len(projection) > RUN_PROJECTION_BYTES || stamp.size != len(projection) {return ""}
	normalized, valid := topic_normalize(topic)
	if !valid || string(normalized.bytes[:normalized.n]) != topic {return ""}
	owner_buf, dev_buf, ino_buf, id_buf, rev_buf: [20]u8
	head_buf, sum_buf: [64]u8
	id := strconv.write_uint(id_buf[:], stamp.id, 10)
	rev := strconv.write_uint(rev_buf[:], stamp.revision, 10)
	head := run_hex(stamp.head, &head_buf)
	parts := []string{"run:v1", strconv.write_uint(owner_buf[:], owner, 10), topic,
		strconv.write_uint(dev_buf[:], root.device, 10), strconv.write_uint(ino_buf[:], root.inode, 10),
		id, rev, head, projection}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for part in parts {
		n := u64(len(part))
		frame: [8]u8
		for i in 0..<8 {frame[7-i] = u8(n >> uint(8*i))}
		sha2.update(&hash, frame[:])
		sha2.update(&hash, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&hash, digest[:])
	at := 0
	key_parts := []string{"run:v1:", id, ":", rev, ":", head, ":", run_hex(digest, &sum_buf)}
	for part in key_parts {
		at += copy(out[at:], part)
	}
	return string(out[:at])
}

run_publication_allowed :: proc(authorized, same_grant, same_evidence: bool, key: string, citations: []string) -> bool {
	same := same_evidence
	when CONTROL_MUTANT == "evidence" {same = true}
	return authorized && same_grant && same && run_key_valid(key) && len(citations) == 1 && citations[0] == key
}
