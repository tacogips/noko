package homeassistant

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import fp "../../flowplan"

MAX_STATES :: 500
MAX_WIRE_BYTES :: 8_000_000

@(private)
origin_host :: proc(origin: string) -> (string, bool) {
	if !strings.has_prefix(origin, "https://") {return "", false}
	host := origin[len("https://"):]
	if strings.has_suffix(host, "/") {host = host[:len(host)-1]}
	buf: [253]u8
	canonical, ok := fp.public_dns_name(host, &buf)
	if !ok || canonical != host {return "", false}
	for suffix in ([5]string{".local", ".localhost", ".internal", ".localdomain", ".home.arpa"}) {
		if strings.has_suffix(host, suffix) {return "", false}
	}
	return host, true
}

// Bound the lexer before the allocating parse. In particular, prevent
// overflowing conversion of numbers and check the depth and token count
// independently of the size of the wire body.
@(private)
parse_json :: proc(text: string, allocator: mem.Allocator) -> (json.Value, bool) {
	if len(text) == 0 || len(text) > MAX_WIRE_BYTES || !utf8.valid_string(text) ||
	   strings.has_prefix(text, "\xef\xbb\xbf") {return nil, false}
	scan := json.make_tokenizer(text, .JSON, true)
	previous: json.Token_Kind
	depth := 0
	for _ in 0..<262_144 {
		token, err := json.get_token(&scan)
		if err != nil && err != .EOF {return nil, false}
		switch token.kind {
		case .EOF:
			if depth != 0 {return nil, false}
			value, parse_err := json.parse(text, .JSON, true, allocator)
			return value, parse_err == nil
		case .Open_Brace, .Open_Bracket:
			depth += 1
			if depth > fp.HOME_JSON_DEPTH {return nil, false}
		case .Close_Brace, .Close_Bracket:
			depth -= 1
			if depth < 0 || previous == .Comma {return nil, false}
		case .Integer:
			if _, ok := strconv.parse_i64(token.text, 10); !ok {return nil, false}
		case .Float:
			num, ok := strconv.parse_f64(token.text)
			if !ok || math.is_inf(num) || math.is_nan(num) {return nil, false}
		case .String:
			if !valid_surrogates(token.text) {return nil, false}
		case .Colon, .Comma, .Null, .True, .False:
		case .Invalid, .Infinity, .NaN, .Ident: return nil, false
		}
		previous = token.kind
	}
	return nil, false
}

// Core JSON's decoder replaces an unpaired surrogate. Refuse that
// ambiguity before comparing decoded keys or inspecting credential echoes.
@(private)
valid_surrogates :: proc(quoted: string) -> bool {
	pending := false
	for i := 1; i < len(quoted)-1; i += 1 {
		if quoted[i] != '\\' {
			if pending {return false}
			continue
		}
		i += 1
		if i >= len(quoted)-1 {return false}
		if quoted[i] != 'u' {
			if pending {return false}
			continue
		}
		if i+4 >= len(quoted)-1 {return false}
		first, second := quoted[i+1] | 0x20, quoted[i+2] | 0x20
		high := first == 'd' && (second >= 'a' && second <= 'b' || quoted[i+2] == '8' || quoted[i+2] == '9')
		low := first == 'd' && second >= 'c' && second <= 'f'
		if pending != low {return false}
		pending = high
		i += 4
	}
	return !pending
}

@(private)
parse_operand :: proc(raw: string, allocator: mem.Allocator) -> (json.Value, bool) {
	if len(raw) > fp.HOME_JSON_LIMIT {return nil, false}
	if raw == "" {return json.Null{}, true}
	return parse_json(raw, allocator)
}

@(private)
Requested_Ids :: struct {
	items: [MAX_STATES]string,
	count: int,
	specified: bool,
}

@(private)
add_id :: proc(ids: ^Requested_Ids, raw: string, allowed: []string, limit: int) -> bool {
	text := strings.trim_space(raw)
	if ids.count == limit || !fp.home_pair(text, 255) || !slice.contains(allowed, text) {return false}
	ids.items[ids.count] = text
	ids.count += 1
	return true
}

@(private)
check_ids :: proc(id_value: json.Value, allowed: []string, limit: int, ids: ^Requested_Ids) -> bool {
	ids.specified = true
	#partial switch list in id_value {
	case json.Array:
		for item in list {
			text, ok := item.(string)
			if !ok || !add_id(ids, text, allowed, limit) {return false}
		}
	case string:
		rest := list
		for {
			dot := strings.index_byte(rest, ',')
			if dot < 0 {return add_id(ids, rest, allowed, limit)}
			if !add_id(ids, rest[:dot], allowed, limit) {return false}
			rest = rest[dot+1:]
		}
	case:
		return false
	}
	return true
}

@(private)
broad_selector :: proc(key: string) -> bool {
	switch key {
	case "device_id", "area_id", "floor_id", "label_id", "target": return true
	}
	return false
}

@(private)
no_nested_selectors :: proc(node: json.Value) -> bool {
	#partial switch value in node {
	case json.Object:
		for key, child in value {
			if key == "entity_id" || broad_selector(key) || !no_nested_selectors(child) {return false}
		}
	case json.Array:
		for child in value {
			if !no_nested_selectors(child) {return false}
		}
	}
	return true
}

@(private)
join_service_body :: proc(target, data: json.Value, a: mem.Allocator) -> (json.Object, bool) {
	merged := make(json.Object, allocator = a)
	for value in ([2]json.Value{target, data}) {
		if _, absent := value.(json.Null); absent {continue}
		object, ok := value.(json.Object)
		if !ok {return nil, false}
		for key, child in object {
			if broad_selector(key) || !no_nested_selectors(child) {return nil, false}
			_, dst, inserted, err := map_entry(&merged, key)
			if err != nil || !inserted {return nil, false}
			dst^ = child
		}
	}
	return merged, true
}

@(private)
Prepared :: struct {
	context_value: json.Value,
	ids: Requested_Ids,
	body: json.Object,
}

@(private)
prepare :: proc(view: fp.Home_View, grant: ^Grant, a: mem.Allocator) -> (Prepared, bool) {
	if grant == nil || view.grant_digest == {} || view.grant_digest != grant.digest ||
	   view.authority == {} || view.workflow_id == "" || view.sequence <= 0 ||
	   view.instance == {} || view.revision == {} || view.revision != grant.revision ||
	   view.timeout_seconds < 1 || view.timeout_seconds > 120 ||
	   grant.timeout_seconds < 1 || grant.timeout_seconds > 120 ||
	   grant.entity_count < 0 || grant.entity_count > len(grant.entities) ||
	   grant.service_count < 0 || grant.service_count > len(grant.services) {
		return {}, false
	}
	host, valid_origin := origin_host(grant.origin)
	if !valid_origin || host != grant.host {return {}, false}
	context_json, valid_context := parse_operand(view.context_json, a)
	if !valid_context {return {}, false}
	req := Prepared{context_value = context_json}
	entities := grant.entities[:grant.entity_count]
	if view.operation != .State && view.entity_id != "" ||
	   view.operation != .States && (view.entity_ids != "" || view.limit != 0) ||
	   view.operation != .Service && (view.service != "" || view.target != "" || view.data != "") ||
	   view.operation != .Service && view.operation != .States && view.domain != "" {
		return {}, false
	}
	switch view.operation {
	case .Invalid: return {}, false
	case .State:
		if !fp.home_pair(view.entity_id, 255) || !slice.contains(entities, view.entity_id) {return {}, false}
	case .States:
		if view.limit < 1 || view.limit > MAX_STATES ||
		   view.domain != "" && !fp.home_component(view.domain, 64) {return {}, false}
		if view.entity_ids != "" {
			ids, ok := parse_operand(view.entity_ids, a)
			if !ok || !check_ids(ids, entities, MAX_STATES, &req.ids) {return {}, false}
		}
	case .Config:
		if !grant.allow_config {return {}, false}
	case .Service:
		if !fp.home_component(view.domain, 64) || !fp.home_component(view.service, 64) {return {}, false}
		key: [129]u8
		n := copy(key[:], view.domain)
		key[n] = '.'
		n += 1+copy(key[n+1:], view.service)
		if !slice.contains(grant.services[:grant.service_count], string(key[:n])) {return {}, false}
		target, t := parse_operand(view.target, a)
		data, d := parse_operand(view.data, a)
		if !t || !d {return {}, false}
		body, ok := join_service_body(target, data, a)
		if !ok || !check_ids(body["entity_id"], entities, MAX_GRANT_ENTRIES, &req.ids) ||
		   req.ids.count == 0 {return {}, false}
		req.body = body
	}
	return req, true
}

authorize :: proc(view: fp.Home_View, grant: ^Grant, allocator: mem.Allocator) -> bool {
	_, ok := prepare(view, grant, allocator)
	return ok
}
