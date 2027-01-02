package wrike_direct

import spec "../../spec"

Wrap :: enum u8 {
	Invalid,
	Plain,
	Required,
	List_Required_Items,
	Required_List_Required_Items,
}

Ref :: struct {
	name: string,
	wrap: Wrap,
}

Field :: struct {
	name:   string,
	result: Ref,
}

@(private = "file")
Object_Def :: struct {
	name:   string,
	fields: []Field,
}

@(private = "file")
task_fields := [?]Field{
	{"id", {"ID", .Required}},
	{"accountId", {"ID", .Plain}},
	{"title", {"String", .Plain}},
	{"description", {"String", .Plain}},
	{"briefDescription", {"String", .Plain}},
	{"status", {"String", .Plain}},
	{"importance", {"String", .Plain}},
	{"createdDate", {"String", .Plain}},
	{"updatedDate", {"String", .Plain}},
	{"completedDate", {"String", .Plain}},
	{"dates", {"TaskDates", .Plain}},
	{"scope", {"String", .Plain}},
	{"authorIds", {"String", .List_Required_Items}},
	{"responsibleIds", {"String", .List_Required_Items}},
	{"customStatusId", {"ID", .Plain}},
	{"hasAttachments", {"Boolean", .Plain}},
	{"permalink", {"String", .Plain}},
	{"priority", {"String", .Plain}},
	{"followedByMe", {"Boolean", .Plain}},
	{"followerIds", {"String", .List_Required_Items}},
	{"superTaskIds", {"String", .List_Required_Items}},
	{"subTaskIds", {"String", .List_Required_Items}},
	{"dependencyIds", {"String", .List_Required_Items}},
	{"parentIds", {"String", .List_Required_Items}},
	{"superParentIds", {"String", .List_Required_Items}},
	{"sharedIds", {"String", .List_Required_Items}},
	{"customFields", {"CustomFieldValue", .List_Required_Items}},
	{"metadata", {"MetadataEntry", .List_Required_Items}},
}

@(private = "file")
task_dates_fields := [?]Field{
	{"type", {"String", .Plain}},
	{"duration", {"Int", .Plain}},
	{"start", {"String", .Plain}},
	{"due", {"String", .Plain}},
	{"workOnWeekends", {"Boolean", .Plain}},
}

@(private = "file")
custom_field_value_fields := [?]Field{
	{"id", {"ID", .Required}},
	{"value", {"String", .Plain}},
}

@(private = "file")
metadata_entry_fields := [?]Field{
	{"key", {"String", .Required}},
	{"value", {"String", .Plain}},
}

@(private = "file")
folder_fields := [?]Field{
	{"id", {"ID", .Required}},
	{"accountId", {"ID", .Plain}},
	{"title", {"String", .Plain}},
	{"createdDate", {"String", .Plain}},
	{"updatedDate", {"String", .Plain}},
	{"description", {"String", .Plain}},
	{"sharedIds", {"String", .List_Required_Items}},
	{"parentIds", {"String", .List_Required_Items}},
	{"childIds", {"String", .List_Required_Items}},
	{"superParentIds", {"String", .List_Required_Items}},
	{"scope", {"String", .Plain}},
	{"hasAttachments", {"Boolean", .Plain}},
	{"permalink", {"String", .Plain}},
	{"workflowId", {"ID", .Plain}},
	{"space", {"Boolean", .Plain}},
	{"color", {"String", .Plain}},
	{"project", {"ProjectDetail", .Plain}},
	{"customFields", {"CustomFieldValue", .List_Required_Items}},
	{"metadata", {"MetadataEntry", .List_Required_Items}},
}

@(private = "file")
project_detail_fields := [?]Field{
	{"authorId", {"ID", .Plain}},
	{"ownerIds", {"String", .List_Required_Items}},
	{"customStatusId", {"ID", .Plain}},
	{"startDate", {"String", .Plain}},
	{"endDate", {"String", .Plain}},
	{"createdDate", {"String", .Plain}},
	{"completedDate", {"String", .Plain}},
	{"contractType", {"String", .Plain}},
}

@(private = "file")
attachment_fields := [?]Field{
	{"id", {"ID", .Required}},
	{"authorId", {"ID", .Plain}},
	{"name", {"String", .Plain}},
	{"createdDate", {"String", .Plain}},
	{"version", {"Int", .Plain}},
	{"type", {"String", .Plain}},
	{"contentType", {"String", .Plain}},
	{"size", {"Int", .Plain}},
	{"taskId", {"ID", .Plain}},
	{"folderId", {"ID", .Plain}},
	{"commentId", {"ID", .Plain}},
	{"currentAttachmentId", {"ID", .Plain}},
	{"previewUrl", {"String", .Plain}},
	{"url", {"String", .Plain}},
	{"width", {"Int", .Plain}},
	{"height", {"Int", .Plain}},
}

@(private = "file")
downloaded_file_fields := [?]Field{
	{"path", {"String", .Required}},
	{"byteCount", {"Int", .Required}},
	{"contentType", {"String", .Plain}},
}

@(private = "file")
task_connection_fields := [?]Field{
	{"nodes", {"Task", .Required_List_Required_Items}},
	{"pageInfo", {"PageInfo", .Required}},
}

@(private = "file")
page_info_fields := [?]Field{
	{"resultCount", {"Int", .Required}},
	{"nextPageToken", {"String", .Plain}},
}

@(private = "file")
objects := [?]Object_Def{
	{"Task", task_fields[:]},
	{"TaskDates", task_dates_fields[:]},
	{"CustomFieldValue", custom_field_value_fields[:]},
	{"MetadataEntry", metadata_entry_fields[:]},
	{"Folder", folder_fields[:]},
	{"ProjectDetail", project_detail_fields[:]},
	{"Attachment", attachment_fields[:]},
	{"DownloadedFile", downloaded_file_fields[:]},
	{"TaskConnection", task_connection_fields[:]},
	{"PageInfo", page_info_fields[:]},
}

object_count :: proc() -> int {
	return len(objects)
}

object_at :: proc(index: int) -> (name: string, count: int, ok: bool) {
	if index < 0 || index >= len(objects) {return "", 0, false}
	obj := objects[index]
	return obj.name, len(obj.fields), true
}

field_at :: proc(object_index, field_index: int) -> (Field, bool) {
	if object_index < 0 || object_index >= len(objects) {return {}, false}
	fields := objects[object_index].fields
	if field_index < 0 || field_index >= len(fields) {return {}, false}
	return fields[field_index], true
}

root_at :: proc(op: spec.ID) -> (Ref, bool) {
	#partial switch op {
	case .Tasks_List: return {"TaskConnection", .Plain}, true
	case .Tasks_Get: return {"Task", .Plain}, true
	case .Folders_List: return {"Folder", .Required_List_Required_Items}, true
	case .Folders_Get: return {"Folder", .Plain}, true
	case .Attachments_List: return {"Attachment", .Required_List_Required_Items}, true
	case .Attachments_Get: return {"Attachment", .Plain}, true
	case .Attachments_Download: return {"DownloadedFile", .Required}, true
	}
	return {}, false
}
