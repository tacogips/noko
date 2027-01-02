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
