package documentocr_tests

import "core:mem"
import "base:runtime"
import "core:strings"
import "core:testing"
import fp "../../odin/flowplan"
import spec "../../odin/connectors/documentocr/spec"

@(private)
OCR_SOURCE_BEGIN :: `{"format":"noko-plan-2","id":"ocr","entryStepId":"start",` +
	`"steps":[{"id":"start","nodeId":"start"},{"id":"effect","nodeId":"target"}],` +
	`"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"effect"}}],` +
	`"nodes":[{"id":"start","kind":"literal","text":"ready"},{"id":"target","kind":"native","native":{`
@(private)
OCR_SOURCE_END :: `}}]}`
@(private)
OCR_TARGET_NODE :: fp.Node_Index(1)
@(private)
OCR_PROCESS :: `"op":"google-document-ocr.projects.locations.processors.process","account":"writer","version":"v1","project":"demo","location":"us","processor":"scanner","file":"/private/a.pdf","mimeType":"application/pdf","allowInputRead":true,"allowPaid":true`

@(test)
saved_documentocr_reopens_owned_operands :: proc(t: ^testing.T) {
	authored := OCR_SOURCE_BEGIN + OCR_PROCESS + `,"body":"{\"skipHumanReview\":true}"` + OCR_SOURCE_END
	bytes, err := make([]u8, len(authored), context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(bytes)
	copy(bytes, authored)
	plan, diagnostic := fp.compile(bytes, nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
	mem.zero_explicit(raw_data(bytes), len(bytes))
	op, typed, found := fp.native(&plan, OCR_TARGET_NODE)
	view, matches := typed.(fp.DocumentOCR_View)
	if !testing.expect(t, found && matches && op == .DocumentOCR) {return}
	testing.expect(t, view.selection.id == spec.ID.Process && view.selection.file == "/private/a.pdf" &&
		view.selection.mime == "application/pdf" && view.selection.body == `{"skipHumanReview":true}`)
	n, exported := fp.export_source(&plan, bytes)
	if !testing.expect(t, exported && n == len(authored) && string(bytes) == authored) {return}
	reopened, again := fp.compile(bytes, nil, context.allocator)
	defer fp.release(&reopened)
	if !testing.expect_value(t, again.code, fp.Code.None) {return}
	next_op, next, known := fp.native(&reopened, OCR_TARGET_NODE)
	next_view, next_matches := next.(fp.DocumentOCR_View)
	testing.expect(t, known && next_matches && next_op == op && next_view.selection == view.selection)
}

@(test)
saved_documentocr_refuses_malformed_fields_atomically :: proc(t: ^testing.T) {
	for row in ([?]struct{case_name, fields: string, code: fp.Code}{
		{"empty body", OCR_PROCESS + `,"body":""`, .Invalid_Value},
		{"raw document in process options", OCR_PROCESS + `,"body":"{\"rawDocument\":{}}"`, .Invalid_Value},
		{"duplicate input read", OCR_PROCESS + `,"allowInputRead":true`, .Duplicate_Key},
		{"surplus process operation ID", OCR_PROCESS + `,"operationId":"surplus"`, .Invalid_Value},
		{"all pages with a body cursor", `"op":"google-document-ocr.projects.locations.processors.dataset.listDocuments","account":"reader","version":"v1beta3","project":"demo","location":"us","processor":"scanner","allPages":true,"body":"{\"pageToken\":\"other\"}"`, .Invalid_Value},
		{"dataset operation at v1", `"op":"google-document-ocr.projects.locations.processors.dataset.listDocuments","account":"reader","version":"v1","project":"demo","location":"us","processor":"scanner"`, .Invalid_Value},
		{"wrong operation case", `"op":"google-document-ocr.projects.locations.processors.dataset.listdocuments","account":"reader","version":"v1beta3","project":"demo","location":"us","processor":"scanner"`, .Unsupported},
		{"noncanonical operation alias", `"op":"google-document-ocr.documentai.projects.locations.processors.dataset.listDocuments","account":"reader","version":"v1beta3","project":"demo","location":"us","processor":"scanner"`, .Unsupported},
	}) {
		authored, err := strings.concatenate({OCR_SOURCE_BEGIN, row.fields, OCR_SOURCE_END}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(authored)
		plan, diagnostic := fp.compile(transmute([]u8)authored, nil, context.allocator)
		defer fp.release(&plan)
		testing.expectf(t, diagnostic.code == row.code && diagnostic.phase == .Schema && plan == nil,
			"%s: expected schema %v with no plan, got %v/%v (plan published: %v)",
			row.case_name, row.code, diagnostic.phase, diagnostic.code, plan != nil)
	}

	// Preserve the old native-only graph as an entry rejection with valid operands.
	native_entry :: `{"format":"noko-plan-2","id":"ocr","entryStepId":"effect","steps":[{"id":"effect","nodeId":"target"}],"nodes":[{"id":"target","kind":"native","native":{` +
		OCR_PROCESS + OCR_SOURCE_END
	plan, diagnostic := fp.compile(transmute([]u8)string(native_entry), nil, context.allocator)
	defer fp.release(&plan)
	testing.expect_value(t, diagnostic.code, fp.Code.Invalid_Entry)
	testing.expect_value(t, diagnostic.phase, fp.Phase.Graph)
	testing.expect(t, plan == nil)

	// An effective entry override must enforce the same rule on the valid graph.
	source :: OCR_SOURCE_BEGIN + OCR_PROCESS + OCR_SOURCE_END
	input := fp.Effective_Input{options = {entry = "effect", deadline_ms = 2000}, host_steps = 256, host_width = 1}
	overridden, override_diagnostic := fp.compile_effective(transmute([]u8)string(source), &input, context.allocator)
	defer fp.release(&overridden)
	testing.expect_value(t, override_diagnostic.code, fp.Code.Invalid_Entry)
	testing.expect_value(t, override_diagnostic.phase, fp.Phase.Resolution)
	testing.expect(t, overridden == nil)
}

@(private)
OCR_Compile_Allocations :: struct {
	attempts, fail_at, live: int,
}

@(private)
ocr_compile_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	audit := (^OCR_Compile_Allocations)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		audit.attempts += 1
		if audit.attempts == audit.fail_at {return nil, .Out_Of_Memory}
	}
	result, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		if allocating {audit.live += 1}
		if mode == .Free && old_memory != nil {audit.live -= 1}
	}
	return result, err
}

@(test)
saved_documentocr_compile_failures_release_the_owner :: proc(t: ^testing.T) {
	authored := OCR_SOURCE_BEGIN + OCR_PROCESS + OCR_SOURCE_END
	source := transmute([]u8)string(authored)
	baseline: OCR_Compile_Allocations
	plan, diagnostic := fp.compile(source, nil, {procedure = ocr_compile_allocator, data = &baseline})
	fp.release(&plan)
	compiled := testing.expect_value(t, diagnostic.code, fp.Code.None)
	if !testing.expect(t, baseline.live == 0 && baseline.attempts > 0) || !compiled {return}
	for attempt in 1..=baseline.attempts {
		failure := OCR_Compile_Allocations{fail_at = attempt}
		result, failed := fp.compile(source, nil, {procedure = ocr_compile_allocator, data = &failure})
		testing.expect(t, result == nil && failed.code == .Out_Of_Memory)
		fp.release(&result)
		testing.expect_value(t, failure.live, 0)
	}
}
