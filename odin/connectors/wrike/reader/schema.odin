// Closed schema projected from the selected Wrike reader definitions.
package wrike_reader

import gql "../../../../vendor/odin-graphql/graphql"

@(private)
Task_fields := [?]gql.Field_Def{
	{"id", gql.ty_nn("ID")},
	{"accountId", gql.ty("ID")},
	{"title", gql.ty("String")},
	{"description", gql.ty("String")},
	{"briefDescription", gql.ty("String")},
	{"status", gql.ty("String")},
	{"importance", gql.ty("String")},
	{"createdDate", gql.ty("String")},
	{"updatedDate", gql.ty("String")},
	{"completedDate", gql.ty("String")},
	{"dates", gql.ty("TaskDates")},
	{"scope", gql.ty("String")},
	{"authorIds", gql.ty_list_nn_items("String")},
	{"responsibleIds", gql.ty_list_nn_items("String")},
	{"customStatusId", gql.ty("ID")},
	{"hasAttachments", gql.ty("Boolean")},
	{"permalink", gql.ty("String")},
	{"priority", gql.ty("String")},
	{"followedByMe", gql.ty("Boolean")},
	{"followerIds", gql.ty_list_nn_items("String")},
	{"superTaskIds", gql.ty_list_nn_items("String")},
	{"subTaskIds", gql.ty_list_nn_items("String")},
	{"dependencyIds", gql.ty_list_nn_items("String")},
	{"parentIds", gql.ty_list_nn_items("String")},
	{"superParentIds", gql.ty_list_nn_items("String")},
	{"sharedIds", gql.ty_list_nn_items("String")},
	{"customFields", gql.ty_list_nn_items("CustomFieldValue")},
	{"metadata", gql.ty_list_nn_items("MetadataEntry")},
}

@(private)
TaskDates_fields := [?]gql.Field_Def{
	{"type", gql.ty("String")},
	{"duration", gql.ty("Int")},
	{"start", gql.ty("String")},
	{"due", gql.ty("String")},
	{"workOnWeekends", gql.ty("Boolean")},
}

@(private)
CustomFieldValue_fields := [?]gql.Field_Def{
	{"id", gql.ty_nn("ID")},
	{"value", gql.ty("String")},
}

@(private)
MetadataEntry_fields := [?]gql.Field_Def{
	{"key", gql.ty_nn("String")},
	{"value", gql.ty("String")},
}

@(private)
Folder_fields := [?]gql.Field_Def{
	{"id", gql.ty_nn("ID")},
	{"accountId", gql.ty("ID")},
	{"title", gql.ty("String")},
	{"createdDate", gql.ty("String")},
	{"updatedDate", gql.ty("String")},
	{"description", gql.ty("String")},
	{"sharedIds", gql.ty_list_nn_items("String")},
	{"parentIds", gql.ty_list_nn_items("String")},
	{"childIds", gql.ty_list_nn_items("String")},
	{"superParentIds", gql.ty_list_nn_items("String")},
	{"scope", gql.ty("String")},
	{"hasAttachments", gql.ty("Boolean")},
	{"permalink", gql.ty("String")},
	{"workflowId", gql.ty("ID")},
	{"space", gql.ty("Boolean")},
	{"color", gql.ty("String")},
	{"project", gql.ty("ProjectDetail")},
	{"customFields", gql.ty_list_nn_items("CustomFieldValue")},
	{"metadata", gql.ty_list_nn_items("MetadataEntry")},
}

@(private)
ProjectDetail_fields := [?]gql.Field_Def{
	{"authorId", gql.ty("ID")},
	{"ownerIds", gql.ty_list_nn_items("String")},
	{"customStatusId", gql.ty("ID")},
	{"startDate", gql.ty("String")},
	{"endDate", gql.ty("String")},
	{"createdDate", gql.ty("String")},
	{"completedDate", gql.ty("String")},
	{"contractType", gql.ty("String")},
}

@(private)
Attachment_fields := [?]gql.Field_Def{
	{"id", gql.ty_nn("ID")},
	{"authorId", gql.ty("ID")},
	{"name", gql.ty("String")},
	{"createdDate", gql.ty("String")},
	{"version", gql.ty("Int")},
	{"type", gql.ty("String")},
	{"contentType", gql.ty("String")},
	{"size", gql.ty("Int")},
	{"taskId", gql.ty("ID")},
	{"folderId", gql.ty("ID")},
	{"commentId", gql.ty("ID")},
	{"currentAttachmentId", gql.ty("ID")},
	{"previewUrl", gql.ty("String")},
	{"url", gql.ty("String")},
	{"width", gql.ty("Int")},
	{"height", gql.ty("Int")},
}

@(private)
DownloadedFile_fields := [?]gql.Field_Def{
	{"path", gql.ty_nn("String")},
	{"byteCount", gql.ty_nn("Int")},
	{"contentType", gql.ty("String")},
}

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
connection_fields := [?]gql.Field_Def{
	{"nodes", gql.ty_nn_list_nn_items("Task")},
	{"pageInfo", gql.ty_nn("PageInfo")},
}
@(private)
page_info_fields := [?]gql.Field_Def{
	{"resultCount", gql.ty_nn("Int")},
	{"nextPageToken", gql.ty("String")},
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
	{"tasks", task_args[:], gql.ty("TaskConnection"), resolve_query},
	{"task", id_args[:], gql.ty("Task"), resolve_query},
	{"folders", folder_args[:], gql.ty_nn_list_nn_items("Folder"), resolve_query},
	{"folder", id_args[:], gql.ty("Folder"), resolve_query},
	{"attachments", attachment_args[:], gql.ty_nn_list_nn_items("Attachment"), resolve_query},
	{"attachment", id_args[:], gql.ty("Attachment"), resolve_query},
	{"attachmentDownload", download_args[:], gql.ty_nn("DownloadedFile"), resolve_query},
}
