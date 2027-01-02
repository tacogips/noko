package wrike_request_contract

import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import req "../../../odin/connectors/wrike/reader/request"
import spec "../../../odin/connectors/wrike/spec"

@(test)
direct_targets :: proc(t: ^testing.T) {
	cases := [?]struct {
		command, flag, id: string,
		op: spec.ID,
		kind: spec.Target_Kind,
	}{
		{"tasks.list", "--tenant", "account-1", .Tasks_List, .Account},
		{"tasks.list", "--folder-id", "folder-1", .Tasks_List, .Folder},
		{"tasks.list", "--project-id", "project-1", .Tasks_List, .Project},
		{"tasks.list", "--space-id", "space-1", .Tasks_List, .Space},
		{"tasks.get", "--id", "task-1", .Tasks_Get, .Task},
		{"folders.list", "--tenant", "account-1", .Folders_List, .Account},
		{"folders.list", "--folder-id", "folder-1", .Folders_List, .Folder},
		{"folders.list", "--space-id", "space-1", .Folders_List, .Space},
		{"folders.get", "--id", "folder-1", .Folders_Get, .Folder},
		{"attachments.list", "--tenant", "account-1", .Attachments_List, .Account},
		{"attachments.list", "--folder-id", "folder-1", .Attachments_List, .Folder},
		{"attachments.list", "--project-id", "project-1", .Attachments_List, .Project},
		{"attachments.list", "--task-id", "task-1", .Attachments_List, .Task},
		{"attachments.get", "--id", "attachment-1", .Attachments_Get, .Attachment},
	}
	for row in cases {
		args := [?]string{row.command, "--account", "reader-a", "--grant", row.command, row.flag, row.id}
		selection, parsed := spec.parse(args[:])
		if !testing.expect(t, parsed) do continue
		testing.expect(t, selection.grants[row.op])
		result, built := operands.direct_request(&selection)
		if !testing.expect(t, built) do continue
		request: req.Request = result
		testing.expect(t, req.valid(request))
		testing.expect_value(t, request.op, row.op)
		testing.expect_value(t, request.target.kind, row.kind)
		testing.expect_value(t, request.target.id, row.id)
		testing.expect_value(t, request.page_size, 0)
		testing.expect_value(t, request.cursor, "")
		testing.expect_value(t, request.destination, "")
	}
}

@(test)
direct_target_and_page_refusals :: proc(t: ^testing.T) {
	cases := [?][]string{
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--folder-id", "f1", "--space-id", "s1"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--folder-id", "f1", "--id", "t1"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--task-id", "t1"},
		{"folders.list", "--account", "reader-a", "--grant", "folders.list", "--project-id", "p1"},
		{"attachments.list", "--account", "reader-a", "--grant", "attachments.list", "--space-id", "s1"},
		{"tasks.get", "--account", "reader-a", "--grant", "tasks.get", "--id", "t1", "--folder-id", "f1"},
		{"tasks.get", "--account", "reader-a", "--grant", "tasks.get", "--id", "t/1"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--tenant", "a1", "--page-size", "0"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--tenant", "a1", "--page-size", "1001"},
		{"tasks.list", "--account", "reader-a", "--grant", "tasks.list", "--tenant", "a1", "--cursor", "bad\ncursor"},
		{"folders.list", "--account", "reader-a", "--grant", "folders.list", "--tenant", "a1", "--page-size", "1"},
	}
	for args in cases {
		selection, parsed := spec.parse(args)
		if !testing.expect(t, parsed) do continue
		_, built := operands.direct_request(&selection)
		testing.expect(t, !built)
	}

	_, missing := spec.parse({"tasks.get", "--account", "reader-a", "--id", "t1"})
	_, wrong := spec.parse({"tasks.get", "--account", "reader-a", "--grant", "folders.get", "--id", "t1"})
	_, extra := spec.parse({"tasks.get", "--account", "reader-a", "--grant", "tasks.get", "--grant", "folders.get", "--id", "t1"})
	testing.expect(t, !missing)
	testing.expect(t, !wrong)
	testing.expect(t, !extra)
}

@(test)
download_requires_matching_safe_sink :: proc(t: ^testing.T) {
	args := [?]string{
		"attachments.download", "--account", "reader-a", "--grant", "attachments.download",
		"--id", "attachment-1", "--destination", "/exports/report.pdf",
		"--sink-grant", "/exports/report.pdf",
	}
	selection, parsed := spec.parse(args[:])
	if !testing.expect(t, parsed) do return
	request, built := operands.direct_request(&selection)
	if !testing.expect(t, built) do return
	testing.expect(t, req.valid(request))
	testing.expect_value(t, request.op, spec.ID.Attachments_Download)
	testing.expect_value(t, request.target.kind, spec.Target_Kind.Attachment)
	testing.expect_value(t, request.target.id, "attachment-1")
	testing.expect_value(t, request.destination, "/exports/report.pdf")

	args[10] = "/exports/other.pdf"
	mismatch, mismatch_parsed := spec.parse(args[:])
	if !testing.expect(t, mismatch_parsed) do return
	_, mismatch_built := operands.direct_request(&mismatch)
	testing.expect(t, !mismatch_built)

	args[8], args[10] = "/exports/../report.pdf", "/exports/../report.pdf"
	unsafe_sink, unsafe_parsed := spec.parse(args[:])
	if !testing.expect(t, unsafe_parsed) do return
	_, unsafe_built := operands.direct_request(&unsafe_sink)
	testing.expect(t, !unsafe_built)

	args[8] = "/exports/report.pdf"
	missing, missing_parsed := spec.parse(args[:9])
	if !testing.expect(t, missing_parsed) do return
	_, missing_built := operands.direct_request(&missing)
	testing.expect(t, !missing_built)
}

@(test)
lookup_targets :: proc(t: ^testing.T) {
	cases := [?]struct {effect, read: spec.ID, target: spec.Target}{
		{.Tasks_Create, .Tasks_List, {.Folder, "folder-1"}},
		{.Tasks_Update, .Tasks_Get, {.Task, "task-1"}},
		{.Folders_Create, .Folders_List, {.Folder, "parent-1"}},
		{.Folders_Update, .Folders_Get, {.Folder, "folder-2"}},
	}
	for row in cases {
		result, built := operands.lookup_request(row.effect, row.target)
		if !testing.expect(t, built) do continue
		request: req.Request = result
		testing.expect(t, req.valid(request))
		testing.expect_value(t, request.op, row.read)
		testing.expect_value(t, request.target.kind, row.target.kind)
		testing.expect_value(t, request.target.id, row.target.id)
		testing.expect_value(t, request.page_size, 0)
		testing.expect_value(t, request.cursor, "")
		testing.expect_value(t, request.destination, "")
	}

	refusals := [?]struct {effect: spec.ID, target: spec.Target}{
		{.Tasks_Create, {.Task, "task-1"}},
		{.Tasks_Update, {.Folder, "folder-1"}},
		{.Folders_Create, {.Project, "project-1"}},
		{.Folders_Update, {.Folder, "folder/2"}},
		{.Groups_Delete, {.Group, "group-1"}},
		{.Tasks_Get, {.Task, "task-1"}},
	}
	for row in refusals {
		_, built := operands.lookup_request(row.effect, row.target)
		testing.expect(t, !built)
	}
}

@(test)
effect_lookup_requires_independent_exact_grant :: proc(t: ^testing.T) {
	args := [?]string{
		"tasks.create", "--account", "writer-a", "--grant", "tasks.create",
		"--plan", "--folder-id", "folder-1", "--title", "Draft & review",
		"--correlation", "request-1", "--reader-account", "reader-a", "--reader-grant", "tasks.list",
	}
	selection, parsed := spec.parse(args[:])
	if !testing.expect(t, parsed) do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	effect, formed := operands.effect_from(&selection, a)
	if !testing.expect(t, formed) do return
	result, built := operands.build_effect(effect, selection.account, selection.options[.Reader],
	                                       spec.resolve(selection.options[.Reader_Grant]), a)
	if !testing.expect(t, built) do return
	testing.expect_value(t, result.op, spec.ID.Tasks_Create)
	testing.expect_value(t, result.path, "/folders/folder-1/tasks")
	testing.expect_value(t, result.body, "title=Draft%20%26%20review&description=%5Bnoko-correlation%3Arequest-1%5D")
	testing.expect_value(t, result.correlation, "request-1")
	lookup: req.Request = result.lookup
	testing.expect(t, req.valid(lookup))
	testing.expect_value(t, lookup.op, spec.ID.Tasks_List)
	testing.expect_value(t, lookup.target.kind, spec.Target_Kind.Folder)
	testing.expect_value(t, lookup.target.id, "folder-1")

	refusals := [?]struct {account: string, grant: spec.ID}{
		{"reader-a", .Tasks_Get},
		{"reader-a", .Invalid},
		{"writer-a", .Tasks_List},
		{"", .Tasks_List},
	}
	for row in refusals {
		_, permitted := operands.build_effect(effect, selection.account, row.account, row.grant, a)
		testing.expect(t, !permitted)
	}
}
