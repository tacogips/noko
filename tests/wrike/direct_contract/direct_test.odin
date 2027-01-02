package wrike_direct_contract

import "core:mem"
import "core:testing"
import directdoc "../../../odin/connectors/wrike/reader/direct"
import req "../../../odin/connectors/wrike/reader/request"

@(test)
roots_and_default_selections :: proc(t: ^testing.T) {
	cases := [?]struct {
		request: req.Request,
		document, variables: string,
	}{
		{
			{op = .Tasks_List, target = {.Account, "account-1"}},
			"query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { id title } pageInfo { resultCount nextPageToken } } }",
			`{"scope":{"accountId":"account-1"}}`,
		},
		{
			{op = .Tasks_Get, target = {.Task, "task-1"}},
			"query ($id: ID!) { task(id: $id) { id } }",
			`{"id":"task-1"}`,
		},
		{
			{op = .Folders_List, target = {.Space, "space-1"}},
			"query ($scope: ScopeInput!) { folders(scope: $scope) { id title } }",
			`{"scope":{"spaceId":"space-1"}}`,
		},
		{
			{op = .Folders_Get, target = {.Folder, "folder-1"}},
			"query ($id: ID!) { folder(id: $id) { id } }",
			`{"id":"folder-1"}`,
		},
		{
			{op = .Attachments_List, target = {.Task, "task-2"}},
			"query ($scope: ScopeInput!) { attachments(scope: $scope) { id name } }",
			`{"scope":{"taskId":"task-2"}}`,
		},
		{
			{op = .Attachments_Get, target = {.Attachment, "attachment-1"}},
			"query ($id: ID!) { attachment(id: $id) { id } }",
			`{"id":"attachment-1"}`,
		},
		{
			{op = .Attachments_Download, target = {.Attachment, "attachment-2"}, destination = "/exports/report.pdf"},
			"query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) { path byteCount contentType } }",
			`{"id":"attachment-2","destination":"/exports/report.pdf"}`,
		},
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for row in cases {
		doc, vars, ok := directdoc.build(row.request, "", a)
		if !testing.expect(t, ok) do continue
		testing.expect_value(t, doc, row.document)
		testing.expect_value(t, vars, row.variables)
	}
}

@(test)
selection_paging_and_escaping_bytes :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	cases := [?]struct {
		size: int,
		cursor, variables: string,
	}{
		{1000, "", `{"scope":{"projectId":"project-1"},"page":{"pageSize":1000}}`},
		{0, `next"\雪`, `{"scope":{"projectId":"project-1"},"page":{"nextPageToken":"next\"\\雪"}}`},
		{1, `next"\雪`, `{"scope":{"projectId":"project-1"},"page":{"pageSize":1,"nextPageToken":"next\"\\雪"}}`},
	}
	for row in cases {
		r := req.Request{
			op = .Tasks_List, target = {.Project, "project-1"},
			page_size = row.size, cursor = row.cursor,
			filters = {status = "Active", sub_tasks = false},
		}
		doc, vars, ok := directdoc.build(r, " id\n  label: title ", a)
		if !testing.expect(t, ok) do continue
		testing.expect_value(t, doc, "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes {  id\n  label: title  } pageInfo { resultCount nextPageToken } } }")
		testing.expect_value(t, vars, row.variables)
	}

	// The request constructor leaves destination safety to the reader.
	doc, vars, ok := directdoc.build({
		op = .Attachments_Download, target = {.Attachment, "attachment-1"},
		destination = "relative\"\\\nfile",
	}, " path ", a)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, doc, "query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) {  path  } }")
	testing.expect_value(t, vars, `{"id":"attachment-1","destination":"relative\"\\\nfile"}`)
}

@(test)
invalid_requests_are_refused :: proc(t: ^testing.T) {
	cases := [?]req.Request{
		{},
		{op = .Tasks_Create, target = {.Folder, "folder-1"}},
		{op = .Tasks_Get, target = {.Folder, "folder-1"}},
		{op = .Tasks_Get, target = {.Task, "task/1"}},
		{op = .Tasks_Get, target = {.Task, "task-1"}, page_size = 1},
		{op = .Tasks_List, target = {.Folder, "folder-1"}, page_size = 1001},
		{op = .Tasks_List, target = {.Folder, "folder-1"}, cursor = "bad\ncursor"},
		{op = .Tasks_List, target = {.Folder, "folder-1"}, filters = {status = "active"}},
		{op = .Attachments_Download, target = {.Attachment, "attachment-1"}},
		{op = .Attachments_Get, target = {.Attachment, "attachment-1"}, destination = "/exports/report.pdf"},
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for r in cases {
		_, _, ok := directdoc.build(r, "", a)
		testing.expect(t, !ok)
	}
}

@(test)
repeated_calls_keep_results_in_the_caller_arena :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	id := [2]u8{'f', '1'}
	selection := [5]u8{'i', 'd', ' ', ' ', ' '}
	r := req.Request{op = .Folders_List, target = {.Folder, string(id[:])}}
	doc, vars, ok := directdoc.build(r, string(selection[:]), a)
	if !testing.expect(t, ok) do return

	id[1] = '2'
	copy(selection[:], "title")
	next_doc, next_vars, next_ok := directdoc.build(r, string(selection[:]), a)
	if !testing.expect(t, next_ok) do return

	testing.expect_value(t, doc, "query ($scope: ScopeInput!) { folders(scope: $scope) { id    } }")
	testing.expect_value(t, vars, `{"scope":{"folderId":"f1"}}`)
	testing.expect_value(t, next_doc, "query ($scope: ScopeInput!) { folders(scope: $scope) { title } }")
	testing.expect_value(t, next_vars, `{"scope":{"folderId":"f2"}}`)
	testing.expect_value(t, string(id[:]), "f2")
	testing.expect_value(t, string(selection[:]), "title")
}

@(test)
allocation_failures_refuse_the_build :: proc(t: ^testing.T) {
	Fault :: struct {
		base: mem.Allocator,
		attempts, fail_at: int,
	}
	allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	                 old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		fault := (^Fault)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			fault.attempts += 1
			if fault.attempts == fault.fail_at {return nil, .Out_Of_Memory}
		}
		return fault.base.procedure(fault.base.data, mode, size, alignment, old, old_size, loc)
	}
	cases := [?]req.Request{
		{op = .Tasks_List, target = {.Folder, "folder-1"}, page_size = 1000, cursor = "next"},
		{op = .Attachments_Download, target = {.Attachment, "attachment-1"}, destination = "/exports/report.pdf"},
	}
	for r in cases {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		fault := Fault{base = mem.dynamic_arena_allocator(&arena)}
		_, _, ok := directdoc.build(r, "", {allocate, &fault})
		if !testing.expect(t, ok && fault.attempts > 1) do continue

		total := fault.attempts
		for fail_at in 1 ..= total {
			fault.attempts, fault.fail_at = 0, fail_at
			_, _, built := directdoc.build(r, "", {allocate, &fault})
			testing.expectf(t, fault.attempts >= fail_at && !built,
			                "%v allocation %d of %d must fail the build", r.op, fail_at, total)
		}
	}
}
