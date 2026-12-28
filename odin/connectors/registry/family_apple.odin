// Calendar, Reminders, Notes, Mail and Clock on this Mac (odin/connectors/apple). No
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
	{"calendar_create", .Write, "calendar"},
	{"calendar_update", .Write, "calendar"},
	{"calendar_delete", .Delete, "calendar"},
	{"reminders_create", .Write, "reminders"},
	{"reminders_update", .Write, "reminders"},
	{"reminders_delete", .Delete, "reminders"},
	{"notes_create", .Write, "notes"},
	{"notes_replace", .Write, "notes"},
	{"notes_move", .Write, "notes"},
	{"notes_delete", .Delete, "notes"},
	{"notes_create_folder", .Write, "notes"},
	{"notes_delete_folder", .Delete, "notes"},
	{"mail_set_read", .Write, "mail"},
	{"mail_set_flagged", .Write, "mail"},
	{"mail_move", .Write, "mail"},
	{"mail_delete", .Delete, "mail"},
	{"notifications_post", .Write, "notifications"},
	{"alarms_list", .Read, "clock"},
	{"alarms_create", .Write, "clock"},
	{"alarms_update", .Write, "clock"},
	{"alarms_toggle", .Write, "clock"},
	{"alarms_delete", .Delete, "clock"},
	{"notes_attachments", .Read, "notes_attachments"},
	{"attachments_export", .Write, "file_export"},
	{"notifications_list", .Read, "notifications_read"},
	{"notifications_settings", .Read, "notifications_read"},
	{"notifications_dismiss", .Delete, "notifications_dismiss"},
	{"phone_call", .Send, "continuity_call"},
	{"phone_end", .Write, "continuity_end"},
	{"phone_audio", .Write, "phone_audio"},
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
