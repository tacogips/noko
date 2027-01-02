package saved_calendar_test

import "core:mem"
import "core:strings"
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
	// The prepared request is compact JSON with sorted keys.
	body :: `{"conferenceData":{"createRequest":{"requestId":"replace"}},"summary":"fixture"}`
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
	testing.expect_value(t, string(original), body)
	testing.expect(t, string(reviewed) != body)
	reopened, authenticated := cal.restore_saved(&p, reviewed, allocator)
	if !testing.expect_value(t, authenticated, cal.Status.Ok) {return}
	testing.expect_value(t, cal.saved_request_digest(&reopened), cal.saved_request_digest(&frozen))
	_, substituted := cal.restore_saved(&p, original, allocator)
	testing.expect_value(t, substituted, cal.Status.Invalid_Request)
	check_borrowed_event_body(t, allocator)
}

@(private = "file")
check_borrowed_event_body :: proc(t: ^testing.T, allocator: mem.Allocator) {
	source :: `{ "summary": "borrowed", "conferenceData": {"createRequest":{"z":1,"requestId":"replace","a":2}}}`
	canonical :: `{"conferenceData":{"createRequest":{"a":2,"requestId":"replace","z":1}},"summary":"borrowed"}`
	prefix :: `{"conferenceData":{"createRequest":{"a":2,"requestId":"`
	suffix :: `","z":1}},"summary":"borrowed"}`
	buffer: [len(source)]u8
	copy(buffer[:], source)
	borrowed := string(buffer[:])
	create := spec.Selection{id = .Create, args = #partial {.Calendar = "primary", .Body = borrowed}}
	prepared, st := cal.prepare_saved(create, "calendar", allocator)
	if !testing.expect_value(t, st, cal.Status.Ok) {return}
	_, _, original := cal.saved_request(&prepared)
	original_digest := cal.saved_request_digest(&prepared)
	testing.expect_value(t, string(original), canonical)
	testing.expect_value(t, borrowed, source)

	direct, dst := cal.prepare({"create", "primary", borrowed}, allocator)
	if !testing.expect_value(t, dst, cal.Status.Ok) {return}
	testing.expect(t, len(direct.body) == len(prefix) + 36 + len(suffix) &&
	               strings.has_prefix(string(direct.body), prefix) && strings.has_suffix(string(direct.body), suffix),
	               "direct create replaces only the request ID")
	testing.expect_value(t, borrowed, source)

	frozen, fst := cal.freeze_saved(&prepared, allocator)
	if !testing.expect_value(t, fst, cal.Status.Ok) {return}
	_, _, reviewed := cal.saved_request(&frozen)
	frozen_digest := cal.saved_request_digest(&frozen)
	reviewed_text := string(reviewed)
	if !testing.expect(t, len(reviewed_text) == len(prefix) + 36 + len(suffix) &&
	                   strings.has_prefix(reviewed_text, prefix) && strings.has_suffix(reviewed_text, suffix),
	                   "only the request ID was replaced") {return}
	id := reviewed_text[len(prefix):len(prefix) + 36]
	testing.expect_value(t, id[14], '4')
	testing.expect(t, strings.index_byte("89ab", id[19]) >= 0, "UUID variant")

	review_buffer: [len(prefix) + 36 + len(suffix)]u8
	copy(review_buffer[:], reviewed)
	restored, rst := cal.restore_saved(&prepared, review_buffer[:], allocator)
	if !testing.expect_value(t, rst, cal.Status.Ok) {return}
	testing.expect_value(t, string(review_buffer[:]), reviewed_text)
	review_buffer[len(prefix) + 14] = '1'
	_, wrong_version := cal.restore_saved(&prepared, review_buffer[:], allocator)
	testing.expect_value(t, wrong_version, cal.Status.Invalid_Request)
	review_buffer[len(prefix) + 14] = '4'
	review_buffer[len(review_buffer) - 3] = 'X'
	_, tampered := cal.restore_saved(&prepared, review_buffer[:], allocator)
	testing.expect_value(t, tampered, cal.Status.Invalid_Request)
	_, _, restored_body := cal.saved_request(&restored)
	testing.expect_value(t, string(restored_body), reviewed_text)
	testing.expect_value(t, cal.saved_request_digest(&restored), frozen_digest)
	testing.expect_value(t, cal.saved_request_digest(&frozen), frozen_digest)

	for selection in ([?]spec.Selection{
		{id = .Update, args = #partial {.Calendar = "primary", .Event = "E", .Body = borrowed}},
		{id = .Raw_Write, args = #partial {.Method = "POST", .Path = "calendars/primary/events", .Access = "write", .Body = borrowed}},
	}) {
		other, ost := cal.prepare_saved(selection, "calendar", allocator)
		if !testing.expect_value(t, ost, cal.Status.Ok) {continue}
		other_frozen, ofst := cal.freeze_saved(&other, allocator)
		if !testing.expect_value(t, ofst, cal.Status.Ok) {continue}
		_, _, other_body := cal.saved_request(&other_frozen)
		testing.expect_value(t, string(other_body), canonical)
		_, wrong := cal.restore_saved(&other, reviewed, allocator)
		testing.expect_value(t, wrong, cal.Status.Invalid_Request)
	}
	testing.expect_value(t, string(original), canonical)
	testing.expect_value(t, cal.saved_request_digest(&prepared), original_digest)
	prepared_again, ast := cal.prepare_saved(create, "calendar", allocator)
	if !testing.expect_value(t, ast, cal.Status.Ok) {return}
	testing.expect_value(t, cal.saved_request_digest(&prepared_again), original_digest)
	testing.expect_value(t, borrowed, source)
}
