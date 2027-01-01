package wrike_reader_contract

import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import reader "../../../odin/connectors/wrike/reader"
import spec "../../../odin/connectors/wrike/spec"

@(test)
direct_request_uses_reader_alias_and_paging :: proc(t: ^testing.T) {
	args := [?]string{
		"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--project-id", "project-1",
		"--page-size", "1000", "--cursor", "next+? x",
	}
	selection, parsed := spec.parse(args[:])
	if !testing.expect(t, parsed) do return
	result, accepted := operands.direct_request(&selection)
	if !testing.expect(t, accepted) do return
	request: reader.Request = result
	testing.expect(t, reader.valid(request))
	testing.expect_value(t, request.target.kind, spec.Target_Kind.Project)
	testing.expect_value(t, request.page_size, 1000)
	testing.expect_value(t, request.cursor, "next+? x")

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	document, variables, built := reader.direct(request, "", a)
	if !testing.expect(t, built) do return
	testing.expect_value(t, document, "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { id title } pageInfo { resultCount nextPageToken } } }")
	testing.expect_value(t, variables, `{"scope":{"projectId":"project-1"},"page":{"pageSize":1000,"nextPageToken":"next+? x"}}`)
	query := reader.Query{document = document, variables = variables, grants = selection.grants, single = true}
	testing.expect(t, reader.validate(query, "", a))
	testing.expect(t, !reader.validate(query, "/exports/report.pdf", a))
	query.grants[.Tasks_List] = false
	testing.expect(t, !reader.validate(query, "", a))
	query.grants[.Tasks_Get] = true
	testing.expect(t, !reader.validate(query, "", a))

	request.filters = reader.Filters{status = "Active", importance = "High", sub_tasks = false}
	testing.expect(t, reader.status_valid(request.filters.status))
	testing.expect(t, reader.importance_valid(request.filters.importance))
	path, params, body, formed := reader.build(request, request.cursor, request.page_size, a)
	if !testing.expect(t, formed) do return
	testing.expect_value(t, path, "/folders/project-1/tasks")
	testing.expect_value(t, params, "pageSize=1000&nextPageToken=next%2B%3F%20x&status=Active&importance=High&subTasks=false")
	testing.expect_value(t, body, "")
	request.filters.status = "active"
	testing.expect(t, !reader.status_valid(request.filters.status))
	testing.expect(t, !reader.valid(request))
}

@(test)
lookup_request_uses_reader_alias_and_closed_schema :: proc(t: ^testing.T) {
	result, accepted := operands.lookup_request(.Folders_Update, {.Folder, "folder-2"})
	if !testing.expect(t, accepted) do return
	request: reader.Request = result
	testing.expect(t, reader.valid(request))
	testing.expect_value(t, request.op, spec.ID.Folders_Get)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	document, variables, built := reader.direct(request, "id project { lead: authorId }", a)
	if !testing.expect(t, built) do return
	testing.expect_value(t, document, "query ($id: ID!) { folder(id: $id) { id project { lead: authorId } } }")
	testing.expect_value(t, variables, `{"id":"folder-2"}`)
	query := reader.Query{document = document, variables = variables, single = true}
	query.grants[.Folders_Get] = true
	testing.expect(t, reader.validate(query, "", a))
	query.grants[.Folders_Get] = false
	query.grants[.Folders_List] = true
	testing.expect(t, !reader.validate(query, "", a))

	path, params, body, formed := reader.build(request, "", 0, a)
	if !testing.expect(t, formed) do return
	testing.expect_value(t, path, "/folders/folder-2")
	testing.expect_value(t, params, "")
	testing.expect_value(t, body, "")

	invalid_document, invalid_variables, invalid_built := reader.direct(request, "id project", a)
	if !testing.expect(t, invalid_built) do return
	query.document, query.variables = invalid_document, invalid_variables
	query.grants[.Folders_Get], query.grants[.Folders_List] = true, false
	testing.expect(t, !reader.validate(query, "", a))
}

@(test)
download_requires_operation_grant_and_sink :: proc(t: ^testing.T) {
	args := [?]string{
		"attachments.download", "--account", "reader-a", "--grant", "attachments.download",
		"--id", "attachment-1", "--destination", "/exports/report.pdf",
		"--sink-grant", "/exports/report.pdf",
	}
	selection, parsed := spec.parse(args[:])
	if !testing.expect(t, parsed) do return
	request, accepted := operands.direct_request(&selection)
	if !testing.expect(t, accepted) do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	document, variables, built := reader.direct(request, "", a)
	if !testing.expect(t, built) do return
	testing.expect_value(t, document, "query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) { path byteCount contentType } }")
	testing.expect_value(t, variables, `{"id":"attachment-1","destination":"/exports/report.pdf"}`)
	query := reader.Query{document = document, variables = variables, grants = selection.grants, single = true}
	sink := selection.options[.Sink_Grant]
	testing.expect(t, reader.validate(query, sink, a))
	testing.expect(t, !reader.validate(query, "", a))
	query.variables = `{"id":"attachment-1","destination":"/exports/../report.pdf"}`
	testing.expect(t, !reader.validate(query, sink, a))
	query.variables = variables
	query.grants[.Attachments_Download], query.grants[.Attachments_Get] = false, true
	testing.expect(t, !reader.validate(query, sink, a))

	path, params, body, formed := reader.build(request, "", 0, a)
	if !testing.expect(t, formed) do return
	testing.expect_value(t, path, "/attachments/attachment-1/download")
	testing.expect_value(t, params, "")
	testing.expect_value(t, body, "")
}
