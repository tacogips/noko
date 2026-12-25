// Gmail drafts and sending. The operation ids are those of
// odin/connectors/gmailwrite (docs/migration/noko-gmail-write.md). The
// credentials stay under the service "google". A row conveys no authority.
package connector_registry

@(private = "file")
READ :: "https://www.googleapis.com/auth/gmail.readonly"
@(private = "file")
COMPOSE :: "https://www.googleapis.com/auth/gmail.compose"
@(private = "file")
SEND :: "https://www.googleapis.com/auth/gmail.send"

@(private = "file")
gmail_write_hosts := [?]string{"gmail.googleapis.com"}

@(private = "file")
gmail_write_operations := [?]Operation {
	{"drafts_list", .Read, READ},
	{"draft_get", .Read, READ},
	{"draft_create", .Write, COMPOSE},
	{"draft_update", .Write, COMPOSE},
	{"draft_reply", .Write, COMPOSE},
	{"draft_forward", .Write, COMPOSE},
	{"draft_delete", .Delete, COMPOSE},
	{"send_message", .Send, SEND},
	{"send_reply", .Send, SEND},
	{"send_forward", .Send, SEND},
	{"send_draft", .Send, SEND},
}

@(private = "file")
gmail_write := Family {
	id                = "gmail-write",
	title             = "Gmail drafts and sending",
	hosts             = gmail_write_hosts[:],
	credential_hosts  = gmail_write_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = gmail_write_operations[:],
}

@(init, private = "file")
register_gmail_write :: proc "contextless" () {
	add(&gmail_write)
}
