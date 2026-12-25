// Google Docs, Sheets and Drive. The operation ids are the lower-case names of
// the operations in odin/connectors/googledocs; its tests hold the two lists
// equal. The three POST reads only read.
package connector_registry

@(private = "file")
DOCS_SCOPE :: "https://www.googleapis.com/auth/documents.readonly"
@(private = "file")
SHEETS_SCOPE :: "https://www.googleapis.com/auth/spreadsheets.readonly"
@(private = "file")
DRIVE_SCOPE :: "https://www.googleapis.com/auth/drive.readonly"
@(private = "file")
DOCS_WRITE :: "https://www.googleapis.com/auth/documents"
@(private = "file")
SHEETS_WRITE :: "https://www.googleapis.com/auth/spreadsheets"
@(private = "file")
DRIVE_WRITE :: "https://www.googleapis.com/auth/drive.file"

@(private = "file")
googledocs_hosts := [?]string{"docs.googleapis.com", "sheets.googleapis.com", "www.googleapis.com", "upload.googleapis.com"}

@(private = "file")
googledocs_operations := [?]Operation {
	{"document_get", .Read, DOCS_SCOPE},
	{"spreadsheet_get", .Read, SHEETS_SCOPE},
	{"spreadsheet_filter", .Read, SHEETS_SCOPE},
	{"values_get", .Read, SHEETS_SCOPE},
	{"values_batch_get", .Read, SHEETS_SCOPE},
	{"values_filter", .Read, SHEETS_SCOPE},
	{"metadata_get", .Read, SHEETS_SCOPE},
	{"metadata_search", .Read, SHEETS_SCOPE},
	{"about_get", .Read, DRIVE_SCOPE},
	{"changes_start", .Read, DRIVE_SCOPE},
	{"changes_list", .Read, DRIVE_SCOPE},
	{"drives_list", .Read, DRIVE_SCOPE},
	{"drives_get", .Read, DRIVE_SCOPE},
	{"files_list", .Read, DRIVE_SCOPE},
	{"files_get", .Read, DRIVE_SCOPE},
	{"files_download", .Read, DRIVE_SCOPE},
	{"files_export", .Read, DRIVE_SCOPE},
	{"permissions_list", .Read, DRIVE_SCOPE},
	{"permissions_get", .Read, DRIVE_SCOPE},
	{"comments_list", .Read, DRIVE_SCOPE},
	{"comments_get", .Read, DRIVE_SCOPE},
	{"replies_list", .Read, DRIVE_SCOPE},
	{"replies_get", .Read, DRIVE_SCOPE},
	{"revisions_list", .Read, DRIVE_SCOPE},
	{"revisions_get", .Read, DRIVE_SCOPE},
	{"revisions_download", .Read, DRIVE_SCOPE},
	{"document_create", .Write, DOCS_WRITE},
	{"document_update", .Write, DOCS_WRITE},
	{"spreadsheet_create", .Write, SHEETS_WRITE},
	{"spreadsheet_update", .Write, SHEETS_WRITE},
	{"sheet_copy", .Write, SHEETS_WRITE},
	{"values_append", .Write, SHEETS_WRITE},
	{"values_update", .Write, SHEETS_WRITE},
	{"values_clear", .Write, SHEETS_WRITE},
	{"values_batch_update", .Write, SHEETS_WRITE},
	{"values_batch_clear", .Write, SHEETS_WRITE},
	{"values_filter_clear", .Write, SHEETS_WRITE},
	{"values_filter_update", .Write, SHEETS_WRITE},
	{"folders_create", .Write, DRIVE_WRITE},
	{"files_upload", .Write, DRIVE_WRITE},
	{"files_copy", .Write, DRIVE_WRITE},
	{"files_rename", .Write, DRIVE_WRITE},
	{"files_move", .Write, DRIVE_WRITE},
	{"files_trash", .Write, DRIVE_WRITE},
	{"files_untrash", .Write, DRIVE_WRITE},
	{"files_delete", .Delete, DRIVE_WRITE},
	{"permissions_create", .Write, DRIVE_WRITE},
	{"permissions_update", .Write, DRIVE_WRITE},
	{"permissions_delete", .Delete, DRIVE_WRITE},
	{"comments_create", .Write, DRIVE_WRITE},
	{"comments_update", .Write, DRIVE_WRITE},
	{"comments_delete", .Delete, DRIVE_WRITE},
	{"replies_create", .Write, DRIVE_WRITE},
	{"replies_update", .Write, DRIVE_WRITE},
	{"replies_delete", .Delete, DRIVE_WRITE},
	{"revisions_update", .Write, DRIVE_WRITE},
}

@(private = "file")
googledocs := Family {
	id                = "googledocs",
	title             = "Google Docs, Sheets and Drive",
	hosts             = googledocs_hosts[:],
	credential_hosts  = googledocs_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = googledocs_operations[:],
}

@(init, private = "file")
register_googledocs :: proc "contextless" () {
	add(&googledocs)
}
