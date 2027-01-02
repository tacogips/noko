package pdfwrite

// The bounded output buffer of one part. After the first fault every append is
// a no-op, so callers check `fault` once per object.

import "core:mem"

@(private)
Builder :: struct {
	buf:   [dynamic]u8, // owned until handed to Output
	limit: int,
	fault: Failure,
}

@(private)
builder_init :: proc(o: ^Builder, limit: int, a: mem.Allocator) -> bool {
	buf, err := make([dynamic]u8, 0, min(limit, 4096), a)
	if err != nil {
		return false
	}
	o.buf = buf
	o.limit = limit
	return true
}

@(private)
put :: proc(o: ^Builder, data: []u8) {
	if o.fault != nil || len(data) == 0 {
		return
	}
	if len(data) > o.limit - len(o.buf) {
		o.fault = limited("output")
		return
	}
	need := len(o.buf) + len(data)
	if need > cap(o.buf) {
		if err := reserve(&o.buf, max(need, min(o.limit, 2 * cap(o.buf)))); err != nil {
			o.fault = no_memory()
			return
		}
	}
	if _, err := append(&o.buf, ..data); err != nil {
		o.fault = no_memory()
	}
}

@(private)
puts :: proc(o: ^Builder, s: string) {
	put(o, transmute([]u8)s)
}

@(private)
put_u64 :: proc(o: ^Builder, v: u64) {
	tmp: [20]u8
	k := len(tmp)
	n := v
	for {
		k -= 1
		tmp[k] = u8('0') + u8(n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	put(o, tmp[k:])
}

@(private)
put_int :: proc(o: ^Builder, v: i64) {
	if v < 0 {
		puts(o, "-")
		put_u64(o, u64(-(v + 1)) + 1)
		return
	}
	put_u64(o, u64(v))
}

// "N 0 R".
@(private)
put_ref :: proc(o: ^Builder, num: u32) {
	put_u64(o, u64(num))
	puts(o, " 0 R")
}

// A hex string with upper case digits.
@(private)
put_hex :: proc(o: ^Builder, data: []u8) {
	digits := "0123456789ABCDEF"
	puts(o, "<")
	chunk: [256]u8
	n := 0
	for b in data {
		chunk[n] = digits[b >> 4]
		chunk[n + 1] = digits[b & 15]
		n += 2
		if n == len(chunk) {
			put(o, chunk[:n])
			n = 0
		}
	}
	put(o, chunk[:n])
	puts(o, ">")
}

// Exactly ten digits; every offset is below MAX_PART_BYTES.
@(private)
put_offset :: proc(o: ^Builder, v: u64) {
	tmp: [10]u8
	n := v
	for k := 9; k >= 0; k -= 1 {
		tmp[k] = u8('0') + u8(n % 10)
		n /= 10
	}
	put(o, tmp[:])
}
