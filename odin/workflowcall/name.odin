package workflowcall

import "core:crypto/sha2"

// The name of one child run. All zero means the root run.
Call_Name :: distinct [16]u8

@(private)
NAME_TAG :: "noko-call-1"

@(private)
digest :: proc(parts: ..[]u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {sha2.update(&ctx, part)}
	sha2.final(&ctx, out[:])
	return
}

@(private)
put_u32 :: proc "contextless" (dst: []u8, v: u32) {
	for i in 0 ..< 4 {dst[i] = u8(v >> uint(8 * i))}
}

@(private)
put_u64 :: proc "contextless" (dst: []u8, v: u64) {
	for i in 0 ..< 8 {dst[i] = u8(v >> uint(8 * i))}
}

@(private)
get_u32 :: proc "contextless" (src: []u8) -> (v: u32) {
	for i in 0 ..< 4 {v |= u32(src[i]) << uint(8 * i)}
	return
}

@(private)
get_u64 :: proc "contextless" (src: []u8) -> (v: u64) {
	for i in 0 ..< 8 {v |= u64(src[i]) << uint(8 * i)}
	return
}

// The name and run id of one try of one ticket of one run. The attempt is not
// an input, so a repeated attempt finds the same child.
call_name :: proc(parent: Call_Name, serial: u32, try: u8) -> (name: Call_Name, run_id: u64) {
	parent := parent
	tail: [5]u8
	put_u32(tail[:4], serial)
	tail[4] = try
	d := digest(transmute([]u8)string(NAME_TAG), parent[:], tail[:])
	copy(name[:], d[:16])
	run_id = get_u64(d[16:24])
	if run_id == 0 {run_id = 1}
	return
}

// "c-" (the child's root directory) or "r-" (its reservation) and 32 hex
// digits. The result borrows dst.
entry_name :: proc(prefix: u8, name: Call_Name, dst: ^[34]u8) -> string {
	digits := "0123456789abcdef"
	dst[0] = prefix
	dst[1] = '-'
	for i in 0 ..< 16 {
		dst[2 + 2 * i] = digits[name[i] >> 4]
		dst[3 + 2 * i] = digits[name[i] & 15]
	}
	return string(dst[:])
}

@(private)
nibble :: proc "contextless" (c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

entry_parse :: proc(leaf: string) -> (prefix: u8, name: Call_Name, ok: bool) {
	if len(leaf) != 34 || leaf[1] != '-' || leaf[0] != 'c' && leaf[0] != 'r' {return 0, {}, false}
	for i in 0 ..< 16 {
		hi, hok := nibble(leaf[2 + 2 * i])
		lo, lok := nibble(leaf[3 + 2 * i])
		if !hok || !lok {return 0, {}, false}
		name[i] = hi << 4 | lo
	}
	return leaf[0], name, true
}
