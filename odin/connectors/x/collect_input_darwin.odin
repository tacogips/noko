package x

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:strconv"
import cf "core:sys/darwin/CoreFoundation"
import soc "../soceffects"
import "spec"
import tr "../../taskreconcile"

COLLECT_OUTPUT_LIMIT :: 8_000_000
COLLECT_POST_LIMIT :: 6_000_000
COLLECT_CURSOR_LIMIT :: 8192
COLLECT_QUERY_LIMIT :: 512

@(private)
Collect_Date :: struct {raw: string, instant: tr.Instant}

// The plan borrows the source and the caller arena. Execute through collect_turn
// to recheck admission; this value alone carries no authority.
Collect_Input :: struct {
	mode: spec.Collect_Input_Mode,
	context_json: string,
	scope: string,
	expected, account: string,
	ids, handles: []string,
	start, end, earliest, requested: Collect_Date,
	maximum, max_pages, page_size, depth, threshold, budget: int,
	links, coverage, bounded, fresh: bool,
	zone: string,
	projection: spec.Projection,
	selection, signature_context, previous: soc.JSON_Node,
	explicit: []Collect_Probability,
}

@(private)
Collect_Probability :: struct {handle: string, value: f64}

@(private)
collect_str :: proc(n: soc.JSON_Node, key: string) -> string {
	v, ok := member_kind(n, key, .String)
	return v.text if ok else ""
}

@(private)
collect_integer :: proc(n: soc.JSON_Node, key: string, fallback, low, high: int) -> (int, bool) {
	v, found := soc.json_member(n, key)
	if !found {return fallback, true}
	if v.kind != .Number {return 0, false}
	value, ok := strconv.parse_f64(v.text)
	if !ok || !(value >= f64(low) && value <= f64(high)) || math.floor(value) != value {return 0, false}
	return int(value), true
}

@(private)
collect_boolean :: proc(n: soc.JSON_Node, key: string, fallback: bool) -> (bool, bool) {
	v, found := soc.json_member(n, key)
	if !found {return fallback, true}
	return v.flag, v.kind == .Bool
}

@(private)
collect_object :: proc(n: soc.JSON_Node, key: string) -> (soc.JSON_Node, bool) {
	v, found := soc.json_member(n, key)
	if !found {return {kind = .Object}, true}
	return v, v.kind == .Object
}

@(private)
collect_date :: proc(raw: string) -> (Collect_Date, bool) {
	if len(raw) < 20 || len(raw) > 64 || raw[10] != 'T' || raw[len(raw)-1] == 'z' {return {}, false}
	value, ok := tr.parse_rfc3339(raw)
	// Keep rounded wire times representable in the four-digit year format.
	if !ok || raw[17:19] == "60" || value.seconds < -62167219200 || value.seconds >= 253402300800 {return {}, false}
	return {raw, value}, true
}

@(private)
collect_millisecond :: proc(date: ^Collect_Date) {
	date.instant.nanos -= date.instant.nanos % 1_000_000
}

@(private)
collect_bound :: proc(node: soc.JSON_Node, key: string, fallback: Collect_Date = {}) -> (Collect_Date, bool) {
	value, found := soc.json_member(node, key)
	if !found {return fallback, true}
	if value.kind != .String {return {}, false}
	return collect_date(value.text)
}

@(private)
collect_handle :: proc(text: string) -> bool {
	if len(text) < 1 || len(text) > 15 {return false}
	for c in transmute([]u8)text {
		if c != '_' && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') {return false}
	}
	return true
}

@(private)
collect_equal_handle :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for letter, i in transmute([]u8)a {
		c, d := letter, b[i]
		if c >= 'A' && c <= 'Z' {c += 'a'-'A'}
		if d >= 'A' && d <= 'Z' {d += 'a'-'A'}
		if c != d {return false}
	}
	return true
}

@(private)
collect_lower :: proc(raw: string, a: mem.Allocator) -> (string, bool) {
	bytes, err := make([]u8, len(raw), a)
	if err != nil {return "", false}
	for c, i in transmute([]u8)raw {bytes[i] = c + ('a'-'A') if c >= 'A' && c <= 'Z' else c}
	return string(bytes), true
}

@(private)
collect_strings :: proc(node: soc.JSON_Node, limit: int, handles: bool, a: mem.Allocator) -> ([]string, bool) {
	if node.kind != .Array || len(node.items) > limit || handles && len(node.items) == 0 {return nil, false}
	list, err := make([]string, len(node.items), a)
	if err != nil {return nil, false}
	for item, i in node.items {
		if item.kind != .String || !(collect_handle(item.text) if handles else spec.digits(item.text, 19)) {return nil, false}
		for earlier in list[:i] {
			if (collect_equal_handle(earlier, item.text) if handles else earlier == item.text) {return nil, false}
		}
		list[i] = item.text
	}
	return list, true
}

// Decode an already preflighted value. The ordinary tree decoder has a smaller
// container limit than the 5000 lookup IDs and 10000 history hashes.
@(private)
collect_node :: proc(t: ^json.Tokenizer, token: json.Token, a: mem.Allocator) -> (soc.JSON_Node, bool) {
	#partial switch token.kind {
	case .String:
		text, err := json.unquote_string(token, .JSON, a)
		return {kind = .String, text = text}, err == nil
	case .Integer, .Float: return {kind = .Number, text = token.text}, true
	case .True, .False: return {kind = .Bool, flag = token.kind == .True}, true
	case .Null: return {}, true
	case .Open_Brace, .Open_Bracket:
		object := token.kind == .Open_Brace
		end := json.Token_Kind.Close_Brace if object else .Close_Bracket
		keys: [dynamic]string
		items: [dynamic]soc.JSON_Node
		keys.allocator, items.allocator = a, a
		next, err := json.get_token(t)
		for err == nil && next.kind != end {
			if object {
				key, key_error := json.unquote_string(next, .JSON, a)
				if key_error != nil {return {}, false}
				if _, failure := append(&keys, key); failure != nil {return {}, false}
				_, err = json.get_token(t)
				if err != nil {return {}, false}
				next, err = json.get_token(t)
				if err != nil {return {}, false}
			}
			item, item_ok := collect_node(t, next, a)
			if !item_ok {return {}, false}
			if _, failure := append(&items, item); failure != nil {return {}, false}
			next, err = json.get_token(t)
			if err == nil && next.kind == .Comma {next, err = json.get_token(t)}
		}
		return {kind = .Object if object else .Array, keys = keys[:], items = items[:]}, err == nil
	case: return {}, false
	}
}

collect_input :: proc(raw: string, a: mem.Allocator) -> (Collect_Input, bool) {
	local, ok := decode_local_input(.collect, raw, a)
	if !ok {return {}, false}
	tokens := json.make_tokenizer(raw, .JSON, true)
	token, err := json.get_token(&tokens)
	if err != nil {return {}, false}
	root, root_ok := collect_node(&tokens, token, a)
	if !root_ok {return {}, false}
	p := Collect_Input{mode = local.mode.(spec.Collect_Input_Mode), scope = collect_str(root, "usageScope")}
	context_value, _ := soc.json_member(root, "context")
	encoded := buffer_start(COLLECT_OUTPUT_LIMIT - 64, a)
	write_node(&encoded, context_value)
	if encoded.failed {return {}, false}
	p.context_json = buffer_text(&encoded)
	p.budget = COLLECT_OUTPUT_LIMIT - len(p.context_json) - 64
	options, _ := soc.json_member(root, "options")
	p.expected = collect_str(options, "expectedHandle")
	if !collect_handle(p.expected) {return {}, false}
	p_start, p_start_ok := collect_bound(options, "start")
	if !p_start_ok {return {}, false}
	p.start = p_start
	p_end, p_end_ok := collect_bound(options, "end")
	if !p_end_ok {return {}, false}
	p.end = p_end
	if p.mode.mode == .Author {
		collect_millisecond(&p.start)
		collect_millisecond(&p.end)
	}
	if p.start.raw != "" && p.end.raw != "" && !tr.before(p.start.instant, p.end.instant) {return {}, false}
	p_links, p_links_ok := collect_boolean(options, "includeStatusLinks", false)
	if !p_links_ok {return {}, false}
	p.links = p_links
	p_coverage, p_coverage_ok := collect_boolean(options, "includeCoverageMetadata", false)
	if !p_coverage_ok {return {}, false}
	p.coverage = p_coverage
	if p.mode.mode == .Lookup {
		for key in options.keys {
			switch key {
			case "mode", "ids", "expectedHandle", "expectedAccount", "maxPosts", "start", "end",
			     "includeStatusLinks", "includeCoverageMetadata":
			case: return {}, false
			}
		}
		p.account = collect_str(options, "expectedAccount")
		ids, _ := soc.json_member(options, "ids")
		p_ids, p_ids_ok := collect_strings(ids, 5000, false, a)
		if !p_ids_ok {return {}, false}
		p.ids = p_ids
		p_maximum, p_maximum_ok := collect_integer(options, "maxPosts", 100, 1, 100)
		if !p_maximum_ok {return {}, false}
		p.maximum = p_maximum
		if !spec.digits(p.account, 19) || p.mode.empty_lookup != (len(p.ids) == 0) {return {}, false}
		p_projection, p_projection_ok := collect_projection(.posts, {}, 2, p.links, p.coverage, a)
		if !p_projection_ok {return {}, false}
		p.projection = p_projection
		initial := buffer_start(p.budget, a)
		collect_lookup_payload(&initial, &p, {}, "")
		put(&initial, "}")
		if initial.failed || 4096 > p.budget - len(buffer_text(&initial)) {return {}, false}
		p.budget = min(COLLECT_POST_LIMIT, p.budget - len(buffer_text(&initial)) - 4096)
		if len(p.ids) != 0 && p.budget < 131072 {return {}, false}
	} else if !collect_author_options(&p, options, a) {
		return {}, false
	}
	return p, true
}

@(private)
collect_author_options :: proc(p: ^Collect_Input, options: soc.JSON_Node, a: mem.Allocator) -> bool {
	for key in options.keys {
		switch key {
		case "expectedHandle", "authorHandles", "start", "end", "earliest", "bounded", "maxPosts",
		     "maxPages", "pageSize", "freshPage", "timezone", "signatureContext", "select", "previous",
		     "includeStatusLinks", "includeCoverageMetadata", "requestedStart", "authorSampling",
		     "authorDailyPostThreshold", "referenceDepth":
		case: return false
		}
	}
	handles, _ := soc.json_member(options, "authorHandles")
	p.handles = collect_strings(handles, 100, true, a) or_return
	p.earliest = collect_bound(options, "earliest") or_return
	p.requested = collect_bound(options, "requestedStart", p.start) or_return
	collect_millisecond(&p.earliest)
	collect_millisecond(&p.requested)
	if p.start.raw == "" || p.end.raw == "" || p.earliest.raw == "" ||
	   tr.before(p.start.instant, p.earliest.instant) || tr.before(p.start.instant, p.requested.instant) {return false}
	p.maximum = collect_integer(options, "maxPosts", 100, 5, 5000) or_return
	p.max_pages = collect_integer(options, "maxPages", 1, 1, 1000) or_return
	p.page_size = collect_integer(options, "pageSize", 25, 10, 100) or_return
	p.fresh = collect_boolean(options, "freshPage", false) or_return
	p.bounded = collect_boolean(options, "bounded", true) or_return
	if p.fresh && (p.max_pages != 1 || p.maximum < 2*p.page_size) {return false}
	p.depth = collect_integer(options, "referenceDepth", 2, 0, 2) or_return
	p.threshold = collect_integer(options, "authorDailyPostThreshold", 0, 1, 100000) or_return
	p.signature_context = collect_object(options, "signatureContext") or_return
	p.previous = collect_object(options, "previous") or_return
	p.selection, _ = soc.json_member(options, "select")
	if _, custom := soc.json_member(options, "select"); custom {
		if _, depth := soc.json_member(options, "referenceDepth"); depth || p.selection.kind != .Object {return false}
	}
	p.projection = collect_projection(.search_posts, p.selection, p.depth, p.links, p.coverage, a) or_return
	p.zone = "UTC"
	if zone, found := soc.json_member(options, "timezone"); found {
		if zone.kind != .String {return false}
		p.zone = zone.text
	}
	zone := collect_zone(p.zone)
	if zone == nil {return false}
	cf.Release(cf.TypeRef(zone))
	entries := collect_object(options, "authorSampling") or_return
	if len(entries.keys) > len(p.handles) {return false}
	if _, found := soc.json_member(options, "authorSampling"); found {
		items, failure := make([]Collect_Probability, len(entries.keys), a)
		if failure != nil {return false}
		p.explicit = items
	}
	for key, i in entries.keys {
		if !collect_handle(key) || entries.items[i].kind != .Number {return false}
		lower := collect_lower(key, a) or_return
		value, ok := strconv.parse_f64(entries.items[i].text)
		if !ok || !(value >= 0 && value <= 1) {return false}
		found := false
		for handle in p.handles {if collect_equal_handle(handle, lower) {found = true; break}}
		if !found {return false}
		for earlier in p.explicit[:i] {if earlier.handle == lower {return false}}
		p.explicit[i] = {lower, value}
	}
	return true
}
