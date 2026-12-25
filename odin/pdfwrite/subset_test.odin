#+test
package pdfwrite

import "core:strings"
import "core:testing"

@(private = "file")
PAGES_TWO :: "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"

@(test)
test_removed_page_is_not_reachable :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /AcroForm 11 0 R /Outlines 13 0 R /Names << /EmbeddedFiles << /Names [(gone.txt) 8 0 R] >> >> >>",
			"<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 /MediaBox [0 0 10 10] >>",
			// A private entry of the kept page still names the removed one.
			"<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [7 0 R] /PieceInfo << /Ref 5 0 R >> >>",
			stream_object("KEPT-CONTENT"),
			"<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Annots [9 0 R 10 0 R] >>",
			stream_object("REMOVED-CONTENT"),
			"<< /Type /Annot /Subtype /Link /Rect [0 0 1 1] /Dest [5 0 R /Fit] /Marker (kept-link) >>",
			"<< /Type /Filespec /F (REMOVED-ATTACHMENT) >>",
			"<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 1 1] /FS 8 0 R >>",
			"<< /Type /Annot /Subtype /Widget /FT /Tx /T (field) /V (REMOVED-VALUE) /Rect [0 0 1 1] /P 5 0 R >>",
			"<< /Fields [10 0 R] >>",
			"",
			"<< /Type /Outlines /First 14 0 R /Last 14 0 R /Count 1 >>",
			"<< /Title (REMOVED-TITLE) /Parent 13 0 R /Dest [5 0 R /Fit] >>",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect(t, has(data, "KEPT-CONTENT"))
	testing.expect(t, has(data, "(kept-link)"))
	for needle in ([]string{"REMOVED-CONTENT", "REMOVED-ATTACHMENT", "REMOVED-VALUE", "REMOVED-TITLE", "gone.txt", "/Dest ", "/Outlines"}) {
		testing.expect(t, !has(data, needle), needle)
	}
	testing.expect(t, strings.contains(object_text(data, 3), "/PieceInfo << /Ref null >>"))
}

@(test)
test_links_and_names :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Names << /Dests 8 0 R /Templates 9 0 R >> >>",
			PAGES_TWO,
			"<< /Type /Page /Parent 2 0 R /Annots [5 0 R 6 0 R 7 0 R] >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Subtype /Link /A << /S /GoTo /D (kept) >> >>",
			"<< /Subtype /Link /A << /S /URI /URI (http://example.invalid/) >> >>",
			"<< /Subtype /Link /A << /S /GoTo /D (gone) >> /Marker 1 >>",
			"<< /Names [(gone) [4 0 R /Fit] (kept) [3 0 R /Fit]] >>",
			"<< /Names [(hidden) 4 0 R] >>",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect(t, strings.contains(object_text(data, 1), "/Dests << /Names [ (kept) [3 0 R /Fit] ] >>"))
	testing.expect(t, has(data, "/D (kept)"))
	testing.expect(t, has(data, "(http://example.invalid/)"))
	testing.expect(t, has(data, "<< /Subtype /Link /Marker 1 >>"))
	testing.expect(t, !has(data, "(gone)"))
	testing.expect(t, !has(data, "(hidden)"))
	testing.expect(t, .Document_Data in out.warnings)
}

@(test)
test_form_fields :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R 8 0 R] /XFA 11 0 R >> >>",
			PAGES_TWO,
			"<< /Type /Page /Parent 2 0 R /Annots [9 0 R] >>",
			"<< /Type /Page /Parent 2 0 R /Annots [6 0 R 7 0 R 10 0 R] >>",
			"<< /FT /Tx /T (gonefield) /Kids [6 0 R 7 0 R] >>",
			"<< /Subtype /Widget /Parent 5 0 R >>",
			"<< /Subtype /Widget /Parent 5 0 R >>",
			"<< /FT /Tx /T (shared) /Kids [9 0 R 10 0 R] >>",
			"<< /Subtype /Widget /Parent 8 0 R >>",
			"<< /Subtype /Widget /Parent 8 0 R >>",
			stream_object("XFA-DATA"),
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect(t, strings.contains(object_text(data, 1), "/AcroForm << /Fields [4 0 R] >>"))
	testing.expect_value(t, object_text(data, 4), "<< /FT /Tx /T (shared) /Kids [5 0 R] >>")
	testing.expect_value(t, object_text(data, 5), "<< /Subtype /Widget /Parent 4 0 R >>")
	testing.expect(t, !has(data, "(gonefield)"))
	testing.expect(t, !has(data, "XFA"))
}

@(test)
test_outline_promotes_children_and_counts :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>",
			PAGES_TWO,
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Outlines /First 6 0 R /Last 10 0 R /Count 3 >>",
			"<< /Title (A) /Parent 5 0 R /Next 7 0 R /Dest [3 0 R /Fit] >>",
			"<< /Title (B) /Parent 5 0 R /Prev 6 0 R /Next 10 0 R /First 8 0 R /Last 9 0 R /Count 2 /Dest [4 0 R /Fit] >>",
			"<< /Title (C) /Parent 7 0 R /Next 9 0 R /Dest [3 0 R /Fit] >>",
			"<< /Title (D) /Parent 7 0 R /Prev 8 0 R /Dest [4 0 R /Fit] >>",
			"<< /Title (E) /Parent 5 0 R /Prev 7 0 R /First 11 0 R /Last 11 0 R /Count -1 /Dest [3 0 R /Fit] >>",
			"<< /Title (F) /Parent 10 0 R /Dest [3 0 R /Fit] >>",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	data := out.buf[:]
	testing.expect(t, strings.contains(object_text(data, 1), "/Outlines 4 0 R"))
	testing.expect_value(t, object_text(data, 4), "<< /Type /Outlines /First 5 0 R /Last 7 0 R /Count 3 >>")
	testing.expect_value(t, object_text(data, 5), "<< /Title (A) /Dest [3 0 R /Fit] /Parent 4 0 R /Next 6 0 R >>")
	testing.expect_value(t, object_text(data, 6), "<< /Title (C) /Dest [3 0 R /Fit] /Parent 4 0 R /Prev 5 0 R /Next 7 0 R >>")
	testing.expect_value(t, object_text(data, 7), "<< /Title (E) /Dest [3 0 R /Fit] /Parent 4 0 R /Prev 6 0 R /First 8 0 R /Last 8 0 R /Count -1 >>")
	testing.expect_value(t, object_text(data, 8), "<< /Title (F) /Dest [3 0 R /Fit] /Parent 7 0 R >>")
	testing.expect(t, out.warnings == Warnings{})
}

@(test)
test_outline_cycle_warns :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>",
			PAGES_TWO,
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Outlines /First 6 0 R >>",
			"<< /Title (loop) /Next 6 0 R /Dest [3 0 R /Fit] >>",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	testing.expect(t, .Outline in out.warnings)
	testing.expect(t, has(out.buf[:], "(loop)"))
}
