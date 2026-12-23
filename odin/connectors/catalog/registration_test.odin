#+test
package connector_catalog

import "core:testing"

@(test)
registration_table_is_valid_and_closed :: proc(t: ^testing.T) {
	table := registration_table()
	testing.expect_value(t, registration_validate(table[:]), Registration_Error.None)
	testing.expect_value(t, len(table), REG_COUNT)
	// One row per exact ID and release, in route then release order.
	want := [?]struct {
		id:      string,
		release: u32,
		input:   u64,
		handler: Handler,
	} {
		{ID_DETECT, 1, RELEASE_1_INPUT_BYTES, .Anydoc_Detect},
		{ID_DETECT, 2, RELEASE_2_INPUT_BYTES, .Anydoc_Detect},
		{ID_CONVERT, 1, RELEASE_1_INPUT_BYTES, .Anydoc_Convert},
		{ID_CONVERT, 2, RELEASE_2_INPUT_BYTES, .Anydoc_Convert},
		{ID_PDF_INFO, 1, RELEASE_1_INPUT_BYTES, .Pdf_Info},
		{ID_PDF_INFO, 2, RELEASE_2_INPUT_BYTES, .Pdf_Info},
	}
	for w, i in want {
		r, ok := registration_at(i)
		testing.expect(t, ok)
		testing.expect_value(t, r.id, w.id)
		testing.expect_value(t, r.release, w.release)
		testing.expect_value(t, r.input_ceiling, w.input)
		testing.expect_value(t, r.handler, w.handler)
		testing.expect_value(t, r.schema, SCHEMA)
		testing.expect(t, r.effect == {.Reads_Local} && r.scopes == {.Read_Private_Directory} && r.platforms == {.Darwin})
		found, fok := registration_lookup(w.id, w.release)
		testing.expect(t, fok && found == r)
	}
	_, ok := registration_at(REG_COUNT)
	testing.expect(t, !ok)
	_, ok = registration_at(-1)
	testing.expect(t, !ok)
	testing.expect_value(t, registration_latest(ID_CONVERT), u32(2))
	testing.expect_value(t, registration_latest("noko.gmail.send"), u32(0))
}

@(test)
registration_lookup_is_exact :: proc(t: ^testing.T) {
	for miss in ([]string{"", "noko.pdf", "noko.pdf.info ", "Noko.pdf.info", "noko.pdf.info.x", "noko.gmail.send", "noko.document.detect\x00"}) {
		_, ok := registration_lookup(miss, 1)
		testing.expectf(t, !ok, "%q", miss)
	}
	for release in ([]u32{0, 3, 4294967295}) {
		_, ok := registration_lookup(ID_PDF_INFO, release)
		testing.expectf(t, !ok, "%d", release)
	}
}

@(private = "file")
Table :: [REG_COUNT]Registration

@(private = "file")
expect_error :: proc(t: ^testing.T, name: string, table: Table, want: Registration_Error) {
	tb := table
	got := registration_validate(tb[:])
	testing.expectf(t, got == want, "%s: got %v want %v", name, got, want)
}

@(test)
registration_corruptions_are_rejected :: proc(t: ^testing.T) {
	base := registration_table()
	m := base
	m[1].release = 1
	expect_error(t, "duplicate pair", m, .Duplicate)
	m = base
	m[1].release = 3
	expect_error(t, "release out of range", m, .Bad_Release)
	m = base
	m[2].schema = 2
	expect_error(t, "schema", m, .Bad_Schema)
	m = base
	m[0].effect = {.Reads_Local, .Network}
	expect_error(t, "unknown effect bit", m, .Bad_Bits)
	m = base
	m[0].scopes = {.Read_Private_Directory, .Write_Private_Directory}
	expect_error(t, "unknown scope bit", m, .Bad_Bits)
	m = base
	m[0].effect = {}
	expect_error(t, "empty effect", m, .Bad_Bits)
	m = base
	m[3].platforms = {.Darwin, .Linux}
	expect_error(t, "platform", m, .Bad_Platform)
	m = base
	m[3].delivery = .Streaming
	expect_error(t, "delivery", m, .Bad_Delivery)
	m = base
	m[4].input_ceiling = 0
	expect_error(t, "zero ceiling", m, .Bad_Limits)
	m = base
	m[4].output_ceiling = ENCODED_OUTPUT_BYTES + 1
	expect_error(t, "output over encoded cap", m, .Bad_Limits)
	m = base
	m[4].handler = .Anydoc_Convert
	expect_error(t, "pdf row with an Anydoc handler", m, .Bad_Handler)
	m = base
	m[0].handler = .Pdf_Info
	expect_error(t, "document row with the PDF handler", m, .Bad_Handler)
	m = base
	m[0].handler_rev = 0
	expect_error(t, "handler revision", m, .Bad_Handler)
	m = base
	m[0].route = .None
	expect_error(t, "unknown route", m, .Bad_Route)
	m = base
	m[5].id = "noko.pdf.other"
	expect_error(t, "other pdf id", m, .Bad_Handler)
	m = base
	m[0].id = "noko.document.other"
	m[1].id = "noko.document.other"
	expect_error(t, "unknown document id", m, .Not_In_Catalog)
	m = base
	m[3].output_ceiling = 10
	expect_error(t, "release rows differ", m, .Inconsistent)
	// Convert release 1 claims the detect route: two IDs on one route.
	m = base
	m[2].route = .Document_Detect
	m[2].handler = .Anydoc_Detect
	m[2].request = .Detect_Request
	m[2].result = .Classification
	expect_error(t, "shared route", m, .Shared_Handler)
	tb := base
	testing.expect_value(t, registration_validate(tb[:0]), Registration_Error.Empty)
	testing.expect_value(t, registration_validate(tb[:3]), Registration_Error.Size)
}

@(test)
document_catalog_is_unchanged_by_the_registration_view :: proc(t: ^testing.T) {
	testing.expect_value(t, count(), 2)
	d0, _ := at(0)
	d1, _ := at(1)
	testing.expect_value(t, d0.id, ID_DETECT)
	testing.expect_value(t, d1.id, ID_CONVERT)
	_, ok := lookup(ID_PDF_INFO, VERSION)
	testing.expect(t, !ok) // PDF info is a registration variant, never an Anydoc descriptor
	testing.expect_value(t, validate(TABLE[:]), Table_Error.None)
}
