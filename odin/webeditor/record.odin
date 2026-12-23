package webeditor

// The versioned copy record: magic, then length-delimited fields.

import "core:mem"

@(private)
MAGIC :: "noko-editor-copy-v1\n"
RECORD_LIMIT :: 2 * SOURCE_MAX + 1024

// profile, source, base and current borrow the decoded bytes.
Record :: struct {
	device, inode, counter: u64,
	profile, source:        string,
	base, current:          []u8,
}

@(private)
u64_bytes :: proc(v: u64) -> (out: [8]u8) {
	for i in 0 ..< 8 {out[i] = u8(v >> uint(8 * i))}
	return out
}

encode_record :: proc(r: Record, allocator: mem.Allocator) -> ([]u8, bool) {
	size := len(MAGIC) + 3 * 8 + 4 * 8 + len(r.profile) + len(r.source) + len(r.base) + len(r.current)
	if len(r.base) > SOURCE_MAX || len(r.current) > SOURCE_MAX || size > RECORD_LIMIT {return nil, false}
	out, err := make([]u8, size, allocator)
	if err != nil {return nil, false}
	n := copy(out, MAGIC)
	for value in ([3]u64{r.device, r.inode, r.counter}) {
		bytes := u64_bytes(value)
		n += copy(out[n:], bytes[:])
	}
	for part in ([4]string{r.profile, r.source, string(r.base), string(r.current)}) {
		bytes := u64_bytes(u64(len(part)))
		n += copy(out[n:], bytes[:])
		n += copy(out[n:], part)
	}
	return out, n == size
}

@(private)
take_u64 :: proc(data: []u8, at: ^int) -> (value: u64, ok: bool) {
	if len(data) - at^ < 8 {return}
	for i in 0 ..< 8 {value |= u64(data[at^ + i]) << uint(8 * i)}
	at^ += 8
	return value, true
}

decode_record :: proc(data: []u8) -> (r: Record, ok: bool) {
	if len(data) < len(MAGIC) || string(data[:len(MAGIC)]) != MAGIC {return}
	at := len(MAGIC)
	r.device = take_u64(data, &at) or_return
	r.inode = take_u64(data, &at) or_return
	r.counter = take_u64(data, &at) or_return
	parts: [4][]u8
	for &part in parts {
		length := take_u64(data, &at) or_return
		if length > u64(len(data) - at) {return}
		part = data[at:at + int(length)]
		at += int(length)
	}
	if at != len(data) || len(parts[2]) > SOURCE_MAX || len(parts[3]) > SOURCE_MAX {return}
	r.profile, r.source = string(parts[0]), string(parts[1])
	r.base, r.current = parts[2], parts[3]
	return r, true
}
