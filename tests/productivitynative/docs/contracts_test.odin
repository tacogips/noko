package saved_docs_tests

import "core:mem"
import "core:testing"
import spec "../../../odin/connectors/googledocs/spec"
import fp "../../../odin/flowplan"
import rh "../../../odin/runhost"

DOCS_NATIVE :: `{"id":"doc","kind":"native","native":{"op":"docs.document_update","version":1,"account":"writer","operands":{"document-id":"D1","json-file":"/private/inputs/changes.json","inputSha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}`
DOCS_SOURCE :: `{"format":"noko-plan-2","id":"write-doc","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"start"},` +
	DOCS_NATIVE + `],"steps":[{"id":"start","nodeId":"seed"},{"id":"effect","nodeId":"doc"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"effect"}}]}`
DOCS_APPLY :: "0123456789abcdef0123456789abcdef"
DOCS_CONFIRM :: DOCS_APPLY + DOCS_APPLY
DOCS_INPUT :: "/private/inputs/changes.json"
DOCS_TOKEN :: "0123456789abcdef0123456789abcdef/write-doc/1"

@(test)
saved_docs_typed_grant_and_projection :: proc(t: ^testing.T) {
	native_entry :: `{"format":"noko-plan-2","id":"write-doc","entryStepId":"effect","nodes":[` +
		DOCS_NATIVE + `],"steps":[{"id":"effect","nodeId":"doc"}],"transitions":[]}`
	refused, refusal := fp.compile(transmute([]u8)string(native_entry), nil, context.allocator)
	defer fp.release(&refused)
	testing.expect_value(t, refusal.code, fp.Code.Invalid_Entry)
	testing.expect(t, refused == nil)

	source, err := make([]u8, len(DOCS_SOURCE), context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(source)
	copy(source, DOCS_SOURCE)
	plan, diagnostic := fp.compile(source, nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
	mem.zero_explicit(raw_data(source), len(source))
	coord, known := rh.catalog_token_parse(DOCS_TOKEN)
	if !testing.expect(t, known) {return}
	_, _, _, entry_found := rh.native_service_preview(&plan, coord, 0)
	testing.expect(t, !entry_found)
	preview, op, native, found := rh.native_service_preview(&plan, coord, 1)
	view, typed := native.(fp.Docs_View)
	if !testing.expect(t, found && typed && op == .Docs && preview.step == "effect") {return}

	selection := fp.docs_selection(&view)
	testing.expect(t, selection.operation == .Document_Update && selection.version == 1 && selection.account == "writer")
	testing.expect_value(t, spec.docs_value(selection, .Document_Id), "D1")
	testing.expect_value(t, spec.docs_value(selection, .Json_File), DOCS_INPUT)
	n, exported := fp.export_source(&plan, source)
	testing.expect(t, exported && string(source[:n]) == DOCS_SOURCE)

	grant := rh.Docs_Grant{operation = .Document_Update, account = "writer", apply = DOCS_APPLY,
	                       confirm = DOCS_CONFIRM, read_grant = DOCS_INPUT, has_read = true}
	service := rh.Service_Grant(grant)
	testing.expect(t, rh.native_service_grant_matches(&service, op, native))
	testing.expect(t, !rh.native_service_grant_matches(&service, .Sheets, native))
	for wrong in ([?]rh.Docs_Grant{
		{.Document_Update, "writer", DOCS_APPLY, DOCS_CONFIRM, DOCS_INPUT, false},
		{.Document_Update, "writer", DOCS_APPLY, DOCS_CONFIRM, "/private/inputs/other.json", true},
		{.Document_Update, "writer", DOCS_APPLY, "", DOCS_INPUT, true},
		{.Document_Update, "reader", DOCS_APPLY, DOCS_CONFIRM, DOCS_INPUT, true},
		{.Document_Create, "writer", DOCS_APPLY, DOCS_CONFIRM, DOCS_INPUT, true},
	}) {
		mismatched := rh.Service_Grant(wrong)
		testing.expect(t, !rh.native_service_grant_matches(&mismatched, op, native))
	}
	swapped := view
	swapped.version = 0
	testing.expect(t, !rh.native_service_grant_matches(&service, op, swapped))
	swapped = view
	swapped.operands[swapped.count] = {.Text, "surplus", false}
	testing.expect(t, !rh.native_service_grant_matches(&service, op, swapped))
}

@(test)
saved_docs_selector_rejects_unrelated_rights :: proc(t: ^testing.T) {
	args := [?]string{"--store", "/private/runs", "--run-id", "3", "--catalog-snapshot", DOCS_TOKEN,
	                  "--authorize-launch", "--connector-grant", "docs.document_update@writer",
	                  "--connector-apply", DOCS_APPLY, "--connector-confirm", DOCS_CONFIRM,
	                  "--connector-read-grant", DOCS_INPUT, "", ""}
	_, parsed := rh.parse("run", args[:len(args)-2])
	if !testing.expect(t, parsed == .Ok) {return}
	for wrong in ([?][2]string{
		{"--connector-read-grant", DOCS_INPUT}, {"--connector-create-grant", "/private/inputs/other"},
		{"--connector-target", "D1"}, {"--connector-reader-grant", "document_get"},
	}) {
		args[len(args)-2], args[len(args)-1] = wrong[0], wrong[1]
		_, refused := rh.parse("run", args[:])
		testing.expect(t, refused == .Usage)
	}
}
