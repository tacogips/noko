// `noko calendar`: arguments become one Plan, a checked request that nothing
// has been sent for. run sends it with the Google account of
// odin/connectors/google. docs/migration/noko-calendar.md holds the invariants.
package connector_calendar

import "core:crypto"
import "core:encoding/uuid"
import "core:mem"
import "core:strings"
import auth "../auth"
import google "../google"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(CALENDAR_MUTANT, "")

SERVICE :: "calendar" // registry family

MAX_URL :: 8192

@(private)
BASE :: "https://www.googleapis.com/calendar/v3/"

Status :: enum u8 {
	Ok,
	Usage, // before anything is sent, as are the next two
	Invalid_Request,
	Write_Disabled,
	Unsupported,
	Memory,
	Sign_In, // Env.sign_in says why
	Refused, // final 3xx or 4xx
	Rate_Limited,
	Network,
	Cancelled,
	Too_Large, // reads only, as are the next two
	Bad_Response,
	Unsafe_Response,
	Applied_Unread, // changes only, as is the next
	Outcome_Unknown,
}

Op :: enum u8 {
	Calendars,
	Events,
	Event,
	Free_Busy,
	Raw_Read,
	Create,
	Update,
	Delete,
	Raw_Write,
	Raw_Delete,
}

Method :: enum u8 {
	Get,
	Post,
	Put,
	Patch,
	Delete,
}

Plan :: struct {
	help:    bool,
	op:      Op,
	writer:  bool, // raw-api GET with ACCESS write
	method:  Method,
	url:     string,
	body:    []u8, // nil: none
	account: string, // lifetime: borrowed from the arguments
}

USAGE :: `noko calendar [--account NAME] calendars
noko calendar [--account NAME] events CALENDAR
noko calendar [--account NAME] event CALENDAR ID
noko calendar [--account NAME] free-busy JSON
noko calendar [--account NAME] graphql [query] QUERY [JSON]
noko calendar [--account NAME] raw-api METHOD PATH ACCESS [JSON]
noko calendar [--account NAME] create CALENDAR JSON
noko calendar [--account NAME] update CALENDAR ID JSON
noko calendar [--account NAME] delete CALENDAR ID

Sign in first: noko google auth login --service calendar
Changes need:  noko google auth login --service calendar:writer
One page is returned. The next is: raw-api GET 'calendars/ID/events?pageToken=...' read
ACCESS is auto, read or write; only write may change a calendar.
`

is_change :: proc(p: ^Plan) -> bool {
	switch p.op {
	case .Create, .Update, .Delete, .Raw_Write, .Raw_Delete:
		return true
	case .Calendars, .Events, .Event, .Free_Busy, .Raw_Read:
	}
	return false
}

@(private)
Url :: struct {
	buffer: [MAX_URL]u8,
	n:      int,
	full:   bool,
}

@(private)
url_put :: proc(u: ^Url, s: string) {
	if len(s) > len(u.buffer) - u.n {
		u.full = true
		return
	}
	u.n += copy(u.buffer[u.n:], s)
}

// An id or name is exactly one path segment.
@(private)
url_segment :: proc(u: ^Url, id: string) -> bool {
	if id == "" || id == "." || id == ".." {return false}
	HEX := "0123456789ABCDEF"
	for i in 0 ..< len(id) {
		c := id[i]
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
			url_put(u, id[i:i + 1])
		case:
			escaped := [3]u8{'%', HEX[c >> 4], HEX[c & 15]}
			url_put(u, string(escaped[:]))
		}
	}
	return true
}

@(private)
url_clone :: proc(u: ^Url, allocator: mem.Allocator) -> (string, Status) {
	if u.full {return "", .Invalid_Request}
	s, err := strings.clone(string(u.buffer[:u.n]), allocator)
	if err != nil || len(s) != u.n {return "", .Memory}
	return s, .Ok
}

@(private)
build_url :: proc(segments: []string, allocator: mem.Allocator) -> (string, Status) {
	u: Url
	url_put(&u, BASE)
	for segment, i in segments {
		if i > 0 {url_put(&u, "/")}
		if !url_segment(&u, segment) {return "", .Invalid_Request}
	}
	return url_clone(&u, allocator)
}

// Names are letters, digits and _, values visible ASCII with whole escapes, and
// nothing that carries a key or token.
@(private)
query_valid :: proc(query: string) -> bool {
	rest := query
	for {
		end := strings.index_byte(rest, '&')
		pair := rest if end < 0 else rest[:end]
		if pair == "" {return false}
		equals := strings.index_byte(pair, '=')
		name := pair if equals < 0 else pair[:equals]
		if name == "" || name == "access_token" || name == "oauth_token" || name == "key" {return false}
		for i in 0 ..< len(name) {
			if !is_word(name[i]) {return false}
		}
		value := "" if equals < 0 else pair[equals + 1:]
		for i in 0 ..< len(value) {
			c := value[i]
			if c < 0x21 || c > 0x7e || c == '#' || c == '\\' {return false}
			if c == '%' {
				if i + 2 >= len(value) {return false}
				_, high := hex_digit(value[i + 1])
				_, low := hex_digit(value[i + 2])
				if !high || !low {return false}
			}
		}
		if end < 0 {return true}
		rest = rest[end + 1:]
	}
}

@(private)
raw_url :: proc(given: string, allocator: mem.Allocator) -> (string, Status) {
	path, query := given, ""
	mark := strings.index_byte(given, '?')
	if mark >= 0 {path, query = given[:mark], given[mark + 1:]}
	path = strings.trim_prefix(path, "/")
	if path == "" || strings.index_any(path, "%\\#") >= 0 {return "", .Invalid_Request}
	if mark >= 0 && !query_valid(query) {return "", .Invalid_Request}
	u: Url
	url_put(&u, BASE)
	rest := path
	for {
		end := strings.index_byte(rest, '/')
		segment := rest if end < 0 else rest[:end]
		if !url_segment(&u, segment) {return "", .Invalid_Request}
		if end < 0 {break}
		url_put(&u, "/")
		rest = rest[end + 1:]
	}
	if mark >= 0 {
		url_put(&u, "?")
		url_put(&u, query)
	}
	return url_clone(&u, allocator)
}

// An argument as JSON. lifetime: borrows from text.
@(private)
argument :: proc(text: string, allocator: mem.Allocator) -> (Value, Status) {
	v, e := json_parse(transmute([]u8)text, allocator)
	switch e {
	case .Syntax, .Limit: return {}, .Invalid_Request // arguments are not limited
	case .Memory: return {}, .Memory
	case .None:
	}
	return v, .Ok
}

// The compact, sorted request body in allocator.
@(private)
encode :: proc(v: Value, allocator: mem.Allocator) -> ([]u8, Status) {
	out := make([dynamic]u8, allocator)
	if json_write(&out, v, nil) != .None {return nil, .Memory}
	// safety: the arena of the Plan owns the buffer; nothing deletes it by itself.
	return out[:], .Ok
}

@(private)
get_plan :: proc(op: Op, segments: []string, allocator: mem.Allocator) -> (Plan, Status) {
	url, st := build_url(segments, allocator)
	if st != .Ok {return {}, st}
	return {op = op, method = .Get, url = url}, .Ok
}

@(private)
free_busy_plan :: proc(input: ^Value, allocator: mem.Allocator) -> (Plan, Status) {
	if !free_busy_valid(input) {return {}, .Invalid_Request}
	body, st := encode(input^, allocator)
	if st != .Ok {return {}, st}
	url, ust := build_url({"freeBusy"}, allocator)
	if ust != .Ok {return {}, ust}
	return {op = .Free_Busy, method = .Post, url = url, body = body}, .Ok
}

// create and update. A new event with a conference request gets a fresh
// requestId, once, so every send of this command has the same bytes.
@(private)
event_plan :: proc(op: Op, segments: []string, text: string, allocator: mem.Allocator, request_id: Maybe(string) = nil) -> (Plan, Status) {
	event, st := argument(text, allocator)
	if st != .Ok {return {}, st}
	if event.kind != .Object {return {}, .Invalid_Request}
	if op == .Create {
		data, _ := json_get(&event, "conferenceData")
		request, found := json_get(data, "createRequest")
		if found && request.kind == .Object {
			if id, supplied := request_id.?; supplied {
				if id != "" && !json_set_text(request, "requestId", id) {return {}, .Memory}
			} else {
				context.random_generator = crypto.random_generator()
				buffer: [uuid.EXPECTED_LENGTH]u8
				generated, err := strings.clone(uuid.to_string_buffer(uuid.generate_v4(), buffer[:]), allocator)
				if err != nil || len(generated) != len(buffer) {return {}, .Memory}
				if !json_set_text(request, "requestId", generated) {return {}, .Memory}
			}
		}
	}
	body, bst := encode(event, allocator)
	if bst != .Ok {return {}, bst}
	url, ust := build_url(segments, allocator)
	if ust != .Ok {return {}, ust}
	method: Method = op == .Create ? .Post : .Patch
	return {op = op, method = method, url = url, body = body}, .Ok
}

@(private)
graphql_plan :: proc(query, text: string, allocator: mem.Allocator) -> (Plan, Status) {
	root, ok := root_field(query)
	if !ok {return {}, .Invalid_Request}
	args, st := argument(text, allocator)
	if st != .Ok {return {}, st}
	switch root {
	case "calendarList", "calendars":
		return get_plan(.Calendars, {"users", "me", "calendarList"}, allocator)
	case "events":
		calendar, a := json_string(&args, "calendar")
		if !a {return {}, .Invalid_Request}
		return get_plan(.Events, {"calendars", calendar, "events"}, allocator)
	case "event":
		calendar, a := json_string(&args, "calendar")
		id, b := json_string(&args, "id")
		if !a || !b {return {}, .Invalid_Request}
		return get_plan(.Event, {"calendars", calendar, "events", id}, allocator)
	case "freeBusy":
		input := &args
		if inner, found := json_get(&args, "input"); found {input = inner}
		return free_busy_plan(input, allocator)
	}
	return {}, .Invalid_Request
}

// METHOD PATH ACCESS [JSON]. The method decides before the access hint.
@(private)
raw_plan :: proc(words: []string, allocator: mem.Allocator) -> (Plan, Status) {
	name, path, access := words[0], words[1], words[2]
	if access != "auto" && access != "read" && access != "write" {return {}, .Usage}
	if name != "GET" && access != "write" {return {}, .Write_Disabled}
	p: Plan
	switch name {
	case "GET":    p.method, p.op = .Get, .Raw_Read
	case "POST":   p.method, p.op = .Post, .Raw_Write
	case "PUT":    p.method, p.op = .Put, .Raw_Write
	case "PATCH":  p.method, p.op = .Patch, .Raw_Write
	case "DELETE": p.method, p.op = .Delete, .Raw_Delete
	case:          return {}, .Invalid_Request
	}
	p.writer = access == "write"
	if p.method == .Get && len(words) == 4 {return {}, .Invalid_Request}
	url, st := raw_url(path, allocator)
	if st != .Ok {return {}, st}
	p.url = url
	if len(words) == 4 {
		v, vst := argument(words[3], allocator)
		if vst != .Ok {return {}, vst}
		body, bst := encode(v, allocator)
		if bst != .Ok {return {}, bst}
		p.body = body
	}
	return p, .Ok
}

@(private)
word_plan :: proc(args: []string, allocator: mem.Allocator) -> (Plan, Status) {
	rest := args[1:]
	n := len(rest)
	switch args[0] {
	case "calendars":
		if n != 0 {return {}, .Usage}
		return get_plan(.Calendars, {"users", "me", "calendarList"}, allocator)
	case "events":
		if n != 1 {return {}, .Usage}
		return get_plan(.Events, {"calendars", rest[0], "events"}, allocator)
	case "event":
		if n != 2 {return {}, .Usage}
		return get_plan(.Event, {"calendars", rest[0], "events", rest[1]}, allocator)
	case "free-busy":
		if n != 1 {return {}, .Usage}
		v, st := argument(rest[0], allocator)
		if st != .Ok {return {}, st}
		return free_busy_plan(&v, allocator)
	case "graphql":
		// In this order, so that `graphql query JSON` reads "query" as the word.
		switch {
		case n == 1:                       return graphql_plan(rest[0], "{}", allocator)
		case n == 2 && rest[0] == "query": return graphql_plan(rest[1], "{}", allocator)
		case n == 3 && rest[0] == "query": return graphql_plan(rest[1], rest[2], allocator)
		case n == 2:                       return graphql_plan(rest[0], rest[1], allocator)
		}
		return {}, .Usage
	case "raw-api":
		if n != 3 && n != 4 {return {}, .Usage}
		return raw_plan(rest, allocator)
	case "create":
		if n != 2 {return {}, .Usage}
		return event_plan(.Create, {"calendars", rest[0], "events"}, rest[1], allocator)
	case "update":
		if n != 3 {return {}, .Usage}
		return event_plan(.Update, {"calendars", rest[0], "events", rest[1]}, rest[2], allocator)
	case "delete":
		if n != 2 {return {}, .Usage}
		p, st := get_plan(.Delete, {"calendars", rest[0], "events", rest[1]}, allocator)
		if st == .Ok {p.method = .Delete}
		return p, st
	}
	return {}, .Usage
}

// Checks all arguments without touching HOME, the store or the network.
// lifetime: allocator must be an arena; the Plan lives as long as it, and its
// account as long as args.
prepare :: proc(args: []string, allocator: mem.Allocator) -> (Plan, Status) {
	args := args
	account: string = google.DEFAULT_ACCOUNT
	if len(args) == 0 {return {help = true}, .Ok}
	if args[0] == "--account" {
		if len(args) < 3 || !auth.valid_name(args[1]) {return {}, .Usage}
		account = args[1]
		args = args[2:]
	}
	if len(args) == 1 && (args[0] == "help" || args[0] == "--help" || args[0] == "-h") {return {help = true}, .Ok}
	p, st := word_plan(args, allocator)
	if st != .Ok {return {}, st}
	p.account = account
	return p, .Ok
}
