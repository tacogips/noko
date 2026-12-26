#+test
package anydoc_office

import "core:strings"
import "core:testing"
import anydoc ".."

// ---- a compound file writer ------------------------------------------------------------
// Sector 0 is the FAT and sector 1 the directory (root and at most three streams). A
// stream is padded to 4,096 bytes and uses the FAT, or with `mini` keeps its exact size in
// the mini stream.

Stream :: struct {
	name: string,
	data: []u8,
	mini: bool,
}

END :: u32(0xffff_fffe)
NONE :: u32(0xffff_ffff)

set16 :: proc(b: []u8, at: int, v: u16) {
	b[at], b[at + 1] = u8(v), u8(v >> 8)
}
set32 :: proc(b: []u8, at: int, v: u32) {
	set16(b, at, u16(v))
	set16(b, at + 2, u16(v >> 16))
}

entry :: proc(b: []u8, at: int, name: string, kind: u8, right, child, start, size: u32) {
	for i in 0 ..< len(name) {b[at + i * 2] = name[i]}
	set16(b, at + 64, u16(len(name) * 2 + 2))
	b[at + 66] = kind
	b[at + 67] = 1
	set32(b, at + 68, NONE)
	set32(b, at + 72, right)
	set32(b, at + 76, child)
	set32(b, at + 116, start)
	set32(b, at + 120, size)
}

// Temporary memory: valid until the test returns.
compound :: proc(streams: []Stream) -> []u8 {
	mini := make([dynamic]u8, context.temp_allocator)
	mini_fat := make([dynamic]u32, context.temp_allocator)
	starts_at := make([]u32, len(streams), context.temp_allocator)
	sizes := make([]u32, len(streams), context.temp_allocator)
	next := u32(2)
	for s, i in streams {
		if s.mini {
			starts_at[i] = u32(len(mini_fat))
			sizes[i] = u32(len(s.data))
			pieces := (len(s.data) + 63) / 64
			for p in 0 ..< pieces {
				append(&mini_fat, END if p == pieces - 1 else u32(len(mini_fat) + 1))
			}
			append(&mini, ..s.data)
			for len(mini) % 64 != 0 {append(&mini, 0)}
		} else {
			starts_at[i] = next
			sizes[i] = u32(max(len(s.data), 4096))
			next += u32((int(sizes[i]) + 511) / 512)
		}
	}
	mini_fat_start, root_start := END, END
	root_sectors := u32((len(mini) + 511) / 512)
	if len(mini_fat) > 0 {
		mini_fat_start = next
		root_start = next + 1
		next += 1 + root_sectors
	}
	out := make([]u8, int(next + 1) * 512, context.temp_allocator)
	copy(out, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")
	set16(out, 24, 0x3e)
	set16(out, 26, 3)
	set16(out, 28, 0xfffe)
	set16(out, 30, 9)
	set16(out, 32, 6)
	set32(out, 44, 1)
	set32(out, 48, 1)
	set32(out, 56, 4096)
	set32(out, 60, mini_fat_start)
	set32(out, 68, END)
	for i in 0 ..< 109 {set32(out, 76 + i * 4, NONE)}
	set32(out, 76, 0)

	for i in 0 ..< 128 {set32(out, 512 + i * 4, NONE)}
	set32(out, 512, 0xffff_fffd)
	set32(out, 516, END)
	chain :: proc(out: []u8, first, sectors: u32) {
		for i in 0 ..< sectors {
			set32(out, 512 + int(first + i) * 4, END if i == sectors - 1 else first + i + 1)
		}
	}

	dir := 1024
	entry(out, dir, "Root Entry", 5, NONE, 1 if len(streams) > 0 else NONE, root_start, u32(len(mini)))
	for s, i in streams {
		right := u32(i + 2) if i + 1 < len(streams) else NONE
		entry(out, dir + (i + 1) * 128, s.name, 2, right, NONE, starts_at[i], sizes[i])
		if !s.mini {
			chain(out, starts_at[i], (sizes[i] + 511) / 512)
			copy(out[int(starts_at[i] + 1) * 512:], s.data)
		}
	}
	if len(mini_fat) > 0 {
		at := int(mini_fat_start + 1) * 512
		for i in 0 ..< 128 {set32(out, at + i * 4, NONE)}
		for v, i in mini_fat {set32(out, at + i * 4, v)}
		set32(out, 64, 1)
		chain(out, mini_fat_start, 1)
		chain(out, root_start, root_sectors)
		copy(out[int(root_start + 1) * 512:], mini[:])
	}
	return out
}

// ---- Word 97 ---------------------------------------------------------------------------

Piece :: struct {
	at:     u32, // byte offset in the document stream
	chars:  u32,
	single: bool,
}

TEXT_AT :: 512

word_stream :: proc(size: int, flags: u16) -> []u8 {
	word := make([]u8, size, context.temp_allocator)
	set16(word, 0, 0xa5ec)
	set16(word, 10, flags)
	return word
}

// The piece table: one block of type 2, and its length stored in the document stream.
table_stream :: proc(word: []u8, pieces: []Piece) -> []u8 {
	n := len(pieces)
	plc := (n + 1) * 4 + n * 8
	table := make([]u8, 5 + plc, context.temp_allocator)
	table[0] = 2
	set32(table, 1, u32(plc))
	position: u32
	for p, i in pieces {
		set32(table, 5 + i * 4, position)
		position += p.chars
		fc := 0x4000_0000 | p.at * 2 if p.single else p.at
		set32(table, 5 + (n + 1) * 4 + i * 8 + 2, fc)
	}
	set32(table, 5 + n * 4, position)
	set32(word, 0x1a2, 0)
	set32(word, 0x1a6, u32(len(table)))
	return table
}

doc_file :: proc(word: []u8, pieces: []Piece, mini_table := false, name := "0Table") -> []u8 {
	table := table_stream(word, pieces)
	return compound({{name = "WordDocument", data = word}, {name = name, data = table, mini = mini_table}})
}

// Single byte text as one piece.
one_piece :: proc(text: string, mini_table := false) -> []u8 {
	word := word_stream(4096, 0)
	copy(word[TEXT_AT:], text)
	return doc_file(word, {{TEXT_AT, u32(len(text)), true}}, mini_table)
}

small_table_doc :: proc() -> []u8 {return one_piece("mini", true)}

trailing_doc :: proc() -> []u8 {
	word := word_stream(4096, 0)
	copy(word[TEXT_AT:], "ab        ")
	copy(word[600:], "    ")
	return doc_file(word, {{TEXT_AT, 10, true}, {600, 4, true}})
}

put_units :: proc(b: []u8, at: int, units: []u16) {
	for u, i in units {set16(b, at + i * 2, u)}
}

// ---- PowerPoint 97 ---------------------------------------------------------------------

record :: proc(options, kind: u16, body: []u8) -> []u8 {
	out := make([]u8, 8 + len(body), context.temp_allocator)
	set16(out, 0, options)
	set16(out, 2, kind)
	set32(out, 4, u32(len(body)))
	copy(out[8:], body)
	return out
}

wide :: proc(text: string) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	for r in text {append(&out, u8(r), u8(r >> 8))} // test text is in the basic plane
	return out[:]
}

// The records followed by one filler record that ends exactly at 4,096 bytes.
ppt_stream :: proc(records: ..[]u8) -> []u8 {
	out := make([]u8, 4096, context.temp_allocator)
	pos := 0
	for r in records {pos += copy(out[pos:], r)}
	set16(out, pos + 2, 999)
	set32(out, pos + 4, u32(4096 - pos - 8))
	return out
}

ppt_file :: proc(records: ..[]u8) -> []u8 {
	return compound({{name = "PowerPoint Document", data = ppt_stream(..records)}})
}

trailing_ppt :: proc() -> []u8 {
	return ppt_file(record(0, 4000, wide("ab        ")), record(0, 4008, transmute([]u8)string("c")))
}

nested :: proc(levels: int) -> []u8 {
	body: []u8
	for _ in 0 ..< levels {body = record(0xf, 1000, body)}
	return body
}

// ---- tests ------------------------------------------------------------------------------

@(test)
doc_pieces_text :: proc(t: ^testing.T) {
	expect_text(t, .Doc, one_piece("Invented \x93green\x94 planet \x80"), "Invented “green” planet €")
	expect_text(t, .Doc, small_table_doc(), "mini")

	word := word_stream(4096, 0x0200)
	copy(word[TEXT_AT:], "ab")
	put_units(word, 600, {0x65e5, 0x672c, 0xd83d})
	put_units(word, 700, {0xde80, 'y', 0xdc00})
	input := doc_file(word, {{TEXT_AT, 2, true}, {600, 3, false}, {700, 3, false}}, false, "1Table")
	expect_text(t, .Doc, input, "ab日本🚀y\ufffd")

	expect_text(t, .Doc, one_piece("a\x13 PAGE \x147\x15b\r\x07c\x1e\x01"), "a7b\n\tc-")
	expect_failure(t, .Doc, one_piece("a\x13 PAGE"), .Malformed)

	locked := word_stream(4096, 0x0100)
	expect_failure(t, .Doc, doc_file(locked, {}), .Encrypted)

	bad := word_stream(4096, 0)
	expect_failure(t, .Doc, doc_file(bad, {{5000, 1, true}}), .Malformed)
}

@(test)
doc_piece_bomb :: proc(t: ^testing.T) {
	word := word_stream(4096, 0)
	word[TEXT_AT] = 0x13
	for i in 1 ..< 3000 {word[TEXT_AT + i] = 'h'}
	pieces := make([]Piece, 1000, context.temp_allocator)
	for &p in pieces {p = {TEXT_AT, 3000, true}}
	r := run(.Doc, doc_file(word, pieces), 4096, 1_000_000)
	testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)
	testing.expect_value(t, r.res.length, 0)
}

@(test)
ppt_atoms :: proc(t: ^testing.T) {
	expect_text(t, .Ppt, ppt_file(record(0, 4000, wide("Invented blue satellite"))), "Invented blue satellite")
	two := ppt_file(record(0, 4000, wide("one")), record(0xf, 1000, record(0, 4008, transmute([]u8)string("caf\xe9"))))
	expect_text(t, .Ppt, two, "one\ncafé")
	expect_text(t, .Ppt, ppt_file(nested(32)), "")
	expect_failure(t, .Ppt, ppt_file(nested(33)), .Limit)
	child := record(0, 4008, {})
	set32(child, 4, 100)
	expect_failure(t, .Ppt, ppt_file(record(0xf, 1000, child)), .Malformed)
	expect_failure(t, .Ppt, ppt_file(record(0, 4000, {1})), .Malformed)

	user := make([]u8, 16, context.temp_allocator)
	set32(user, 12, 0xf3d1_c4df)
	locked := compound({
		{name = "PowerPoint Document", data = ppt_stream()},
		{name = "Current User", data = user, mini = true},
	})
	expect_failure(t, .Ppt, locked, .Encrypted)
}

@(test)
compound_damage :: proc(t: ^testing.T) {
	cycle := one_piece("x")
	set32(cycle, 512 + 2 * 4, 2) // the first document sector follows itself
	expect_failure(t, .Doc, cycle, .Malformed)

	loop := one_piece("x")
	set32(loop, 1024 + 128 + 68, 1) // the first stream is its own left sibling
	expect_failure(t, .Doc, loop, .Malformed)

	junk := transmute([]u8)strings.concatenate({"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1", "junk"}, context.temp_allocator)
	expect_failure(t, .Ppt, junk, .Malformed)

	sealed := compound({{name = "EncryptedPackage", data = {1}}})
	expect_failure(t, .Docx, sealed, .Encrypted)
	old := compound({{name = "Workbook", data = {9, 8, 0, 0}}})
	expect_failure(t, .Excel, old, .Unsupported)
	expect_failure(t, .Docx, old, .Malformed)

	// Entry 1 becomes a storage that holds the document stream.
	inner := one_piece("x")
	inner[1024 + 128 + 66] = 1
	set32(inner, 1024 + 128 + 72, NONE)
	set32(inner, 1024 + 128 + 76, 2)
	for c, i in "WordDocument" {set16(inner, 1024 + 2 * 128 + i * 2, u16(c))}
	set16(inner, 1024 + 2 * 128 + 64, 26)
	expect_failure(t, .Doc, inner, .Malformed)
}

// Version 4 with 4,096 byte sectors: sector 0 is the FAT, 1 the directory, 2 the document
// stream and 3 the table stream. `low` and `high` are the two words of the table's size.
v4_doc :: proc(low, high: u32, version: u16 = 4, shift: u16 = 12) -> []u8 {
	SECTOR :: 4096
	word := word_stream(SECTOR, 0)
	copy(word[TEXT_AT:], "wide")
	table := table_stream(word, {{TEXT_AT, 4, true}})
	out := make([]u8, 5 * SECTOR, context.temp_allocator)
	copy(out, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")
	set16(out, 24, 0x3e)
	set16(out, 26, version)
	set16(out, 28, 0xfffe)
	set16(out, 30, shift)
	set16(out, 32, 6)
	set32(out, 44, 1)
	set32(out, 48, 1)
	set32(out, 56, 4096)
	set32(out, 60, END)
	set32(out, 68, END)
	for i in 0 ..< 109 {set32(out, 76 + i * 4, NONE)}
	set32(out, 76, 0)
	for i in 0 ..< SECTOR / 4 {set32(out, SECTOR + i * 4, NONE)}
	set32(out, SECTOR, 0xffff_fffd)
	for i in 1 ..< 4 {set32(out, SECTOR + i * 4, END)}
	dir := 2 * SECTOR
	entry(out, dir, "Root Entry", 5, NONE, 1, END, 0)
	entry(out, dir + 128, "WordDocument", 2, 2, NONE, 2, SECTOR)
	entry(out, dir + 256, "0Table", 2, NONE, NONE, 3, low)
	set32(out, dir + 256 + 124, high)
	copy(out[3 * SECTOR:], word)
	copy(out[4 * SECTOR:], table)
	return out
}

// The whole table stream is one sector, so 4,096 is its full declared size.
@(test)
compound_stream_sizes :: proc(t: ^testing.T) {
	expect_text(t, .Doc, v4_doc(4096, 0), "wide")
	expect_failure(t, .Doc, v4_doc(4096, 1), .Limit)
	expect_failure(t, .Doc, v4_doc(0, 1), .Limit)
	expect_failure(t, .Doc, v4_doc(max(u32), max(u32)), .Limit)
	expect_failure(t, .Doc, v4_doc(4096, 0, 3, 12), .Malformed)
	expect_failure(t, .Doc, v4_doc(4096, 0, 4, 9), .Malformed)
	// Version 3 leaves the high word undefined.
	v3 := one_piece("low")
	set32(v3, 1024 + 2 * 128 + 124, 1)
	expect_text(t, .Doc, v3, "low")
}

// The header's mini FAT count and the root's size bound every mini sector.
@(test)
mini_stream_bounds :: proc(t: ^testing.T) {
	expect_text(t, .Doc, small_table_doc(), "mini")
	// The piece table of "mini" is 5 + 16 bytes, so one mini sector of 64.
	ROOT_SIZE :: 1024 + 120
	whole := small_table_doc()
	testing.expect_value(t, whole[ROOT_SIZE], u8(64))
	for size in ([?]u32{0, 63}) {
		short := small_table_doc()
		set32(short, ROOT_SIZE, size)
		expect_failure(t, .Doc, short, .Malformed)
	}
	for count in ([?]u32{0, 2}) {
		counted := small_table_doc()
		set32(counted, 64, count)
		expect_failure(t, .Doc, counted, .Malformed)
	}
}
