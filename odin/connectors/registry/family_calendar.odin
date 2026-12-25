// Google Calendar. Each row names the scope that its requests need; the account
// and its consent are those of the google family.
package connector_registry

@(private = "file")
EVENTS_READ :: "https://www.googleapis.com/auth/calendar.events.readonly"
@(private = "file")
EVENTS :: "https://www.googleapis.com/auth/calendar.events"
@(private = "file")
CALENDARS :: "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
@(private = "file")
FREEBUSY :: "https://www.googleapis.com/auth/calendar.freebusy"

@(private = "file")
calendar_hosts := [?]string{"www.googleapis.com"}

@(private = "file")
calendar_operations := [?]Operation {
	{"calendars", .Read, CALENDARS},
	{"events", .Read, EVENTS_READ},
	{"event", .Read, EVENTS_READ},
	{"raw_read", .Read, EVENTS_READ},
	{"free_busy", .Read, FREEBUSY},
	{"create", .Write, EVENTS},
	{"update", .Write, EVENTS},
	{"raw_write", .Write, EVENTS},
	{"delete", .Delete, EVENTS},
	{"raw_delete", .Delete, EVENTS},
}

@(private = "file")
calendar := Family {
	id                = "calendar",
	title             = "Google Calendar",
	hosts             = calendar_hosts[:],
	credential_hosts  = calendar_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = calendar_operations[:],
}

@(init, private = "file")
register_calendar :: proc "contextless" () {
	add(&calendar)
}
