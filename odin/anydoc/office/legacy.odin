// Text of Word 97 (piece table) and PowerPoint 97 (text atoms) streams.
package anydoc_office

import anydoc ".."

@(private)
Legacy :: struct {
	o:             ^Out, // lifetime: the frame of convert
	fields:        bool, // Word: 0x13, 0x14 and 0x15 delimit fields
	level, hidden: int, // open fields, and the level whose code is hidden
	high:          rune, // a high surrogate waiting for its pair
}

@(private)
legacy_char :: proc(s: ^Legacy, r: rune) {
	r := r
	switch r {
	case 0x0d, 0x0b, 0x0c:
		r = '\n'
	case 0x07:
		r = '\t'
	case 0x1e:
		r = '-'
	case 0x13:
		if s.fields {
			s.level += 1
			if s.hidden == 0 {s.hidden = s.level}
		}
		return
	case 0x14:
		if s.fields && s.hidden == s.level {s.hidden = 0}
		return
	case 0x15:
		if s.fields {
			if s.hidden == s.level {s.hidden = 0}
			if s.level > 0 {s.level -= 1}
		}
		return
	}
	if r < 0x20 && r != '\t' && r != '\n' {return}
	if s.hidden != 0 {return}
	out_rune(s.o, r)
}

// A surrogate with no partner becomes U+FFFD.
@(private)
legacy_flush :: proc(s: ^Legacy) {
	if s.high == 0 {return}
	s.high = 0
	legacy_char(s, 0xfffd)
}

// One UTF-16 unit, or one character of a single byte encoding.
@(private)
legacy_unit :: proc(s: ^Legacy, u: rune) {
	if s.high != 0 && u >= 0xdc00 && u <= 0xdfff {
		r := 0x10000 + (s.high - 0xd800) << 10 + (u - 0xdc00)
		s.high = 0
		legacy_char(s, r)
		return
	}
	legacy_flush(s)
	switch {
	case u >= 0xd800 && u <= 0xdbff:
		s.high = u
	case u >= 0xdc00 && u <= 0xdfff:
		legacy_char(s, 0xfffd)
	case:
		legacy_char(s, u)
	}
}

// windows-1252 0x80 to 0x9F. The five unassigned bytes stay C1 and are dropped on output.
@(private, rodata)
CP1252 := [32]rune {
	0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021,
	0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
	0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014,
	0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178,
}

// A root stream by name, owned by the caller. found=false when it does not exist.
@(private)
root_stream :: proc(
	c: ^Compound,
	name: string,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> (
	data: []u8,
	found: bool,
	f: anydoc.Failure,
) {
	entry, exists, ff := ole_find(c, name)
	if ff != .None || !exists {return nil, false, ff}
	bytes, rf := ole_read(c, entry, b, l)
	return bytes, true, rf
}

@(private)
doc_convert :: proc(c: ^Compound, o: ^Out, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	word, found, wf := root_stream(c, "WordDocument", b, l)
	defer delete(word, c.allocator)
	if wf != .None {return wf}
	if !found {return .Malformed}
	magic, magic_ok := rd16(word, 0)
	flags, flags_ok := rd16(word, 10)
	if !magic_ok || !flags_ok || magic != 0xa5ec {return .Malformed}
	if flags & 0x0100 != 0 {return .Encrypted}
	table, table_found, tf := root_stream(c, "1Table" if flags & 0x0200 != 0 else "0Table", b, l)
	defer delete(table, c.allocator)
	if tf != .None {return tf}
	if !table_found {return .Malformed}
	offset, offset_ok := rd32(word, 0x1a2)
	length, length_ok := rd32(word, 0x1a6)
	if !offset_ok || !length_ok {return .Malformed}
	clx, clx_ok := cut(table, u64(offset), u64(length))
	if !clx_ok {return .Malformed}
	return doc_pieces(word, clx, o, b, l)
}

@(private)
doc_pieces :: proc(word, clx: []u8, o: ^Out, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	pos: u64
	for pos < u64(len(clx)) && clx[pos] == 1 {
		skip, ok := rd16(clx, pos + 1)
		if !ok {return .Malformed}
		pos += 3 + u64(skip)
	}
	if pos >= u64(len(clx)) || clx[pos] != 2 {return .Malformed}
	length, ok := rd32(clx, pos + 1)
	if !ok {return .Malformed}
	plc, plc_ok := cut(clx, pos + 5, u64(length))
	if !plc_ok || len(plc) < 4 || (len(plc) - 4) % 12 != 0 {return .Malformed}
	count := u64(len(plc) - 4) / 12

	o.gap = ""
	out_begin(o)
	s := Legacy {
		o      = o,
		fields = true,
	}
	for i in 0 ..< count {
		first, first_ok := rd32(plc, i * 4)
		last, last_ok := rd32(plc, (i + 1) * 4)
		fc, fc_ok := rd32(plc, (count + 1) * 4 + i * 8 + 2)
		if !first_ok || !last_ok || !fc_ok || last < first {return .Malformed}
		single := fc & 0x4000_0000 != 0
		at := u64(fc & 0x3fff_ffff)
		bytes := u64(last - first)
		if single {at /= 2} else {bytes *= 2}
		text, text_ok := cut(word, at, bytes)
		if !text_ok {return .Malformed}
		if o.sink.omitted {continue}
		if !anydoc.charge_work(b, l, bytes) {return .Limit}
		if single {
			for c in text {
				legacy_unit(&s, CP1252[c - 0x80] if c >= 0x80 && c <= 0x9f else rune(c))
			}
		} else {
			for j := 0; j + 1 < len(text); j += 2 {
				legacy_unit(&s, rune(u16(text[j]) | u16(text[j + 1]) << 8))
			}
		}
	}
	legacy_flush(&s)
	out_end(o)
	if s.hidden != 0 && !o.sink.omitted {return .Malformed}
	return .None
}

@(private)
CURRENT_USER_ENCRYPTED :: u32(0xf3d1_c4df)

@(private)
ppt_convert :: proc(c: ^Compound, o: ^Out, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	user, _, uf := root_stream(c, "Current User", b, l)
	defer delete(user, c.allocator)
	if uf != .None {return uf}
	if token, ok := rd32(user, 12); ok && token == CURRENT_USER_ENCRYPTED {return .Encrypted}
	stream, found, sf := root_stream(c, "PowerPoint Document", b, l)
	defer delete(stream, c.allocator)
	if sf != .None {return sf}
	if !found {return .Malformed}
	return ppt_records(stream, o, b, l)
}

// The record tree without recursion: ends[level] is where the open container stops.
@(private)
ppt_records :: proc(stream: []u8, o: ^Out, b: ^anydoc.Budget, l: anydoc.Limits) -> anydoc.Failure {
	if !anydoc.charge_work(b, l, u64(len(stream))) {return .Limit}
	o.gap = "\n"
	ends: [MAX_PPT_DEPTH + 1]u64
	ends[0] = u64(len(stream))
	level := 0
	pos: u64
	for {
		for level > 0 && pos == ends[level] {level -= 1}
		if pos >= ends[level] {return .None}
		if !fits(pos, 8, ends[level]) {return .Malformed}
		options, options_ok := rd16(stream, pos)
		kind, kind_ok := rd16(stream, pos + 2)
		length, length_ok := rd32(stream, pos + 4)
		if !options_ok || !kind_ok || !length_ok {return .Malformed}
		if !fits(pos + 8, u64(length), ends[level]) {return .Malformed}
		end := pos + 8 + u64(length)
		if options & 0xf == 0xf {
			if level == MAX_PPT_DEPTH {return .Limit}
			level += 1
			ends[level] = end
			pos += 8
			continue
		}
		if kind == 4000 || kind == 4008 {
			if kind == 4000 && length % 2 != 0 {return .Malformed}
			body, body_ok := cut(stream, pos + 8, u64(length))
			if !body_ok {return .Malformed}
			if !o.sink.omitted {ppt_atom(body, kind == 4000, o)}
		}
		pos = end
	}
}

// One atom is one section: UTF-16, or one Latin-1 byte per character.
@(private)
ppt_atom :: proc(body: []u8, wide: bool, o: ^Out) {
	out_begin(o)
	s := Legacy {
		o = o,
	}
	if wide {
		for j := 0; j + 1 < len(body); j += 2 {
			legacy_unit(&s, rune(u16(body[j]) | u16(body[j + 1]) << 8))
		}
	} else {
		for c in body {legacy_unit(&s, rune(c))}
	}
	legacy_flush(&s)
	out_end(o)
}
