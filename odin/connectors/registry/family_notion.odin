// Notion, reading (odin/connectors/notion). The token goes to the API host
// only; the other two hosts serve Notion-hosted files without a credential.
// The write part of the connector adds its rows here.
package connector_registry

@(private = "file")
CONTENT :: "read_content"

@(private = "file")
COMMENTS :: "read_comments"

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
