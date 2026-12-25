// Gmail, read only. The operation ids are the names of the closed operation
// set in odin/connectors/gmail.
package connector_registry

@(private = "file")
SCOPE :: "https://www.googleapis.com/auth/gmail.readonly"

@(private = "file")
gmail_hosts := [?]string{"gmail.googleapis.com"}

@(private = "file")
gmail_operations := [?]Operation {
	{"message_get", .Read, SCOPE},
	{"messages_list", .Read, SCOPE},
	{"messages_search", .Read, SCOPE},
	{"collect", .Read, SCOPE},
	{"resume", .Read, SCOPE},
	{"digest", .Read, SCOPE},
	{"profile", .Read, SCOPE},
	{"labels", .Read, SCOPE},
	{"thread_get", .Read, SCOPE},
	{"threads_list", .Read, SCOPE},
	{"attachment_get", .Read, SCOPE},
}

@(private = "file")
gmail := Family {
	id                = "gmail",
	title             = "Gmail",
	hosts             = gmail_hosts[:],
	credential_hosts  = gmail_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = gmail_operations[:],
}

@(init, private = "file")
register_gmail :: proc "contextless" () {
	add(&gmail)
}
