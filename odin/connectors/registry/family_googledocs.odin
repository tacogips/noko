// Google Docs, Sheets and Drive, read only. The operation ids are the lower-case
// names of the operations in odin/connectors/googledocs; its tests hold the two
// lists equal. The three POST operations only read.
package connector_registry

@(private = "file")
DOCS_SCOPE :: "https://www.googleapis.com/auth/documents.readonly"
@(private = "file")
SHEETS_SCOPE :: "https://www.googleapis.com/auth/spreadsheets.readonly"
@(private = "file")
DRIVE_SCOPE :: "https://www.googleapis.com/auth/drive.readonly"

@(private = "file")
googledocs_hosts := [?]string{"docs.googleapis.com", "sheets.googleapis.com", "www.googleapis.com"}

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
