// Notion, reading and writing (odin/connectors/notion). The token goes to the
// API host only; the other two hosts serve Notion-hosted files without a
// credential. A write scope names what the Notion integration must be allowed to
// do; noko itself asks for --allow-write at login.
package connector_registry

@(private = "file")
CONTENT :: "read_content"

@(private = "file")
COMMENTS :: "read_comments"

@(private = "file")
INSERT :: "insert_content"

@(private = "file")
UPDATE :: "update_content"

@(private = "file")
notion_hosts := [?]string{"api.notion.com", "prod-files-secure.s3.us-west-2.amazonaws.com", "s3.us-west-2.amazonaws.com"}

@(private = "file")
notion_credential_hosts := [?]string{"api.notion.com"}

@(private = "file")
notion_operations := [?]Operation {
	{"searchPages", .Read, CONTENT},
	{"searchDataSources", .Read, CONTENT},
	{"page", .Read, CONTENT},
	{"pageMarkdown", .Read, CONTENT},
	{"pageProperty", .Read, CONTENT},
	{"block", .Read, CONTENT},
	{"blockChildren", .Read, CONTENT},
	{"findChildPage", .Read, CONTENT},
	{"fileUpload", .Read, CONTENT},
	{"downloadBlockFile", .Read, CONTENT},
	{"downloadBlockImage", .Read, CONTENT},
	{"database", .Read, CONTENT},
	{"dataSource", .Read, CONTENT},
	{"queryDataSource", .Read, CONTENT},
	{"comments", .Read, COMMENTS},
	{"comment", .Read, COMMENTS},
	{"createPage", .Write, INSERT},
	{"updatePage", .Write, UPDATE},
	{"archivePage", .Delete, UPDATE},
	{"restorePage", .Write, UPDATE},
	{"appendBlocks", .Write, INSERT},
	{"updateBlock", .Write, UPDATE},
	{"deleteBlock", .Delete, UPDATE},
	{"updateMarkdown", .Write, UPDATE},
	{"createFileUpload", .Write, INSERT},
	{"createAttachmentUpload", .Write, INSERT},
	{"ensurePagePath", .Write, INSERT},
	{"uploadLocalFile", .Write, INSERT},
	{"publishPage", .Write, INSERT},
}

@(private = "file")
notion := Family {
	id                = "notion",
	title             = "Notion",
	hosts             = notion_hosts[:],
	credential_hosts  = notion_credential_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = notion_operations[:],
}

@(init, private = "file")
register_notion :: proc "contextless" () {
	add(&notion)
}
