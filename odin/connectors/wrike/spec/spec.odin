package wrike_spec

import "core:strings"
import "core:unicode/utf8"

FAMILY :: "wrike"
VERSION :: 1
MAX_DOCUMENT :: 64 * 1024
MAX_TOKEN_RECORD :: 1024 * 1024
MAX_BODY :: 16 * 1024 * 1024
MAX_PAGE_SIZE :: 1000
MAX_PAGES :: 10
MAX_ID :: 512
MAX_CURSOR :: 4096
HOSTS := [?]string{"www.wrike.com", "app-eu.wrike.com", "app-us2.wrike.com"}

Role :: enum u8 {Invalid, Reader, Writer, Admin}
Method :: enum u8 {Invalid, Get, Post, Put, Delete}
ID :: enum u8 {
	Invalid, Tasks_List, Tasks_Get, Folders_List, Folders_Get,
	Attachments_List, Attachments_Get, Attachments_Download,
	Tasks_Create, Tasks_Update, Folders_Create, Folders_Update, Groups_Delete,
}
COUNT :: int(ID.Groups_Delete)
Target_Kind :: enum u8 {Invalid, Account, Folder, Project, Space, Task, Attachment, Group}
Target :: struct {kind: Target_Kind, id: string}
Row :: struct {id: ID, name, field, resource: string, role: Role, method: Method}

TABLE := [ID]Row{
	.Invalid = {},
	.Tasks_List = {.Tasks_List, "tasks.list", "tasks", "tasks", .Reader, .Get},
	.Tasks_Get = {.Tasks_Get, "tasks.get", "task", "tasks", .Reader, .Get},
	.Folders_List = {.Folders_List, "folders.list", "folders", "folders", .Reader, .Get},
	.Folders_Get = {.Folders_Get, "folders.get", "folder", "folders", .Reader, .Get},
	.Attachments_List = {.Attachments_List, "attachments.list", "attachments", "attachments", .Reader, .Get},
	.Attachments_Get = {.Attachments_Get, "attachments.get", "attachment", "attachments", .Reader, .Get},
	.Attachments_Download = {.Attachments_Download, "attachments.download", "attachmentDownload", "attachments", .Reader, .Get},
	.Tasks_Create = {.Tasks_Create, "tasks.create", "createTask", "tasks", .Writer, .Post},
	.Tasks_Update = {.Tasks_Update, "tasks.update", "updateTask", "tasks", .Writer, .Put},
	.Folders_Create = {.Folders_Create, "folders.create", "createFolder", "folders", .Writer, .Post},
	.Folders_Update = {.Folders_Update, "folders.update", "updateFolder", "folders", .Writer, .Put},
	.Groups_Delete = {.Groups_Delete, "groups.delete", "deleteGroup", "groups", .Admin, .Delete},
}

get :: proc "contextless" (id: ID) -> Row {
	if int(id) > COUNT {return {}}
	return TABLE[id]
}

resolve :: proc "contextless" (name: string, graphql := false) -> ID {
	for row in TABLE {
		if row.id != .Invalid && name == (row.field if graphql else row.name) {return row.id}
	}
	return .Invalid
}

// A qualified command spelling resolves to the same row. Grants are still
// compared to the canonical bare operation name.
resolve_cli :: proc "contextless" (name: string) -> ID {
	prefix :: FAMILY + "."
	if len(name) > len(prefix) && name[:len(prefix)] == prefix {
		return resolve(name[len(prefix):])
	}
	return resolve(name)
}

listing :: proc "contextless" (id: ID) -> bool {
	return id == .Tasks_List || id == .Folders_List || id == .Attachments_List
}

valid_target :: proc "contextless" (id: ID, kind: Target_Kind) -> bool {
	switch id {
	case .Tasks_List: return kind == .Folder || kind == .Project || kind == .Space || kind == .Account
	case .Folders_List: return kind == .Folder || kind == .Space || kind == .Account
	case .Attachments_List: return kind == .Folder || kind == .Project || kind == .Task || kind == .Account
	case .Tasks_Get, .Tasks_Update: return kind == .Task
	case .Folders_Get, .Folders_Update, .Tasks_Create, .Folders_Create: return kind == .Folder
	case .Attachments_Get, .Attachments_Download: return kind == .Attachment
	case .Groups_Delete: return kind == .Group
	case .Invalid: return false
	}
	return false
}

identifier :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_ID {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

account_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for c, i in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || i > 0 && (c == '_' || c == '-')) {
			return false
		}
	}
	return true
}

text :: proc(s: string, limit: int) -> bool {
	if len(s) > limit || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 32 || c == 127 {return false}
	}
	return true
}

host_valid :: proc "contextless" (host: string) -> bool {
	for allowed in HOSTS {if host == allowed {return true}}
	return false
}

role_name :: proc "contextless" (role: Role) -> string {
	switch role {
	case .Reader: return "reader"
	case .Writer: return "writer"
	case .Admin: return "admin"
	case .Invalid: return ""
	}
	return ""
}

scope_allowed :: proc "contextless" (role: Role, scope: string) -> bool {
	switch role {
	case .Reader: return scope == "Default" || scope == "wsReadOnly" || scope == "wsReadWrite"
	case .Writer: return scope == "Default" || scope == "wsReadWrite"
	case .Admin: return scope == "amReadWriteGroup"
	case .Invalid: return false
	}
	return false
}

syntax :: proc "contextless" (op: ID) -> string {
	effect :: " (--plan | --apply ID --confirm DIGEST)"
	switch op {
	case .Tasks_List: return " (--folder-id ID | --project-id ID | --space-id ID | --tenant ID) [--page-size N] [--cursor TOKEN] [--select FIELDS]"
	case .Folders_List: return " (--folder-id ID | --space-id ID | --tenant ID) [--select FIELDS]"
	case .Attachments_List: return " (--folder-id ID | --project-id ID | --task-id ID | --tenant ID) [--select FIELDS]"
	case .Tasks_Get, .Folders_Get, .Attachments_Get: return " --id ID [--select FIELDS]"
	case .Attachments_Download: return " --id ID --destination PATH --sink-grant PATH"
	case .Tasks_Create: return " --folder-id ID --title TITLE [--description TEXT] [--task-status STATUS] [--importance LEVEL] [--responsible-ids IDS] [--follower-ids IDS]" + effect
	case .Tasks_Update: return " --task-id ID [--title TITLE] [--description TEXT] [--task-status STATUS] [--importance LEVEL] [--custom-status-id ID] [--add-responsible-ids IDS] [--remove-responsible-ids IDS]" + effect
	case .Folders_Create: return " --parent-folder-id ID --title TITLE [--description TEXT] [--share-ids IDS]" + effect
	case .Folders_Update: return " --folder-id ID [--title TITLE] [--description TEXT] [--add-share-ids IDS] [--remove-share-ids IDS]" + effect
	case .Groups_Delete: return " --group-id ID --confirm-group-id ID" + effect
	case .Invalid: return ""
	}
	return ""
}

safe_path :: proc(path: string) -> bool {
	if !strings.has_prefix(path, "/") || len(path) < 2 || !text(path, 1000) {return false}
	start := 1
	for at in 1..=len(path) {
		if at == len(path) || path[at] == '/' {
			part := path[start:at]
			if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
			start = at + 1
		}
	}
	return true
}

