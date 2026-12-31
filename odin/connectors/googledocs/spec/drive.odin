package office_spec

import "core:strings"
import "core:unicode/utf8"

DRIVE_PATH_LIMIT :: 1023
DRIVE_VALUE_LIMIT :: 8192
DRIVE_LARGE_LIMIT :: 8 * 1024 * 1024
DRIVE_OPTION_COUNT :: int(max(Option)) + 1
Drive_Option_Set :: bit_set[Option]

Drive_Row :: struct {
    group, verb: string,
    required, optional: Drive_Option_Set,
}

@(private, rodata)
DRIVE_ROWS := #partial [ID]Drive_Row {
	.About_Get = {"about", "get", {}, {}},
	.Changes_Start = {"changes", "start-token", {}, {.Drive_Id}},
	.Changes_List = {"changes", "list", {.Page_Token}, {.Drive_Id, .Page_Size, .Page_All, .Max_Pages}},
	.Drives_List = {"shared-drives", "list", {}, {.Query, .Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Drives_Get = {"shared-drives", "get", {.Drive_Id}, {}},
	.Files_List = {"files", "list", {}, {.Drive_Id, .Query, .Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Files_Get = {"files", "get", {.File_Id}, {}},
	.Files_Download = {"files", "download", {.File_Id}, {.Max_Bytes, .Output, .Overwrite}},
	.Files_Export = {"files", "export", {.File_Id, .Mime_Type}, {.Max_Bytes, .Output, .Overwrite}},
	.Permissions_List = {"permissions", "list", {.File_Id}, {.Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Permissions_Get = {"permissions", "get", {.File_Id, .Permission_Id}, {}},
	.Comments_List = {"comments", "list", {.File_Id}, {.Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Comments_Get = {"comments", "get", {.File_Id, .Comment_Id}, {}},
	.Replies_List = {"replies", "list", {.File_Id, .Comment_Id}, {.Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Replies_Get = {"replies", "get", {.File_Id, .Comment_Id, .Reply_Id}, {}},
	.Revisions_List = {"revisions", "list", {.File_Id}, {.Page_Size, .Page_Token, .Page_All, .Max_Pages}},
	.Revisions_Get = {"revisions", "get", {.File_Id, .Revision_Id}, {}},
	.Revisions_Download = {"revisions", "download", {.File_Id, .Revision_Id}, {.Max_Bytes, .Output, .Overwrite}},
	.Folders_Create = {"folders", "create", {.Name, .Parent_Id}, {}},
	.Files_Upload = {"files", "upload", {.Input, .Name, .Parent_Id, .Mime_Type}, {.Max_Bytes}},
	.Files_Copy = {"files", "copy", {.File_Id, .Confirm_File}, {.Name, .Parent_Id}},
	.Files_Rename = {"files", "rename", {.File_Id, .Confirm_File, .Name}, {}},
	.Files_Move = {"files", "move", {.File_Id, .Confirm_File}, {.Add_Parents, .Remove_Parents}},
	.Files_Trash = {"files", "trash", {.File_Id, .Confirm_File}, {}},
	.Files_Untrash = {"files", "untrash", {.File_Id, .Confirm_File}, {}},
	.Files_Delete = {"files", "delete", {.File_Id, .Confirm_File, .Acknowledge_Delete}, {}},
	.Permissions_Create = {"permissions", "create", {.File_Id, .Type, .Role}, {.Email, .Domain, .Acknowledge_Broad}},
	.Permissions_Update = {"permissions", "update", {.File_Id, .Permission_Id, .Confirm_Permission, .Role}, {}},
	.Permissions_Delete = {"permissions", "delete", {.File_Id, .Permission_Id, .Confirm_Permission}, {}},
	.Comments_Create = {"comments", "create", {.File_Id, .Content}, {}},
	.Comments_Update = {"comments", "update", {.File_Id, .Comment_Id, .Confirm_Comment, .Content}, {}},
	.Comments_Delete = {"comments", "delete", {.File_Id, .Comment_Id, .Confirm_Comment}, {}},
	.Replies_Create = {"replies", "create", {.File_Id, .Comment_Id, .Content}, {.Action}},
	.Replies_Update = {"replies", "update", {.File_Id, .Comment_Id, .Reply_Id, .Confirm_Reply, .Content}, {}},
	.Replies_Delete = {"replies", "delete", {.File_Id, .Comment_Id, .Reply_Id, .Confirm_Reply}, {}},
	.Revisions_Update = {"revisions", "update", {.File_Id, .Revision_Id, .Confirm_Revision}, {.Keep_Forever, .Publish}},
}

@(private, rodata)
DRIVE_NAMES := #partial [Option]string {
	.File_Id = "file-id",
	.Drive_Id = "drive-id",
	.Permission_Id = "permission-id",
	.Comment_Id = "comment-id",
	.Reply_Id = "reply-id",
	.Revision_Id = "revision-id",
	.Query = "query",
	.Page_Size = "page-size",
	.Page_Token = "page-token",
	.Page_All = "page-all",
	.Max_Pages = "max-pages",
	.Mime_Type = "mime-type",
	.Max_Bytes = "max-bytes",
	.Output = "output",
	.Overwrite = "overwrite",
	.Add_Parents = "add-parents",
	.Remove_Parents = "remove-parents",
	.Name = "name",
	.Parent_Id = "parent-id",
	.Content = "content",
	.Action = "action",
	.Type = "type",
	.Role = "role",
	.Email = "email",
	.Domain = "domain",
	.Keep_Forever = "keep-forever",
	.Publish = "publish",
	.Input = "input",
	.Confirm_File = "confirm-file-id",
	.Confirm_Permission = "confirm-permission-id",
	.Confirm_Comment = "confirm-comment-id",
	.Confirm_Reply = "confirm-reply-id",
	.Confirm_Revision = "confirm-revision-id",
	.Acknowledge_Delete = "acknowledge-permanent-delete",
	.Acknowledge_Broad = "acknowledge-broad-access",
}

drive_row :: proc(id: ID) -> Drive_Row {
	if identity(id).product != .Drive {return {}}
	return DRIVE_ROWS[id]
}

drive_option_name :: proc(option: Option) -> string {
	if option > max(Option) {return ""}
	return DRIVE_NAMES[option]
}

drive_option :: proc(name: string) -> Option {
	if name == "" {return .Invalid}
	for spelling, option in DRIVE_NAMES {
		if spelling == name {return option}
	}
	return .Invalid
}

drive_flag :: proc(option: Option) -> bool {
	return option in Drive_Option_Set{.Page_All, .Overwrite, .Keep_Forever, .Publish, .Acknowledge_Delete, .Acknowledge_Broad}
}

drive_value_limit :: proc(option: Option) -> int {
	switch option {
	case .Content, .Name: return DRIVE_LARGE_LIMIT
	case .Input, .Output: return DRIVE_PATH_LIMIT
	case: return DRIVE_VALUE_LIMIT
	}
}

drive_account :: proc(account: string) -> bool {
	if len(account) == 0 || len(account) > 64 {return false}
	for i in 0..<len(account) {
		c := account[i]
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if i > 0 && (c == '_' || c == '-') {continue}
		return false
	}
	return true
}

drive_path :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > DRIVE_PATH_LIMIT || path[0] != '/' ||
	   path[len(path)-1] == '/' || strings.index_byte(path, 0) >= 0 || !utf8.valid_string(path) {return false}
	rest := path[1:]
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
	}
	return true
}

drive_sha256 :: proc(digest: string) -> bool {
	if len(digest) != 64 {return false}
	for i in 0..<len(digest) {
		c := digest[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
drive_id :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 1024 {return false}
	for i in 0..<len(value) {
		switch value[i] {
		case 'A'..='Z', 'a'..='z', '0'..='9', '-', '_':
		case: return false
		}
	}
	return true
}

@(private)
drive_number :: proc(value: string) -> (u64, bool) {
	n: u64
	for i in 0..<len(value) {
		if value[i] < '0' || value[i] > '9' {return 0, false}
		digit := u64(value[i] - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, n != 0
}

@(private)
drive_operand_valid :: proc(arg: Operand, id: ID) -> bool {
	value := arg.value
	if drive_flag(arg.option) {return arg.flag && value == ""}
	if arg.flag || value == "" || len(value) > drive_value_limit(arg.option) ||
	   strings.index_byte(value, 0) >= 0 || !utf8.valid_string(value) {return false}
	switch arg.option {
	case .File_Id, .Drive_Id, .Permission_Id, .Comment_Id, .Reply_Id, .Revision_Id, .Parent_Id,
	     .Confirm_File, .Confirm_Permission, .Confirm_Comment, .Confirm_Reply, .Confirm_Revision:
		return drive_id(value)
	case .Add_Parents, .Remove_Parents:
		if value[len(value)-1] == ',' {return false}
		rest := value
		for part in strings.split_iterator(&rest, ",") {
			if !drive_id(part) {return false}
		}
	case .Input, .Output:
		return drive_path(value)
	case .Page_Size, .Max_Pages, .Max_Bytes:
		n, ok := drive_number(value)
		if !ok {return false}
		if arg.option == .Page_Size {return n <= 1000}
		if arg.option == .Max_Pages {return n <= 100}
		return id != .Files_Upload || n <= 64 * 1024 * 1024
	case .Type:
		return value == "user" || value == "group" || value == "domain" || value == "anyone"
	case .Role:
		return value == "organizer" || value == "fileOrganizer" || value == "writer" ||
		       value == "commenter" || value == "reader"
	case .Action:
		return value == "resolve" || value == "reopen"
	case .Mime_Type:
		for i in 0..<len(value) {
			if value[i] < ' ' || value[i] == 127 {return false}
		}
	case:
	}
	return true
}

// Checks every saved option and cross-field constraint without opening a path.
drive_selection_valid :: proc(selection: Selection) -> bool {
	row := drive_row(selection.operation)
	if row.group == "" || selection.version != VERSION || !drive_account(selection.account) {return false}
	allowed := row.required + row.optional
	seen: Drive_Option_Set
	values: [Option]string
	for arg in selection.operands {
		if arg.option > max(Option) || arg.option not_in allowed || arg.option in seen ||
		   !drive_operand_valid(arg, selection.operation) {return false}
		seen += {arg.option}
		values[arg.option] = arg.value
	}
	if row.required - seen != {} || .Max_Pages in seen && .Page_All not_in seen ||
	   .Overwrite in seen && .Output not_in seen {return false}
	if .Input in seen {
		if !drive_sha256(selection.input_sha256) {return false}
	} else if selection.input_sha256 != "" {return false}
	for pair in ([?][2]Option{
		{.Confirm_File, .File_Id}, {.Confirm_Permission, .Permission_Id}, {.Confirm_Comment, .Comment_Id},
		{.Confirm_Reply, .Reply_Id}, {.Confirm_Revision, .Revision_Id},
	}) {
		if pair[0] in seen && values[pair[0]] != values[pair[1]] {return false}
	}
	switch selection.operation {
	case .Files_Move:
		return .Add_Parents in seen || .Remove_Parents in seen
	case .Revisions_Update:
		return .Keep_Forever in seen || .Publish in seen
	case .Permissions_Create:
		kind := values[.Type]
		broad := kind == "domain" || kind == "anyone"
		return (.Email in seen) == (kind == "user" || kind == "group") &&
		       (.Domain in seen) == (kind == "domain") && (.Acknowledge_Broad in seen) == broad
	case:
		return true
	}
}
