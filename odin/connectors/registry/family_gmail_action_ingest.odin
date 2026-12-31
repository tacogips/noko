// Separate registry authority for saved Gmail MessageBox ingest.
package connector_registry

@(private = "file")
gmail_action_ingest_hosts := [?]string{"gmail.googleapis.com"}

@(private = "file")
gmail_action_ingest_operations := [?]Operation{
	{"import_message", .Write, "https://mail.google.com/"},
	{"insert_message", .Write, "https://mail.google.com/"},
}

@(private = "file")
gmail_action_ingest := Family{
	id = "gmail-ingest",
	title = "Gmail MessageBox ingest",
	hosts = gmail_action_ingest_hosts[:],
	credential_hosts = gmail_action_ingest_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations = gmail_action_ingest_operations[:],
}

@(init, private = "file")
register_gmail_action_ingest :: proc "contextless" () {
	add(&gmail_action_ingest)
}
