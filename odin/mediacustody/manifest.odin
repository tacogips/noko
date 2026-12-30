// Immutable input commitments. File names in the run are derived solely from
// canonical ordinals. Operator leaves never enter the manifest.
package mediacustody

import "core:encoding/endian"
import "core:crypto/sha2"

MAX_INPUTS :: 128
MAX_NODE_INPUTS :: 16
MAX_INPUT_SIZE :: 64 * 1024 * 1024
MAX_TOTAL_SIZE :: 256 * 1024 * 1024
MAX_MANIFEST_SIZE :: 64 * 1024
MAX_NAME :: 128

Role :: enum u8 {Invalid, Video, Audio}
Input :: struct {
	node: string,
	role: Role,
	index: u8,
	size: u32,
	digest: [32]u8,
}

// Input_Leaf borrows an operator-owned configuration. Only Input is durable.
Input_Leaf :: struct {
	input: Input,
	leaf: string,
}

Context :: struct {
	device, inode, run_id: u64,
	owner, revision, instance, configuration: [32]u8,
}

Manifest :: struct {
	scope: Context,
	rows: [MAX_INPUTS]Input,
	count: int,
}

@(private)
TAG :: "NOKOMED1"

valid_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_NAME {return false}
	for c, i in s {
		if 'a' <= c && c <= 'z' || 'A' <= c && c <= 'Z' || '0' <= c && c <= '9' {continue}
		if i == 0 || (c != '_' && c != '-' && c != '.') || (c == '.' && s[i-1] == '.') {return false}
	}
	return true
}

valid_leaf :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 255 || s == "." || s == ".." {return false}
	for c in transmute([]u8)s {
		if c == 0 || c == '/' || c == '\\' {return false}
	}
	return true
}

@(private)
valid_scope :: proc "contextless" (scope: Context) -> bool {
	return scope.device != 0 && scope.inode != 0 && scope.run_id != 0 &&
	       scope.owner != {} && scope.revision != {} && scope.instance != {} && scope.configuration != {}
}

valid_inputs :: proc "contextless" (rows: []Input) -> bool {
	if len(rows) > MAX_INPUTS {return false}
	total: u64
	for row, i in rows {
		if !valid_name(row.node) || (row.role != .Audio && row.role != .Video) ||
		   row.index >= MAX_NODE_INPUTS || row.size == 0 || row.size > MAX_INPUT_SIZE ||
		   row.digest == {} {return false}
		total += u64(row.size)
		if total > MAX_TOTAL_SIZE {return false}
		if i == 0 || row.node != rows[i - 1].node {
			if row.index != 0 || i != 0 && row.node <= rows[i - 1].node {return false}
		} else {
			prior := rows[i - 1]
			if row.role != .Audio || prior.role != .Audio || row.index != prior.index + 1 {return false}
		}
	}
	return true
}

@(private)
put_u64 :: proc(dst: []u8, n: u64) {
	endian.put_u64(dst, .Little, n)
}

@(private)
get_u64 :: proc(src: []u8) -> u64 {
	value, _ := endian.get_u64(src, .Little)
	return value
}

// Writes a versioned byte representation. Failure leaves dst untouched.
encode :: proc(scope: Context, rows: []Input, dst: []u8) -> (int, bool) {
	if !valid_scope(scope) || !valid_inputs(rows) {return 0, false}
	total := len(TAG) + 24 + 128 + 1
	for row in rows {total += 7 + 32 + len(row.node)}
	if total > len(dst) || total > MAX_MANIFEST_SIZE {return 0, false}
	copy(dst, TAG)
	put_u64(dst[8:16], scope.device)
	put_u64(dst[16:24], scope.inode)
	put_u64(dst[24:32], scope.run_id)
	scope := scope
	copy(dst[32:64], scope.owner[:])
	copy(dst[64:96], scope.revision[:])
	copy(dst[96:128], scope.instance[:])
	copy(dst[128:160], scope.configuration[:])
	dst[160] = u8(len(rows))
	at := 161
	for row in rows {
		dst[at], dst[at + 1], dst[at + 2] = u8(len(row.node)), u8(row.role), row.index
		endian.put_u32(dst[at + 3:at + 7], .Little, row.size)
		digest := row.digest
		copy(dst[at + 7:at + 39], digest[:])
		at += 39
		at += copy(dst[at:], row.node)
	}
	return at, true
}

// The returned node names borrow source through the manifest's last use.
decode :: proc(source: []u8) -> (Manifest, bool) {
	if len(source) < 161 || len(source) > MAX_MANIFEST_SIZE || string(source[:8]) != TAG {return {}, false}
	m: Manifest
	m.scope.device, m.scope.inode, m.scope.run_id = get_u64(source[8:16]), get_u64(source[16:24]), get_u64(source[24:32])
	copy(m.scope.owner[:], source[32:64])
	copy(m.scope.revision[:], source[64:96])
	copy(m.scope.instance[:], source[96:128])
	copy(m.scope.configuration[:], source[128:160])
	if !valid_scope(m.scope) {return {}, false}
	m.count = int(source[160])
	if m.count > MAX_INPUTS {return {}, false}
	at := 161
	for &row in m.rows[:m.count] {
		if len(source) - at < 39 {return {}, false}
		n := int(source[at])
		if n > len(source) - at - 39 {return {}, false}
		row.role, row.index = Role(source[at + 1]), source[at + 2]
		row.size, _ = endian.get_u32(source[at + 3:at + 7], .Little)
		copy(row.digest[:], source[at + 7:at + 39])
		at += 39
		row.node = string(source[at:at + n])
		at += n
	}
	if at != len(source) || !valid_inputs(m.rows[:m.count]) {return {}, false}
	return m, true
}

digest :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}
