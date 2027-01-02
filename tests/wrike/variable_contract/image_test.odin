package wrike_variable_contract

import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"
import spec "../../../odin/connectors/wrike/spec"
import plan "../../../odin/flowplan"

Operand :: struct {option: spec.Option, value: string}

set_operand :: proc(view: ^plan.Wrike_View, option: spec.Option, value: string) {
	view.options[option], view.seen[option] = value, true
}

saved :: proc(op: spec.ID, options: ..Operand) -> plan.Wrike_View {
	view := plan.Wrike_View{version = 1, operation = op, account = "demo"}
	for item in options do set_operand(&view, item.option, item.value)
	return view
}

saved_request :: proc(t: ^testing.T, view: plan.Wrike_View, want: req.Request) -> (req.Request, string, bool) {
	selection, selected := plan.wrike_selection(view)
	if !testing.expectf(t, selected, "%v: saved selection refused", view.operation) do return {}, "", false
	testing.expect_value(t, selection.mode, spec.Mode.Read)
	testing.expect_value(t, selection.op, view.operation)
	testing.expect_value(t, selection.account, "demo")
	for grant, op in selection.grants {
		testing.expectf(t, grant == (op == view.operation), "%v: unexpected grant bit for %v", view.operation, op)
	}
	for value, option in view.options {
		// The saved profile and matching grant are inserted by wrike_selection.
		if option == .Account || option == .Grant do continue
		testing.expectf(t, selection.options[option] == value && selection.seen[option] == view.seen[option],
			"%v: %v lost its saved value or presence bit", view.operation, option)
	}
	testing.expect(t, selection.seen[.Account] && selection.seen[.Grant])
	testing.expect_value(t, selection.options[.Account], "demo")
	testing.expect_value(t, selection.options[.Grant], "")

	request, formed := operands.direct_request(&selection)
	if !testing.expectf(t, formed, "%v: saved request refused", view.operation) do return {}, "", false
	testing.expect(t, req.valid(request))
	testing.expect_value(t, request.op, want.op)
	testing.expect_value(t, request.target.kind, want.target.kind)
	testing.expect_value(t, request.target.id, want.target.id)
	testing.expect_value(t, request.page_size, want.page_size)
	testing.expect_value(t, request.cursor, want.cursor)
	testing.expect_value(t, request.destination, want.destination)
	f := request.filters
	testing.expect(t, f.status == "" && f.importance == "" && f.title == "" && f.responsibles == nil &&
		f.sub_tasks == nil && f.descendants == nil && f.deleted == nil && f.versions == nil && f.with_urls == nil &&
		f.permalink == "" && f.metadata == "" && f.start == "" && f.end == "" && f.created_date == "")
	return request, selection.options[.Select], true
}

expect_image :: proc(t: ^testing.T, request: req.Request, fields, literal: string, byte_count: int) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	// Both outputs borrow this arena, including the dynamic variable buffer.
	_, variables, built := reader.direct(request, fields, mem.dynamic_arena_allocator(&arena))
	if !testing.expectf(t, built, "%v: direct refused the typed request", request.op) do return
	testing.expectf(t, variables == literal, "%v/%v with %d Select bytes: variable bytes differ; got %q, want %q",
		request.op, request.target.kind, len(fields), variables, literal)
	testing.expectf(t, len(variables) == byte_count, "%v/%v: got %d variable bytes, want %d",
		request.op, request.target.kind, len(variables), byte_count)
}

expect_saved_image :: proc(t: ^testing.T, view: plan.Wrike_View, want: req.Request, literal: string, byte_count: int) {
	request, fields, formed := saved_request(t, view, want)
	if formed do expect_image(t, request, fields, literal, byte_count)
}

Image :: struct {
	view: plan.Wrike_View,
	request: req.Request,
	literal: string,
	byte_count: int,
	explicit_fields: string,
}

// Every complete object is authored independently of the constructor and the proof.
images :: proc() -> [15]Image {
	return {
		{saved(.Tasks_List, {.Tenant, "X"}), {op = .Tasks_List, target = {.Account, "X"}},
			`{"scope":{"accountId":"X"}}`, 27, " id title "},
		{saved(.Tasks_List, {.Folder, "F"}, {.Page_Size, "1"}), {op = .Tasks_List, target = {.Folder, "F"}, page_size = 1},
			`{"scope":{"folderId":"F"},"page":{"pageSize":1}}`, 48, " id title "},
		{saved(.Tasks_List, {.Space, "S"}, {.Cursor, `a"b\c`}), {op = .Tasks_List, target = {.Space, "S"}, cursor = `a"b\c`},
			`{"scope":{"spaceId":"S"},"page":{"nextPageToken":"a\"b\\c"}}`, 60, " id title "},
		{saved(.Tasks_List, {.Project, "P"}, {.Page_Size, "1000"}, {.Cursor, "next+? x"}),
			{op = .Tasks_List, target = {.Project, "P"}, page_size = 1000, cursor = "next+? x"},
			`{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"next+? x"}}`, 79, " id title "},
		{saved(.Tasks_Get, {.ID, "T"}), {op = .Tasks_Get, target = {.Task, "T"}},
			`{"id":"T"}`, 10, " id title "},
		{saved(.Folders_List, {.Space, "S"}), {op = .Folders_List, target = {.Space, "S"}},
			`{"scope":{"spaceId":"S"}}`, 25, " id title "},
		{saved(.Folders_Get, {.ID, "F"}), {op = .Folders_Get, target = {.Folder, "F"}},
			`{"id":"F"}`, 10, " id title "},
		{saved(.Attachments_List, {.Task, "T"}), {op = .Attachments_List, target = {.Task, "T"}},
			`{"scope":{"taskId":"T"}}`, 24, " id name "},
		{saved(.Attachments_Get, {.ID, "A"}), {op = .Attachments_Get, target = {.Attachment, "A"}},
			`{"id":"A"}`, 10, " id name "},
		{saved(.Attachments_Download, {.ID, "A"}, {.Destination, `/tmp/a"b\c`}, {.Sink_Grant, `/tmp/a"b\c`}),
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = `/tmp/a"b\c`},
			`{"id":"A","destination":"/tmp/a\"b\\c"}`, 39, " path "},
		{saved(.Folders_List, {.Tenant, "X"}), {op = .Folders_List, target = {.Account, "X"}},
			`{"scope":{"accountId":"X"}}`, 27, " id title "},
		{saved(.Folders_List, {.Folder, "F"}), {op = .Folders_List, target = {.Folder, "F"}},
			`{"scope":{"folderId":"F"}}`, 26, " id title "},
		{saved(.Attachments_List, {.Tenant, "X"}), {op = .Attachments_List, target = {.Account, "X"}},
			`{"scope":{"accountId":"X"}}`, 27, " id name "},
		{saved(.Attachments_List, {.Folder, "F"}), {op = .Attachments_List, target = {.Folder, "F"}},
			`{"scope":{"folderId":"F"}}`, 26, " id name "},
		{saved(.Attachments_List, {.Project, "P"}), {op = .Attachments_List, target = {.Project, "P"}},
			`{"scope":{"projectId":"P"}}`, 27, " id name "},
	}
}

@(test)
saved_literal_images :: proc(t: ^testing.T) {
	comment := [?]u8{0x69, 0x64, 0x20, 0x23, 0xff, 0x00, 0x0d, 0x0a}
	quoted := [?]u8{0x22, 0xc3, 0x28, 0x22}
	for row in images() {
		expect_saved_image(t, row.view, row.request, row.literal, row.byte_count)
		for fields in ([?]string{row.explicit_fields, string(comment[:]), string(quoted[:])}) {
			view := row.view
			set_operand(&view, .Select, fields)
			expect_saved_image(t, view, row.request, row.literal, row.byte_count)
		}
	}
}
