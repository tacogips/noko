// `noko gdocs`: reads and changes Google Docs, Sheets and Drive with the account
// of `noko google auth` (docs/migration/noko-gdocs-read.md and
// noko-gdocs-write.md). This file holds the closed set of commands, their data
// and the argument grammar. It is pure.
package connector_googledocs

import "core:strings"
import "core:unicode/utf8"
import auth "../auth"
import google "../google"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(GDOCS_MUTANT, "")

Operation :: enum u8 {
	Document_Get,
	Spreadsheet_Get, Spreadsheet_Filter, Values_Get, Values_Batch_Get, Values_Filter, Metadata_Get, Metadata_Search,
	About_Get, Changes_Start, Changes_List, Drives_List, Drives_Get, Files_List, Files_Get, Files_Download, Files_Export,
	Permissions_List, Permissions_Get, Comments_List, Comments_Get, Replies_List, Replies_Get,
	Revisions_List, Revisions_Get, Revisions_Download,
	// Changes (noko-gdocs-write.md).
	Document_Create, Document_Update,
	Spreadsheet_Create, Spreadsheet_Update, Sheet_Copy, Values_Append, Values_Update, Values_Clear,
	Values_Batch_Update, Values_Batch_Clear, Values_Filter_Clear, Values_Filter_Update,
	Folders_Create, Files_Upload, Files_Copy, Files_Rename, Files_Move, Files_Trash, Files_Untrash, Files_Delete,
	Permissions_Create, Permissions_Update, Permissions_Delete,
	Comments_Create, Comments_Update, Comments_Delete, Replies_Create, Replies_Update, Replies_Delete,
	Revisions_Update,
}

// The order is the order of the query fields in a URL and, from Title to
// Publish, of the members of a body.
Option :: enum u8 {
	Account, Dry_Run, Document_Id, Spreadsheet_Id, File_Id, Drive_Id, Permission_Id, Comment_Id, Reply_Id, Revision_Id,
	Metadata_Id, Range, Include_Tabs, Suggestions, Input_File, Query, Page_Size, Page_Token, Page_All, Max_Pages,
	Mime_Type, Max_Bytes, Output, Overwrite,
	Value_Input, Add_Parents, Remove_Parents,
	Title, Name, Parent_Id, Destination, Content, Action, Type, Role, Email, Domain, Keep_Forever, Publish,
	Text, Json, Json_File, Json_Values, Values, Major_Dimension, Sheet_Id, Input,
	Confirm_Spreadsheet, Confirm_Range, Confirm_Clear, Confirm_File, Confirm_Permission,
	Confirm_Comment, Confirm_Reply, Confirm_Revision,
	Acknowledge_Delete, Acknowledge_Broad, Expected_Modified, Expected_Role,
}

DEFAULT_MAX_BYTES :: u64(8 * 1024 * 1024)
MAX_BYTES_CAP :: u64(64 * 1024 * 1024)
DEFAULT_MAX_PAGES :: 10
MAX_MAX_PAGES :: 100
MAX_PAGE_SIZE :: 1000

@(private)
MAX_ID :: 1024
@(private)
MAX_VALUE :: 8 * 1024
// An input file, a body and the content options may be this long.
@(private)
INPUT_LIMIT :: 8 * 1024 * 1024
@(private)
LARGE :: bit_set[Option]{.Text, .Json, .Json_Values, .Values, .Content, .Title, .Name}

// Borrows the argument strings.
Request :: struct {
	help:      bool,
	op:        Operation,
	seen:      bit_set[Option],
	values:    [Option]string,
	max_bytes: u64, // 8 MiB, at most 64 MiB
	max_pages: int, // 10, 1 to 100
}

Parsed :: enum u8 {
	Usage,
	Unknown_Command,
	Ok,
	Unavailable, // a command of Rust that is refused
}

@(private)
Trait :: enum u8 {
	Post, // sends the input file; only reads
	Paged,
	Media, // the answer is a file, not JSON
	Upload, // a change that sends a file in parts
}

// The method of a change; None is a read.
@(private)
Change :: enum u8 {
	None,
	Post,
	Put,
	Patch,
	Delete,
}

// Everything that differs between two operations.
@(private)
Command :: struct {
	group, verb:        string,
	id:                 string, // in the connector registry
	need:               google.Need,
	api:                string, // the Google Cloud API name
	host:               string,
	path:               string, // "*" stands for the next of ids
	ids:                []Option,
	required, optional: bit_set[Option], // beside ids, --account and --dry-run
	fixed:              string, // query text that is always sent
	with_drive:         string, // query text that --drive-id adds
	traits:             bit_set[Trait],
	change:             Change,
	batch:              Batch, // which request names the body may hold
	fields:             bit_set[Option], // written into the JSON body, never into the query
	wrap, constant:     string, // an object around the fields; a member that is always sent
	one_of, any_of:     bit_set[Option], // exactly one, or at least one, must be given
}

@(private)
DOCS_HOST :: "docs.googleapis.com"
@(private)
SHEETS_HOST :: "sheets.googleapis.com"
@(private)
DRIVE_HOST :: "www.googleapis.com"
// Only an upload session may be on this host.
UPLOAD_HOST :: "upload.googleapis.com"

HOSTS := [4]string{DOCS_HOST, SHEETS_HOST, DRIVE_HOST, UPLOAD_HOST}

@(private)
DOCS :: google.Need{.Docs, .Reader}
@(private)
SHEETS :: google.Need{.Sheets, .Reader}
@(private)
DRIVE :: google.Need{.Drive, .Reader}
@(private)
DOCS_WRITE :: google.Need{.Docs, .Writer}
@(private)
SHEETS_WRITE :: google.Need{.Sheets, .Writer}
@(private)
DRIVE_WRITE :: google.Need{.Drive, .Writer}

// Drive requires fields for comments and replies; SAD allows shared drives.
@(private)
FF :: "fields=%2A"
@(private)
SAD :: "supportsAllDrives=true"

@(private)
DOCS_API :: "Google Docs"
@(private)
SHEETS_API :: "Google Sheets"
@(private)
DRIVE_API :: "Google Drive"

@(private)
PAGING :: bit_set[Option]{.Page_Size, .Page_Token, .Page_All, .Max_Pages}
@(private)
SAVING :: bit_set[Option]{.Max_Bytes, .Output, .Overwrite}
@(private)
EVERY :: bit_set[Option]{.Account, .Dry_Run}
@(private)
FLAGS :: bit_set[Option]{
	.Dry_Run, .Page_All, .Overwrite, .Confirm_Clear, .Keep_Forever, .Publish, .Acknowledge_Delete, .Acknowledge_Broad,
} // take no value

@(private)
OPTION_NAMES := [Option]string {
	.Account        = "--account",
	.Dry_Run        = "--dry-run",
	.Document_Id    = "--document-id",
	.Spreadsheet_Id = "--spreadsheet-id",
	.File_Id        = "--file-id",
	.Drive_Id       = "--drive-id",
	.Permission_Id  = "--permission-id",
	.Comment_Id     = "--comment-id",
	.Reply_Id       = "--reply-id",
	.Revision_Id    = "--revision-id",
	.Metadata_Id    = "--metadata-id",
	.Range          = "--range",
	.Include_Tabs   = "--include-tabs-content",
	.Suggestions    = "--suggestions-view-mode",
	.Input_File     = "--input-file",
	.Query          = "--query",
	.Page_Size      = "--page-size",
	.Page_Token     = "--page-token",
	.Page_All       = "--page-all",
	.Max_Pages      = "--max-pages",
	.Mime_Type      = "--mime-type",
	.Max_Bytes      = "--max-bytes",
	.Output         = "--output",
	.Overwrite      = "--overwrite",
	.Value_Input    = "--value-input-option",
	.Add_Parents    = "--add-parents",
	.Remove_Parents = "--remove-parents",
	.Title          = "--title",
	.Name           = "--name",
	.Parent_Id      = "--parent-id",
	.Destination    = "--destination-spreadsheet-id",
	.Content        = "--content",
	.Action         = "--action",
	.Type           = "--type",
	.Role           = "--role",
	.Email          = "--email",
	.Domain         = "--domain",
	.Keep_Forever   = "--keep-forever",
	.Publish        = "--publish",
	.Text           = "--text",
	.Json           = "--json",
	.Json_File      = "--json-file",
	.Json_Values    = "--json-values",
	.Values         = "--values",
	.Major_Dimension     = "--major-dimension",
	.Sheet_Id            = "--sheet-id",
	.Input               = "--input",
	.Confirm_Spreadsheet = "--confirm-spreadsheet-id",
	.Confirm_Range       = "--confirm-range",
	.Confirm_Clear       = "--confirm-clear",
	.Confirm_File        = "--confirm-file-id",
	.Confirm_Permission  = "--confirm-permission-id",
	.Confirm_Comment     = "--confirm-comment-id",
	.Confirm_Reply       = "--confirm-reply-id",
	.Confirm_Revision    = "--confirm-revision-id",
	.Acknowledge_Delete  = "--acknowledge-permanent-delete",
	.Acknowledge_Broad   = "--acknowledge-broad-access",
	.Expected_Modified   = "--expected-modified-time",
	.Expected_Role       = "--expected-role",
}

@(private)
COMMANDS := [Operation]Command {
	.Document_Get = {
		group = "document", verb = "get", id = "document_get", need = DOCS, api = DOCS_API, host = DOCS_HOST,
		path = "/v1/documents/*", ids = {.Document_Id}, optional = {.Include_Tabs, .Suggestions},
	},
	.Spreadsheet_Get = {
		group = "spreadsheet", verb = "get", id = "spreadsheet_get", need = SHEETS, api = SHEETS_API, host = SHEETS_HOST,
		path = "/v4/spreadsheets/*", ids = {.Spreadsheet_Id},
	},
	.Spreadsheet_Filter = {
		group = "spreadsheet", verb = "get-by-data-filter", id = "spreadsheet_filter", need = SHEETS, api = SHEETS_API,
		host = SHEETS_HOST, path = "/v4/spreadsheets/*:getByDataFilter", ids = {.Spreadsheet_Id},
		required = {.Input_File}, traits = {.Post},
	},
	.Values_Get = {
		group = "values", verb = "get", id = "values_get", need = SHEETS, api = SHEETS_API, host = SHEETS_HOST,
		path = "/v4/spreadsheets/*/values/*", ids = {.Spreadsheet_Id, .Range},
	},
	.Values_Batch_Get = {
		group = "values", verb = "batch-get", id = "values_batch_get", need = SHEETS, api = SHEETS_API, host = SHEETS_HOST,
		path = "/v4/spreadsheets/*/values:batchGet", ids = {.Spreadsheet_Id}, required = {.Range},
	},
	.Values_Filter = {
		group = "values", verb = "batch-get-by-data-filter", id = "values_filter", need = SHEETS, api = SHEETS_API,
		host = SHEETS_HOST, path = "/v4/spreadsheets/*/values:batchGetByDataFilter", ids = {.Spreadsheet_Id},
		required = {.Input_File}, traits = {.Post},
	},
	.Metadata_Get = {
		group = "developer-metadata", verb = "get", id = "metadata_get", need = SHEETS, api = SHEETS_API, host = SHEETS_HOST,
		path = "/v4/spreadsheets/*/developerMetadata/*", ids = {.Spreadsheet_Id, .Metadata_Id},
	},
	.Metadata_Search = {
		group = "developer-metadata", verb = "search", id = "metadata_search", need = SHEETS, api = SHEETS_API,
		host = SHEETS_HOST, path = "/v4/spreadsheets/*/developerMetadata:search", ids = {.Spreadsheet_Id},
		required = {.Input_File}, traits = {.Post},
	},
	.About_Get = {
		group = "about", verb = "get", id = "about_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/about", fixed = "fields=%2A",
	},
	.Changes_Start = {
		group = "changes", verb = "start-token", id = "changes_start", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/changes/startPageToken", optional = {.Drive_Id}, with_drive = "supportsAllDrives=true",
	},
	.Changes_List = {
		group = "changes", verb = "list", id = "changes_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/changes", required = {.Page_Token}, optional = {.Drive_Id, .Page_Size, .Page_All, .Max_Pages},
		with_drive = "supportsAllDrives=true&includeItemsFromAllDrives=true", traits = {.Paged},
	},
	.Drives_List = {
		group = "shared-drives", verb = "list", id = "drives_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/drives", optional = {.Query, .Page_Size, .Page_Token, .Page_All, .Max_Pages}, traits = {.Paged},
	},
	.Drives_Get = {
		group = "shared-drives", verb = "get", id = "drives_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/drives/*", ids = {.Drive_Id},
	},
	.Files_List = {
		group = "files", verb = "list", id = "files_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files", optional = {.Drive_Id, .Query, .Page_Size, .Page_Token, .Page_All, .Max_Pages},
		with_drive = "corpora=drive&supportsAllDrives=true&includeItemsFromAllDrives=true", traits = {.Paged},
	},
	.Files_Get = {
		group = "files", verb = "get", id = "files_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*", ids = {.File_Id}, fixed = "supportsAllDrives=true",
	},
	.Files_Download = {
		group = "files", verb = "download", id = "files_download", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*", ids = {.File_Id}, optional = SAVING, fixed = "supportsAllDrives=true&alt=media",
		traits = {.Media},
	},
	.Files_Export = {
		group = "files", verb = "export", id = "files_export", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/export", ids = {.File_Id}, required = {.Mime_Type}, optional = SAVING, traits = {.Media},
	},
	.Permissions_List = {
		group = "permissions", verb = "list", id = "permissions_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/permissions", ids = {.File_Id}, optional = PAGING, fixed = "supportsAllDrives=true",
		traits = {.Paged},
	},
	.Permissions_Get = {
		group = "permissions", verb = "get", id = "permissions_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/permissions/*", ids = {.File_Id, .Permission_Id}, fixed = "supportsAllDrives=true",
	},
	.Comments_List = {
		group = "comments", verb = "list", id = "comments_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/comments", ids = {.File_Id}, optional = PAGING, fixed = "fields=%2A", traits = {.Paged},
	},
	.Comments_Get = {
		group = "comments", verb = "get", id = "comments_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/comments/*", ids = {.File_Id, .Comment_Id}, fixed = "fields=%2A",
	},
	.Replies_List = {
		group = "replies", verb = "list", id = "replies_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/comments/*/replies", ids = {.File_Id, .Comment_Id}, optional = PAGING,
		fixed = "fields=%2A", traits = {.Paged},
	},
	.Replies_Get = {
		group = "replies", verb = "get", id = "replies_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/comments/*/replies/*", ids = {.File_Id, .Comment_Id, .Reply_Id}, fixed = "fields=%2A",
	},
	.Revisions_List = {
		group = "revisions", verb = "list", id = "revisions_list", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/revisions", ids = {.File_Id}, optional = PAGING, traits = {.Paged},
	},
	.Revisions_Get = {
		group = "revisions", verb = "get", id = "revisions_get", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/revisions/*", ids = {.File_Id, .Revision_Id},
	},
	.Revisions_Download = {
		group = "revisions", verb = "download", id = "revisions_download", need = DRIVE, api = DRIVE_API, host = DRIVE_HOST,
		path = "/drive/v3/files/*/revisions/*", ids = {.File_Id, .Revision_Id}, optional = SAVING, fixed = "alt=media",
		traits = {.Media},
	},
	.Document_Create = {
		group = "document", verb = "create", id = "document_create", need = DOCS_WRITE, api = DOCS_API, host = DOCS_HOST,
		change = .Post, path = "/v1/documents",
		optional = {.Title, .Json, .Json_File}, one_of = {.Title, .Json, .Json_File}, fields = {.Title},
	},
	.Document_Update = {
		group = "document", verb = "batch-update", id = "document_update", need = DOCS_WRITE, api = DOCS_API, host = DOCS_HOST,
		change = .Post, path = "/v1/documents/*:batchUpdate",
		ids = {.Document_Id}, optional = {.Text, .Json, .Json_File}, one_of = {.Text, .Json, .Json_File}, batch = .Docs,
	},
	.Spreadsheet_Create = {
		group = "spreadsheet", verb = "create", id = "spreadsheet_create", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets",
		required = {.Title}, fields = {.Title}, wrap = "properties",
	},
	.Spreadsheet_Update = {
		group = "spreadsheet", verb = "batch-update", id = "spreadsheet_update", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*:batchUpdate",
		ids = {.Spreadsheet_Id}, required = {.Confirm_Spreadsheet, .Input_File}, batch = .Sheets,
	},
	.Sheet_Copy = {
		group = "sheet", verb = "copy-to", id = "sheet_copy", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/sheets/*:copyTo",
		ids = {.Spreadsheet_Id, .Sheet_Id}, required = {.Destination}, fields = {.Destination},
	},
	.Values_Append = {
		group = "values", verb = "append", id = "values_append", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values/*:append",
		ids = {.Spreadsheet_Id, .Range}, required = {.Value_Input}, optional = {.Input_File, .Json_Values, .Values, .Major_Dimension},
		one_of = {.Input_File, .Json_Values, .Values},
	},
	.Values_Update = {
		group = "values", verb = "update", id = "values_update", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Put, path = "/v4/spreadsheets/*/values/*",
		ids = {.Spreadsheet_Id, .Range}, required = {.Value_Input}, optional = {.Input_File, .Json_Values, .Values, .Major_Dimension},
		one_of = {.Input_File, .Json_Values, .Values},
	},
	.Values_Clear = {
		group = "values", verb = "clear", id = "values_clear", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values/*:clear",
		ids = {.Spreadsheet_Id, .Range}, required = {.Confirm_Range},
	},
	.Values_Batch_Update = {
		group = "values", verb = "batch-update", id = "values_batch_update", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values:batchUpdate",
		ids = {.Spreadsheet_Id}, required = {.Input_File}, optional = {.Value_Input}, fields = {.Value_Input},
	},
	.Values_Batch_Clear = {
		group = "values", verb = "batch-clear", id = "values_batch_clear", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values:batchClear",
		ids = {.Spreadsheet_Id}, required = {.Input_File, .Confirm_Clear},
	},
	.Values_Filter_Clear = {
		group = "values", verb = "batch-clear-by-data-filter", id = "values_filter_clear", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values:batchClearByDataFilter",
		ids = {.Spreadsheet_Id}, required = {.Input_File, .Confirm_Clear},
	},
	.Values_Filter_Update = {
		group = "values", verb = "batch-update-by-data-filter", id = "values_filter_update", need = SHEETS_WRITE, api = SHEETS_API, host = SHEETS_HOST,
		change = .Post, path = "/v4/spreadsheets/*/values:batchUpdateByDataFilter",
		ids = {.Spreadsheet_Id}, required = {.Input_File}, optional = {.Value_Input}, fields = {.Value_Input},
	},
	.Folders_Create = {
		group = "folders", verb = "create", id = "folders_create", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/drive/v3/files",
		required = {.Name, .Parent_Id}, fields = {.Name, .Parent_Id}, fixed = SAD,
		constant = `"mimeType":"application/vnd.google-apps.folder"`,
	},
	.Files_Upload = {
		group = "files", verb = "upload", id = "files_upload", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/upload/drive/v3/files",
		required = {.Input, .Name, .Parent_Id, .Mime_Type}, optional = {.Max_Bytes}, fields = {.Mime_Type, .Name, .Parent_Id},
		fixed = SAD + "&uploadType=resumable", traits = {.Upload},
	},
	.Files_Copy = {
		group = "files", verb = "copy", id = "files_copy", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/drive/v3/files/*/copy",
		ids = {.File_Id}, required = {.Confirm_File}, optional = {.Name, .Parent_Id}, fields = {.Name, .Parent_Id}, fixed = SAD,
	},
	.Files_Rename = {
		group = "files", verb = "rename", id = "files_rename", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*",
		ids = {.File_Id}, fixed = SAD, required = {.Confirm_File, .Name}, optional = {.Expected_Modified}, fields = {.Name},
	},
	.Files_Move = {
		group = "files", verb = "move", id = "files_move", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*",
		ids = {.File_Id}, fixed = SAD, required = {.Confirm_File},
		optional = {.Add_Parents, .Remove_Parents, .Expected_Modified}, any_of = {.Add_Parents, .Remove_Parents},
	},
	.Files_Trash = {
		group = "files", verb = "trash", id = "files_trash", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*",
		ids = {.File_Id}, fixed = SAD, required = {.Confirm_File}, optional = {.Expected_Modified}, constant = `"trashed":true`,
	},
	.Files_Untrash = {
		group = "files", verb = "untrash", id = "files_untrash", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*",
		ids = {.File_Id}, fixed = SAD, required = {.Confirm_File}, optional = {.Expected_Modified}, constant = `"trashed":false`,
	},
	.Files_Delete = {
		group = "files", verb = "delete", id = "files_delete", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Delete, path = "/drive/v3/files/*",
		ids = {.File_Id}, fixed = SAD, required = {.Confirm_File, .Acknowledge_Delete}, optional = {.Expected_Modified},
	},
	.Permissions_Create = {
		group = "permissions", verb = "create", id = "permissions_create", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/drive/v3/files/*/permissions",
		ids = {.File_Id}, fixed = SAD, required = {.Type, .Role},
		optional = {.Email, .Domain, .Acknowledge_Broad}, fields = {.Type, .Role, .Email, .Domain},
	},
	.Permissions_Update = {
		group = "permissions", verb = "update", id = "permissions_update", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*/permissions/*",
		ids = {.File_Id, .Permission_Id}, fixed = SAD, required = {.Confirm_Permission, .Role}, optional = {.Expected_Role},
		fields = {.Role},
	},
	.Permissions_Delete = {
		group = "permissions", verb = "delete", id = "permissions_delete", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Delete, path = "/drive/v3/files/*/permissions/*",
		ids = {.File_Id, .Permission_Id}, fixed = SAD, required = {.Confirm_Permission}, optional = {.Expected_Role},
	},
	.Comments_Create = {
		group = "comments", verb = "create", id = "comments_create", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/drive/v3/files/*/comments",
		ids = {.File_Id}, fixed = FF, required = {.Content}, fields = {.Content},
	},
	.Comments_Update = {
		group = "comments", verb = "update", id = "comments_update", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*/comments/*",
		ids = {.File_Id, .Comment_Id}, fixed = FF, required = {.Confirm_Comment, .Content}, fields = {.Content},
	},
	.Comments_Delete = {
		group = "comments", verb = "delete", id = "comments_delete", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Delete, path = "/drive/v3/files/*/comments/*",
		ids = {.File_Id, .Comment_Id}, required = {.Confirm_Comment},
	},
	.Replies_Create = {
		group = "replies", verb = "create", id = "replies_create", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Post, path = "/drive/v3/files/*/comments/*/replies",
		ids = {.File_Id, .Comment_Id}, fixed = FF, required = {.Content}, optional = {.Action}, fields = {.Content, .Action},
	},
	.Replies_Update = {
		group = "replies", verb = "update", id = "replies_update", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*/comments/*/replies/*",
		ids = {.File_Id, .Comment_Id, .Reply_Id}, fixed = FF, required = {.Confirm_Reply, .Content}, fields = {.Content},
	},
	.Replies_Delete = {
		group = "replies", verb = "delete", id = "replies_delete", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Delete, path = "/drive/v3/files/*/comments/*/replies/*",
		ids = {.File_Id, .Comment_Id, .Reply_Id}, required = {.Confirm_Reply},
	},
	.Revisions_Update = {
		group = "revisions", verb = "update", id = "revisions_update", need = DRIVE_WRITE, api = DRIVE_API, host = DRIVE_HOST,
		change = .Patch, path = "/drive/v3/files/*/revisions/*",
		ids = {.File_Id, .Revision_Id}, required = {.Confirm_Revision}, optional = {.Keep_Forever, .Publish},
		any_of = {.Keep_Forever, .Publish}, fields = {.Keep_Forever, .Publish},
	},
}

USAGE :: `usage:
  noko gdocs document get --document-id ID [--include-tabs-content BOOL] [--suggestions-view-mode MODE]
  noko gdocs spreadsheet get --spreadsheet-id ID
  noko gdocs spreadsheet get-by-data-filter --spreadsheet-id ID --input-file FILE
  noko gdocs values get --spreadsheet-id ID --range RANGE
  noko gdocs values batch-get --spreadsheet-id ID --range RANGE
  noko gdocs values batch-get-by-data-filter --spreadsheet-id ID --input-file FILE
  noko gdocs developer-metadata get --spreadsheet-id ID --metadata-id ID
  noko gdocs developer-metadata search --spreadsheet-id ID --input-file FILE
  noko gdocs about get
  noko gdocs changes start-token [--drive-id ID]
  noko gdocs changes list --page-token TOKEN [--drive-id ID] [PAGING]
  noko gdocs shared-drives list [--query QUERY] [PAGING]
  noko gdocs shared-drives get --drive-id ID
  noko gdocs files list [--drive-id ID] [--query QUERY] [PAGING]
  noko gdocs files get --file-id ID
  noko gdocs files download --file-id ID [SAVE]
  noko gdocs files export --file-id ID --mime-type TYPE [SAVE]
  noko gdocs permissions list --file-id ID [PAGING]
  noko gdocs permissions get --file-id ID --permission-id ID
  noko gdocs comments list --file-id ID [PAGING]
  noko gdocs comments get --file-id ID --comment-id ID
  noko gdocs replies list --file-id ID --comment-id ID [PAGING]
  noko gdocs replies get --file-id ID --comment-id ID --reply-id ID
  noko gdocs revisions list --file-id ID [PAGING]
  noko gdocs revisions get --file-id ID --revision-id ID
  noko gdocs revisions download --file-id ID --revision-id ID [SAVE]


Changes:
  noko gdocs document create (--title T | --json JSON | --json-file FILE)
  noko gdocs document batch-update --document-id ID (--text T | --json JSON | --json-file FILE)
  noko gdocs spreadsheet create --title T
  noko gdocs spreadsheet batch-update --spreadsheet-id ID --confirm-spreadsheet-id ID --input-file FILE
  noko gdocs sheet copy-to --spreadsheet-id ID --sheet-id ID --destination-spreadsheet-id ID
  noko gdocs values append --spreadsheet-id ID --range RANGE --value-input-option RAW|USER_ENTERED VALUES
  noko gdocs values update --spreadsheet-id ID --range RANGE --value-input-option RAW|USER_ENTERED VALUES
  noko gdocs values clear --spreadsheet-id ID --range RANGE --confirm-range RANGE
  noko gdocs values batch-update --spreadsheet-id ID --input-file FILE [--value-input-option OPTION]
  noko gdocs values batch-clear --spreadsheet-id ID --input-file FILE --confirm-clear
  noko gdocs values batch-clear-by-data-filter --spreadsheet-id ID --input-file FILE --confirm-clear
  noko gdocs values batch-update-by-data-filter --spreadsheet-id ID --input-file FILE [--value-input-option OPTION]
  noko gdocs folders create --name NAME --parent-id ID
  noko gdocs files upload --input FILE --name NAME --parent-id ID --mime-type TYPE [--max-bytes N]
  noko gdocs files copy --file-id ID --confirm-file-id ID [--name NAME] [--parent-id ID]
  noko gdocs files rename --file-id ID --confirm-file-id ID --name NAME
  noko gdocs files move --file-id ID --confirm-file-id ID [--add-parents IDS] [--remove-parents IDS]
  noko gdocs files trash --file-id ID --confirm-file-id ID
  noko gdocs files untrash --file-id ID --confirm-file-id ID
  noko gdocs files delete --file-id ID --confirm-file-id ID --acknowledge-permanent-delete
  noko gdocs permissions create --file-id ID --type user|group|domain|anyone --role ROLE
        [--email ADDRESS] [--domain NAME] [--acknowledge-broad-access]
  noko gdocs permissions update --file-id ID --permission-id ID --confirm-permission-id ID --role ROLE
  noko gdocs permissions delete --file-id ID --permission-id ID --confirm-permission-id ID
  noko gdocs comments create --file-id ID --content TEXT
  noko gdocs comments update --file-id ID --comment-id ID --confirm-comment-id ID --content TEXT
  noko gdocs comments delete --file-id ID --comment-id ID --confirm-comment-id ID
  noko gdocs replies create --file-id ID --comment-id ID --content TEXT [--action resolve|reopen]
  noko gdocs replies update --file-id ID --comment-id ID --reply-id ID --confirm-reply-id ID --content TEXT
  noko gdocs replies delete --file-id ID --comment-id ID --reply-id ID --confirm-reply-id ID
  noko gdocs revisions update --file-id ID --revision-id ID --confirm-revision-id ID [--keep-forever] [--publish]

PAGING: [--page-size 1..1000] [--page-token TOKEN] [--page-all [--max-pages 1..100]]
SAVE:   [--max-bytes N] [--output PATH [--overwrite]]
VALUES: (--input-file FILE | --json-values JSON | --values JSON) [--major-dimension ROWS|COLUMNS]
ROLE:   organizer, fileOrganizer, writer, commenter or reader
Every command takes [--account NAME] and [--dry-run].
A change needs the writer access of its product: run noko google auth login with --service docs:writer,
sheets:writer or drive:writer. Google sends a mail when a file is shared with a user or group.
`

// The registry id of an operation, for example "files_list".
operation_id :: proc(op: Operation) -> string {
	return COMMANDS[op].id
}

@(private)
options_of :: proc(op: Operation) -> (all, required: bit_set[Option]) {
	c := &COMMANDS[op]
	required = c.required
	for id in c.ids {required += {id}}
	return required + c.optional + EVERY, required
}

// ASCII digits only; overflow is refused before it happens.
@(private)
parse_number :: proc(text: string) -> (u64, bool) {
	if text == "" {return 0, false}
	v: u64
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {return 0, false}
		d := u64(text[i] - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
valid_id :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > MAX_ID {return false}
	for i in 0 ..< len(text) {
		switch text[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '-':
		case:
			return false
		}
	}
	return true
}

// Ids separated by single commas.
@(private)
valid_id_list :: proc(text: string) -> bool {
	rest := text
	for {
		comma := strings.index_byte(rest, ',')
		if comma < 0 {return valid_id(rest)}
		if !valid_id(rest[:comma]) {return false}
		rest = rest[comma + 1:]
	}
}

@(private)
one_of_words :: proc(value: string, words: []string) -> bool {
	for word in words {
		if value == word {return true}
	}
	return false
}

// The check of one value, and its number where it has one.
@(private)
accept_value :: proc(r: ^Request, o: Option, value: string) -> bool {
	limit := o in LARGE ? INPUT_LIMIT : MAX_VALUE
	if value == "" || len(value) > limit || !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 {
		return false
	}
	#partial switch o {
	case .Account:
		return auth.valid_name(value)
	case .Document_Id, .Spreadsheet_Id, .File_Id, .Drive_Id, .Permission_Id, .Comment_Id, .Reply_Id, .Revision_Id, .Metadata_Id,
	     .Sheet_Id, .Destination, .Parent_Id, .Confirm_Spreadsheet, .Confirm_File, .Confirm_Permission, .Confirm_Comment,
	     .Confirm_Reply, .Confirm_Revision:
		return valid_id(value)
	case .Add_Parents, .Remove_Parents:
		return valid_id_list(value)
	case .Range, .Confirm_Range:
		// As a path segment these two would move the request elsewhere.
		return COMMANDS[r.op].required >= {.Range} || (value != "." && value != "..")
	case .Value_Input:
		return one_of_words(value, {"RAW", "USER_ENTERED"})
	case .Major_Dimension:
		return one_of_words(value, {"ROWS", "COLUMNS"})
	case .Action:
		return one_of_words(value, {"resolve", "reopen"})
	case .Type:
		return one_of_words(value, {"user", "group", "domain", "anyone"})
	case .Role:
		return one_of_words(value, {"organizer", "fileOrganizer", "writer", "commenter", "reader"})
	case .Include_Tabs:
		return value == "true" || value == "false"
	case .Suggestions:
		switch value {
		case "DEFAULT_FOR_CURRENT_ACCESS", "SUGGESTIONS_INLINE", "PREVIEW_SUGGESTIONS_ACCEPTED", "PREVIEW_WITHOUT_SUGGESTIONS":
			return true
		}
		return false
	case .Page_Size:
		n, ok := parse_number(value)
		return ok && n >= 1 && n <= MAX_PAGE_SIZE
	case .Max_Pages:
		n, ok := parse_number(value)
		if !ok || n < 1 || n > MAX_MAX_PAGES {return false}
		r.max_pages = int(n)
	case .Max_Bytes:
		n, ok := parse_number(value)
		if !ok || n < 1 {return false}
		// A download is capped; an upload that asks for more is a mistake.
		if .Upload in COMMANDS[r.op].traits && n > MAX_BYTES_CAP {return false}
		r.max_bytes = min(n, MAX_BYTES_CAP)
	}
	return true
}

// args are the words after "gdocs".
cli_parse :: proc(args: []string) -> (Request, Parsed) {
	r := Request{max_bytes = DEFAULT_MAX_BYTES, max_pages = DEFAULT_MAX_PAGES}
	r.values[.Account] = google.DEFAULT_ACCOUNT
	if len(args) == 0 || (len(args) == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help")) {
		r.help = true
		return r, .Ok
	}
	if len(args) < 2 {return r, .Unknown_Command}
	// noko cannot check the file before it replaces the content.
	if args[0] == "files" && args[1] == "replace-content" {return r, .Unavailable}
	found := false
	for &c, op in COMMANDS {
		if c.group == args[0] && c.verb == args[1] {r.op, found = op, true}
	}
	if !found {return r, .Unknown_Command}
	allowed, required := options_of(r.op)
	for i := 2; i < len(args); i += 1 {
		name, value := args[i], ""
		inline := false
		if equals := strings.index_byte(name, '='); equals >= 0 {
			name, value, inline = name[:equals], name[equals + 1:], true
		}
		option: Option
		known := false
		for text, o in OPTION_NAMES {
			if text == name {option, known = o, true}
		}
		if !known || option not_in allowed || option in r.seen {return r, .Usage}
		r.seen += {option}
		if option in FLAGS {
			if inline {return r, .Usage}
			continue
		}
		if !inline {
			i += 1
			if i >= len(args) || strings.has_prefix(args[i], "--") {return r, .Usage}
			value = args[i]
		}
		if !accept_value(&r, option, value) {return r, .Usage}
		r.values[option] = value
	}
	if required - r.seen != {} {return r, .Usage}
	if .Max_Pages in r.seen && .Page_All not_in r.seen {return r, .Usage}
	if .Overwrite in r.seen && .Output not_in r.seen {return r, .Usage}
	return r, .Ok
}
