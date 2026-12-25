#+test
package pdfwrite

import "core:compress/deflate"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
deflated :: proc(data: []u8) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.temp_allocator
	_ = deflate.compress_zlib(&out, data, allocator = context.temp_allocator)
	return out[:]
}

// One xref stream entry with /W [1 4 2].
@(private = "file")
entry :: proc(out: ^[dynamic]u8, kind: u8, second, third: int) {
	append(out, kind, u8(second >> 24), u8(second >> 16), u8(second >> 8), u8(second), u8(third >> 8), u8(third))
}

// PNG "up" rows of seven columns, the form /Predictor 12 writes.
@(private = "file")
up_predicted :: proc(data: []u8) -> []u8 {
	out: [dynamic]u8
	out.allocator = context.temp_allocator
	for row := 0; row < len(data); row += 7 {
		append(&out, u8(2))
		for i in 0 ..< 7 {
			above := data[row - 7 + i] if row > 0 else 0
			append(&out, data[row + i] - above)
		}
	}
	return out[:]
}

// A file of objects 1 to 3 in an object stream with the given header, indexed by
// a predicted and compressed xref stream. Returns that stream's offset.
@(private = "file")
object_stream_file :: proc(b: ^strings.Builder, header, members: string, count: int) -> int {
	strings.write_string(b, "%PDF-1.5\n")
	body := deflated(transmute([]u8)fmt.tprintf("%s%s", header, members))
	objstm := strings.builder_len(b^)
	fmt.sbprintf(b, "4 0 obj\n<< /Type /ObjStm /N %d /First %d /Filter /FlateDecode /Length %d >>\nstream\n", count, len(header), len(body))
	strings.write_bytes(b, body)
	strings.write_string(b, "\nendstream\nendobj\n")
	content := strings.builder_len(b^)
	fmt.sbprintf(b, "5 0 obj\n%s\nendobj\n", stream_object("BASE-CONTENT"))
	xref := strings.builder_len(b^)
	table: [dynamic]u8
	table.allocator = context.temp_allocator
	entry(&table, 0, 0, 65535)
	entry(&table, 2, 4, 0)
	entry(&table, 2, 4, 1)
	entry(&table, 2, 4, 2)
	entry(&table, 1, objstm, 0)
	entry(&table, 1, content, 0)
	entry(&table, 1, xref, 0)
	packed := deflated(up_predicted(table[:]))
	fmt.sbprintf(b, "6 0 obj\n<< /Type /XRef /Size 7 /W [1 4 2] /Root 1 0 R /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 7 >> /Length %d >>\nstream\n", len(packed))
	strings.write_bytes(b, packed)
	strings.write_string(b, "\nendstream\nendobj\n")
	return xref
}

@(private = "file")
MEMBER_CATALOG :: "<< /Type /Catalog /Pages 2 0 R >>"
@(private = "file")
MEMBER_PAGES :: "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
@(private = "file")
MEMBER_PAGE :: "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>"

// A file whose catalog, pages and page sit in an object stream.
@(private = "file")
compressed_file :: proc(b: ^strings.Builder) -> int {
	header := fmt.tprintf("1 0 2 %d 3 %d ", len(MEMBER_CATALOG) + 1, len(MEMBER_CATALOG) + len(MEMBER_PAGES) + 2)
	members := fmt.tprintf("%s %s %s", MEMBER_CATALOG, MEMBER_PAGES, MEMBER_PAGE)
	return object_stream_file(b, header, members, 3)
}

@(private = "file")
rewritten :: proc(t: ^testing.T, input: []u8, loc := #caller_location) -> (Output, Session_Result) {
	s: Session
	defer session_close(&s)
	if f := session_open(&s, {input}); f != nil {
		testing.expectf(t, false, "open: %v", f, loc = loc)
		return {}, {}
	}
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
	testing.expect(t, f == nil, loc = loc)
	return out, {pages = source_pages(&s.sources[0])}
}

@(private = "file")
Session_Result :: struct {
	pages: int,
}

@(test)
test_xref_stream_and_object_stream :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	first := compressed_file(&b)
	fmt.sbprintf(&b, "startxref\n%d\n%%%%EOF\n", first)
	{
		out, got := rewritten(t, b.buf[:])
		defer output_destroy(&out)
		testing.expect_value(t, got.pages, 1)
		testing.expect(t, has(out.buf[:], "BASE-CONTENT"))
		testing.expect_value(t, object_text(out.buf[:], 3), "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>")
	}

	// A later revision replaces the content; the newest entry wins.
	newer := strings.builder_len(b)
	fmt.sbprintf(&b, "5 0 obj\n%s\nendobj\n", stream_object("NEWER-CONTENT"))
	table := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n5 1\n%010d 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", newer, first, table)
	out, _ := rewritten(t, b.buf[:])
	defer output_destroy(&out)
	testing.expect(t, has(out.buf[:], "NEWER-CONTENT"))
	testing.expect(t, !has(out.buf[:], "BASE-CONTENT"))
}

// A newer in-use entry at offset 0 is damage in both encodings; it must not
// fall through to the older object.
@(test)
test_zero_offset_in_use_is_refused :: proc(t: ^testing.T) {
	refused :: proc(t: ^testing.T, input: []u8, loc := #caller_location) {
		s: Session
		defer session_close(&s)
		f := session_open(&s, {input})
		testing.expect_value(t, status_of(f), Status.Damaged, loc = loc)
		testing.expect_value(t, code_of(f), "xref-offset", loc = loc)
	}
	b := strings.builder_make(context.temp_allocator)
	first := compressed_file(&b)
	fmt.sbprintf(&b, "startxref\n%d\n%%%%EOF\n", first)
	base := strings.clone(strings.to_string(b), context.temp_allocator)

	// A classic table replaces object 5.
	table := len(base)
	refused(t, transmute([]u8)fmt.tprintf("%sxref\n5 1\n0000000000 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", base, first, table))

	// The same with an xref stream, object 7.
	row: [dynamic]u8
	row.allocator = context.temp_allocator
	entry(&row, 1, 0, 0)
	s := strings.builder_make(context.temp_allocator)
	strings.write_string(&s, base)
	stream := strings.builder_len(s)
	fmt.sbprintf(&s, "7 0 obj\n<< /Type /XRef /Size 8 /Index [5 1] /W [1 4 2] /Root 1 0 R /Prev %d /Length %d >>\nstream\n", first, len(row))
	strings.write_bytes(&s, row[:])
	fmt.sbprintf(&s, "\nendstream\nendobj\nstartxref\n%d\n%%%%EOF\n", stream)
	refused(t, s.buf[:])

	// An older zero entry that a newer revision replaces is never read.
	old := strings.builder_make(context.temp_allocator)
	strings.write_string(&old, "%PDF-1.7\n")
	bodies := []string{CATALOG, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>"}
	offsets: [3]int
	for body, i in bodies {
		offsets[i] = strings.builder_len(old)
		fmt.sbprintf(&old, "%d 0 obj\n%s\nendobj\n", i + 1, body)
	}
	xref := strings.builder_len(old)
	fmt.sbprintf(&old, "xref\n0 5\n0000000000 65535 f \n%010d 00000 n \n%010d 00000 n \n%010d 00000 n \n0000000000 00000 n \n", offsets[0], offsets[1], offsets[2])
	fmt.sbprintf(&old, "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", xref)
	refused(t, transmute([]u8)strings.clone(strings.to_string(old), context.temp_allocator))
	body := strings.builder_len(old)
	fmt.sbprintf(&old, "4 0 obj\n%s\nendobj\n", stream_object("VALID-CONTENT"))
	newer := strings.builder_len(old)
	fmt.sbprintf(&old, "xref\n4 1\n%010d 00000 n \ntrailer\n<< /Size 5 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n", body, xref, newer)
	out, got := rewritten(t, old.buf[:])
	defer output_destroy(&out)
	testing.expect_value(t, got.pages, 1)
	testing.expect(t, has(out.buf[:], "VALID-CONTENT"))
}

@(test)
test_hybrid_file :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "%PDF-1.5\n")
	bodies := []string{CATALOG, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R >>"}
	offsets: [3]int
	for body, i in bodies {
		offsets[i] = strings.builder_len(b)
		fmt.sbprintf(&b, "%d 0 obj\n%s\nendobj\n", i + 1, body)
	}
	// Object 3 is free in the table and supplied by /XRefStm.
	row: [dynamic]u8
	row.allocator = context.temp_allocator
	entry(&row, 1, offsets[2], 0)
	stream := strings.builder_len(b)
	fmt.sbprintf(&b, "4 0 obj\n<< /Type /XRef /Size 5 /Index [3 1] /W [1 4 2] /Length %d >>\nstream\n", len(row))
	strings.write_bytes(&b, row[:])
	strings.write_string(&b, "\nendstream\nendobj\n")
	table := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n0 5\n0000000000 65535 f \n%010d 00000 n \n%010d 00000 n \n0000000000 00000 f \n%010d 00000 n \n", offsets[0], offsets[1], stream)
	fmt.sbprintf(&b, "trailer\n<< /Size 5 /Root 1 0 R /XRefStm %d >>\nstartxref\n%d\n%%%%EOF\n", stream, table)
	out, got := rewritten(t, b.buf[:])
	defer output_destroy(&out)
	testing.expect_value(t, got.pages, 1)
	testing.expect_value(t, object_text(out.buf[:], 3), "<< /Type /Page /Parent 2 0 R >>")
}

// `levels` tree nodes above one page.
@(private = "file")
deep_file :: proc(levels: int) -> []u8 {
	objects: [dynamic]string
	objects.allocator = context.temp_allocator
	append(&objects, CATALOG)
	for k in 0 ..< levels {
		append(&objects, fmt.tprintf("<< /Type /Pages /Kids [%d 0 R] /Count 1 >>", k + 3))
	}
	append(&objects, "<< /Type /Page >>")
	return build_pdf(objects[:])
}

@(test)
test_damaged_table :: proc(t: ^testing.T) {
	PAGES :: "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
	PAGE :: "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>"
	good := []string{CATALOG, PAGES, PAGE, stream_object("abc")}
	Case :: struct {
		input:  []u8,
		status: Status,
		code:   string,
	}
	cases := []Case {
		{build_pdf(good, {root = "/Root 1 0 R", skew = 3}), .Damaged, "object-header"},
		{build_pdf({CATALOG, PAGES, PAGE, "<< /Length 2 >>\nstream\nabc\nendstream"}), .Damaged, "stream-length"},
		{build_pdf(good, {root = "/Root 1 0 R", self_prev = true}), .Damaged, "xref-loop"},
		{build_pdf({CATALOG, PAGES, PAGE, "<< /Length 4 0 R >>\nstream\nabc\nendstream"}), .Damaged, "object-loop"},
		{build_pdf({CATALOG, "<< /Type /Pages /Kids [2 0 R] /Count 1 >>"}), .Damaged, "page-tree"},
		{deep_file(65), .Damaged, "page-tree"},
		{build_pdf(good, {root = ""}), .Damaged, "catalog"},
		{transmute([]u8)string("not a PDF at all"), .Damaged, "header"},
	}
	for c, i in cases {
		s: Session
		defer session_close(&s)
		f := session_open(&s, {c.input})
		if f == nil {
			out, g := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
			output_destroy(&out)
			f = g
		}
		testing.expectf(t, status_of(f) == c.status && code_of(f) == c.code, "case %d: %v", i, f)
	}
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {deep_file(64)}) == nil)
}

@(test)
test_object_stream_members_are_confined :: proc(t: ^testing.T) {
	second := len(MEMBER_CATALOG) + 1
	third := second + len(MEMBER_PAGES) + 1
	noted := "<< /Type /Page /Parent 2 0 R /Note (abcdef) >>"
	plain := fmt.tprintf("%s %s %s", MEMBER_CATALOG, MEMBER_PAGES, MEMBER_PAGE)
	text := fmt.tprintf("%s %s %s", MEMBER_CATALOG, MEMBER_PAGES, noted)
	padded := fmt.tprintf("%s %s %s %% comment\n null", MEMBER_CATALOG, MEMBER_PAGES, MEMBER_PAGE)
	two_values := fmt.tprintf("%s %s %s 7", MEMBER_CATALOG, MEMBER_PAGES, MEMBER_PAGE)
	Case :: struct {
		header, members: string,
		count:           int,
		opens:           bool,
	}
	cases := []Case{
		// Repeated, decreasing and past-the-end offsets.
		{fmt.tprintf("1 0 2 0 3 %d ", third), plain, 3, false},
		{fmt.tprintf("1 0 2 %d 3 1 ", second), plain, 3, false},
		{fmt.tprintf("1 0 2 %d 3 %d ", second, len(plain)), plain, 3, false},
		// An entry nothing uses still ends the page inside its string.
		{fmt.tprintf("1 0 2 %d 3 %d 9 %d ", second, third, third + strings.index(noted, "cde")), text, 4, false},
		// Two values in one span.
		{fmt.tprintf("1 0 2 %d 3 %d ", second, third), two_values, 3, false},
		// A sparse stream: an unused member after the page, comment as padding.
		{fmt.tprintf("1 0 2 %d 3 %d 9 %d ", second, third, len(padded) - 4), padded, 4, true},
	}
	for c, i in cases {
		b := strings.builder_make(context.temp_allocator)
		first := object_stream_file(&b, c.header, c.members, c.count)
		fmt.sbprintf(&b, "startxref\n%d\n%%%%EOF\n", first)
		s: Session
		defer session_close(&s)
		f := session_open(&s, {b.buf[:]})
		testing.expectf(t, (f == nil) == c.opens, "case %d: %v", i, f)
		if !c.opens {
			testing.expect_value(t, status_of(f), Status.Damaged)
		}
	}
}
