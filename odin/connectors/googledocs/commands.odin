// `noko gdocs`: reads Google Docs, Sheets and Drive with the account of
// `noko google auth` (docs/migration/noko-gdocs-read.md). This file holds the
// closed set of commands, their data and the argument grammar. It is pure.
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
}

// The order is the order of the query fields in a URL.
Option :: enum u8 {
	Account, Dry_Run, Document_Id, Spreadsheet_Id, File_Id, Drive_Id, Permission_Id, Comment_Id, Reply_Id, Revision_Id,
	Metadata_Id, Range, Include_Tabs, Suggestions, Input_File, Query, Page_Size, Page_Token, Page_All, Max_Pages,
	Mime_Type, Max_Bytes, Output, Overwrite,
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
}

@(private)
Trait :: enum u8 {
	Post, // sends the input file; only reads
	Paged,
	Media, // the answer is a file, not JSON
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
}

@(private)
DOCS_HOST :: "docs.googleapis.com"
@(private)
SHEETS_HOST :: "sheets.googleapis.com"
@(private)
DRIVE_HOST :: "www.googleapis.com"

HOSTS := [3]string{DOCS_HOST, SHEETS_HOST, DRIVE_HOST}

@(private)
DOCS :: google.Need{.Docs, .Reader}
@(private)
SHEETS :: google.Need{.Sheets, .Reader}
@(private)
DRIVE :: google.Need{.Drive, .Reader}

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
FLAGS :: bit_set[Option]{.Dry_Run, .Page_All, .Overwrite} // take no value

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

PAGING: [--page-size 1..1000] [--page-token TOKEN] [--page-all [--max-pages 1..100]]
SAVE:   [--max-bytes N] [--output PATH [--overwrite]]
Every command takes [--account NAME] and [--dry-run]. Nothing is written to Google.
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

// The check of one value, and its number where it has one.
@(private)
accept_value :: proc(r: ^Request, o: Option, value: string) -> bool {
	if value == "" || len(value) > MAX_VALUE || !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 {
		return false
	}
	#partial switch o {
	case .Account:
		return auth.valid_name(value)
	case .Document_Id, .Spreadsheet_Id, .File_Id, .Drive_Id, .Permission_Id, .Comment_Id, .Reply_Id, .Revision_Id, .Metadata_Id:
		return valid_id(value)
	case .Range:
		// As a path segment these two would move the request elsewhere.
		return COMMANDS[r.op].required >= {.Range} || (value != "." && value != "..")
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
