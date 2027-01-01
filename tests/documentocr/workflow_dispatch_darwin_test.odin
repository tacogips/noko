package documentocr_tests

import "core:mem"
import "core:testing"
import "core:time"
import spec "../../odin/connectors/documentocr/spec"
import fp "../../odin/flowplan"
import rh "../../odin/runhost"

@(private)
OCR_EFFECT_STEP :: fp.Step_Index(1)

@(test)
saved_documentocr_batch_grant_matches_compiled_account_roles :: proc(t: ^testing.T) {
	source :: OCR_SOURCE_BEGIN +
		`"op":"google-document-ocr.projects.locations.processors.batchProcess","account":"writer","version":"v1","project":"demo","location":"us","processor":"scanner","allowPaid":true,"gcsInput":"gs://input-bucket/report.pdf","gcsOutput":"gs://output-bucket/result/","inputGeneration":"19","storageAccount":"storage","readerAccount":"reader"` +
		OCR_SOURCE_END
	plan, diagnostic := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
	op, view, found := fp.native(&plan, OCR_TARGET_NODE)
	if !testing.expect(t, found && op == .DocumentOCR) {return}

	exact := rh.DocumentOCR_Grant{
		operation = .Batch, version = .V1, account = "writer", paid = true,
		apply = "0123456789abcdef0123456789abcdef",
		confirmation = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
		reader_account = "reader", reader_grant = spec.OPERATION_GET, storage_account = "storage",
		storage_grants = {"buckets.get", "objects.get", "objects.list"},
	}
	grant: rh.Service_Grant = exact
	testing.expect(t, rh.native_service_grant_matches(&grant, op, view))
	for substitution in ([?]struct{writer, reader, storage: string}{
		{"other", "reader", "storage"},
		{"writer", "other", "storage"},
		{"writer", "reader", "other"},
		{"writer", "storage", "reader"},
	}) {
		swapped := exact
		swapped.account, swapped.reader_account, swapped.storage_account = substitution.writer, substitution.reader, substitution.storage
		grant = swapped
		testing.expect(t, !rh.native_service_grant_matches(&grant, op, view))
	}
}

@(test)
saved_documentocr_dataset_grant_requires_the_canonical_beta_operation :: proc(t: ^testing.T) {
	canonical :: "google-document-ocr.projects.locations.processors.dataset.listDocuments@reader"
	for row in ([?]struct{selector, version: string, expected: rh.Parse_Kind}{
		{canonical, "v1beta3", .Ok},
		{canonical, "", .Usage},
		{canonical, "v1", .Usage},
		{"google-document-ocr.projects.locations.processors.dataset.listdocuments@reader", "v1beta3", .Usage},
		{"google-document-ocr.documentai.projects.locations.processors.dataset.listDocuments@reader", "v1beta3", .Usage},
	}) {
		args := [?]string{"--store", "/private/store", "--run-id", "3", "--catalog-snapshot",
			"0123456789abcdef0123456789abcdef/ocr/1", "--authorize-launch", "--connector-grant", row.selector,
			"--connector-version", row.version}
		n := len(args)-2 if row.version == "" else len(args)
		_, parsed := rh.parse("run", args[:n])
		testing.expectf(t, parsed == row.expected, "%s at %q parsed as %v", row.selector, row.version, parsed)
	}
}

@(test)
saved_documentocr_dispatch_requires_the_host_selected_view_and_grant :: proc(t: ^testing.T) {
	source :: OCR_SOURCE_BEGIN +
		`"op":"google-document-ocr.projects.locations.processors.dataset.listDocuments","account":"reader","version":"v1beta3","project":"demo","location":"us","processor":"scanner"` +
		OCR_SOURCE_END
	plan, diagnostic := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}

	coord, decoded := rh.catalog_token_parse("0123456789abcdef0123456789abcdef/ocr/1")
	if !testing.expect(t, decoded) {return}
	_, _, _, entry_is_native := rh.native_service_preview(&plan, coord, 0)
	testing.expect(t, !entry_is_native)
	preview, op, native, found := rh.native_service_preview(&plan, coord, OCR_EFFECT_STEP)
	view, typed := native.(fp.DocumentOCR_View)
	if !testing.expect(t, found && typed && op == .DocumentOCR) {return}
	testing.expect_value(t, preview.step, "effect")
	right := rh.DocumentOCR_Grant{operation = .Documents_List, account = "reader", version = .V1beta3}
	grant := rh.Native_Grant{service = right}
	cancel: rh.Native_Cancel
	started := time.tick_now()
	allowed := proc(_: rawptr) -> bool {return true}
	dispatch := rh.Native_Dispatch{
		op = op, view = native, grant = &grant, cancel = &cancel,
		active = allowed, live = allowed, started = started, deadline = time.tick_add(started, 30*time.Second),
		connector = {preview = preview, inode = 1, ticket = {run_id = 1, step = u32(OCR_EFFECT_STEP), serial = 1}},
	}
	dispatch.connector.policy[0] = 1
	calls := 0
	// lifetime: documentocr_work invokes the boundary synchronously.
	boundary := rh.DocumentOCR_Boundary{&calls, proc(ctx: rawptr, work: ^rh.DocumentOCR_Work, out: []u8, _: mem.Allocator) -> (int, rh.Native_Result) {
		if work.view.selection.id != spec.ID.Documents_List || work.preview == {} || work.ticket == {} ||
		   work.dispatch.connector.ticket.step != u32(OCR_EFFECT_STEP) {return 0, .Refused}
		(^int)(ctx)^ += 1
		return copy(out, "{}\n"), .Ok
	}}
	out: [32]u8

	swapped := view
	swapped.selection.processor = "other"
	_, result := rh.documentocr_work(boundary, swapped, &right, &dispatch, out[:], context.allocator)
	testing.expect_value(t, result, rh.Native_Result.Refused)
	swapped = view
	swapped.selection.account = "other"
	swapped_right := right
	swapped_right.account = "other"
	_, result = rh.documentocr_work(boundary, swapped, &swapped_right, &dispatch, out[:], context.allocator)
	testing.expect_value(t, result, rh.Native_Result.Refused)
	testing.expect_value(t, calls, 0)

	n: int
	n, result = rh.documentocr_work(boundary, view, &right, &dispatch, out[:], context.allocator)
	testing.expect_value(t, result, rh.Native_Result.Ok)
	testing.expect_value(t, calls, 1)
	if testing.expect_value(t, n, 3) {testing.expect_value(t, string(out[:n]), "{}\n")}
}
