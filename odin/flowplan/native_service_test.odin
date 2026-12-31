#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
SERVICE_SOURCES :: [3]string{
	NATIVE_BEGIN + `{"op":"wrike.tasks.get","version":1,"account":"reader","operands":{"id":"T","select":"id title"}}` + NATIVE_END,
	NATIVE_BEGIN + `{"op":"resend.receiving.get","version":1,"account":"reader","id":"incoming"}` + NATIVE_END,
	NATIVE_BEGIN + `{"op":"google-document-ocr.projects.locations.processors.list","version":"v1","account":"reader","project":"project","location":"us"}` + NATIVE_END,
}

@(test)
native_service_projections_own_source_and_reject_wrong_arms :: proc(t: ^testing.T) {
	tags := [3]Native_Op{.Wrike, .Resend, .DocumentOCR}
	families := [3]string{"wrike", "resend", "google-document-ocr"}
	for source, i in SERVICE_SOURCES {
		input, err := make([]u8, len(source), context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(input)
		copy(input, source)
		plan, diagnostic := compile(input, nil, context.allocator)
		defer release(&plan)
		if !testing.expect_value(t, diagnostic.code, Code.None) {return}
		if !testing.expect_value(t, admit(&plan, {roles = {.Compute}, kinds = {.Native}}).code, Code.None) {return}
		for j in 0..<len(input) {input[j] = 'x'}
		size, exported := export_source(&plan, input)
		if !testing.expect(t, exported && size == len(source) && string(input) == source) {return}
		reopened, again := compile(input, nil, context.allocator)
		defer release(&reopened)
		if !testing.expect_value(t, again.code, Code.None) {return}
		op, view, projected := native(&reopened, 1)
		testing.expect(t, projected && op == tags[i] && native_op_name(op) == families[i])
		switch row in view {
		case Wrike_View:
			testing.expect(t, row.account == "reader" && row.options[.ID] == "T" && row.options[.Select] == "id title")
		case Resend_View:
			testing.expect(t, row.account == "reader" && row.target == "incoming")
		case DocumentOCR_View:
			s := row.selection
			testing.expect(t, s.account == "reader" && s.project == "project" && s.location == "us" && s.version == .V1)
		case Public_Search_View, Public_Page_View, Home_View, Google_Service_View,
		     Gmail_View, Docs_View, Sheets_View, Drive_View,
		     Calendar_View, Gmail_Action_View, X_View, YouTube_View,
		     Thread_View, Instagram_View, TikTok_Business_View, Google_Marketing_View,
		     Google_Analytics_View, Meta_Marketing_View:
			testing.expect(t, false, "unexpected native operand family")
		case:
			testing.expect(t, false, "unexpected native operand family")
		}
		record := &backing(&reopened).natives[1]
		original := record^
		for wrong in tags {
			if wrong == op {continue}
			record.op = wrong
			refused, empty, ok := native(&reopened, 1)
			testing.expect(t, !ok && refused == .Invalid && empty == nil)
		}
		record^ = original
		record.operands = nil
		_, empty, ok := native(&reopened, 1)
		testing.expect(t, !ok && empty == nil)
		record^ = original
	}
}

@(test)
native_service_schema_and_graph_are_closed :: proc(t: ^testing.T) {
	for raw in ([]string{
		`{"op":"wrike.tasks.get","version":1,"account":"bad@account","operands":{"id":"T"}}`,
		`{"op":"wrike.tasks.get","version":1,"account":"reader","operands":{"id":"T","\u0069d":"U"}}`,
		`{"op":"wrike.tasks.get","version":2,"account":"reader","operands":{"id":"T"}}`,
		`{"op":"resend.emails.get","version":1,"account":"reader","id":"M","readGrant":"/input"}`,
		`{"op":"google-document-ocr.projects.locations.processors.dataset.listDocuments","version":"v1","account":"reader","project":"p","location":"us","processor":"p"}`,
	}) {
		source, err := strings.concatenate({NATIVE_BEGIN, raw, NATIVE_END}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		testing.expect(t, plan == nil && d.code != .None)
	}
	// An unused native, a mixed used native and a reused selected node
	// must each be refused independently.
	extra_node :: `},{"id":"other","kind":"native","native":{"op":"public.page","url":"https://example.org/"}}`
	variants := []string{
		NATIVE_BEGIN + `{"op":"resend.emails.get","version":1,"account":"reader","id":"M"}` +
			extra_node + `],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`,
		NATIVE_BEGIN + `{"op":"resend.emails.get","version":1,"account":"reader","id":"M"}` +
			extra_node + `],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"},{"id":"r","nodeId":"other"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"r"}}]}`,
		NATIVE_BEGIN + `{"op":"resend.emails.get","version":1,"account":"reader","id":"M"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"},{"id":"r","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"r"}}]}`,
	}
	for variant, i in variants {
		plan, d := compile(transmute([]u8)variant, nil, context.allocator)
		defer release(&plan)
		testing.expect(t, plan == nil && d.code == (.Unused_Node if i == 0 else .Unsupported))
	}
}

@(test)
native_service_allocation_failures_return_no_owner :: proc(t: ^testing.T) {
	for source in SERVICE_SOURCES {
		audit: Compile_Allocation_Audit
		a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
		plan, d := compile(transmute([]u8)source, nil, a)
		testing.expect(t, plan != nil && d.code == .None)
		release(&plan)
		testing.expect_value(t, audit.live, 0)
		for failure in 1..=audit.attempts {
			fault := Compile_Allocation_Audit{fail_at = failure}
			failing := mem.Allocator{procedure = compile_audit_allocator, data = &fault}
			refused, reason := compile(transmute([]u8)source, nil, failing)
			testing.expect(t, refused == nil && reason.code == .Out_Of_Memory)
			release(&refused)
			testing.expect_value(t, fault.live, 0)
		}
	}
}
