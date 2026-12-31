package saved_calendar_test

import "core:mem"
import "core:testing"
import cal "../../../odin/connectors/calendar"
import spec "../../../odin/connectors/calendar/spec"
import registry "../../../odin/connectors/registry"

@(test)
registry_and_direct_builders_match_saved_rows :: proc(t: ^testing.T) {
	Case :: struct {
		id: spec.ID,
		operands: [spec.Option]string,
		direct: []string,
	}
	free :: `{"timeMin":"2026-03-08T01:59:59.999999999-08:00","timeMax":"2026-03-08T03:00:00-07:00","items":[{"id":"primary"}]}`
	event :: `{"summary":"fixture","start":{"date":"2026-03-08"},"end":{"date":"2026-03-09"}}`
	rows := [?]Case{
		{.Calendars, {}, {"calendars"}},
		{.Events, #partial {.Calendar = "team/α"}, {"events", "team/α"}},
		{.Event, #partial {.Calendar = "team/α", .Event = "event#1"}, {"event", "team/α", "event#1"}},
		{.Free_Busy, #partial {.Body = free}, {"free-busy", free}},
		{.Create, #partial {.Calendar = "primary", .Body = event}, {"create", "primary", event}},
		{.Update, #partial {.Calendar = "primary", .Event = "E", .Body = event}, {"update", "primary", "E", event}},
		{.Delete, #partial {.Calendar = "primary", .Event = "E"}, {"delete", "primary", "E"}},
		{.Raw_Read, #partial {.Method = "GET", .Access = "auto", .Path = "calendars/primary/events?pageToken=a%3Db&maxResults=5"},
		 {"raw-api", "GET", "calendars/primary/events?pageToken=a%3Db&maxResults=5", "auto"}},
		{.Raw_Write, #partial {.Method = "PATCH", .Access = "write", .Path = "calendars/primary/events/E", .Body = event},
		 {"raw-api", "PATCH", "calendars/primary/events/E", "write", event}},
		{.Raw_Delete, #partial {.Method = "DELETE", .Access = "write", .Path = "calendars/primary/events/E"},
		 {"raw-api", "DELETE", "calendars/primary/events/E", "write"}},
	}
	family, registered := registry.find("calendar")
	if !testing.expect(t, registered) {return}
	testing.expect_value(t, len(family.operations), len(rows))
	a: mem.Dynamic_Arena
	mem.dynamic_arena_init(&a)
	defer mem.dynamic_arena_destroy(&a)
	allocator := mem.dynamic_arena_allocator(&a)
	for row in rows {
		selection := spec.Selection{row.id, row.operands}
		_, known := cal.saved_registry(selection)
		testing.expect(t, known)
		saved, st := cal.prepare_saved(selection, "calendar-fixture", allocator)
		direct, dst := cal.prepare(row.direct, allocator)
		if !testing.expect(t, st == .Ok && dst == .Ok) {return}
		_, url, bytes := cal.saved_request(&saved)
		testing.expect_value(t, url, direct.url)
		testing.expect_value(t, string(bytes), string(direct.body))
	}
}

@(test)
saved_raw_only_allows_one_calendar_relative_request :: proc(t: ^testing.T) {
	for path in ([?]string{
		"https://unknown.invalid/calendar/v3/events", "//calendars/primary/events", "calendars/../events",
		"calendars/%2f/events", "calendars/primary/events#fragment", "calendars\\primary",
		"calendars/primary/events?access_TOKEN=x", "calendars/primary/events?%61ccess_token=x",
		"calendars/primary/events?apiKey=x", "calendars/primary/events?oauth_token=x",
		"calendars/primary/events?key=x", "calendars/primary/events?_method=DELETE",
		"calendars/primary/events?X_HTTP_METHOD_OVERRIDE=DELETE",
		"calendars/primary/events?pageToken=1&PageToken=2",
		"calendars/primary/events?bad=%q2", "calendars/primary/events?maxResults=5;",
	}) {
		s := spec.Selection{id = .Raw_Read, args = #partial {.Method = "GET", .Path = path, .Access = "read"}}
		testing.expect(t, !spec.valid(s), path)
	}
}

@(test)
saved_free_busy_bounds_and_meet_id :: proc(t: ^testing.T) {
	body :: `{"summary":"fixture","conferenceData":{"createRequest":{"requestId":"replace"}}}`
	a: mem.Dynamic_Arena
	mem.dynamic_arena_init(&a)
	defer mem.dynamic_arena_destroy(&a)
	allocator := mem.dynamic_arena_allocator(&a)
	for row in ([?]struct{body: string, status: cal.Status}{
		{`{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2027-01-02T00:00:00Z","items":[{"id":"primary"}]}`, .Ok},
		{`{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2027-01-02T00:00:00.000000001Z","items":[{"id":"primary"}]}`, .Invalid_Request},
		{`{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"id":"primary"}],"groupExpansionMax":101}`, .Invalid_Request},
	}) {
		_, parsed := cal.prepare_saved({id = .Free_Busy, args = #partial {.Body = row.body}}, "calendar", allocator)
		testing.expect_value(t, parsed, row.status)
	}
	p, st := cal.prepare_saved({id = .Create, args = #partial {.Calendar = "primary", .Body = body}}, "calendar", allocator)
	if !testing.expect_value(t, st, cal.Status.Ok) {return}
	frozen, built := cal.freeze_saved(&p, allocator)
	if !testing.expect_value(t, built, cal.Status.Ok) {return}
	_, _, original := cal.saved_request(&p)
	_, _, reviewed := cal.saved_request(&frozen)
	testing.expect(t, string(original) == body && string(reviewed) != body)
	reopened, authenticated := cal.restore_saved(&p, reviewed, allocator)
	if !testing.expect_value(t, authenticated, cal.Status.Ok) {return}
	testing.expect_value(t, cal.saved_request_digest(&reopened), cal.saved_request_digest(&frozen))
	_, substituted := cal.restore_saved(&p, original, allocator)
	testing.expect_value(t, substituted, cal.Status.Invalid_Request)
}
