#+test
package anydoc_office

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import anydoc ".."

// ---- a stored archive writer with its own CRC-32 --------------------------------------

Row :: struct {
	name, data: string,
	flags:      u16,
	method:     u16,
	declared:   u32, // uncompressed size in the directory, 0 for the real one
	local_name: string, // name in the local header, "" for the same
}

bitwise_crc :: proc(data: string) -> u32 {
	c := max(u32)
	for i in 0 ..< len(data) {
		c ~= u32(data[i])
		for _ in 0 ..< 8 {
			c = (c >> 1) ~ (0xedb8_8320 if c & 1 != 0 else 0)
		}
	}
	return ~c
}

p16 :: proc(out: ^[dynamic]u8, v: u16) {append(out, u8(v), u8(v >> 8))}
p32 :: proc(out: ^[dynamic]u8, v: u32) {append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}

// Temporary memory: valid until the test returns.
archive :: proc(rows: []Row) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	offsets := make([]u32, len(rows), context.temp_allocator)
	for r, i in rows {
		offsets[i] = u32(len(out))
		name := r.local_name if r.local_name != "" else r.name
		append(&out, "PK\x03\x04")
		p16(&out, 20)
		p16(&out, r.flags)
		p16(&out, r.method)
		p32(&out, 0)
		p32(&out, bitwise_crc(r.data))
		p32(&out, u32(len(r.data)))
		p32(&out, r.declared if r.declared != 0 else u32(len(r.data)))
		p16(&out, u16(len(name)))
		p16(&out, 0)
		append(&out, name)
		append(&out, r.data)
	}
	start := u32(len(out))
	for r, i in rows {
		append(&out, "PK\x01\x02")
		p16(&out, 20)
		p16(&out, 20)
		p16(&out, r.flags)
		p16(&out, r.method)
		p32(&out, 0)
		p32(&out, bitwise_crc(r.data))
		p32(&out, u32(len(r.data)))
		p32(&out, r.declared if r.declared != 0 else u32(len(r.data)))
		p16(&out, u16(len(r.name)))
		for _ in 0 ..< 4 {p16(&out, 0)} // extra, comment, disk, internal attributes
		p32(&out, 0)
		p32(&out, offsets[i])
		append(&out, r.name)
	}
	size := u32(len(out)) - start
	append(&out, "PK\x05\x06")
	p16(&out, 0)
	p16(&out, 0)
	p16(&out, u16(len(rows)))
	p16(&out, u16(len(rows)))
	p32(&out, size)
	p32(&out, start)
	p16(&out, 0)
	return out[:]
}

Run :: struct {
	res:  anydoc.Convert_Result,
	text: string,
	work: u64,
}

run :: proc(format: anydoc.Format, input: []u8, cap := 4096, work := u64(0)) -> Run {
	limits := anydoc.DEFAULT_LIMITS
	if work != 0 {limits.work = work}
	budget: anydoc.Budget
	out := make([]u8, cap, context.temp_allocator)
	res := convert(format, input, out, &budget, limits, context.allocator)
	return Run{res = res, text = string(out[:res.length]), work = budget.work}
}

expect_text :: proc(t: ^testing.T, format: anydoc.Format, input: []u8, want: string, loc := #caller_location) {
	r := run(format, input, max(len(want) * 2, 4096))
	testing.expect_value(t, r.res.failure, anydoc.Failure.None, loc = loc)
	testing.expect_value(t, r.text, want, loc = loc)
	testing.expect(t, !r.res.truncated, "truncated", loc = loc)
}

expect_failure :: proc(t: ^testing.T, format: anydoc.Format, input: []u8, want: anydoc.Failure, loc := #caller_location) {
	r := run(format, input)
	testing.expect_value(t, r.res.failure, want, loc = loc)
	testing.expect_value(t, r.res.length, 0, loc = loc)
}

join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

docx :: proc(body: string) -> []u8 {
	return archive({{name = "word/document.xml", data = join("<w:document><w:body>", body, "</w:body></w:document>")}})
}

sheet :: proc(rows: string) -> string {
	return join("<worksheet><sheetData>", rows, "</sheetData></worksheet>")
}

STRINGS :: "<sst><si><t>zero</t></si><si/><si><r><t>tw</t></r><r><t>o</t></r><rPh><t>ruby</t></rPh></si></sst>"

book :: proc(rows: string, shared := STRINGS) -> []u8 {
	return archive({
		{name = "xl/worksheets/sheet1.xml", data = sheet(rows)},
		{name = "xl/sharedStrings.xml", data = shared},
	})
}

slide :: proc(text: string) -> string {
	return join("<p:sld><a:p><a:r><a:t>", text, "</a:t></a:r></a:p></p:sld>")
}

// ---- tests ------------------------------------------------------------------------------

@(test)
rust_fixtures :: proc(t: ^testing.T) {
	Case :: struct {
		format: anydoc.Format,
		data:   []u8,
		want:   string,
	}
	docx_bytes := #load("synthetic-structured.docx")
	pptx_bytes := #load("synthetic-structured.pptx")
	odt_bytes := #load("synthetic-structured.odt")
	ods_bytes := #load("synthetic-structured.ods")
	odp_bytes := #load("synthetic-structured.odp")
	shared_bytes := #load("synthetic-shared-strings.xlsx")
	cells_bytes := #load("synthetic-cells.xlsx")
	cases := [?]Case {
		{.Docx, docx_bytes, "Blue lantern\nAcross the pond"},
		{.Pptx, pptx_bytes, "Amber kite\nNorth wind"},
		{.Odt, odt_bytes, "Silver otter\nRiver bend"},
		{.Ods, ods_bytes, "Green pear\nSeven boxes"},
		{.Odp, odp_bytes, "Quiet planet\nThird moon"},
		{.Excel, shared_bytes, "Maple\tOrchid"},
		{.Excel, cells_bytes, "\t3\tOrchid\nTenth"},
	}
	for c in cases {expect_text(t, c.format, c.data, c.want)}
}

@(test)
word_text_rules :: proc(t: ^testing.T) {
	body := join(
		`<w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr>`,
		`<w:r><w:t>A</w:t><w:tab/><w:t>B</w:t><w:br/><w:t>C</w:t><w:noBreakHyphen/><w:t>D</w:t></w:r></w:p>`,
		`<w:p><w:del><w:r><w:delText>gone</w:delText></w:r></w:del><w:r><w:instrText> PAGE </w:instrText></w:r>`,
		`<wp:posOffset>12345</wp:posOffset><mc:AlternateContent><mc:Choice><w:t>box</w:t></mc:Choice>`,
		`<mc:Fallback><w:t>box</w:t></mc:Fallback></mc:AlternateContent></w:p>`,
		"<w:p><x:t>東京</x:t></w:p>",
	)
	expect_text(t, .Docx, docx(body), "A\tB\nC-D\nbox\n東京")
}

@(test)
slides_in_number_order :: proc(t: ^testing.T) {
	input := archive({
		{name = "ppt/slides/slide10.xml", data = slide("ten")},
		{name = "ppt/slides/slide2.xml", data = slide("two")},
		{name = "ppt/slides/slide11.xml", data = slide("eleven")},
		{name = "ppt/slides/slide1.xml", data = slide("one")},
	})
	expect_text(t, .Pptx, input, "one\n\ntwo\n\nten\n\neleven")
}

@(test)
sheet_cells :: proc(t: ^testing.T) {
	gap := `<row><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="C1" t="str"><v>c</v></c></row>`
	expect_text(t, .Excel, book(gap), "a\t\tc")
	expect_text(t, .Excel, book(`<row><c r="C1"><v>c</v></c></row>`), "\t\tc")
	unnamed := `<row><c><v>a</v></c><c><v>b</v></c></row><row><c><v>d</v></c></row>`
	expect_text(t, .Excel, book(unnamed), "a\tb\nd")
	shared := `<row><c t="s"><v>0</v></c><c t="s"><v>1</v></c><c t="s"><v>2</v></c></row>`
	expect_text(t, .Excel, book(shared), "zero\t\ttwo")
	expect_text(t, .Excel, book("<row><c><v>x&#10;y</v></c></row>"), "x y")
	expect_text(t, .Excel, book("<row><c><v>x\r\ny</v></c></row>"), "x y")

	expect_failure(t, .Excel, book(`<row><c r="XFD1"/><c/></row>`), .Malformed)
	expect_failure(t, .Excel, book(`<row><c t="s"><v>3</v></c></row>`), .Malformed)
	expect_failure(t, .Excel, book(`<row><c t="s"><v></v></c></row>`), .Malformed)
	expect_failure(t, .Excel, book(`<row><c t="s"><v>1x</v></c></row>`), .Malformed)
	expect_failure(t, .Excel, book(`<row><c r="A1"/><c r="A1"/></row>`), .Malformed)
	expect_failure(t, .Excel, book(`<row><c r="XFE1"/></row>`), .Malformed)
	// A shared string cell needs a first `v` that names a string.
	empty_entry := `<row><c t="s"><v>1</v></c><c/><c s="1"/></row>`
	expect_text(t, .Excel, book(empty_entry), "\t\t")
	for bad in ([?]string {
		`<row><c t="s"/></row>`,
		`<row><c t="s"></c></row>`,
		`<row><c t="s"><f>A1</f></c></row>`,
		`<row><c t="s"><is><t>no</t></is></c></row>`,
		`<row><c t="s"><v/></c></row>`,
	}) {
		expect_failure(t, .Excel, book(bad), .Malformed)
	}
	expect_failure(t, .Excel, book(`<row><c t="s"><v>0</v></c></row>`, "<sst/>"), .Malformed)
	lost := run(.Excel, book(`<row><c><v>abc</v></c><c t="s"><v>9</v></c></row>`), 1)
	testing.expect_value(t, lost.res.failure, anydoc.Failure.Malformed)
	testing.expect_value(t, lost.res.length, 0)

	// A workbook without a worksheet has no cells.
	expect_failure(t, .Excel, archive({{name = "xl/sharedStrings.xml", data = STRINGS}}), .Malformed)
}

@(test)
column_vectors :: proc(t: ^testing.T) {
	Case :: struct {
		ref:    string,
		column: int,
	}
	good := [?]Case {
		{"A1", 1}, {"Z9", 26}, {"AA1", 27}, {"AZ1", 52}, {"BA1", 53}, {"ZZ1", 702}, {"C7", 3}, {"XFD1048576", 16_384},
	}
	for c in good {
		column, ok := column_of(c.ref)
		testing.expectf(t, ok && column == c.column, "%s gave %d %v", c.ref, column, ok)
	}
	for ref in ([?]string{"XFE1", "A", "1", "a1", "AAAA1", "A1x", "A12345678", ""}) {
		_, ok := column_of(ref)
		testing.expectf(t, !ok, "%s was accepted", ref)
	}
}

@(test)
xml_rules :: proc(t: ^testing.T) {
	expect_text(t, .Docx, docx("<w:p><w:t>&#65; &#x1F680; &amp;#38; &amp;amp;</w:t></w:p>"), "A 🚀 &#38; &amp;")
	expect_text(t, .Docx, docx(`<w:p><w:t a=">">ok &nbsp; &</w:t></w:p>`), "ok &nbsp; &")
	expect_text(t, .Docx, docx("<w:p><w:t><![CDATA[&amp;<b>]]></w:t></w:p>"), "&amp;<b>")
	expect_text(t, .Docx, docx("<!-- <w:t>no</w:t> --><?pi ?><w:p><w:t>yes</w:t></w:p>"), "yes")
	for bad in ([?]string {
		"<w:t>&#xD800;</w:t>",
		"<w:t>&#1114112;</w:t>",
		"<w:t>&#0;</w:t>",
		"<w:t>&#12</w:t>",
		"<!DOCTYPE d><w:t>x</w:t>",
		"<w:t>x",
		"<w:t>x</w:t></w:t>",
		"<w:t>x</w:t",
		"<w:t>\xff</w:t>",
		"<w:t>\x01</w:t>",
	}) {
		expect_failure(t, .Docx, docx(bad), .Malformed)
	}
}

@(test)
zip_refuses_damage :: proc(t: ^testing.T) {
	part := "<w:document><w:t>hello</w:t></w:document>"
	name := "word/document.xml"
	good := archive({{name = name, data = part}})
	expect_text(t, .Docx, good, "hello")

	changed := archive({{name = name, data = part}})
	at := strings.index(string(changed), "hello")
	testing.expect(t, at > 0)
	changed[at] = 'j'
	expect_failure(t, .Docx, changed, .Malformed)

	expect_failure(t, .Docx, archive({{name = name, data = part, local_name = "word/documenX.xml"}}), .Malformed)
	expect_failure(t, .Docx, archive({{name = name, data = part}, {name = name, data = part}}), .Malformed)

	short := archive({{name = name, data = part}})
	short[len(short) - 10] -= 1 // declared directory size
	expect_failure(t, .Docx, short, .Malformed)

	trailing := make([]u8, len(good) + 1, context.temp_allocator)
	copy(trailing, good)
	expect_failure(t, .Docx, trailing, .Malformed)

	expect_failure(t, .Docx, archive({{name = name, data = part, flags = 1}}), .Encrypted)
	expect_failure(t, .Docx, archive({{name = name, data = part, method = 12}}), .Unsupported)
	expect_failure(t, .Docx, archive({{name = "word/other.xml", data = part}}), .Malformed)

	many := archive({{name = name, data = part}})
	for field in ([?]int{14, 12}) {
		many[len(many) - field] = u8(10_001 & 0xff)
		many[len(many) - field + 1] = u8(10_001 >> 8)
	}
	expect_failure(t, .Docx, many, .Limit)
}

@(test)
zip_total_limit :: proc(t: ^testing.T) {
	input := archive({
		{name = "ppt/slides/slide1.xml", data = slide("a"), declared = 16_000_001},
		{name = "ppt/slides/slide2.xml", data = slide("b"), declared = 16_000_001},
	})
	r := run(.Pptx, input)
	testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)
	testing.expect_value(t, r.work, u64(2 * len(input)))
}

@(test)
work_is_exact :: proc(t: ^testing.T) {
	part := "<w:document><w:p><w:t>priced</w:t></w:p></w:document>"
	input := archive({{name = "word/document.xml", data = part}})
	// Two passes over the file, then stored bytes plus five passes over the part.
	price := u64(2 * len(input) + 6 * len(part))
	r := run(.Docx, input, 64, price)
	testing.expect_value(t, r.res.failure, anydoc.Failure.None)
	testing.expect_value(t, r.text, "priced")
	testing.expect_value(t, r.work, price)
	r = run(.Docx, input, 64, price - 1)
	testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)
	testing.expect_value(t, r.res.length, 0)
}

@(test)
shared_strings_are_charged :: proc(t: ^testing.T) {
	padding := strings.repeat(" ", 100_000, context.temp_allocator)
	cells := strings.repeat(`<c t="s"><v>0</v></c>`, 2_000, context.temp_allocator)
	input := book(join("<row>", cells, "</row>"), join("<sst><si>", padding, "</si></sst>"))
	r := run(.Excel, input, 4096, 100_000_000)
	testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)
	testing.expect_value(t, r.res.length, 0)
}

// Every cap from 0 to the full length gives the longest prefix of whole characters.
check_caps :: proc(t: ^testing.T, format: anydoc.Format, input: []u8, full: string, loc := #caller_location) {
	for cap in 0 ..= len(full) {
		end := cap
		for end > 0 && end < len(full) && full[end] & 0xc0 == 0x80 {end -= 1}
		r := run(format, input, cap)
		testing.expectf(t, r.res.failure == .None, "cap %d: %v", cap, r.res.failure, loc = loc)
		testing.expectf(t, r.text == full[:end], "cap %d: %q want %q", cap, r.text, full[:end], loc = loc)
		testing.expectf(t, r.res.truncated == (cap < len(full)), "cap %d: truncated %v", cap, r.res.truncated, loc = loc)
	}
}

trailing_slides :: proc() -> []u8 {
	return archive({
		{name = "ppt/slides/slide1.xml", data = slide("ab        ")},
		{name = "ppt/slides/slide2.xml", data = slide("c")},
	})
}

trailing_cells :: proc() -> []u8 {
	return book(`<row><c><v>a        </v></c><c><v>b</v></c></row>`)
}

@(test)
truncation :: proc(t: ^testing.T) {
	check_caps(t, .Docx, docx("<w:p><w:t>héllo</w:t></w:p><w:p><w:t>東京 x</w:t></w:p>"), "héllo\n東京 x")
	check_caps(t, .Pptx, trailing_slides(), "ab\n\nc")
	check_caps(t, .Excel, trailing_cells(), "a\tb")
	check_caps(t, .Ppt, trailing_ppt(), "ab\nc")
	check_caps(t, .Doc, trailing_doc(), "ab")
}

@(test)
trailing_space_reopens :: proc(t: ^testing.T) {
	Case :: struct {
		format: anydoc.Format,
		input:  []u8,
		cap:    int,
		want:   string,
	}
	cases := [?]Case {
		{.Pptx, trailing_slides(), 5, "ab\n\nc"},
		{.Excel, trailing_cells(), 3, "a\tb"},
		{.Ppt, trailing_ppt(), 4, "ab\nc"},
		{.Doc, trailing_doc(), 2, "ab"},
	}
	for c in cases {
		r := run(c.format, c.input, c.cap)
		testing.expect_value(t, r.res.failure, anydoc.Failure.None)
		testing.expect_value(t, r.text, c.want)
		testing.expect(t, !r.res.truncated)
	}
}

Failing :: struct {
	backing:       mem.Allocator,
	seen, fail_at: int,
	injected:      bool,
}

failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Failing)(data) // lifetime: the loop body of allocation_failures
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen == f.fail_at {
			f.injected = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_ptr, old_size, loc)
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	Case :: struct {
		format: anydoc.Format,
		input:  []u8,
		want:   string,
	}
	docx_bytes := #load("synthetic-structured.docx")
	xlsx_bytes := #load("synthetic-shared-strings.xlsx")
	cases := [?]Case {
		{.Docx, docx_bytes, "Blue lantern\nAcross the pond"},
		{.Excel, xlsx_bytes, "Maple\tOrchid"},
		{.Doc, small_table_doc(), "mini"},
		{.Ppt, trailing_ppt(), "ab\nc"},
	}
	for c, n in cases {
		out: [128]u8
		finished := false
		for k in 1 ..= 64 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			failing := Failing {
				backing = mem.tracking_allocator(&track),
				fail_at = k,
			}
			allocator := runtime.Allocator {
				procedure = failing_proc,
				data      = &failing,
			}
			budget: anydoc.Budget
			res := convert(c.format, c.input, out[:], &budget, anydoc.DEFAULT_LIMITS, allocator)
			if failing.injected {
				testing.expectf(t, res.failure == .Allocation && res.length == 0, "case %d allocation %d: %v", n, k, res.failure)
			} else {
				testing.expectf(t, res.failure == .None && string(out[:res.length]) == c.want, "case %d: %v %q", n, res.failure, string(out[:res.length]))
			}
			testing.expectf(t, len(track.allocation_map) == 0, "case %d allocation %d leaked", n, k)
			testing.expectf(t, len(track.bad_free_array) == 0, "case %d allocation %d freed badly", n, k)
			mem.tracking_allocator_destroy(&track)
			if !failing.injected {
				testing.expectf(t, k > 1, "case %d never allocated", n)
				finished = true
				break
			}
		}
		testing.expectf(t, finished, "case %d did not finish", n)
	}
}

// Ignored text is still XML, before and after the output is full. `charged` is what had
// been written when the item failed.
@(test)
ignored_text_is_checked :: proc(t: ^testing.T) {
	Case :: struct {
		format:  anydoc.Format,
		input:   []u8,
		charged: int,
	}
	TEXT :: "<w:p><w:r><w:t>abc</w:t></w:r></w:p>"
	FIELD :: "<w:r><w:instrText>&#0;</w:instrText></w:r>"
	SKIPPED :: "<mc:Fallback><![CDATA[\x01]]></mc:Fallback>"
	CELL :: `<c><v>abc</v></c>`
	FORMULA :: `<c><f>&#xD800;</f><v>1</v></c>`
	cases := [?]Case {
		{.Docx, docx(FIELD + TEXT), 0},
		{.Docx, docx(TEXT + FIELD), 1},
		{.Docx, docx(SKIPPED + TEXT), 0},
		{.Docx, docx(TEXT + SKIPPED), 1},
		{.Excel, book("<row>" + FORMULA + CELL + "</row>"), 0},
		{.Excel, book("<row>" + CELL + FORMULA + "</row>"), 1},
		{.Excel, book("<row>" + CELL + "<c><v>1</v><f>&#0;</f></c></row>"), 1},
		{.Excel, book("<row>" + CELL + "</row>&#0;"), 1},
		{.Excel, book(`<row><c t="inlineStr"><is><rPh><t>&#0;</t></rPh><t>x</t></is></c></row>`), 0},
	}
	for c, i in cases {
		r := run(c.format, c.input, 1)
		testing.expectf(t, r.res.failure == .Malformed, "case %d: %v", i, r.res.failure)
		testing.expect_value(t, r.res.length, 0)
		testing.expectf(t, r.res.charged == c.charged, "case %d charged %d", i, r.res.charged)
	}
	// A reference inside CDATA is literal text.
	expect_text(t, .Docx, docx("<mc:Fallback><![CDATA[&#0;]]></mc:Fallback>" + TEXT), "abc")
	expect_text(t, .Excel, book("<row><c><f><![CDATA[&#0;]]></f><v>1</v></c></row>"), "1")
}

// The tabs of a sparse row are priced: stored sheet bytes and five passes over them, two
// over the file, then one unit per tab up to the first that does not fit.
@(test)
sparse_columns_are_priced :: proc(t: ^testing.T) {
	Case :: struct {
		rows:      string,
		cap, gap:  int,
		want:      string,
		truncated: bool,
	}
	wide := strings.repeat("\t", 16_383, context.temp_allocator)
	last := `<row><c r="XFD1"><v>x</v></c></row>`
	cases := [?]Case {
		{last, 16_384, 16_383, join(wide, "x"), false},
		{last, 16_383, 16_383, wide, true},
		{last, 10, 11, wide[:10], true},
		{last, 0, 1, "", true},
		{`<row><c r="A1"><v>a</v></c><c r="B1"><v>b</v></c></row>`, 16, 1, "a\tb", false},
		{`<row><c r="J1"/><c r="XFD1"/></row>`, 4, 5, "\t\t\t\t", true},
	}
	for c, i in cases {
		data := sheet(c.rows)
		input := archive({{name = "xl/worksheets/sheet1.xml", data = data}})
		price := u64(2 * len(input) + 6 * len(data) + c.gap)
		r := run(.Excel, input, c.cap, price)
		testing.expectf(t, r.res.failure == .None, "case %d: %v", i, r.res.failure)
		testing.expectf(t, r.text == c.want, "case %d: %d bytes", i, len(r.text))
		testing.expect_value(t, r.res.truncated, c.truncated)
		testing.expectf(t, r.work == price, "case %d: work %d of %d", i, r.work, price)
		short := run(.Excel, input, c.cap, price - 1)
		testing.expectf(t, short.res.failure == .Limit, "case %d short: %v", i, short.res.failure)
		testing.expect_value(t, short.res.length, 0)
	}

	// A refused gap debits and writes nothing.
	data := sheet(last)
	input := archive({{name = "xl/worksheets/sheet1.xml", data = data}})
	base := u64(2 * len(input) + 6 * len(data))
	refused := run(.Excel, input, 16_384, base + 16_382)
	testing.expect_value(t, refused.work, base)
	testing.expect_value(t, refused.res.charged, 0)

	// Validation continues after the loss: a later bad index still fails the item.
	for cap in ([2]int{0, 4}) {
		bad := sheet(`<row><c r="J1"/><c r="K1" t="s"><v>9</v></c></row>`)
		zip := archive({{name = "xl/worksheets/sheet1.xml", data = bad}})
		r := run(.Excel, zip, cap)
		testing.expect_value(t, r.res.failure, anydoc.Failure.Malformed)
		testing.expect_value(t, r.res.length, 0)
		testing.expect_value(t, r.res.charged, cap)
		testing.expect_value(t, r.work, u64(2 * len(zip) + 6 * len(bad) + min(9, cap + 1)))
	}
}

@(test)
shared_strings_render_once :: proc(t: ^testing.T) {
	padding := strings.repeat(" ", 100_000, context.temp_allocator)
	part := transmute([]u8)join("<sst><si>", padding, "</si></sst>")
	data := transmute([]u8)sheet(join("<row>", strings.repeat(`<c t="s"><v>0</v></c>`, 2_000, context.temp_allocator), "</row>"))
	table, tf := shared_table(part, context.allocator)
	defer delete(table)
	testing.expect_value(t, tf, anydoc.Failure.None)
	shared := Shared{part = part, table = table}
	made: bool
	shared.cache, made = cache_make(len(table), len(part), context.allocator)
	defer cache_destroy(&shared.cache, context.allocator)
	testing.expect(t, made)

	out: [4096]u8
	sink := anydoc.Sink{buf = out[:], active = true}
	o := Out{sink = &sink}
	rows: u64
	budget: anydoc.Budget
	f := sheet_text(data, &shared, &o, &rows, &budget, anydoc.DEFAULT_LIMITS)
	testing.expect_value(t, f, anydoc.Failure.None)
	testing.expect_value(t, sink.len, 1_999)
	testing.expect_value(t, string(out[:sink.len]), strings.repeat("\t", 1_999, context.temp_allocator))
	testing.expect_value(t, shared.cache.parses, 1)
	// Every reference pays for its span, and every tab for itself.
	testing.expect_value(t, budget.work, u64(2_000 * 100_000 + 1_999))
}

// The same two sheets with and without a cache, at every output length.
@(test)
cached_strings_match :: proc(t: ^testing.T) {
	Seen :: struct {
		f:             anydoc.Failure,
		text:          string,
		high, parses:  int,
		full, omitted: bool,
		work:          u64,
	}
	render :: proc(t: ^testing.T, cached: bool, cap: int) -> Seen {
		part := transmute([]u8)string(
			"<sst><si><t>  héllo </t></si><si/><si><r><t>a </t></r><rPh><t>ruby</t></rPh><r><t>b  </t></r></si></sst>",
		)
		data := transmute([]u8)sheet(
			`<row><c t="s"><v>0</v></c><c t="s"><v>2</v></c><c t="s"><v>1</v></c><c t="s"><v>0</v></c></row>`,
		)
		table, tf := shared_table(part, context.allocator)
		defer delete(table)
		testing.expect_value(t, tf, anydoc.Failure.None)
		shared := Shared{part = part, table = table}
		defer cache_destroy(&shared.cache, context.allocator)
		if cached {
			made: bool
			shared.cache, made = cache_make(len(table), len(part), context.allocator)
			testing.expect(t, made)
		}
		out := make([]u8, cap, context.temp_allocator)
		sink := anydoc.Sink{buf = out, active = true}
		o := Out{sink = &sink}
		rows: u64
		budget: anydoc.Budget
		seen: Seen
		for _ in 0 ..< 2 {
			seen.f = sheet_text(data, &shared, &o, &rows, &budget, anydoc.DEFAULT_LIMITS)
			testing.expect_value(t, seen.f, anydoc.Failure.None)
		}
		seen.text = string(out[:sink.len])
		seen.high, seen.full, seen.omitted = sink.high, sink.full, sink.omitted
		seen.parses, seen.work = shared.cache.parses, budget.work
		return seen
	}
	FULL :: "héllo\ta b\t\théllo\nhéllo\ta b\t\théllo"
	whole := render(t, true, 64)
	testing.expect_value(t, whole.text, FULL)
	testing.expect_value(t, whole.parses, 3)
	testing.expect_value(t, render(t, false, 64).parses, 8)
	for cap in 0 ..= len(FULL) + 4 {
		a, b := render(t, true, cap), render(t, false, cap)
		a.parses, b.parses = 0, 0
		testing.expectf(t, a == b, "cap %d: %v want %v", cap, a, b)
	}
}

// A value one byte over the cache is scanned once for each reference, never twice. After
// an exact fill a new string is rendered each time and the stored one is still copied.
@(test)
long_strings_render_once :: proc(t: ^testing.T) {
	Case :: struct {
		strings, cells, want: string,
		parses:               int,
	}
	over := strings.repeat("a", CACHE_BYTES + 1, context.temp_allocator)
	exact := over[:CACHE_BYTES]
	zero := `<c t="s"><v>0</v></c>`
	one := `<c t="s"><v>1</v></c>`
	cases := [?]Case {
		{join("<si><t>", over, "</t></si>"), zero, over, 1},
		{join("<si><t>", over, "</t></si>"), join(zero, zero), join(over, "\t", over), 2},
		{join("<si><t>", exact, "</t></si><si><t>b</t></si>"), join(zero, one, one, zero), join(exact, "\tb\tb\t", exact), 3},
	}
	for c, i in cases {
		part := transmute([]u8)join("<sst>", c.strings, "</sst>")
		data := transmute([]u8)sheet(join("<row>", c.cells, "</row>"))
		table, tf := shared_table(part, context.allocator)
		defer delete(table)
		testing.expect_value(t, tf, anydoc.Failure.None)
		shared := Shared{part = part, table = table}
		made: bool
		shared.cache, made = cache_make(len(table), len(part), context.allocator)
		defer cache_destroy(&shared.cache, context.allocator)
		testing.expect(t, made)

		out := make([]u8, 2 * CACHE_BYTES + 16, context.temp_allocator)
		sink := anydoc.Sink{buf = out, active = true}
		o := Out{sink = &sink}
		rows: u64
		budget: anydoc.Budget
		f := sheet_text(data, &shared, &o, &rows, &budget, anydoc.DEFAULT_LIMITS)
		testing.expect_value(t, f, anydoc.Failure.None)
		testing.expectf(t, string(out[:sink.len]) == c.want, "case %d: %d bytes", i, sink.len)
		testing.expectf(t, shared.cache.parses == c.parses, "case %d: %d parses", i, shared.cache.parses)
	}
}
