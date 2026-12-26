package pdfinspect

// A small bounded zlib decoder. It follows the structure of the public
// domain "puff" decoder. Output never exceeds `cap` bytes: the check happens
// before each write, so a hostile stream cannot grow a buffer past the cap.
// The stream must be complete: header, final block, Adler-32 and no extra
// bytes. Preset dictionaries are refused.

import "core:mem"

Inflate_Status :: enum u8 {
	Ok,
	Bad_Data,
	Over_Cap,
	No_Memory,
}

@(private) MAX_BITS  :: 15
@(private) MAX_LCODES :: 286
@(private) MAX_DCODES :: 30
@(private) FIX_LCODES :: 288

@(private)
Huffman :: struct {
	count:  [MAX_BITS + 1]u16,
	symbol: [FIX_LCODES]u16,
}

@(private)
Inflater :: struct {
	src:    []u8,
	pos:    int,
	bitbuf: u32,
	bitcnt: u32,
	out:    [dynamic]u8,
	cap:    int,
	status: Inflate_Status,
	// The tables of fixed blocks, built by the first one.
	fixed_len, fixed_dist: Huffman,
	fixed_built:           bool,
	fixed_builds:          int, // constructions made, read by tests
}

@(private, rodata)
LEN_BASE := [29]u16{3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258}
@(private, rodata)
LEN_EXTRA := [29]u8{0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0}
@(private, rodata)
DIST_BASE := [30]u16{1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577}
@(private, rodata)
DIST_EXTRA := [30]u8{0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13}
@(private, rodata)
CL_ORDER := [19]u8{16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15}

@(private)
bad :: proc(s: ^Inflater) -> bool {
	if s.status == .Ok {
		s.status = .Bad_Data
	}
	return false
}

@(private)
get_bits :: proc(s: ^Inflater, need: u32) -> (val: u32, ok: bool) {
	val = s.bitbuf
	for s.bitcnt < need {
		if s.pos >= len(s.src) {
			return 0, bad(s)
		}
		val |= u32(s.src[s.pos]) << s.bitcnt
		s.pos += 1
		s.bitcnt += 8
	}
	s.bitbuf = val >> need
	s.bitcnt -= need
	return val & ((u32(1) << need) - 1), true
}

@(private)
put_byte :: proc(s: ^Inflater, b: u8) -> bool {
	if len(s.out) >= s.cap {
		s.status = .Over_Cap
		return false
	}
	if len(s.out) == cap(s.out) {
		grow := max(len(s.out), 256)
		if reserve(&s.out, min(s.cap, len(s.out) + grow)) != nil {
			s.status = .No_Memory
			return false
		}
	}
	append(&s.out, b)
	return true
}

// Returns <0 over-subscribed, 0 complete, >0 incomplete (the unused codes).
@(private)
construct :: proc(h: ^Huffman, length: []u16) -> int {
	h.count = {}
	for l in length {
		h.count[l] += 1
	}
	if int(h.count[0]) == len(length) {
		return 0
	}
	left := 1
	for l in 1 ..= MAX_BITS {
		left <<= 1
		left -= int(h.count[l])
		if left < 0 {
			return left
		}
	}
	offs: [MAX_BITS + 1]u16
	for l in 1 ..< MAX_BITS {
		offs[l + 1] = offs[l] + h.count[l]
	}
	for sym in 0 ..< len(length) {
		if length[sym] != 0 {
			h.symbol[offs[length[sym]]] = u16(sym)
			offs[length[sym]] += 1
		}
	}
	return left
}

@(private)
decode_sym :: proc(s: ^Inflater, h: ^Huffman) -> (sym: int, ok: bool) {
	code, first, index := 0, 0, 0
	for l in 1 ..= MAX_BITS {
		bit, got := get_bits(s, 1)
		if !got {
			return 0, false
		}
		code |= int(bit)
		count := int(h.count[l])
		if code - count < first {
			return int(h.symbol[index + (code - first)]), true
		}
		index += count
		first += count
		first <<= 1
		code <<= 1
	}
	return 0, bad(s)
}

@(private)
codes :: proc(s: ^Inflater, lencode, distcode: ^Huffman) -> bool {
	for {
		sym := decode_sym(s, lencode) or_return
		if sym < 256 {
			put_byte(s, u8(sym)) or_return
		} else if sym == 256 {
			return true
		} else {
			sym -= 257
			if sym >= 29 {
				return bad(s)
			}
			extra := get_bits(s, u32(LEN_EXTRA[sym])) or_return
			length := int(LEN_BASE[sym]) + int(extra)
			dsym := decode_sym(s, distcode) or_return
			if dsym >= MAX_DCODES {
				return bad(s)
			}
			dextra := get_bits(s, u32(DIST_EXTRA[dsym])) or_return
			dist := int(DIST_BASE[dsym]) + int(dextra)
			if dist > len(s.out) {
				return bad(s)
			}
			for _ in 0 ..< length {
				put_byte(s, s.out[len(s.out) - dist]) or_return
			}
		}
	}
}

@(private)
stored_block :: proc(s: ^Inflater) -> bool {
	s.bitbuf = 0
	s.bitcnt = 0
	if s.pos + 4 > len(s.src) {
		return bad(s)
	}
	n := int(s.src[s.pos]) | int(s.src[s.pos + 1]) << 8
	nn := int(s.src[s.pos + 2]) | int(s.src[s.pos + 3]) << 8
	s.pos += 4
	if n != (~nn & 0xFFFF) {
		return bad(s)
	}
	if s.pos + n > len(s.src) {
		return bad(s)
	}
	for k in 0 ..< n {
		put_byte(s, s.src[s.pos + k]) or_return
	}
	s.pos += n
	return true
}

@(private)
build_fixed :: proc(s: ^Inflater) {
	lengths: [FIX_LCODES]u16
	for k in 0 ..< 144 {
		lengths[k] = 8
	}
	for k in 144 ..< 256 {
		lengths[k] = 9
	}
	for k in 256 ..< 280 {
		lengths[k] = 7
	}
	for k in 280 ..< FIX_LCODES {
		lengths[k] = 8
	}
	construct(&s.fixed_len, lengths[:])
	dl: [MAX_DCODES]u16
	for k in 0 ..< MAX_DCODES {
		dl[k] = 5
	}
	construct(&s.fixed_dist, dl[:])
	s.fixed_built = true
	s.fixed_builds += 1
}

@(private)
fixed_block :: proc(s: ^Inflater) -> bool {
	if !s.fixed_built {
		build_fixed(s)
	}
	return codes(s, &s.fixed_len, &s.fixed_dist)
}

@(private)
dynamic_block :: proc(s: ^Inflater) -> bool {
	nlen := int(get_bits(s, 5) or_return) + 257
	ndist := int(get_bits(s, 5) or_return) + 1
	ncode := int(get_bits(s, 4) or_return) + 4
	if nlen > MAX_LCODES || ndist > MAX_DCODES {
		return bad(s)
	}
	lengths: [MAX_LCODES + MAX_DCODES]u16
	for k in 0 ..< ncode {
		lengths[CL_ORDER[k]] = u16(get_bits(s, 3) or_return)
	}
	lencode, distcode: Huffman
	if construct(&lencode, lengths[:19]) != 0 {
		return bad(s)
	}
	idx := 0
	lengths = {}
	for idx < nlen + ndist {
		sym := decode_sym(s, &lencode) or_return
		if sym < 16 {
			lengths[idx] = u16(sym)
			idx += 1
			continue
		}
		prev: u16 = 0
		rep: int
		switch sym {
		case 16:
			if idx == 0 {
				return bad(s)
			}
			prev = lengths[idx - 1]
			rep = 3 + int(get_bits(s, 2) or_return)
		case 17:
			rep = 3 + int(get_bits(s, 3) or_return)
		case:
			rep = 11 + int(get_bits(s, 7) or_return)
		}
		if idx + rep > nlen + ndist {
			return bad(s)
		}
		for _ in 0 ..< rep {
			lengths[idx] = prev
			idx += 1
		}
	}
	if lengths[256] == 0 {
		return bad(s)
	}
	lerr := construct(&lencode, lengths[:nlen])
	if lerr != 0 && (lerr < 0 || nlen - int(lencode.count[0]) != 1) {
		return bad(s)
	}
	derr := construct(&distcode, lengths[nlen:nlen + ndist])
	if derr != 0 && (derr < 0 || ndist - int(distcode.count[0]) != 1) {
		return bad(s)
	}
	return codes(s, &lencode, &distcode)
}

@(private)
adler32 :: proc "contextless" (data: []u8) -> u32 {
	a, b: u32 = 1, 0
	for c in data {
		a = (a + u32(c)) % 65521
		b = (b + a) % 65521
	}
	return b << 16 | a
}

// Decodes the whole of `src`. On success the caller owns the result, which is
// allocated from `a` with its exact length. On any other status nothing is
// owned. `cap` bounds the output size.
inflate_zlib :: proc(src: []u8, cap: u64, a: mem.Allocator) -> (out: []u8, status: Inflate_Status) {
	return inflate_counted(src, cap, a, nil)
}

// inflate_zlib, adding the fixed table pairs it built to fixed_builds.
@(private)
inflate_counted :: proc(src: []u8, cap: u64, a: mem.Allocator, fixed_builds: ^int) -> (out: []u8, status: Inflate_Status) {
	s: Inflater
	defer delete(s.out)
	status = inflate_run(&s, src, cap, a)
	if fixed_builds != nil {
		fixed_builds^ += s.fixed_builds
	}
	if status != .Ok {
		return nil, status
	}
	exact, err := make([]u8, len(s.out), a)
	if err != nil {
		return nil, .No_Memory
	}
	copy(exact, s.out[:])
	return exact, .Ok
}

// The decoded size of `src`, checked like inflate_zlib, without copying the
// result out. Back references still need the decoded bytes while it runs.
@(private)
inflate_size :: proc(src: []u8, cap: u64, a: mem.Allocator) -> (n: int, status: Inflate_Status) {
	s: Inflater
	defer delete(s.out)
	status = inflate_run(&s, src, cap, a)
	if status != .Ok {
		return 0, status
	}
	return len(s.out), .Ok
}

// Decodes and checks into `s.out`, which the caller deletes. The first
// allocation is the checked reserve of the first byte.
@(private)
inflate_run :: proc(s: ^Inflater, src: []u8, cap: u64, a: mem.Allocator) -> Inflate_Status {
	s.out.allocator = a
	if len(src) < 6 {
		return .Bad_Data
	}
	cmf, flg := u32(src[0]), u32(src[1])
	if cmf & 0x0F != 8 || cmf >> 4 > 7 || (cmf << 8 | flg) % 31 != 0 || flg & 0x20 != 0 {
		return .Bad_Data
	}
	s.src = src
	s.pos = 2
	s.cap = int(min(cap, u64(MAX_STREAM)))
	for {
		last, ok := get_bits(s, 1)
		if !ok {
			return s.status
		}
		kind: u32
		kind, ok = get_bits(s, 2)
		if !ok {
			return s.status
		}
		switch kind {
		case 0:
			ok = stored_block(s)
		case 1:
			ok = fixed_block(s)
		case 2:
			ok = dynamic_block(s)
		case:
			ok = bad(s)
		}
		if !ok {
			return s.status
		}
		if last == 1 {
			break
		}
	}
	if s.pos + 4 != len(src) {
		return .Bad_Data
	}
	want := u32(src[s.pos]) << 24 | u32(src[s.pos + 1]) << 16 | u32(src[s.pos + 2]) << 8 | u32(src[s.pos + 3])
	if adler32(s.out[:]) != want {
		return .Bad_Data
	}
	return .Ok
}
