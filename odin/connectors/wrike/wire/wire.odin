package wrike_wire

import "core:encoding/json"
import "core:mem"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "../spec"

// The caller owns an arena for each decoded document. Token preflight rejects
// duplicate decoded names before the JSON library constructs any maps.
parse :: proc(source: string, limit: int, allocator: mem.Allocator) -> (json.Value, bool) {
	if source == "" || len(source) > limit || !utf8.valid_string(source) ||
	   strings.has_prefix(source, "\xef\xbb\xbf") {return nil, false}
	t := json.make_tokenizer(source, .JSON, true)
	first, err := json.get_token(&t)
	nodes := 0
	if err != nil || !value(&t, first, 0, &nodes, allocator) {return nil, false}
	last, ended := json.get_token(&t)
	if ended != .EOF || last.offset != len(source) {return nil, false}
	res, parsed := json.parse(source, .JSON, true, allocator)
	return res, parsed == nil
}

@(private)
value :: proc(t: ^json.Tokenizer, first: json.Token, depth: int, nodes: ^int, allocator: mem.Allocator) -> bool {
	if nodes^ == 200_000 {return false}
	nodes^ += 1
	#partial switch first.kind {
	case .String: return well_formed_string(first)
	case .Integer:
		consumed: int
		_, ok := strconv.parse_i64(first.text, 10, &consumed)
		return ok && consumed == len(first.text)
	case .Float:
		consumed: int
		n, ok := strconv.parse_f64(first.text, &consumed)
		return ok && consumed == len(first.text) && !math.is_inf(n) && !math.is_nan(n)
	case .False, .True, .Null: return true
	case .Open_Brace, .Open_Bracket:
	case: return false
	}
	if depth == 32 {return false}
	object := first.kind == .Open_Brace
	end := json.Token_Kind.Close_Brace if object else json.Token_Kind.Close_Bracket
	current, err := json.get_token(t)
	if err == nil && current.kind == end {return true}
	keys: [128]string
	count := 0
	for err == nil {
		if object {
			if !well_formed_string(current) || len(current.text) > spec.MAX_ID || count == len(keys) {return false}
			key, unquoted := json.unquote_string(current, .JSON, allocator)
			if unquoted != nil || !utf8.valid_string(key) {return false}
			for other in keys[:count] {if key == other {return false}}
			keys[count] = key
			count += 1
			colon, sep := json.get_token(t)
			if sep != nil || colon.kind != .Colon {return false}
			current, err = json.get_token(t)
			if err != nil {return false}
		}
		if !value(t, current, depth + 1, nodes, allocator) {return false}
		current, err = json.get_token(t)
		if err != nil {return false}
		if current.kind == end {return true}
		if current.kind != .Comma {return false}
		current, err = json.get_token(t)
	}
	return false
}

@(private)
well_formed_string :: proc(token: json.Token) -> bool {
	if token.kind != .String || len(token.text) < 2 || token.text[0] != '"' {return false}
	text := token.text[1:len(token.text)-1]
	for index := 0; index < len(text); index += 1 {
		if text[index] < 32 {return false}
		if text[index] != '\\' {continue}
		index += 1
		if index == len(text) {return false}
		if text[index] != 'u' {
			if strings.index_byte(`"\/bfnrt`, text[index]) < 0 {return false}
			continue
		}
		if len(text) - index < 5 {return false}
		word, ok := strconv.parse_u64(text[index+1:index+5], 16)
		if !ok {return false}
		index += 4
		if word >= 0xdc00 && word <= 0xdfff {return false}
		if word < 0xd800 || word > 0xdbff {continue}
		if len(text) - index < 7 || text[index+1:index+3] != "\\u" {return false}
		low, valid := strconv.parse_u64(text[index+3:index+7], 16)
		if !valid || low < 0xdc00 || low > 0xdfff {return false}
		index += 6
	}
	return true
}

null :: proc(v: json.Value) -> bool {
	if v == nil {return true}
	_, tagged := v.(json.Null)
	return tagged
}

member :: proc(o: json.Object, key: string) -> string {
	s, _ := o[key].(json.String)
	return s
}

envelope :: proc(body: []u8, allocator: mem.Allocator) -> (json.Array, string, bool) {
	parsed, ok := parse(string(body), spec.MAX_BODY, allocator)
	o, object := parsed.(json.Object)
	if !ok || !object {return nil, "", false}
	items, array := o["data"].(json.Array)
	if !array {return nil, "", false}
	next := ""
	if raw := o["nextPageToken"]; raw != nil && !null(raw) {
		s, str := raw.(json.String)
		if !str || !spec.text(s, spec.MAX_CURSOR) {return nil, "", false}
		next = s
	}
	return items, next, true
}

has_id :: proc(v: json.Value, expected: string) -> bool {
	list, ok := v.(json.Array)
	if !ok {return false}
	for entry in list {
		if id, str := entry.(json.String); str && id == expected {return true}
	}
	return false
}

Buffer :: struct {
	data: [dynamic]u8,
	failed: bool,
}

put :: proc(b: ^Buffer, parts: ..string) {
	if b.failed {return}
	for part in parts {
		if len(part) > spec.MAX_BODY - len(b.data) {b.failed = true; return}
		if _, err := append(&b.data, ..transmute([]u8)part); err != nil {b.failed = true; return}
	}
}

encode :: proc(b: ^Buffer, s: string) {
	hex := "0123456789ABCDEF"
	for c, at in transmute([]u8)s {
		if c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' ||
		   c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.' || c == '~' {
			put(b, s[at:at+1])
		} else {
			encoded := [3]u8{'%', hex[c >> 4], hex[c & 15]}
			put(b, string(encoded[:]))
		}
	}
}

pair :: proc(b: ^Buffer, key, value: string) {
	if len(b.data) != 0 {put(b, "&")}
	put(b, key, "=")
	encode(b, value)
}
