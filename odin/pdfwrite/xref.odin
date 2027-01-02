package pdfwrite

// Cross-reference sections (classic tables, xref streams, hybrid files and
// /Prev chains) and the bounded decoding of structure streams. The first
// entry seen for an object number wins, newest section first. Offsets are
// relative to the header. Damaged files are refused, never repaired.

import "core:mem"
import "../pdfinspect"

@(private)
Obj_Kind :: enum u8 {
	Free,
	Offset, // at = byte offset
	Member, // at = object stream number, index = position inside it
	Virtual, // an inherited direct dictionary of the page tree; at = its object
}

// Sets the entry of `num` unless a newer section already did.
@(private)
set_entry :: proc(s: ^Source, num: u64, kind: Obj_Kind, at: u64, gen: u16, index: u32) -> Failure {
	if num >= MAX_SLOTS {
		return limited("objects")
	}
	if num == 0 {
		return nil
	}
	need := int(num) + 1
	if need > len(s.objs) {
		if !charge(&s.budget.slots, u64(need - len(s.objs)), MAX_SLOTS) {
			return limited("objects")
		}
		if need > cap(s.objs) {
			if err := reserve(&s.objs, max(need, 2 * cap(s.objs))); err != nil {
				return no_memory()
			}
		}
		if err := resize(&s.objs, need); err != nil {
			return no_memory()
		}
	}
	o := &s.objs[num]
	if o.seen {
		return nil
	}
	// The winning entry of a number in use. No object starts at offset 0 (the
	// header is there), and parsing from it would skip the header as a comment.
	// Skipping the entry instead would revive an older revision's object.
	if kind == .Offset && at == 0 {
		return damaged("xref-offset")
	}
	o^ = Obj{seen = true, kind = kind, at = at, gen = gen, index = index}
	return nil
}

// "N G obj" at pos.
@(private)
object_header :: proc "contextless" (buf: []u8, pos: ^int) -> (num, gen: u64, ok: bool) {
	skip_space(buf, pos)
	num = read_uint(buf, pos) or_return
	skip_space(buf, pos)
	gen = read_uint(buf, pos) or_return
	skip_space(buf, pos)
	take_word(buf, pos, "obj") or_return
	return num, gen, true
}

// Whether a stream starts at pos; on success pos is at the first payload byte.
@(private)
stream_start :: proc "contextless" (buf: []u8, pos: ^int) -> (found: bool, good: bool) {
	p := pos^
	skip_space(buf, &p)
	if !take_word(buf, &p, "stream") {
		return false, true
	}
	if p < len(buf) && buf[p] == '\n' {
		p += 1
	} else if p + 1 < len(buf) && buf[p] == '\r' && buf[p + 1] == '\n' {
		p += 2
	} else {
		return true, false
	}
	pos^ = p
	return true, true
}

// The payload of `length` bytes at `start` must be followed by "endstream".
@(private)
stream_end :: proc "contextless" (buf: []u8, start: int, length: i64) -> bool {
	if length < 0 || length > i64(len(buf) - start) {
		return false
	}
	p := start + int(length)
	if p < len(buf) && buf[p] == '\r' {
		p += 1
	}
	if p < len(buf) && buf[p] == '\n' {
		p += 1
	}
	return take_word(buf, &p, "endstream")
}

// Undoes a PNG predictor (10 to 15) with one byte per pixel.
@(private)
unpredict :: proc(data: []u8, columns: int, a: mem.Allocator) -> ([]u8, Failure) {
	row := columns + 1
	if len(data) % row != 0 {
		return nil, damaged("predictor")
	}
	rows := len(data) / row
	out, err := make([]u8, rows * columns, a)
	if err != nil {
		return nil, no_memory()
	}
	for r in 0 ..< rows {
		tag := data[r * row]
		src := data[r * row + 1:(r + 1) * row]
		cur := out[r * columns:(r + 1) * columns]
		for i in 0 ..< columns {
			left := int(cur[i - 1]) if i > 0 else 0
			up := int(out[(r - 1) * columns + i]) if r > 0 else 0
			corner := int(out[(r - 1) * columns + i - 1]) if r > 0 && i > 0 else 0
			add := 0
			switch tag {
			case 0:
			case 1:
				add = left
			case 2:
				add = up
			case 3:
				add = (left + up) / 2
			case 4:
				p := left + up - corner
				pa, pb, pc := abs(p - left), abs(p - up), abs(p - corner)
				add = left if pa <= pb && pa <= pc else (up if pb <= pc else corner)
			case:
				delete(out, a)
				return nil, damaged("predictor")
			}
			cur[i] = u8((int(src[i]) + add) & 0xFF)
		}
	}
	return out, nil
}

// Decodes an xref or object stream payload. The caller owns the result.
@(private)
decode_structure :: proc(s: ^Source, dict: u32, payload: []u8) -> ([]u8, Failure) {
	p := &s.pool
	single :: proc "contextless" (p: ^Pool, n: u32) -> (u32, bool) {
		node := p.nodes[n]
		if node.kind != .Array {
			return n, true
		}
		if node.count > 1 {
			return 0, false
		}
		return p.kids[node.first] if node.count == 1 else NULL_NODE, true
	}
	filter, one := single(p, dict_find(p, dict, "Filter"))
	if !one {
		return nil, unsupported("structure-filter")
	}
	parms, one_parms := single(p, dict_find(p, dict, "DecodeParms"))
	if !one_parms {
		return nil, unsupported("structure-filter")
	}
	if is_null(p, filter) {
		if !charge(&s.budget.decoded, u64(len(payload)), MAX_DECODED) {
			return nil, limited("decoded")
		}
		out, err := make([]u8, len(payload), s.allocator)
		if err != nil {
			return nil, no_memory()
		}
		copy(out, payload)
		return out, nil
	}
	if !name_is(p.nodes[filter].src, "FlateDecode") {
		return nil, unsupported("structure-filter")
	}
	predictor, columns := i64(1), i64(1)
	if !is_null(p, parms) {
		if p.nodes[parms].kind != .Dict {
			return nil, unsupported("structure-filter")
		}
		number :: proc "contextless" (p: ^Pool, dict: u32, key: string, fallback: i64) -> (i64, bool) {
			n := dict_find(p, dict, key)
			if is_null(p, n) {
				return fallback, true
			}
			return node_int(p, n)
		}
		ok1, ok2, ok3, ok4: bool
		colors, bits: i64
		predictor, ok1 = number(p, parms, "Predictor", 1)
		columns, ok2 = number(p, parms, "Columns", 1)
		colors, ok3 = number(p, parms, "Colors", 1)
		bits, ok4 = number(p, parms, "BitsPerComponent", 8)
		if !ok1 || !ok2 || !ok3 || !ok4 {
			return nil, damaged("decode-parms")
		}
		if predictor != 1 && (predictor < 10 || predictor > 15) || colors != 1 || bits != 8 {
			return nil, unsupported("structure-filter")
		}
		if columns < 1 || columns > 65_536 {
			return nil, damaged("decode-parms")
		}
	}
	// Some writers count the end of line before `endstream` into /Length.
	data := payload
	out, status := pdfinspect.inflate_zlib(data, pdfinspect.MAX_STREAM, s.allocator)
	for trimmed := 0; status == .Bad_Data && trimmed < 2; trimmed += 1 {
		if len(data) == 0 || (data[len(data) - 1] != '\r' && data[len(data) - 1] != '\n') {
			break
		}
		data = data[:len(data) - 1]
		out, status = pdfinspect.inflate_zlib(data, pdfinspect.MAX_STREAM, s.allocator)
	}
	switch status {
	case .Ok:
	case .Bad_Data:
		return nil, damaged("flate")
	case .Over_Cap:
		return nil, limited("structure-stream")
	case .No_Memory:
		return nil, no_memory()
	}
	if !charge(&s.budget.decoded, u64(len(out)), MAX_DECODED) {
		delete(out, s.allocator)
		return nil, limited("decoded")
	}
	if predictor == 1 {
		return out, nil
	}
	plain, f := unpredict(out, int(columns), s.allocator)
	delete(out, s.allocator)
	return plain, f
}

// One classic table. Entries in use are recorded at once; free ones are
// returned so that a hybrid /XRefStm of the same section can still supply them.
@(private)
read_table :: proc(s: ^Source, pos: ^int, frees: ^[dynamic]u32) -> (trailer: u32, f: Failure) {
	buf := s.data
	for {
		skip_space(buf, pos)
		if take_word(buf, pos, "trailer") {
			break
		}
		first, ok1 := read_uint(buf, pos)
		skip_space(buf, pos)
		count, ok2 := read_uint(buf, pos)
		if !ok1 || !ok2 {
			return 0, damaged("xref-table")
		}
		if !charge(&s.budget.entries, count, MAX_XREF_ENTRIES) {
			return 0, limited("xref-entries")
		}
		if first >= MAX_SLOTS || count > MAX_SLOTS - first {
			return 0, limited("objects")
		}
		for i in 0 ..< count {
			skip_space(buf, pos)
			offset, ok3 := read_uint(buf, pos)
			skip_space(buf, pos)
			gen, ok4 := read_uint(buf, pos)
			skip_space(buf, pos)
			if !ok3 || !ok4 || gen > 65535 {
				return 0, damaged("xref-table")
			}
			if take_word(buf, pos, "n") {
				set_entry(s, first + i, .Offset, offset, u16(gen), 0) or_return
			} else if take_word(buf, pos, "f") {
				if !push(frees, u32(first + i)) {
					return 0, no_memory()
				}
			} else {
				return 0, damaged("xref-table")
			}
		}
	}
	trailer = parse_value(&s.pool, buf, pos, 0) or_return
	if s.pool.nodes[trailer].kind != .Dict {
		return 0, damaged("trailer")
	}
	return trailer, nil
}

// An xref stream at pos. Its dictionary doubles as the trailer.
@(private)
read_xref_stream :: proc(s: ^Source, pos: ^int) -> (dict: u32, f: Failure) {
	buf := s.data
	p := &s.pool
	if _, _, good := object_header(buf, pos); !good {
		return 0, damaged("xref-stream")
	}
	dict = parse_value(p, buf, pos, 0) or_return
	if p.nodes[dict].kind != .Dict || !name_is(p.nodes[dict_find(p, dict, "Type")].src, "XRef") {
		return 0, damaged("xref-stream")
	}
	found, good := stream_start(buf, pos)
	if !found || !good {
		return 0, damaged("xref-stream")
	}
	length, have := node_int(p, dict_find(p, dict, "Length"))
	if !have || !stream_end(buf, pos^, length) {
		return 0, damaged("stream-length")
	}
	payload := buf[pos^:pos^ + int(length)]

	widths := p.nodes[dict_find(p, dict, "W")]
	if widths.kind != .Array || widths.count != 3 {
		return 0, damaged("xref-stream")
	}
	w: [3]int
	for k in 0 ..< 3 {
		v, good_w := node_int(p, p.kids[int(widths.first) + k])
		if !good_w || v < 0 || v > 8 {
			return 0, damaged("xref-stream")
		}
		w[k] = int(v)
	}
	row := w[0] + w[1] + w[2]
	size, have_size := node_int(p, dict_find(p, dict, "Size"))
	if row == 0 || !have_size || size < 0 {
		return 0, damaged("xref-stream")
	}
	if size > MAX_SLOTS {
		return 0, limited("objects")
	}
	index := p.nodes[dict_find(p, dict, "Index")]
	pairs := 1
	if index.kind == .Array {
		if index.count % 2 != 0 {
			return 0, damaged("xref-stream")
		}
		pairs = int(index.count) / 2
	}
	data := decode_structure(s, dict, payload) or_return
	defer delete(data, s.allocator)

	field :: proc "contextless" (b: []u8) -> (v: u64) {
		for c in b {
			v = v << 8 | u64(c)
		}
		return
	}
	at := 0
	for k in 0 ..< pairs {
		first, count := i64(0), size
		if index.kind == .Array {
			ok1, ok2: bool
			first, ok1 = node_int(p, p.kids[int(index.first) + 2 * k])
			count, ok2 = node_int(p, p.kids[int(index.first) + 2 * k + 1])
			if !ok1 || !ok2 || first < 0 || count < 0 {
				return 0, damaged("xref-stream")
			}
		}
		if first >= MAX_SLOTS || count > MAX_SLOTS - first {
			return 0, limited("objects")
		}
		if !charge(&s.budget.entries, u64(count), MAX_XREF_ENTRIES) {
			return 0, limited("xref-entries")
		}
		if i64(row) * count > i64(len(data) - at) {
			return 0, damaged("xref-stream")
		}
		for i in 0 ..< int(count) {
			e := data[at:at + row]
			at += row
			kind := u64(1) if w[0] == 0 else field(e[:w[0]])
			f2 := field(e[w[0]:w[0] + w[1]])
			f3 := field(e[w[0] + w[1]:])
			num := u64(first) + u64(i)
			switch kind {
			case 1:
				if f3 > 65535 {
					return 0, damaged("xref-stream")
				}
				set_entry(s, num, .Offset, f2, u16(f3), 0) or_return
			case 2:
				if f2 >= MAX_SLOTS || f3 >= MAX_SLOTS {
					return 0, damaged("xref-stream")
				}
				set_entry(s, num, .Member, f2, 0, u32(f3)) or_return
			case:
				set_entry(s, num, .Free, 0, 0, 0) or_return
			}
		}
	}
	return dict, nil
}

// Follows every section from `start`. The trailer of the newest one is returned.
@(private)
read_xref :: proc(s: ^Source, start: u64) -> (newest: u32, f: Failure) {
	visited, err := make([dynamic]u64, 0, 8, s.allocator)
	if err != nil {
		return 0, no_memory()
	}
	defer delete(visited)
	frees: [dynamic]u32
	frees, err = make([dynamic]u32, 0, 8, s.allocator)
	if err != nil {
		return 0, no_memory()
	}
	defer delete(frees)

	visit :: proc(s: ^Source, visited: ^[dynamic]u64, at: u64) -> Failure {
		for v in visited {
			if v == at {
				return damaged("xref-loop")
			}
		}
		if len(visited) >= MAX_SECTIONS {
			return limited("xref-sections")
		}
		if at >= u64(len(s.data)) {
			return damaged("xref-offset")
		}
		if !push(visited, at) {
			return no_memory()
		}
		return nil
	}

	next := start
	for {
		visit(s, &visited, next) or_return
		pos := int(next)
		skip_space(s.data, &pos)
		trailer: u32
		if take_word(s.data, &pos, "xref") {
			clear(&frees)
			trailer = read_table(s, &pos, &frees) or_return
			hybrid := dict_find(&s.pool, trailer, "XRefStm")
			if !is_null(&s.pool, hybrid) {
				off, good := node_int(&s.pool, hybrid)
				if !good || off < 0 {
					return 0, damaged("xref-offset")
				}
				visit(s, &visited, u64(off)) or_return
				at := int(off)
				_ = read_xref_stream(s, &at) or_return
			}
			for num in frees {
				set_entry(s, u64(num), .Free, 0, 0, 0) or_return
			}
		} else {
			trailer = read_xref_stream(s, &pos) or_return
		}
		if newest == NULL_NODE {
			newest = trailer
		}
		prev := dict_find(&s.pool, trailer, "Prev")
		if is_null(&s.pool, prev) {
			break
		}
		off, good := node_int(&s.pool, prev)
		if !good || off < 0 {
			return 0, damaged("xref-offset")
		}
		next = u64(off)
	}
	return newest, nil
}
