// Closed schema projected from the selected Wrike reader definitions.
package wrike_reader

import "base:runtime"
import gql "../../../../vendor/odin-graphql/graphql"
import spec "../spec"
import directdoc "direct"

@(private)
Task_fields: [28]gql.Field_Def

@(private)
TaskDates_fields: [5]gql.Field_Def

@(private)
CustomFieldValue_fields: [2]gql.Field_Def

@(private)
MetadataEntry_fields: [2]gql.Field_Def

@(private)
Folder_fields: [19]gql.Field_Def

@(private)
ProjectDetail_fields: [8]gql.Field_Def

@(private)
Attachment_fields: [16]gql.Field_Def

@(private)
DownloadedFile_fields: [3]gql.Field_Def

@(private)
connection_fields: [2]gql.Field_Def

@(private)
page_info_fields: [2]gql.Field_Def

@(private)
types := [?]gql.Type_Def{
	{name = "Task", kind = .Object, fields = Task_fields[:]},
	{name = "TaskDates", kind = .Object, fields = TaskDates_fields[:]},
	{name = "CustomFieldValue", kind = .Object, fields = CustomFieldValue_fields[:]},
	{name = "MetadataEntry", kind = .Object, fields = MetadataEntry_fields[:]},
	{name = "Folder", kind = .Object, fields = Folder_fields[:]},
	{name = "ProjectDetail", kind = .Object, fields = ProjectDetail_fields[:]},
	{name = "Attachment", kind = .Object, fields = Attachment_fields[:]},
	{name = "DownloadedFile", kind = .Object, fields = DownloadedFile_fields[:]},

	{name = "TaskConnection", kind = .Object, fields = connection_fields[:]},
	{name = "PageInfo", kind = .Object, fields = page_info_fields[:]},
	{name = "InstantRangeInput", kind = .Input_Object, inputs = instant_range_fields[:]},
	{name = "ScopeInput", kind = .Input_Object, inputs = scope_fields[:]},
	{name = "PageInput", kind = .Input_Object, inputs = page_fields[:]},
	{name = "TaskStatus", kind = .Enum, values = statuses[:]},
	{name = "TaskImportance", kind = .Enum, values = importance[:]},
}

@(private)
instant_range_fields := [?]gql.Input_Field{
	{name = "end", type = gql.ty("String")},
	{name = "start", type = gql.ty("String")},
}
@(private)
scope_fields := [?]gql.Input_Field{
	{name = "accountId", type = gql.ty("ID")},
	{name = "folderId", type = gql.ty("ID")},
	{name = "projectId", type = gql.ty("ID")},
	{name = "spaceId", type = gql.ty("ID")},
	{name = "taskId", type = gql.ty("ID")},
}
@(private)
page_fields := [?]gql.Input_Field{
	{name = "pageSize", type = gql.ty("Int")},
	{name = "nextPageToken", type = gql.ty("String")},
}
@(private)
statuses := [?]string{"Active", "Completed", "Deferred", "Cancelled"}
@(private)
importance := [?]string{"High", "Normal", "Low"}

@(private)
task_args := [?]gql.Input_Field{
	{name = "scope", type = gql.ty("ScopeInput")},
	{name = "page", type = gql.ty("PageInput")},
	{name = "status", type = gql.ty("TaskStatus")},
	{name = "importance", type = gql.ty("TaskImportance")},
	{name = "title", type = gql.ty("String")},
	{name = "responsibles", type = gql.ty_list_nn_items("ID")},
	{name = "subTasks", type = gql.ty("Boolean")},
	{name = "descendants", type = gql.ty("Boolean")},
	{name = "updatedDate", type = gql.ty("InstantRangeInput")},
}

@(private)
folder_args := [?]gql.Input_Field{
	{name = "scope", type = gql.ty("ScopeInput")},
	{name = "permalink", type = gql.ty("String")},
	{name = "descendants", type = gql.ty("Boolean")},
	{name = "deleted", type = gql.ty("Boolean")},
	{name = "metadata", type = gql.ty("String")},
	{name = "updatedDate", type = gql.ty("InstantRangeInput")},
}

@(private)
attachment_args := [?]gql.Input_Field{
	{name = "scope", type = gql.ty("ScopeInput")},
	{name = "versions", type = gql.ty("Boolean")},
	{name = "withUrls", type = gql.ty("Boolean")},
	{name = "createdDate", type = gql.ty("String")},
}

@(private)
download_args := [?]gql.Input_Field{
	{name = "id", type = gql.ty_nn("ID")},
	{name = "destination", type = gql.ty_nn("String")},
}

@(private)
id_args := [?]gql.Input_Field{{name = "id", type = gql.ty_nn("ID")}}

@(private)
query_roots := [?]gql.Root{
	{"tasks", task_args[:], {}, resolve_query},
	{"task", id_args[:], {}, resolve_query},
	{"folders", folder_args[:], {}, resolve_query},
	{"folder", id_args[:], {}, resolve_query},
	{"attachments", attachment_args[:], {}, resolve_query},
	{"attachment", id_args[:], {}, resolve_query},
	{"attachmentDownload", download_args[:], {}, resolve_query},
}

@(private = "file")
root_ops := [7]spec.ID{
	.Tasks_List,
	.Tasks_Get,
	.Folders_List,
	.Folders_Get,
	.Attachments_List,
	.Attachments_Get,
	.Attachments_Download,
}

@(private = "file")
gql_ref :: proc(r: directdoc.Ref) -> (gql.Type_Ref, bool) {
	if r.name == "" {return {}, false}
	switch r.wrap {
	case .Plain: return gql.ty(r.name), true
	case .Required: return gql.ty_nn(r.name), true
	case .List_Required_Items: return gql.ty_list_nn_items(r.name), true
	case .Required_List_Required_Items: return gql.ty_nn_list_nn_items(r.name), true
	case .Invalid: return {}, false
	}
	return {}, false
}

@(private = "file")
@(init)
init_schema :: proc "contextless" () {
	context = runtime.default_context()
	assert(directdoc.object_count() == 10)
	for i in 0 ..< 10 {
		name, count, ok := directdoc.object_at(i)
		assert(ok && types[i].kind == .Object && types[i].name == name && len(types[i].fields) == count)
		for j in 0 ..< count {
			field, fok := directdoc.field_at(i, j)
			assert(fok && field.name != "")
			tr, tok := gql_ref(field.result)
			assert(tok)
			types[i].fields[j] = {field.name, tr}
		}
	}
	for op, i in root_ops {
		row := spec.get(op)
		assert(row.role == .Reader && query_roots[i].name == row.field)
		ref, rok := directdoc.root_at(op)
		assert(rok)
		tr, tok := gql_ref(ref)
		assert(tok)
		query_roots[i].result = tr
	}
}
