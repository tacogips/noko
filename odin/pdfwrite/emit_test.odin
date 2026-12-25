#+test
package pdfwrite

import "core:strings"
import "core:testing"
import "../pdfinspect"

@(test)
test_merge_order :: proc(t: ^testing.T) {
	s: Session
	defer session_close(&s)
	a, b, c := one_page("one"), one_page("two"), one_page("three")
	testing.expect(t, session_open(&s, {a, b, c}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Merge, picks = every_page(&s)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect_value(t, out.pages, 3)
	testing.expect_value(t, object_text(data, 1), "<< /Type /Catalog /Pages 2 0 R >>")
	testing.expect_value(t, object_text(data, 2), "<< /Type /Pages /Count 3 /Kids [3 0 R 4 0 R 5 0 R] >>")
	testing.expect_value(t, object_text(data, 3), "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /MediaBox [0 0 10 10] >>")
	testing.expect_value(t, object_text(data, 6), "<< /Length 3 >>\nstream\none\nendstream")
	testing.expect_value(t, object_text(data, 7), "<< /Length 3 >>\nstream\ntwo\nendstream")
	testing.expect_value(t, object_text(data, 8), "<< /Length 5 >>\nstream\nthree\nendstream")

	// The same input twice gives two objects.
	twice: Session
	defer session_close(&twice)
	testing.expect(t, session_open(&twice, {a, a}) == nil)
	again, g := emitter_write(&twice.emitter, Plan{mode = .Merge, picks = every_page(&twice)})
	defer output_destroy(&again)
	testing.expect(t, g == nil)
	testing.expect_value(t, object_text(again.buf[:], 5), "<< /Length 3 >>\nstream\none\nendstream")
	testing.expect_value(t, object_text(again.buf[:], 6), "<< /Length 3 >>\nstream\none\nendstream")
}

@(test)
test_xref_offsets_name_their_objects :: proc(t: ^testing.T) {
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {one_page("content")}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	offsets, ok := scan_offsets(out.buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(offsets), out.objects + 1)
	for num in 1 ..< len(offsets) {
		testing.expectf(t, object_text(out.buf[:], num) != "", "object %d", num)
	}
}

@(test)
test_reference_closure :: proc(t: ^testing.T) {
	s: Session
	defer session_close(&s)
	input := build_pdf(
		{
			CATALOG,
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /Foo 99 0 R /Free 4 0 R /Gen 5 7 R /Real 5 0 R >>",
			"",
			"<< /Back 3 0 R >>",
		},
	)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	testing.expect_value(t, object_text(out.buf[:], 3), "<< /Type /Page /Parent 2 0 R /Foo null /Free null /Gen null /Real 4 0 R >>")
	testing.expect_value(t, object_text(out.buf[:], 4), "<< /Back 3 0 R >>")
	testing.expect_value(t, out.objects, 4)
}

@(test)
test_inherited_attributes :: proc(t: ^testing.T) {
	s: Session
	defer session_close(&s)
	input := build_pdf(
		{
			CATALOG,
			"<< /Type /Pages /Kids [3 0 R] /Count 3 /MediaBox [0 0 100 100] /Rotate 90 /Resources << /ProcSet [/PDF] >> >>",
			"<< /Type /Pages /Parent 2 0 R /Kids [4 0 R 5 0 R 6 0 R] /Count 3 /CropBox [1 1 2 2] >>",
			"<< /Type /Page /Parent 3 0 R >>",
			"<< /Type /Page /Parent 3 0 R /CropBox [5 5 6 6] >>",
			"<< /Type /Page /Parent 3 0 R >>",
		},
	)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect_value(t, object_text(data, 3), "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /CropBox [1 1 2 2] /Resources 6 0 R /Rotate 90 >>")
	testing.expect_value(t, object_text(data, 4), "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /CropBox [5 5 6 6] /Resources 6 0 R /Rotate 90 >>")
	// One shared object, not three copies.
	testing.expect_value(t, object_text(data, 6), "<< /ProcSet [/PDF] >>")
	testing.expect_value(t, out.objects, 6)
}

@(test)
test_full_mode_keeps_catalog :: proc(t: ^testing.T) {
	s: Session
	defer session_close(&s)
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /AcroForm << /Fields [] >> /StructTreeRoot 6 0 R /PageLabels << /Nums [0 << /S /D >>] >> >>",
			"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Outlines >>",
			"<< /Type /StructTreeRoot >>",
		},
	)
	testing.expect(t, session_open(&s, {input}) == nil)
	{
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = picks_of(1, 0), reordered = true})
		defer output_destroy(&out)
		testing.expect(t, f == nil)
		catalog := object_text(out.buf[:], 1)
		for needle in ([]string{"/Outlines ", "/AcroForm ", "/StructTreeRoot "}) {
			testing.expect(t, strings.contains(catalog, needle), needle)
		}
		testing.expect(t, !strings.contains(catalog, "/PageLabels"))
		testing.expect(t, out.warnings == Warnings{.Page_Labels})
	}
	{
		picks := picks_of(0, 1)
		picks[0].delta = 90
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = picks})
		defer output_destroy(&out)
		testing.expect(t, f == nil)
		testing.expect(t, strings.contains(object_text(out.buf[:], 1), "/PageLabels"))
		testing.expect_value(t, object_text(out.buf[:], 3), "<< /Type /Page /Parent 2 0 R /Rotate 90 >>")
		testing.expect_value(t, object_text(out.buf[:], 4), "<< /Type /Page /Parent 2 0 R >>")
		testing.expect(t, out.warnings == Warnings{})
	}
}

@(test)
test_metadata :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Metadata 5 0 R >>",
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Author (keep) /Title (old) >>",
			stream_object("XMP-MARKER", "/Type /Metadata "),
		},
		{root = "/Root 1 0 R", extra = "/Info 4 0 R"},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	{
		info: Info_Edit
		info.set[.Title] = "日本語"
		info.set[.Subject] = `(\)`
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s), info = info})
		defer output_destroy(&out)
		testing.expect(t, f == nil)
		// Catalog, pages, page, the metadata stream, then Info.
		testing.expect_value(t, object_text(out.buf[:], 5), `<< /Author (keep) /Title <FEFF65E5672C8A9E> /Subject (\(\\\)) >>`)
		testing.expect(t, has(out.buf[:], "/Info 5 0 R"))
		testing.expect(t, !has(out.buf[:], "(old)"))
	}
	{
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s), info = {clear = true}})
		defer output_destroy(&out)
		testing.expect(t, f == nil)
		testing.expect(t, !has(out.buf[:], "/Info"))
		testing.expect(t, !has(out.buf[:], "/Metadata"))
		testing.expect(t, !has(out.buf[:], "XMP-MARKER"))
		testing.expect(t, !has(out.buf[:], "(keep)"))
	}
}

@(test)
test_optimize :: proc(t: ^testing.T) {
	long := strings.repeat("a", 1000, context.temp_allocator)
	input := build_pdf(
		{
			CATALOG,
			"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /Contents [4 0 R 5 0 R] >>",
			stream_object(long),
			stream_object("0123456789"),
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s), compress = true})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	packed := object_text(out.buf[:], 4)
	testing.expect(t, strings.has_prefix(packed, "<< /Filter /FlateDecode /Length "))
	start := strings.index(packed, "stream\n") + 7
	end := strings.last_index(packed, "\nendstream")
	testing.expect(t, start >= 7 && end > start)
	if start >= 7 && end > start {
		plain, status := pdfinspect.inflate_zlib(transmute([]u8)packed[start:end], 4096, context.allocator)
		defer delete(plain)
		testing.expect_value(t, status, pdfinspect.Inflate_Status.Ok)
		testing.expect_value(t, string(plain), long)
	}
	testing.expect_value(t, object_text(out.buf[:], 5), "<< /Length 10 >>\nstream\n0123456789\nendstream")
}

@(test)
test_limits :: proc(t: ^testing.T) {
	input := one_page("x")
	// Entries 0 to 4 take five slots.
	for over in 0 ..< 2 {
		s: Session
		defer session_close(&s)
		s.budget.slots = MAX_SLOTS - 5 + u64(over)
		f := session_open(&s, {input})
		if over == 0 {
			testing.expect(t, f == nil)
		} else {
			expect_fault(t, f, .Limit, "objects")
		}
	}

	needed: u64
	size: u64
	{
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		needed = s.budget.nodes
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
		defer output_destroy(&out)
		testing.expect(t, f == nil)
		size = u64(len(out.buf))
	}
	for over in 0 ..< 2 {
		s: Session
		defer session_close(&s)
		s.budget.nodes = MAX_NODES - needed + u64(over)
		f := session_open(&s, {input})
		if over == 0 {
			testing.expect(t, f == nil)
		} else {
			expect_fault(t, f, .Limit, "nodes")
		}
	}
	for over in 0 ..< 2 {
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		s.budget.part_cap = size - u64(over)
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
		defer output_destroy(&out)
		if over == 0 {
			testing.expect(t, f == nil)
		} else {
			expect_fault(t, f, .Limit, "output")
		}
		s.budget.part_cap = 0
		s.budget.written = MAX_TOTAL_BYTES - size + u64(over)
		total, g := emitter_write(&s.emitter, Plan{mode = .Full, picks = every_page(&s)})
		defer output_destroy(&total)
		if over == 0 {
			testing.expect(t, g == nil)
		} else {
			expect_fault(t, g, .Limit, "total-output")
		}
	}

	declared := build_pdf({CATALOG, "<< /Type /Pages /Kids [3 0 R] /Count 10001 >>", "<< /Type /Page /Parent 2 0 R >>"})
	s: Session
	defer session_close(&s)
	expect_fault(t, session_open(&s, {declared}), .Limit, "pages")
}
