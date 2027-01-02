package wrike_variable_contract

import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"
import plan "../../../odin/flowplan"

expect_selection_refusal :: proc(t: ^testing.T, label: string, view: plan.Wrike_View) {
	_, selected := plan.wrike_selection(view)
	testing.expectf(t, !selected, "%s: saved selection unexpectedly accepted", label)
}

expect_request_refusal :: proc(t: ^testing.T, label: string, view: plan.Wrike_View) {
	selection, selected := plan.wrike_selection(view)
	if !testing.expectf(t, selected && selection.mode == .Read, "%s: expected a saved read selection", label) do return
	_, formed := operands.direct_request(&selection)
	// A refused request can contain a populated target and other operands.
	testing.expectf(t, !formed, "%s: saved request unexpectedly accepted", label)
}

@(test)
saved_selection_guards :: proc(t: ^testing.T) {
	base := saved(.Tasks_List, {.Tenant, "X"})
	view := base
	view.version = 0
	expect_selection_refusal(t, "version", view)
	view = base
	view.account = "Demo"
	expect_selection_refusal(t, "profile syntax", view)

	for item in ([?]Operand{{.Tenant, ""}, {.Select, ""}, {.Page_Size, ""}, {.Cursor, ""}}) {
		view = base
		set_operand(&view, item.option, item.value)
		expect_selection_refusal(t, "seen empty", view)
	}
	for item in ([?]Operand{{.Folder, "F"}, {.Select, "id"}, {.Page_Size, "1"}, {.Cursor, "x"},
		{.Destination, "/a"}, {.Sink_Grant, "/a"}}) {
		view = base
		view.options[item.option] = item.value
		expect_selection_refusal(t, "hidden operand", view)
	}
	for fields in ([?]string{"}", "{id", "# unterminated comment", `"unterminated`}) {
		view = base
		set_operand(&view, .Select, fields)
		expect_selection_refusal(t, "Select containment", view)
	}

	for row in ([?]struct {label: string, view: plan.Wrike_View}{
		{"zero scopes", saved(.Tasks_List)},
		{"two scopes", saved(.Tasks_List, {.Tenant, "X"}, {.Folder, "F"})},
		{"list with ID", saved(.Tasks_List, {.Tenant, "X"}, {.ID, "T"})},
		{"task list with task scope", saved(.Tasks_List, {.Task, "T"})},
		{"folder list with project scope", saved(.Folders_List, {.Project, "P"})},
		{"folder list with task scope", saved(.Folders_List, {.Task, "T"})},
		{"attachment list with space scope", saved(.Attachments_List, {.Space, "S"})},
		{"get without ID", saved(.Tasks_Get)},
		{"get with scope", saved(.Tasks_Get, {.ID, "T"}, {.Tenant, "X"})},
		{"forbidden size", saved(.Folders_List, {.Folder, "F"}, {.Page_Size, "1"})},
		{"forbidden cursor", saved(.Attachments_Get, {.ID, "A"}, {.Cursor, "x"})},
		{"download without sink", saved(.Attachments_Download, {.ID, "A"}, {.Destination, "/a"})},
		{"download without destination", saved(.Attachments_Download, {.ID, "A"}, {.Sink_Grant, "/a"})},
		{"download without destination or sink", saved(.Attachments_Download, {.ID, "A"})},
		{"extra sink", saved(.Attachments_Get, {.ID, "A"}, {.Sink_Grant, "/a"})},
		{"extra destination and sink", saved(.Attachments_Get, {.ID, "A"}, {.Destination, "/a"}, {.Sink_Grant, "/a"})},
	}) {
		expect_selection_refusal(t, row.label, row.view)
	}
}

@(test)
saved_identifier_guards :: proc(t: ^testing.T) {
	expect_saved_image(t, saved(.Tasks_Get, {.ID, "Az09-_"}),
		{op = .Tasks_Get, target = {.Task, "Az09-_"}}, `{"id":"Az09-_"}`, 15)

	id_bytes: [513]u8
	for &b in id_bytes do b = 'i'
	id := string(id_bytes[:512])
	expected: [521]u8
	copy(expected[:], `{"id":"`)
	for &b in expected[7:519] do b = 'i'
	copy(expected[519:], `"}`)
	expect_saved_image(t, saved(.Tasks_Get, {.ID, id}), {op = .Tasks_Get, target = {.Task, id}},
		string(expected[:]), 521)

	expect_selection_refusal(t, "empty ID", saved(.Tasks_Get, {.ID, ""}))
	for bad in ([?]string{string(id_bytes[:]), "a.b", "a/b", "a b", "é", `a"b`, `a\b`}) {
		expect_request_refusal(t, "invalid identifier", saved(.Tasks_Get, {.ID, bad}))
		expect_request_refusal(t, "invalid scope identifier", saved(.Tasks_List, {.Tenant, bad}))
	}
}

@(test)
public_direct_request_guard :: proc(t: ^testing.T) {
	// These typed inputs bypass saved selection and operand construction.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	for row in ([?]req.Request{
		{},
		{op = .Tasks_List, target = {.Task, "T"}},
		{op = .Folders_Get, target = {.Task, "T"}},
		{op = .Tasks_Get, target = {.Task, ""}},
		{op = .Tasks_List, target = {.Account, "X"}, page_size = -1},
		{op = .Tasks_List, target = {.Account, "X"}, page_size = 1001},
		{op = .Folders_List, target = {.Folder, "F"}, page_size = 1},
		{op = .Folders_List, target = {.Folder, "F"}, cursor = "x"},
		{op = .Tasks_List, target = {.Account, "X"}, cursor = "a\nb"},
		{op = .Attachments_Download, target = {.Attachment, "A"}},
		{op = .Attachments_Get, target = {.Attachment, "A"}, destination = "/a"},
		{op = .Tasks_List, target = {.Account, "X"}, filters = {status = "Wrong"}},
	}) {
		testing.expect(t, !req.valid(row))
		document, variables, built := reader.direct(row, "", allocator)
		testing.expectf(t, !built && document == "" && variables == "", "%v: invalid direct request returned output", row)
	}
}

@(test)
public_direct_outside_saved_domain :: proc(t: ^testing.T) {
	unsafe := req.Request{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/../a"}
	filtered := req.Request{op = .Tasks_List, target = {.Account, "X"},
		filters = {status = "Active", title = "ignored", sub_tasks = false}}
	testing.expect(t, req.valid(unsafe))
	testing.expect(t, req.valid(filtered))
	expect_image(t, unsafe, "", `{"id":"A","destination":"/../a"}`, 32)
	expect_image(t, filtered, "", `{"scope":{"accountId":"X"}}`, 27)

	malformed := req.Request{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/\xff\n\x7f"}
	testing.expect(t, req.valid(malformed))
	expect_image(t, malformed, "", `{"id":"A","destination":"/�\n\u007f"}`, 39)
}
