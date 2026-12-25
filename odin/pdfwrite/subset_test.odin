#+test
package pdfwrite

import "core:strings"
import "core:fmt"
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

@(test)
test_outline_root_cannot_alias_pages :: proc(t: ^testing.T) {
 for root in ([?]string{"4 0 R", "3 0 R", "2 0 R", "8 0 R"}) {
  catalog := fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root)
  input := build_pdf({catalog,
   "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /First 7 0 R >>",
   "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /First 7 0 R /PieceInfo << /Self 3 0 R /Other 4 0 R >> >>",
   "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /First 7 0 R >>",
   stream_object("PAGE-ONE"), stream_object("PAGE-TWO"),
   "<< /Title (leaf) >>", "4 0 R"})
  s: Session
  if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
  for pick in 0 ..< 2 {
   out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(u32(pick))})
   testing.expect(t, f == nil)
   testing.expect(t, .Outline in out.warnings)
   data := out.buf[:]
   _, ok := scan_offsets(data)
   testing.expect(t, ok)
   testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines"))
   testing.expect(t, strings.contains(object_text(data, 2), "/Kids [3 0 R]"))
   testing.expect_value(t, has(data, "PAGE-ONE"), pick == 0)
   testing.expect_value(t, has(data, "PAGE-TWO"), pick == 1)
   if pick == 0 {
    testing.expect(t, strings.contains(object_text(data, 3), "/Self 3 0 R"))
    testing.expect(t, strings.contains(object_text(data, 3), "/Other null"))
   }
   output_destroy(&out)
  }
  session_close(&s)
 }
}

@(test)
test_direct_outline_root_survives :: proc(t: ^testing.T) {
 input := build_pdf({
  "<< /Type /Catalog /Pages 2 0 R /Outlines << /First 5 0 R >> >>",
  PAGES_TWO,
  "<< /Type /Page /Parent 2 0 R >>",
  "<< /Type /Page /Parent 2 0 R >>",
  "<< /Title (direct-root-leaf) >>",
 })
 s: Session
 defer session_close(&s)
 if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); return}
 out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
 defer output_destroy(&out)
 testing.expect(t, f == nil)
 testing.expect(t, .Outline not_in out.warnings)
 testing.expect(t, has(out.buf[:], "(direct-root-leaf)"))
 testing.expect(t, strings.contains(object_text(out.buf[:], 1), "/Outlines"))
}

@(test)
test_outline_rejects_widget_ownership :: proc(t: ^testing.T) {
 for mode in 0 ..< 4 {
  form := ""
  if mode == 0 {form = "/AcroForm << /Fields [8 0 R] >>"}
  outline := "8 0 R"
  if mode == 2 {outline = "9 0 R"}
  annots := "/Annots [8 0 R]"
  if mode == 3 {annots = ""}
  input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s %s >>", outline, form), PAGES_TWO,
   "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
   fmt.tprintf("<< /Type /Page /Parent 2 0 R /Contents 6 0 R %s >>", annots),
   stream_object("KEPT"), stream_object("OTHER"), "<< /Title (leaf) >>",
   "<< /Subtype /Widget /FT /Tx /P 4 0 R /V (PRIVATE) /First 7 0 R >>",
   "<< /Type /Outlines /First 8 0 R >>"})
  s: Session
  if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
  for pick in 0 ..< 2 {
   out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(u32(pick))})
   testing.expect(t, f == nil)
   _, ok := scan_offsets(out.buf[:]); testing.expect(t, ok)
   if pick == 0 {
    testing.expect(t, .Outline in out.warnings)
    testing.expect(t, !strings.contains(object_text(out.buf[:], 1), "/Outlines"))
    testing.expect(t, !has(out.buf[:], "PRIVATE"))
    if mode == 0 {testing.expect(t, strings.contains(object_text(out.buf[:], 1), "/Fields []"))}
   } else if mode != 3 {
    found := false
    for num in 4 ..< 20 {
     ref := fmt.tprintf("%d 0 R", num)
     if strings.contains(object_text(out.buf[:], num), "/V (PRIVATE)") &&
        strings.contains(object_text(out.buf[:], 3), fmt.tprintf("/Annots [%s]", ref)) {
      found = true
      if mode == 0 {testing.expect(t, strings.contains(object_text(out.buf[:], 1), fmt.tprintf("/Fields [%s]", ref)))}
     }
    }
    testing.expect(t, found)
   }
   output_destroy(&out)
  }
  session_close(&s)
 }
}

@(test)
test_outline_cannot_replace_stream :: proc(t: ^testing.T) {
 for mode in 0 ..< 3 {
  root := "5 0 R"
  extra := ""
  if mode == 1 {extra = "/First 7 0 R "}
  if mode == 2 {root = "8 0 R"}
  input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root), PAGES_TWO,
   "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>", "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
   stream_object("UNIQUE-STREAM", extra), stream_object("EXCLUDED"), "<< /Title (leaf) >>", "<< /First 5 0 R >>"})
  s: Session
  if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
  out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
  testing.expect(t, f == nil)
  _, ok := scan_offsets(out.buf[:]); testing.expect(t, ok)
  testing.expect(t, .Outline in out.warnings)
  testing.expect(t, !strings.contains(object_text(out.buf[:], 1), "/Outlines"))
  testing.expect(t, strings.contains(object_text(out.buf[:], 3), "/Contents 4 0 R"))
  stream := object_text(out.buf[:], 4)
  testing.expect(t, strings.contains(stream, "/Length 13"))
  testing.expect(t, strings.contains(stream, "stream\nUNIQUE-STREAM\nendstream"))
  testing.expect(t, !has(out.buf[:], "EXCLUDED"))
  output_destroy(&out); session_close(&s)
 }
}

@(test)
test_outline_reserves_effective_page_resources :: proc(t: ^testing.T) {
 for inherited in 0 ..< 2 {
  for mode in 0 ..< 3 {
   root := "8 0 R"
   outline := "<< /First 8 0 R >>"
   if mode == 1 {root = "10 0 R"}
   if mode == 2 {root = "10 0 R"; outline = "<< /First 7 0 R >>"}
   parent_resources := ""
   page_resources := "/Resources 8 0 R"
   if inherited == 1 {parent_resources = page_resources; page_resources = ""}
   input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root),
    fmt.tprintf("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 %s >>", parent_resources),
    fmt.tprintf("<< /Type /Page /Parent 2 0 R /Contents 5 0 R %s >>", page_resources),
    "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
    stream_object("/F1 12 Tf KEPT"), stream_object("EXCLUDED"), "<< /Title (valid-leaf) >>",
    "<< /Font << /F1 9 0 R >> >>", "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>", outline})
   s: Session
   if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
   out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
   testing.expect(t, f == nil)
   data := out.buf[:]
   _, ok := scan_offsets(data); testing.expect(t, ok)
   testing.expect(t, has(data, "/F1 12 Tf KEPT")); testing.expect(t, !has(data, "EXCLUDED"))
   testing.expect_value(t, .Outline in out.warnings, mode != 2)
   testing.expect_value(t, strings.contains(object_text(data, 1), "/Outlines"), mode == 2)
   testing.expect_value(t, has(data, "(valid-leaf)"), mode == 2)
   found := false
   for resource in 4 ..< 12 {
    if !strings.contains(object_text(data, 3), fmt.tprintf("/Resources %d 0 R", resource)) {continue}
    for font in 4 ..< 12 {
     if strings.contains(object_text(data, resource), fmt.tprintf("/F1 %d 0 R", font)) &&
        strings.contains(object_text(data, font), "/BaseFont /Helvetica") {found = true}
    }
   }
   testing.expect(t, found)
   if mode != 2 {
    testing.expect(t, strings.contains(object_text(data, 3), "/Contents 4 0 R"))
    testing.expect(t, strings.contains(object_text(data, 3), "/Resources 5 0 R"))
    testing.expect(t, strings.contains(object_text(data, 5), "/F1 6 0 R"))
   }
   output_destroy(&out); session_close(&s)
  }
 }
}

@(test)
test_outline_root_cannot_claim_font_resources :: proc(t: ^testing.T) {
 for inherited in 0 ..< 2 {
  for mode in 0 ..< 6 {
   root := "9 0 R"
   resources := "<< /Font << /F1 9 0 R >> >>"
   font := "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
   if mode == 1 {font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /First 7 0 R >>"}
   if mode == 2 {root = "11 0 R"; resources = "<< /Font 11 0 R >>"}
   outline := "<< /Type /Outlines >>"
   if mode >= 3 {root = "10 0 R"}
   if mode == 4 {outline = "<< >>"}
   if mode == 5 {outline = "<< /First /bad >>"}
   parent_resources := ""
   page_resources := "/Resources 8 0 R"
   if inherited == 1 {parent_resources = page_resources; page_resources = ""}
   input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root),
    fmt.tprintf("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 %s >>", parent_resources),
    fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 5 0 R %s >>", page_resources),
    "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
    stream_object("BT /F1 12 Tf 20 20 Td (KEPT) Tj ET"), stream_object("EXCLUDED"),
    "<< /Title (leaf) >>", resources, font, outline, "<< /F1 9 0 R >>"})
   s: Session
   if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
   out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
   testing.expect(t, f == nil)
   data := out.buf[:]
   _, ok := scan_offsets(data); testing.expect(t, ok)
   testing.expect_value(t, .Outline in out.warnings, mode < 3 || mode == 5)
   testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines"))
   page := object_text(data, 3)
   testing.expect(t, strings.contains(page, "/Contents 4 0 R"))
   testing.expect(t, strings.contains(page, "/Resources 5 0 R"))
   testing.expect(t, strings.contains(object_text(data, 4), "BT /F1 12 Tf 20 20 Td (KEPT) Tj ET"))
   testing.expect(t, !has(data, "EXCLUDED"))
   if mode == 2 {
    testing.expect(t, strings.contains(object_text(data, 5), "/Font 6 0 R"))
    testing.expect(t, strings.contains(object_text(data, 6), "/F1 7 0 R"))
    testing.expect(t, strings.contains(object_text(data, 7), "/BaseFont /Helvetica"))
   } else {
    testing.expect(t, strings.contains(object_text(data, 5), "/F1 6 0 R"))
    testing.expect(t, strings.contains(object_text(data, 6), "/Type /Font"))
    testing.expect(t, strings.contains(object_text(data, 6), "/BaseFont /Helvetica"))
   }
   output_destroy(&out); session_close(&s)
  }
 }
}

@(test)
test_outline_does_not_claim_resource_maps_or_typed_children :: proc(t: ^testing.T) {
 image_extra := "/Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 "
 for mode in 0 ..< 4 {
  for inherited in 0 ..< 2 {
   root := "10 0 R"
   outline := "<< /Type /Outlines /First 11 0 R >>"
   resources := "/Resources 8 0 R"
   parent_resources := ""
   if mode == 0 {root = "11 0 R"}
   if mode == 2 {resources = "/Resources << /XObject 11 0 R >>"}
   if inherited == 1 {parent_resources = resources; resources = ""}
   resource_body := "<< /XObject 11 0 R >>"
   first := stream_object("ABC", image_extra)
   map_body := "<< /First 9 0 R /Kept 12 0 R >>"
   content := "q 50 0 0 50 0 0 cm /Kept Do Q"
   seventh := "<< >>"
   if mode == 3 {
    outline = "<< /Type /Outlines /First 9 0 R >>"
    resource_body = "<< /Font << /F1 9 0 R >> >>"
    first = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /First 7 0 R >>"
    seventh = stream_object("FONT-AUX")
    content = "BT /F1 12 Tf 20 20 Td (KEPT) Tj ET"
   }
   input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root),
    fmt.tprintf("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 %s >>", parent_resources),
    fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 5 0 R %s >>", resources),
    "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>", stream_object(content), stream_object("EXCLUDED"),
    seventh, resource_body, first, outline, map_body, stream_object("XYZ", image_extra)})
   s: Session
   if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
   out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
   testing.expect(t, f == nil)
   data := out.buf[:]
   _, ok := scan_offsets(data); testing.expect(t, ok)
   testing.expect(t, .Outline in out.warnings)
   testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines"))
   testing.expect(t, !has(data, "EXCLUDED"))
   testing.expect(t, strings.contains(object_text(data, 3), "/Contents 4 0 R"))
   testing.expect(t, strings.contains(object_text(data, 4), content))
   if mode == 3 {
    testing.expect(t, strings.contains(object_text(data, 3), "/Resources 5 0 R"))
    testing.expect(t, strings.contains(object_text(data, 5), "/F1 6 0 R"))
    font := object_text(data, 6)
    testing.expect(t, strings.contains(font, "/Type /Font") && strings.contains(font, "/Subtype /Type1") && strings.contains(font, "/BaseFont /Helvetica") && strings.contains(font, "/First 7 0 R"))
    testing.expect(t, strings.contains(object_text(data, 7), "stream\nFONT-AUX\nendstream"))
   } else {
    map_num := 6
    if mode == 2 && inherited == 0 {map_num = 5} else {
     testing.expect(t, strings.contains(object_text(data, 3), "/Resources 5 0 R"))
     testing.expect(t, strings.contains(object_text(data, 5), "/XObject 6 0 R"))
    }
    if mode == 2 && inherited == 0 {testing.expect(t, strings.contains(object_text(data, 3), "/XObject 5 0 R"))}
    m := object_text(data, map_num)
    testing.expect(t, strings.contains(m, fmt.tprintf("/First %d 0 R", map_num + 1)))
    testing.expect(t, strings.contains(m, fmt.tprintf("/Kept %d 0 R", map_num + 2)))
    bodies := [2]string{"ABC", "XYZ"}
    for body, index in bodies {
     image := object_text(data, map_num + index + 1)
     testing.expect(t, strings.contains(image, "/Subtype /Image") && strings.contains(image, "/Length 3") && strings.contains(image, fmt.tprintf("stream\n%s\nendstream", body)))
    }
   }
   output_destroy(&out); session_close(&s)
  }
 }
}

@(test)
test_outline_rejected_form_resource_map :: proc(t: ^testing.T) {
 image_extra := "/Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 "
 for mode in 0 ..< 3 {
  root := "10 0 R"
  if mode == 0 {root = "11 0 R"}
  map_body := "<< /First 9 0 R /Kept 12 0 R >>"
  if mode == 2 {map_body = "<< /First 9 0 R /Title 9 0 R /Kept 12 0 R >>"}
  input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", root), PAGES_TWO,
   "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 5 0 R /Resources 8 0 R >>",
   "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
   stream_object("q /Fm Do Q"), stream_object("EXCLUDED"),
   stream_object("q 50 0 0 50 0 0 cm /Kept Do Q", "/Type /XObject /Subtype /Form /BBox [0 0 100 100] /Resources << /XObject 11 0 R >> "),
   "<< /XObject << /Fm 7 0 R >> >>", stream_object("ABC", image_extra),
   "<< /Type /Outlines /First 11 0 R >>", map_body, stream_object("XYZ", image_extra)})
  s: Session
  if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
  out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
  testing.expect(t, f == nil)
  data := out.buf[:]
  _, ok := scan_offsets(data); testing.expect(t, ok)
  testing.expect(t, .Outline in out.warnings)
  testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines") && !has(data, "EXCLUDED"))
  page := object_text(data, 3)
  testing.expect(t, strings.contains(page, "/Contents 4 0 R") && strings.contains(page, "/Resources 5 0 R"))
  testing.expect(t, strings.contains(object_text(data, 4), "stream\nq /Fm Do Q\nendstream"))
  testing.expect(t, strings.contains(object_text(data, 5), "/Fm 6 0 R"))
  form := object_text(data, 6)
  testing.expect(t, strings.contains(form, "/Type /XObject") && strings.contains(form, "/Subtype /Form") && strings.contains(form, "/BBox [0 0 100 100]") && strings.contains(form, "/XObject 7 0 R"))
  testing.expect(t, strings.contains(form, "stream\nq 50 0 0 50 0 0 cm /Kept Do Q\nendstream"))
  map_text := object_text(data, 7)
  testing.expect(t, strings.contains(map_text, "/First 8 0 R") && strings.contains(map_text, "/Kept 9 0 R"))
  for body, index in ([2]string{"ABC", "XYZ"}) {
   img := object_text(data, 8 + index)
   testing.expect(t, strings.contains(img, "/Type /XObject") && strings.contains(img, "/Subtype /Image") && strings.contains(img, "/Width 1") && strings.contains(img, "/Height 1") && strings.contains(img, "/ColorSpace /DeviceRGB") && strings.contains(img, "/BitsPerComponent 8") && strings.contains(img, "/Length 3") && strings.contains(img, fmt.tprintf("stream\n%s\nendstream", body)))
  }
  output_destroy(&out); session_close(&s)
 }
}

@(test)
test_outline_confirmed_pruned_objects_stay_dropped :: proc(t: ^testing.T) {
 input := build_pdf({"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>", PAGES_TWO,
  "<< /Type /Page /Parent 2 0 R /PieceInfo << /RootRef 5 0 R /ItemRef 6 0 R >> >>",
  "<< /Type /Page /Parent 2 0 R >>", "<< /First 6 0 R >>",
  "<< /Title (REMOVED-TITLE) /Parent 5 0 R /Dest [4 0 R /Fit] >>"})
 s: Session
 defer session_close(&s)
 if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); return}
 out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
 defer output_destroy(&out)
 testing.expect(t, f == nil)
 data := out.buf[:]
 _, ok := scan_offsets(data); testing.expect(t, ok)
 testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines") && !has(data, "REMOVED-TITLE"))
 testing.expect(t, strings.contains(object_text(data, 3), "/RootRef null") && strings.contains(object_text(data, 3), "/ItemRef null"))
}

@(test)
test_outline_scans_shared_resources_once_per_part :: proc(t: ^testing.T) {
 input := build_pdf({"<< /Type /Catalog /Pages 2 0 R /Outlines 8 0 R >>",
  "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources << /XObject 8 0 R >> >>",
  "<< /Type /Page /Parent 2 0 R >>", "<< /Type /Page /Parent 2 0 R >>",
  "<< >>", "<< >>", "<< >>", "<< /First 5 0 R >>"})
 s: Session
 defer session_close(&s)
 if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); return}
 for _ in 0 ..< 2 {
  before := s.emitter.resource_scans
  out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0, 1)})
  testing.expect(t, f == nil)
  testing.expect_value(t, s.emitter.resource_scans - before, 1)
  testing.expect(t, .Outline in out.warnings)
  output_destroy(&out)
 }
}

@(test)
test_outline_classifies_rejected_field_once_per_part :: proc(t: ^testing.T) {
 input := build_pdf({
  "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>", PAGES_TWO,
  "<< /Type /Page /Parent 2 0 R >>",
  "<< /Type /Page /Parent 2 0 R /PieceInfo << /Ref 9 0 R >> >>",
  "<< /First 6 0 R >>",
  "<< /Title (one) /First 9 0 R /Next 7 0 R >>",
  "<< /Title (two) /First 9 0 R /Next 8 0 R >>",
  "<< /Title (three) /First 9 0 R >>",
  "<< /FT /Tx /P 4 0 R /V (PRIVATE-FIELD) /Filler1 1 /Filler2 2 /Filler3 3 >>",
 })
 s: Session
 defer session_close(&s)
 if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); return}
 previous_serial := s.emitter.serial
 for pick in 0 ..< 2 {
  before := s.emitter.outline_classifications
  out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(u32(pick))})
  testing.expect(t, f == nil)
  testing.expect(t, s.emitter.serial != previous_serial)
  previous_serial = s.emitter.serial
  testing.expect_value(t, s.emitter.outline_classifications - before, 5)
  _, ok := scan_offsets(out.buf[:]); testing.expect(t, ok)
  testing.expect(t, .Outline in out.warnings)
  testing.expect_value(t, s.emitter.seen[0][9], s.emitter.serial)
  if pick == 0 {
   testing.expect(t, s.emitter.mark[0][9] != s.emitter.serial)
   testing.expect(t, !has(out.buf[:], "PRIVATE-FIELD"))
   testing.expect(t, !strings.contains(object_text(out.buf[:], 1), "/Outlines"))
  } else {
   found := false
   for num in 4 ..< 15 {
    if strings.contains(object_text(out.buf[:], 3), fmt.tprintf("/Ref %d 0 R", num)) &&
       strings.contains(object_text(out.buf[:], num), "/V (PRIVATE-FIELD)") {found = true}
   }
   testing.expect(t, found)
  }
  output_destroy(&out)
 }
}

@(test)
test_outline_root_type_is_looked_up_once_per_part :: proc(t: ^testing.T) {
 // A titled grouping item whose only child is a stream is pruned, so private
 // references to it become null. A number is not a title: that item is never
 // confirmed and stays an ordinary object.
 titles := [3]string{"(Name)", "<4E616D65>", "42"}
 for title, variant in titles {
  for direct in ([2]bool{false, true}) {
   root := "<< /Type /Outlines /First 6 0 R >>"
   entry := root if direct else "5 0 R"
   input := build_pdf({fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Outlines %s >>", entry), PAGES_TWO,
    "<< /Type /Page /Parent 2 0 R /PieceInfo << /ItemRef 6 0 R >> >>",
    "<< /Type /Page /Parent 2 0 R >>", root,
    fmt.tprintf("<< /Title %s /First 7 0 R >>", title), stream_object("CHILD")})
   s: Session
   if session_open(&s, {input}) != nil {testing.expect(t, false, "open"); session_close(&s); continue}
   for part in 1 ..= 2 {
    out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
    testing.expect(t, f == nil)
    testing.expect_value(t, s.emitter.root_type_lookups, 0 if direct else part)
    testing.expect(t, .Outline in out.warnings)
    data := out.buf[:]
    testing.expect(t, !strings.contains(object_text(data, 1), "/Outlines"))
    page := object_text(data, 3)
    if variant < 2 {
     testing.expect(t, strings.contains(page, "/ItemRef null"), title)
    } else {
     testing.expect(t, !strings.contains(page, "/ItemRef null") && has(data, "/Title 42"), title)
    }
    output_destroy(&out)
   }
   session_close(&s)
  }
 }
}

// `parents` name-tree nodes that all share one indirect array of `kids` references
// to the same two leaves, reached by both name trees.
@(private = "file")
shared_kids_pdf :: proc(parents, kids: int) -> []u8 {
 root := strings.builder_make(context.temp_allocator)
 strings.write_string(&root, "<< /Kids [")
 for i in 0 ..< parents {fmt.sbprintf(&root, " %d 0 R", 9 + i)}
 strings.write_string(&root, " ] >>")
 array := strings.builder_make(context.temp_allocator)
 strings.write_string(&array, "[")
 for i in 0 ..< kids {fmt.sbprintf(&array, " %d 0 R", 6 + i % 2)}
 strings.write_string(&array, " ]")
 objects := make([dynamic]string, context.temp_allocator)
 append(&objects,
  "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 5 0 R /EmbeddedFiles 5 0 R >> >>",
  "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
  "<< /Type /Page /Parent 2 0 R >>",
  strings.to_string(array),
  strings.to_string(root),
  "<< /Names [(a) [3 0 R /Fit]] >>",
  "<< /Names [(b) [3 0 R /Fit]] >>",
  "<< >>")
 for _ in 0 ..< parents {append(&objects, "<< /Kids 4 0 R >>")}
 return build_pdf(objects[:])
}

@(test)
test_name_tree_edges_are_charged_cumulatively :: proc(t: ^testing.T) {
 // Root: 3 edges. Each of 3 parents schedules the 2 shared references: 9 in all.
 s: Session
 defer session_close(&s)
 if session_open(&s, {shared_kids_pdf(3, 2)}) != nil {testing.expect(t, false, "open"); return}
 source := &s.sources[0]
 names, lf := lookup(source, source.catalog, "Names")
 testing.expect(t, lf == nil)
 for key in ([2]string{"Dests", "EmbeddedFiles"}) {
  root := dict_find(&source.pool, names, key)
  exact := make([dynamic]Pair)
  f := collect_tree(source, root, &exact, 9)
  testing.expect(t, f == nil, key)
  testing.expect_value(t, len(exact), 2)
  if len(exact) == 2 {
   testing.expect_value(t, string(source.pool.nodes[exact[0].key].src), "(a)")
   testing.expect_value(t, string(source.pool.nodes[exact[1].key].src), "(b)")
  }
  delete(exact)
  short := make([dynamic]Pair)
  over := collect_tree(source, root, &short, 8)
  testing.expect_value(t, status_of(over), Status.Limit)
  testing.expect_value(t, code_of(over), "name-tree")
  delete(short)
 }
 for _ in 0 ..< 2 {
  out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
  testing.expect(t, f == nil)
  output_destroy(&out)
 }
}

@(test)
test_name_tree_shared_kids_hit_the_production_limit :: proc(t: ^testing.T) {
 // 450 root edges plus 450 * 450 shared ones pass MAX_TREE_NODES (200000),
 // while the live stack never holds more than about 900 entries.
 s: Session
 defer session_close(&s)
 if session_open(&s, {shared_kids_pdf(450, 450)}) != nil {testing.expect(t, false, "open"); return}
 out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
 defer output_destroy(&out)
 testing.expect_value(t, status_of(f), Status.Limit)
 testing.expect_value(t, code_of(f), "name-tree")
 testing.expect_value(t, len(out.buf), 0)
}
