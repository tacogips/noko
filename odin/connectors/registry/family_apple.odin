// Calendar, Reminders, Notes and Mail on this Mac (odin/connectors/apple). No
// host and no credential: macOS asks the user for each permission.
package connector_registry

@(private = "file")
apple_operations := [?]Operation {
	{"permissions_status", .Read, "macos_privacy"},
	{"permissions_request", .Write, "macos_privacy"},
	{"calendar_sources", .Read, "calendar"},
	{"calendar_list", .Read, "calendar"},
	{"calendar_events", .Read, "calendar"},
	{"reminders_list", .Read, "reminders"},
	{"notes_accounts", .Read, "notes"},
	{"notes_folders", .Read, "notes"},
	{"notes_list", .Read, "notes"},
	{"notes_get", .Read, "notes"},
	{"notes_search", .Read, "notes"},
	{"mail_accounts", .Read, "mail"},
	{"mail_mailboxes", .Read, "mail"},
	{"mail_messages", .Read, "mail"},
	{"mail_get", .Read, "mail"},
}

@(private = "file")
apple := Family {
	id         = "apple",
	title      = "Apple apps",
	local      = true,
	operations = apple_operations[:],
}

@(init, private = "file")
register_apple :: proc "contextless" () {
	add(&apple)
}
