// Pure: the arguments of one operation become one request. Nothing is opened.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// Every string lives in the arena. Do not copy or move a Plan.
Plan :: struct {
	arena: mem.Dynamic_Arena,
	open:  bool,
	op:    Operation,
	path:  string, // relative to BASE_URL
	body:  string,
	id:    string, // the parent id for Find_Child
	title: string,
}

plan_close :: proc(p: ^Plan) {
	if p.open {mem.dynamic_arena_destroy(&p.arena)}
	p^ = {}
}

// Fills p in place. On a failure p is already closed.
plan_open :: proc(p: ^Plan, op: Operation, input: string, allocator := context.allocator) -> Fault {
	p^ = {}
	if len(input) > MAX_INPUT {return bad_argument("input")}
	mem.dynamic_arena_init(&p.arena, allocator, allocator)
	p.open = true
	p.op = op
	f := plan_fill(p, input)
	if f.status != .Ok {plan_close(p)}
	return f
}

@(private)
field_of :: proc(name: string) -> (Field, bool) {
	for text, field in FIELD_NAMES {
		if text == name {return field, true}
	}
	return .Id, false
}

// pageSize is read from its digits: the JSON reader wraps numbers above 64 bits.
@(private)
page_size_ok :: proc(raw: string) -> bool {
	if len(raw) == 0 || len(raw) > 3 || raw[0] == '0' {return false}
	n := 0
	for i in 0 ..< len(raw) {
		if raw[i] < '0' || raw[i] > '9' {return false}
		n = n * 10 + int(raw[i] - '0')
	}
	return n <= 100
}

@(private)
plan_fill :: proc(p: ^Plan, input: string) -> Fault {
	allocator := mem.dynamic_arena_allocator(&p.arena)
	text: Sink
	text.b.buf.allocator = allocator
	if !compact(&text, input == "" ? "{}" : input) {return bad_argument("input")}
	if text.failed {return fault_of(.Memory)}
	arguments := sink_text(&text)
	if !strings.has_prefix(arguments, "{") {return bad_argument("input")}

	// Only for types and strings; it also refuses a repeated name.
	value, err := json.parse(mem.byte_slice(raw_data(arguments), len(arguments)), .JSON, true, allocator)
	if err == .Out_Of_Memory || err == .Invalid_Allocator {return fault_of(.Memory)}
	object, is_object := value.(json.Object)
	if err != .None || !is_object {return bad_argument("input")}
	for name in object {
		field, known := field_of(name)
		if !known || field not_in p.op.allowed {return bad_argument("argument")}
	}

	raw: [Field]string // "" when absent or null
	strs: [Field]string
	for field in Field {
		if field not_in p.op.allowed {continue}
		name := FIELD_NAMES[field]
		found, ok := member(arguments, name)
		if !ok || found == "null" {
			if field in p.op.needed {return bad_argument(name)}
			continue
		}
		raw[field] = found
		given := object[name]
		s, is_string := given.(json.String)
		valid := false
		switch field {
		case .Id, .Parent_Id:
			valid = is_string && uuid_ok(s)
		case .Property_Id:
			valid = is_string && len(s) >= 1 && len(s) <= MAX_PROPERTY
		case .Title:
			valid = is_string && len(s) >= 1 && utf8.rune_count_in_string(s) <= MAX_TITLE_RUNES
		case .Query:
			valid = is_string
		case .Start_Cursor:
			valid = is_string && len(s) >= 1 && len(s) <= MAX_CURSOR
		case .Filter:
			_, valid = given.(json.Object)
		case .Sorts:
			_, valid = given.(json.Array)
		case .Page_Size:
			valid = page_size_ok(found)
		}
		if !valid {return bad_argument(name)}
		strs[field] = s
	}
	p.id = p.op.kind == .Find_Child ? strs[.Parent_Id] : strs[.Id]
	p.title = strs[.Title]

	property: string
	if .Property_Id in p.op.allowed {
		st: Status
		property, st = percent_decoded(strs[.Property_Id], allocator)
		if st == .Memory {return fault_of(.Memory)}
		if st != .Ok {return bad_argument(FIELD_NAMES[.Property_Id])}
	}

	path: Sink
	path.b.buf.allocator = allocator
	for i in 0 ..< len(p.op.path) {
		switch p.op.path[i] {
		case '*': put(&path, p.id)
		case '+': encode_segment(&path, property)
		case:     put(&path, p.op.path[i:i + 1])
		}
	}
	if !p.op.post && p.op.kind == .Request {
		separator := strings.index_byte(p.op.path, '?') < 0 ? "?" : "&"
		if raw[.Page_Size] != "" {
			put(&path, separator, "page_size=", raw[.Page_Size])
			separator = "&"
		}
		if raw[.Start_Cursor] != "" {
			put(&path, separator, "start_cursor=")
			encode_query(&path, strs[.Start_Cursor])
		}
	}

	body: Sink
	body.b.buf.allocator = allocator
	if p.op.post {
		filter := raw[.Filter]
		put(&body, "{")
		separator := ""
		if p.op.object != "" {
			put(&body, `"filter":{"property":"object","value":"`, p.op.object, `"}`)
			separator = ","
		} else if filter != "" {
			put(&body, `"filter":`, filter)
			separator = ","
		}
		for part in ([][2]string {
			{`"page_size":`, raw[.Page_Size]},
			{`"query":`, raw[.Query]},
			{`"sorts":`, raw[.Sorts]},
			{`"start_cursor":`, raw[.Start_Cursor]},
		}) {
			if part[1] == "" {continue}
			put(&body, separator, part[0], part[1])
			separator = ","
		}
		put(&body, "}")
	}
	if path.failed || body.failed {return fault_of(.Memory)}
	p.path, p.body = sink_text(&path), sink_text(&body)
	if len(p.body) > MAX_INPUT {return bad_argument("input")}
	return fault_of(.Ok)
}
