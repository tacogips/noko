package wrike_document_contract

import "core:bytes"
import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import reader "../../../odin/connectors/wrike/reader"
import spec "../../../odin/connectors/wrike/spec"
import plan "../../../odin/flowplan"

Vector :: struct {
	view: plan.Wrike_View,
	prefix, default_fields, suffix, explicit_fields: string,
}

// Frozen literals from db733bb15's reader/query.odin and spec/spec.odin.
// These expectations do not depend on the builder, spec table or Lean image.
tasks_list := Vector{
	view = {
		operation = .Tasks_List,
		options = #partial [spec.Option]string{.Project = "P", .Page_Size = "1000", .Cursor = "next+? x"},
		seen = #partial [spec.Option]bool{.Project = true, .Page_Size = true, .Cursor = true},
	},
	prefix = "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { ",
	default_fields = "id title",
	suffix = " } pageInfo { resultCount nextPageToken } } }",
	explicit_fields = " id title ",
}

tasks_get := Vector{
	view = {
		operation = .Tasks_Get,
		options = #partial [spec.Option]string{.ID = "T"},
		seen = #partial [spec.Option]bool{.ID = true},
	},
	prefix = "query ($id: ID!) { task(id: $id) { ",
	default_fields = "id",
	suffix = " } }",
	explicit_fields = " id title ",
}

other_vectors := [?]Vector{
	{
		view = {
			operation = .Folders_List,
			options = #partial [spec.Option]string{.Space = "S"},
			seen = #partial [spec.Option]bool{.Space = true},
		},
		prefix = "query ($scope: ScopeInput!) { folders(scope: $scope) { ",
		default_fields = "id title",
		suffix = " } }",
		explicit_fields = " id title ",
	},
	{
		view = {
			operation = .Folders_Get,
			options = #partial [spec.Option]string{.ID = "F"},
			seen = #partial [spec.Option]bool{.ID = true},
		},
		prefix = "query ($id: ID!) { folder(id: $id) { ",
		default_fields = "id",
		suffix = " } }",
		explicit_fields = " id title ",
	},
	{
		view = {
			operation = .Attachments_List,
			options = #partial [spec.Option]string{.Task = "T"},
			seen = #partial [spec.Option]bool{.Task = true},
		},
		prefix = "query ($scope: ScopeInput!) { attachments(scope: $scope) { ",
		default_fields = "id name",
		suffix = " } }",
		explicit_fields = " id name ",
	},
	{
		view = {
			operation = .Attachments_Get,
			options = #partial [spec.Option]string{.ID = "A"},
			seen = #partial [spec.Option]bool{.ID = true},
		},
		prefix = "query ($id: ID!) { attachment(id: $id) { ",
		default_fields = "id",
		suffix = " } }",
		explicit_fields = " id name ",
	},
	{
		view = {
			operation = .Attachments_Download,
			options = #partial [spec.Option]string{.ID = "A", .Destination = "/tmp/a", .Sink_Grant = "/tmp/a"},
			seen = #partial [spec.Option]bool{.ID = true, .Destination = true, .Sink_Grant = true},
		},
		prefix = "query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) { ",
		default_fields = "path byteCount contentType",
		suffix = " } }",
		explicit_fields = " path ",
	},
}

saved_view :: proc(vector: Vector, fields: string, seen: bool) -> plan.Wrike_View {
	view := vector.view
	view.version, view.account = 1, "reader"
	view.options[.Select], view.seen[.Select] = fields, seen
	return view
}

saved_read :: proc(t: ^testing.T, view: plan.Wrike_View) -> (spec.Selection, bool) {
	selection, ok := plan.wrike_selection(view)
	if !testing.expectf(t, ok, "%v: selection refused %d input bytes", view.operation, len(view.options[.Select])) {
		return {}, false
	}
	testing.expect_value(t, selection.seen[.Select], view.seen[.Select])
	testing.expectf(t, bytes.equal(transmute([]u8)selection.options[.Select], transmute([]u8)view.options[.Select]),
		"%v: selection did not preserve the supplied bytes", view.operation)
	return selection, testing.expectf(t, selection.mode == .Read, "%v: expected read mode", view.operation)
}

expect_document :: proc(t: ^testing.T, request: reader.Request, fields, insertion: string, vector: Vector) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	document, _, built := reader.direct(request, fields, mem.dynamic_arena_allocator(&arena))
	op := vector.view.operation
	if !testing.expectf(t, built, "%v: direct refused %d field bytes", op, len(fields)) do return

	doc := transmute([]u8)document
	start := len(vector.prefix)
	end := start + len(insertion)
	if !testing.expectf(t, len(doc) >= end, "%v: document too short for insertion [%d:%d]", op, start, end) do return

	testing.expectf(t, bytes.equal(doc[:start], transmute([]u8)vector.prefix),
		"%v: expected prefix %q before byte %d, got %q", op, vector.prefix, start, string(doc[:start]))
	testing.expectf(t, bytes.equal(doc[start:end], transmute([]u8)insertion),
		"%v: insertion bytes differ at [%d:%d]", op, start, end)
	testing.expectf(t, bytes.equal(doc[end:], transmute([]u8)vector.suffix),
		"%v: expected suffix %q at byte %d, got %q", op, vector.suffix, end, string(doc[end:]))
	testing.expectf(t, len(doc) == end + len(vector.suffix),
		"%v: document length %d, expected %d", op, len(doc), end + len(vector.suffix))
}

expect_saved_document :: proc(t: ^testing.T, vector: Vector, fields, insertion: string, seen: bool) {
	selection, parsed := saved_read(t, saved_view(vector, fields, seen))
	if !parsed do return
	request, ok := operands.direct_request(&selection)
	if !testing.expectf(t, ok, "%v: direct request refused the saved operands", vector.view.operation) do return
	expect_document(t, request, selection.options[.Select], insertion, vector)
}

expect_selection_refused :: proc(t: ^testing.T, vector: Vector, fields: string, seen: bool) {
	_, ok := plan.wrike_selection(saved_view(vector, fields, seen))
	testing.expectf(t, !ok, "%v: selection accepted %d bytes with Select seen=%v",
		vector.view.operation, len(fields), seen)
}

expect_select_presence :: proc(t: ^testing.T, vector: Vector) {
	expect_saved_document(t, vector, vector.explicit_fields, vector.explicit_fields, true)
	expect_selection_refused(t, vector, "", true)
	expect_selection_refused(t, vector, vector.explicit_fields, false)
}

@(test)
tasks_list_default_document :: proc(t: ^testing.T) {
	expect_saved_document(t, tasks_list, "", tasks_list.default_fields, false)
}

@(test)
tasks_get_default_document :: proc(t: ^testing.T) {
	expect_saved_document(t, tasks_get, "", tasks_get.default_fields, false)
}

@(test)
folder_and_attachment_default_documents :: proc(t: ^testing.T) {
	for vector in other_vectors {
		expect_saved_document(t, vector, "", vector.default_fields, false)
	}
}

@(test)
documents_preserve_select_presence :: proc(t: ^testing.T) {
	expect_select_presence(t, tasks_list)
	expect_select_presence(t, tasks_get)
	for vector in other_vectors {
		expect_select_presence(t, vector)
	}
}

@(test)
task_documents_copy_malformed_bytes :: proc(t: ^testing.T) {
	comment := [?]u8{0x69, 0x64, 0x20, 0x23, 0xff, 0x00, 0x0d, 0x0a}
	quoted := [?]u8{0x22, 0xc3, 0x28, 0x22}
	for vector in ([?]Vector{tasks_list, tasks_get}) {
		for fields in ([?]string{string(comment[:]), string(quoted[:])}) {
			expect_saved_document(t, vector, fields, fields, true)
		}
	}
}

@(test)
task_documents_at_saved_select_lengths :: proc(t: ^testing.T) {
	padded: [4097]u8
	padded[0], padded[1] = 'i', 'd'
	for &value in padded[2:] {
		value = ' '
	}
	for vector in ([?]Vector{tasks_list, tasks_get}) {
		expect_saved_document(t, vector, "x", "x", true)
		for length in ([?]int{4095, 4096}) {
			fields := string(padded[:length])
			expect_saved_document(t, vector, fields, fields, true)
		}
		expect_selection_refused(t, vector, string(padded[:]), true)
	}
}

@(test)
direct_builds_at_document_length_boundary :: proc(t: ^testing.T) {
	selection, parsed := saved_read(t, saved_view(tasks_get, "", false))
	if !parsed do return
	request, ok := operands.direct_request(&selection)
	if !testing.expect(t, ok) do return

	// The direct builder accepts these insertions outside the saved domain.
	frame_length := len(tasks_get.prefix) + len(tasks_get.suffix)
	repeated: [65537]u8
	for &value in repeated[:] {
		value = 'x'
	}
	for length in ([?]int{65535, 65536, 65537}) {
		fields := string(repeated[:length - frame_length])
		expect_document(t, request, fields, fields, tasks_get)
	}
}
