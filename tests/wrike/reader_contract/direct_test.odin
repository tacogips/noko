package wrike_reader_contract

import "core:mem"
import "core:testing"
import reader "../../../odin/connectors/wrike/reader"

@(test)
direct_facade_keeps_builder_and_interpreter_contract :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	request := reader.Request{
		op = .Tasks_List, target = {.Folder, "folder-1"},
		page_size = 2, cursor = `next"\token`,
		filters = {status = "Active", sub_tasks = false},
	}
	doc, vars, built := reader.direct(r = request, selection = "label: title", allocator = a)
	if !testing.expect(t, built) do return
	testing.expect_value(t, doc, "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { label: title } pageInfo { resultCount nextPageToken } } }")
	testing.expect_value(t, vars, `{"scope":{"folderId":"folder-1"},"page":{"pageSize":2,"nextPageToken":"next\"\\token"}}`)

	query := reader.Query{document = doc, variables = vars, single = true}
	query.grants[.Tasks_List] = true
	testing.expect(t, reader.validate(query, "", a))

	bad_doc, bad_vars, formed := reader.direct(request, "unknownField", a)
	if !testing.expect(t, formed) do return
	query.document, query.variables = bad_doc, bad_vars
	testing.expect(t, !reader.validate(query, "", a))

	request.filters.status = "active"
	_, _, accepted := reader.direct(request, "", a)
	testing.expect(t, !accepted)
}

@(test)
catalog_backed_schema_validates_nested_objects_and_all_roots :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	cases := [?]struct {
		request:   reader.Request,
		selection: string,
		sink:      string,
		want:      bool,
	}{
		{{op = .Tasks_List, target = {.Account, "acct-1"}}, "id dates { start due workOnWeekends } customFields { id value } metadata { key value }", "", true},
		{{op = .Tasks_Get, target = {.Task, "task-1"}}, "id title dates { duration }", "", true},
		{{op = .Folders_List, target = {.Space, "space-1"}}, "id project { lead: authorId ownerIds contractType } metadata { key value }", "", true},
		{{op = .Folders_Get, target = {.Folder, "folder-1"}}, "id title project { startDate endDate }", "", true},
		{{op = .Attachments_List, target = {.Task, "task-1"}}, "id name contentType size width height", "", true},
		{{op = .Attachments_Get, target = {.Attachment, "att-1"}}, "id previewUrl url version", "", true},
		{{op = .Attachments_Download, target = {.Attachment, "att-1"}, destination = "/exports/out.pdf"}, "path byteCount contentType", "/exports/out.pdf", true},
		// Invalid nested field or bare object without child selection must fail.
		{{op = .Tasks_Get, target = {.Task, "task-1"}}, "id dates", "", false},
		{{op = .Folders_Get, target = {.Folder, "folder-1"}}, "id project { nonexistent }", "", false},
		{{op = .Attachments_Download, target = {.Attachment, "att-1"}, destination = "/exports/out.pdf"}, "path byteCount", "", false},
	}

	for row in cases {
		doc, vars, built := reader.direct(row.request, row.selection, a)
		if !testing.expect(t, built) do continue
		query := reader.Query{document = doc, variables = vars, single = true}
		query.grants[row.request.op] = true
		testing.expect_value(t, reader.validate(query, row.sink, a), row.want)
	}
}
