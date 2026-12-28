package connector_web

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import store "../webcollect"

@(private)
item_field :: proc(s: string, cap: int) -> bool {
	if len(s) > cap || strings.trim_space(s) == "" || !utf8.valid_string(s) {return false}
	for r in s {if r < 0x20 || !allowed_rune(r) {return false}}
	return true
}

@(private)
add_item :: proc(items: ^Items, base, url, title: string, published: Maybe(string), allocator: mem.Allocator) -> Status {
	if !item_field(url, MAX_URL) || (title != "" && !item_field(title, MAX_FIELD)) {return .Invalid_Sample}
	buffer: [MAX_URL]u8 = ---
	joined, status := join_into(buffer[:], base, url)
	if status != .Ok || !explicit_https(joined) {return .Invalid_Sample}
	normalized, admitted := admit_url(joined, allocator)
	if admitted != .Ok {return admitted}
	if len(normalized) > MAX_URL {return .Invalid_Sample}
	date: Maybe(string)
	if supplied, present := published.?; present {
		if !item_field(supplied, MAX_FIELD) {return .Invalid_Sample}
		unix, parsed := parse_date(supplied)
		if !parsed {return .Invalid_Sample}
		formatted := format_time(unix, allocator)
		if formatted == "" {return .Memory}
		date = formatted
	}
	for item in items.values[:items.count] {
		if item.url == normalized {return .Ok}
	}
	if items.count == len(items.values) {return .Too_Large}
	items.values[items.count] = {normalized, normalized if title == "" else title, date}
	items.count += 1
	return .Ok
}

@(private)
json_items :: proc(items: ^Items, array: json.Array, base: string, allocator: mem.Allocator) -> Status {
	if len(array) < 1 || len(array) > len(items.values) {return .Invalid_Sample}
	for row in array {
		obj, ok := row.(json.Object)
		if !ok || len(obj) < 2 || len(obj) > 3 {return .Invalid_Sample}
		title, titled := obj["title"].(json.String)
		url, linked := obj["url"].(json.String)
		if !titled || !linked || !item_field(string(title), MAX_FIELD) {return .Invalid_Sample}
		published: Maybe(string)
		if len(obj) == 3 {
			date, dated := obj["published"].(json.String)
			if !dated {return .Invalid_Sample}
			published = string(date)
		}
		if st := add_item(items, base, string(url), string(title), published, allocator); st != .Ok {return st}
	}
	return .Ok
}

@(private)
extract_strategy :: proc(a: ^Answer, o: Options, rule: store.Strategy, p: Strategy_Plan, host: Host, model: Model_Request,
                         items: ^Items, allocator: mem.Allocator) -> (store.Rule_Kind, string, Status) {
	media := media_of(a.content_type, allocator)
	kind := kind_of(media, a.body)
	field := rule.field
	desired := rule.kind
	if p.action != .Apply {
		desired = .Invalid
		if p.field != "" {field, desired = p.field, .Json_Field}
	}
	if p.model {desired, field = .Model, ""}
	when MUTANT == "strategy_ignore_field" {
		if p.action == .Apply && desired == .Json_Field {field = "items"}
	}
	if field == "" && desired == .Invalid {field = "items"}
	if kind == .None {return .Invalid, "", .Unsupported_Type}

	// JSON is UTF-8 and must be checked before page cleaning can alter syntax.
	is_json := media == "application/json" || strings.has_suffix(media, "+json") ||
	           (kind == .Text && strings.has_prefix(strings.trim_left(string(a.body), " \t\r\n"), "{"))
	if desired == .Json_Field || (desired == .Invalid && is_json) {
		if !is_json {return .Invalid, "", .Invalid_Sample}
		value, parsed := strict_json(string(a.body), 8, allocator)
		if parsed != .Ok {return .Invalid, "", parsed}
		object, ok := value.(json.Object)
		if !ok {return .Invalid, "", .Invalid_Sample}
		list, found := object[field].(json.Array)
		if !found {return .Invalid, "", .Invalid_Sample}
		return .Json_Field, field, json_items(items, list, a.url, allocator)
	}

	text, _, _, decoded := decode_body(a.body, a.content_type)
	if decoded != .Ok {return .Invalid, "", decoded}
	defer delete(text)
	if desired == .Model {
		if is_json {return .Invalid, "", .Unsupported_Type}
		return .Model, "", model_items(a, text, kind, host, model, items, allocator)
	}
	if kind == .Feed && (desired == .Invalid || desired == .Feed) {
		result: Result
		st := read_feed(text, a.url, "", o, &result, allocator, true)
		if st != .Ok {return .Invalid, "", st}
		if result.truncated {return .Invalid, "", .Too_Large}
		for record in result.records {
			if added := add_item(items, a.url, record.url, record.title, record.published_at, allocator); added != .Ok {
				return .Invalid, "", added
			}
		}
		return .Feed, "", .Ok if items.count > 0 else .Invalid_Sample
	}
	if kind == .Page && (desired == .Invalid || desired == .Visible_Links) {
		page, st := html_to_text(text, a.url, MAX_CHARS, allocator)
		if st != .Ok {return .Invalid, "", st}
		if page.truncated {return .Invalid, "", .Too_Large}
		for link in page.links {
			if !explicit_https(link) {continue}
			if added := add_item(items, a.url, link, "", nil, allocator); added != .Ok {return .Invalid, "", added}
		}
		return .Visible_Links, "", .Ok if items.count > 0 else .Invalid_Sample
	}
	return .Invalid, "", .Invalid_Sample
}
