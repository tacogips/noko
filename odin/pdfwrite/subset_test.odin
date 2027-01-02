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

// Page 1 reaches object 5 through `keys`; object 7 is a dictionary queued
// behind it, object 8 only a reference to it. Object 6 is a widget that no page
// lists, placed on page 2.
@(private = "file")
shared_array_pdf :: proc(keys, array, later: string) -> []u8 {
	return build_pdf(
		{
			CATALOG,
			PAGES_TWO,
			fmt.tprintf("<< /Type /Page /Parent 2 0 R %s >>", keys),
			"<< /Type /Page /Parent 2 0 R >>",
			array,
			"<< /Type /Annot /Subtype /Widget /P 4 0 R >>",
			later,
			"5 0 R",
			"<< /Kept true >>",
		},
	)
}

@(test)
test_an_array_needing_two_forms_is_refused_in_any_order :: proc(t: ^testing.T) {
	Case :: struct {
		keys, later: string,
	}
	for c, k in ([]Case {
		{"/Custom 5 0 R /CO 5 0 R", "null"},
		{"/CO 5 0 R /Custom 5 0 R", "null"},
		// The second use comes after the array was written.
		{"/CO 5 0 R /D 7 0 R", "<< /Custom 5 0 R >>"},
		{"/Custom 5 0 R /D 7 0 R", "<< /CO 5 0 R >>"},
		// Through an object that is only a reference.
		{"/Custom 8 0 R /CO 8 0 R", "null"},
		{"/Custom 8 0 R /D 7 0 R", "<< /CO 8 0 R >>"},
		{"/CO 8 0 R /D 7 0 R", "<< /Custom 8 0 R >>"},
	}) {
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {shared_array_pdf(c.keys, "[6 0 R]", c.later)}) == nil)
		out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
		defer output_destroy(&out)
		testing.expectf(t, status_of(f) == .Unsupported && code_of(f) == "shared-array", "case %d: %v", k, f)
		testing.expect_value(t, len(out.buf), 0)
		// With both pages nothing is dropped, and nothing is left over.
		both, g := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0, 1)})
		defer output_destroy(&both)
		testing.expectf(t, g == nil, "case %d: %v", k, g)
	}
}

@(test)
test_an_array_with_one_form_stays_shared :: proc(t: ^testing.T) {
	Case :: struct {
		keys, array, want: string,
	}
	for c, k in ([]Case {
		{"/Custom 5 0 R", "[6 0 R]", "[null]"},
		{"/CO 5 0 R", "[6 0 R]", "[]"},
		// Nothing is dropped: a kept object, and a removed page, which is null
		// under every key.
		{"/Custom 5 0 R /CO 5 0 R", "[9 0 R]", "[5 0 R]"},
		{"/Custom 5 0 R /CO 5 0 R", "[4 0 R]", "[null]"},
	}) {
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {shared_array_pdf(c.keys, c.array, "null")}) == nil)
		out := part(t, &s, 0)
		defer output_destroy(&out)
		testing.expectf(t, object_text(out.buf[:], 4) == c.want, "case %d: %q", k, object_text(out.buf[:], 4))
	}
}

// Writes one subset part and says whether it succeeded.
@(private = "file")
part :: proc(t: ^testing.T, s: ^Session, page: u32, loc := #caller_location) -> Output {
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(page)})
	testing.expectf(t, f == nil, "write: %v", f, loc = loc)
	return out
}

// The part fails with a limit of this code and publishes nothing.
@(private = "file")
refused_part :: proc(t: ^testing.T, s: ^Session, code: string, loc := #caller_location) {
	out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(0)})
	defer output_destroy(&out)
	expect_fault(t, f, .Limit, code, loc = loc)
	testing.expect_value(t, len(out.buf), 0, loc = loc)
}

// `parents` fields that share one Kids array of `kids` widgets, each placed on
// page `on` (object 3 or 4).
@(private = "file")
shared_form_pdf :: proc(parents, kids, on: int) -> []u8 {
	objects := make([dynamic]string, context.temp_allocator)
	fields := strings.builder_make(context.temp_allocator)
	list := strings.builder_make(context.temp_allocator)
	// 1 catalog, 2 pages, 3 and 4 pages, 5 the array, then parents, then kids.
	for i in 0 ..< parents {
		fmt.sbprintf(&fields, "%d 0 R ", 6 + i)
	}
	for i in 0 ..< kids {
		fmt.sbprintf(&list, "%d 0 R ", 6 + parents + i)
	}
	append(&objects,
		fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [%s] >> >>", strings.to_string(fields)),
		PAGES_TWO,
		"<< /Type /Page /Parent 2 0 R >>",
		"<< /Type /Page /Parent 2 0 R >>",
		fmt.tprintf("[%s]", strings.to_string(list)))
	for _ in 0 ..< parents {
		append(&objects, "<< /FT /Tx /T (parent) /Kids 5 0 R >>")
	}
	for _ in 0 ..< kids {
		append(&objects, fmt.tprintf("<< /Subtype /Widget /P %d 0 R >>", on))
	}
	return build_pdf(objects[:])
}

@(test)
test_form_visits_are_charged_over_all_parts :: proc(t: ^testing.T) {
	// 3 roots, then 4 scheduled and 4 examined under each of them.
	VISITS :: 3 + 3 * 4 + 3 * 4
	for on in ([2]int{3, 4}) {
		input := shared_form_pdf(3, 4, on)
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		for parts in 1 ..= 2 {
			out := part(t, &s, 0)
			defer output_destroy(&out)
			testing.expect_value(t, s.budget.form, u64(parts * VISITS))
			// Widgets of the kept page stay; with all kids dropped, so do the parents.
			testing.expect_value(t, has(out.buf[:], "(parent)"), on == 3)
		}
		s.budget.form = MAX_FORM_VISITS - VISITS
		out := part(t, &s, 0)
		output_destroy(&out)
		testing.expect_value(t, s.budget.form, u64(MAX_FORM_VISITS))
		s.budget.form = MAX_FORM_VISITS - VISITS + 1
		refused_part(t, &s, "form")
		// The last scan did not fit; nothing was charged for it.
		testing.expect_value(t, s.budget.form, u64(MAX_FORM_VISITS - 3))
	}
}

@(test)
test_form_roots_are_bounded :: proc(t: ^testing.T) {
	for count in ([2]int{MAX_TREE_NODES, MAX_TREE_NODES + 1}) {
		fields := strings.repeat("5 0 R ", count, context.temp_allocator)
		input := build_pdf({
			fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [%s] >> >>", fields),
			PAGES_TWO,
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /FT /Tx >>",
		})
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		if count > MAX_TREE_NODES {
			refused_part(t, &s, "form")
			testing.expect_value(t, s.budget.form, u64(0))
		} else {
			out := part(t, &s, 0)
			output_destroy(&out)
			testing.expect_value(t, s.budget.form, u64(count))
		}
	}
}

// Page one lists one annotation `times` times. The annotation has 100 other
// pairs beside `typed`, and page two has its own attachment.
@(private = "file")
repeated_annot_pdf :: proc(typed: string, times: int) -> []u8 {
	annot := strings.builder_make(context.temp_allocator)
	strings.write_string(&annot, "<< ")
	strings.write_string(&annot, typed)
	for i in 0 ..< 100 {
		fmt.sbprintf(&annot, " /K%d 0", i)
	}
	strings.write_string(&annot, " >>")
	return build_pdf({
		CATALOG,
		PAGES_TWO,
		fmt.tprintf("<< /Type /Page /Parent 2 0 R /Annots [%s] >>", strings.repeat("5 0 R ", times, context.temp_allocator)),
		"<< /Type /Page /Parent 2 0 R /Annots [7 0 R] >>",
		strings.to_string(annot),
		"<< /Type /Filespec /F (KEPT-FILE) >>",
		"<< /Type /Annot /Subtype /FileAttachment /FS 8 0 R >>",
		"<< /Type /Filespec /F (REMOVED-FILE) >>",
	})
}

@(test)
test_annotation_scans_are_charged_before_they_run :: proc(t: ^testing.T) {
	Case :: struct {
		typed: string,
		scan:  u64, // probes of one listing
	}
	// 100 pairs and one comparison; the typed forms have one or two more pairs.
	cases := []Case{
		{"", 101},
		{"/Subtype /Link", 102},
		{"/Subtype /FileAttachment /FS 6 0 R", 2 * 103},
	}
	// Page two: its attachment has three pairs, scanned for Subtype and FS.
	OTHER :: 2 * 4
	TIMES :: 50
	for c in cases {
		input := repeated_annot_pdf(c.typed, TIMES)
		exact := u64(TIMES) * c.scan + OTHER
		{
			s: Session
			defer session_close(&s)
			testing.expect(t, session_open(&s, {input}) == nil)
			s.budget.probes = MAX_PROBES - exact
			out := part(t, &s, 0)
			defer output_destroy(&out)
			testing.expect_value(t, s.budget.probes, u64(MAX_PROBES))
			testing.expect_value(t, has(out.buf[:], "KEPT-FILE"), strings.contains(c.typed, "FileAttachment"))
			testing.expect(t, !has(out.buf[:], "REMOVED-FILE"))
		}
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		s.budget.probes = MAX_PROBES - exact + 1
		refused_part(t, &s, "annotations")
		testing.expect(t, s.budget.probes <= MAX_PROBES)
	}
	// An ordinary small page is far from the limit.
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {repeated_annot_pdf("/Subtype /Link", 1)}) == nil)
	out := part(t, &s, 0)
	output_destroy(&out)
	testing.expect_value(t, s.budget.probes, u64(102 + OTHER))
}

// Two pages with 50 links each, all naming the string held by object 5. Object 6
// is the name tree; object 7 only keeps the links numbered from 8.
// With aliases, objects 108 and 109 both forward to 5 and the links name them in
// turn.
@(private = "file")
linked_pdf :: proc(key, tree: string, aliases := false) -> []u8 {
	objects := make([dynamic]string, context.temp_allocator)
	first := strings.builder_make(context.temp_allocator)
	second := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 50 {
		fmt.sbprintf(&first, "%d 0 R ", 8 + i)
		fmt.sbprintf(&second, "%d 0 R ", 58 + i)
	}
	append(&objects,
		"<< /Type /Catalog /Pages 2 0 R /Names << /Dests 6 0 R >> >>",
		PAGES_TWO,
		fmt.tprintf("<< /Type /Page /Parent 2 0 R /Annots [%s] >>", strings.to_string(first)),
		fmt.tprintf("<< /Type /Page /Parent 2 0 R /Annots [%s] >>", strings.to_string(second)),
		key,
		tree,
		"null")
	for i in 0 ..< 100 {
		dest := 5
		if aliases {
			dest = 108 + i % 2
		}
		append(&objects, fmt.tprintf("<< /Subtype /Link /Dest %d 0 R >>", dest))
	}
	if aliases {
		append(&objects, "5 0 R", "5 0 R")
	}
	return build_pdf(objects[:])
}

@(test)
test_named_destinations_are_looked_up_once :: proc(t: ^testing.T) {
	long := strings.concatenate({"(", strings.repeat("k", 10_000, context.temp_allocator), ")"}, context.temp_allocator)
	named := fmt.tprintf("<< /Names [%s [3 0 R /Fit]] >>", long)
	Case :: struct {
		key, tree: string,
		decoded:   u64,
		// Whether the links of part one and part two keep their destination.
		kept: [2]bool,
	}
	cases := []Case{
		// A hit: kept where page one is, removed where it is not.
		{long, named, u64(len(long)), {true, false}},
		// A miss is remembered too.
		{"(missing)", named, u64(len("(missing)")), {true, true}},
		// No names, nothing to decode.
		{long, "<< >>", 0, {true, true}},
		// A name that leads to itself counts as removed.
		{"(a)", "<< /Names [(a) 5 0 R] >>", 3, {false, false}},
	}
	for c in cases {
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {linked_pdf(c.key, c.tree)}) == nil)
		for page in 0 ..< 2 {
			out := part(t, &s, u32(page))
			defer output_destroy(&out)
			testing.expect_value(t, has(out.buf[:], "/Dest "), c.kept[page])
			testing.expect_value(t, s.budget.key_bytes, c.decoded)
		}
	}
	// The decode bound is checked before the key is decoded.
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {linked_pdf(long, named)}) == nil)
	s.budget.key_bytes = MAX_DECODED - u64(len(long)) + 1
	refused_part(t, &s, "destinations")

	// Two objects that forward to the key share its one lookup, over both parts.
	for c in cases[:2] {
		a: Session
		defer session_close(&a)
		testing.expect(t, session_open(&a, {linked_pdf(c.key, c.tree, true)}) == nil)
		a.budget.key_bytes = MAX_DECODED - c.decoded
		for page in 0 ..< 2 {
			out := part(t, &a, u32(page))
			defer output_destroy(&out)
			testing.expect_value(t, has(out.buf[:], "/Dest "), c.kept[page])
			testing.expect_value(t, a.budget.key_bytes, u64(MAX_DECODED))
		}
	}
	short: Session
	defer session_close(&short)
	testing.expect(t, session_open(&short, {linked_pdf(long, named, true)}) == nil)
	short.budget.key_bytes = MAX_DECODED - u64(len(long)) + 1
	refused_part(t, &short, "destinations")
}

// Two pages with three links each. Every link goes through object 5, by the
// entry `how` ("/A" for an action, "/Dest" for a destination dictionary).
@(private = "file")
shared_target_pdf :: proc(how, shared: string) -> []u8 {
	link := fmt.tprintf("<< /Subtype /Link %s 5 0 R >>", how)
	return build_pdf({
		CATALOG,
		PAGES_TWO,
		"<< /Type /Page /Parent 2 0 R /Annots [6 0 R 7 0 R 8 0 R] >>",
		"<< /Type /Page /Parent 2 0 R /Annots [9 0 R 10 0 R 11 0 R] >>",
		shared,
		link, link, link, link, link, link,
	})
}

@(test)
test_destination_searches_are_charged_per_link :: proc(t: ^testing.T) {
	wide := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 100 {
		fmt.sbprintf(&wide, " /K%d 0", i)
	}
	filler := strings.to_string(wide)
	Case :: struct {
		how, shared: string,
		per_link:    u64, // probes of one link
		last:        u64, // probes of its last search
		kept:        [2]bool, // part one, part two
	}
	cases := []Case{
		// 102 pairs: /S and /D are each searched once.
		{"/A", strings.concatenate({"<< /S /GoTo /D [3 0 R /Fit]", filler, " >>"}, context.temp_allocator), 2 * 103, 103, {true, false}},
		// No /D: the search that misses is charged too.
		{"/A", strings.concatenate({"<< /S /GoTo", filler, " >>"}, context.temp_allocator), 2 * 102, 102, {true, true}},
		// Repeated keys: the last wins, and every pair is charged.
		{"/A", "<< /S /URI /D [4 0 R /Fit] /S /GoTo /D [3 0 R /Fit] >>", 2 * 5, 5, {true, false}},
		// Not a GoTo action: /D is never searched.
		{"/A", "<< /D [4 0 R /Fit] >>", 2, 2, {true, true}},
		{"/Dest", strings.concatenate({"<< /D [3 0 R /Fit]", filler, " >>"}, context.temp_allocator), 102, 102, {true, false}},
		{"/Dest", strings.concatenate({"<<", filler, " >>"}, context.temp_allocator), 101, 101, {true, true}},
		{"/Dest", "<< /D [4 0 R /Fit] /D [3 0 R /Fit] >>", 3, 3, {true, false}},
	}
	for c in cases {
		input := shared_target_pdf(c.how, c.shared)
		entry := fmt.tprintf("%s ", c.how)
		total := 2 * 3 * c.per_link
		{
			s: Session
			defer session_close(&s)
			testing.expect(t, session_open(&s, {input}) == nil)
			s.budget.dest_probes = MAX_DEST_PROBES - total
			for page in 0 ..< 2 {
				out := part(t, &s, u32(page))
				defer output_destroy(&out)
				testing.expect_value(t, has(out.buf[:], entry), c.kept[page])
				testing.expect_value(t, s.budget.dest_probes, MAX_DEST_PROBES - total + u64(page + 1) * 3 * c.per_link)
			}
			testing.expect_value(t, s.budget.probes, u64(2 * 3 * 3))
		}
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {input}) == nil)
		s.budget.dest_probes = MAX_DEST_PROBES - total + 1
		first := part(t, &s, 0)
		output_destroy(&first)
		out, f := emitter_write(&s.emitter, Plan{mode = .Subset, picks = picks_of(1)})
		defer output_destroy(&out)
		expect_fault(t, f, .Limit, "destinations")
		testing.expect_value(t, len(out.buf), 0)
		// The last search did not fit and was not charged.
		testing.expect_value(t, s.budget.dest_probes, MAX_DEST_PROBES + 1 - c.last)
	}
}

// Every link is listed by both pages, so each part shows what became of it.
@(test)
test_names_and_strings_are_different_destinations :: proc(t: ^testing.T) {
	Link :: struct {
		entry: string,
		// 0 leads to the old /Dests page, 1 to the name tree page, 2 is unknown.
		table: int,
	}
	links := []Link{
		{"/Dest /k", 0},
		{"/Dest (k)", 1},
		{"/Dest <6B>", 1},
		{"/Dest /#6B", 0},
		{"/A << /S /GoTo /D /k >>", 0},
		{"/A << /S /GoTo /D (k) >>", 1},
		{"/A << /S /GoTo /D <6b> >>", 1},
		// Through an object that holds the key.
		{"/Dest 30 0 R", 0},
		{"/Dest 31 0 R", 1},
		{"/Dest 30 0 R /Alias 2", 0},
		{"/Dest 31 0 R /Alias 2", 1},
		// Each spelling exists only in the other table.
		{"/Dest /treeonly", 2},
		{"/Dest (legacyonly)", 2},
	}
	for swapped in ([2]bool{false, true}) {
		// The pages of the two tables, as object numbers.
		legacy, tree := 3, 4
		if swapped {
			legacy, tree = 4, 3
		}
		objects := make([dynamic]string, context.temp_allocator)
		refs := strings.builder_make(context.temp_allocator)
		for i in 0 ..< len(links) {
			fmt.sbprintf(&refs, "%d 0 R ", 5 + i)
		}
		page := fmt.tprintf("<< /Type /Page /Parent 2 0 R /Annots [%s] >>", strings.to_string(refs))
		append(&objects,
			fmt.tprintf("<< /Type /Catalog /Pages 2 0 R /Dests << /k [%d 0 R /Fit] /legacyonly [%d 0 R /Fit] >> " +
				"/Names << /Dests << /Names [(k) [%d 0 R /Fit] (treeonly) [%d 0 R /Fit]] >> >> >>",
				legacy, legacy, tree, tree),
			PAGES_TWO, page, page)
		for link, i in links {
			append(&objects, fmt.tprintf("<< /Marker %d /Subtype /Link %s >>", i, link.entry))
		}
		for len(objects) < 29 {
			append(&objects, "null")
		}
		append(&objects, "/k", "(k)")
		s: Session
		defer session_close(&s)
		testing.expect(t, session_open(&s, {build_pdf(objects[:])}) == nil)
		for picked in 0 ..< 2 {
			out := part(t, &s, u32(picked))
			defer output_destroy(&out)
			for link, i in links {
				target := legacy if link.table == 0 else tree
				kept := link.table == 2 || target == 3 + picked
				head := fmt.tprintf("<< /Marker %d /Subtype /Link", i)
				// A kept entry follows as written; references are renumbered.
				if !kept {
					removed := ""
					if at := strings.index(link.entry, " /Alias"); at >= 0 {
						removed = link.entry[at:]
					}
					testing.expectf(t, has(out.buf[:], fmt.tprintf("%s%s >>", head, removed)), "link %d, part %d", i, picked)
				} else {
					start := link.entry
					if at := strings.index(link.entry, " 0 R"); at >= 0 && strings.has_prefix(link.entry, "/Dest ") {
						start = "/Dest "
					}
					testing.expectf(t, has(out.buf[:], fmt.tprintf("%s %s", head, start)), "link %d, part %d", i, picked)
				}
			}
		}
	}
}
