package soc_effects

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import strict "../../authusers/strictjson"

JSON_Node :: strict.Node
json_member :: strict.member

JSON_Result :: enum u8 {Invalid, Duplicate, Limit, Memory, Valid}

JSON_Bounds :: struct {
	bytes, depth, nodes, members, key_bytes: int,
}

json_bounds :: proc(bytes: int) -> JSON_Bounds {
	return {bytes = bytes, depth = 32, nodes = 2_000_000, members = 4096, key_bytes = 4096}
}

@(private)
Scanner :: struct {
	tokens: json.Tokenizer,
	bounds: JSON_Bounds,
	nodes: int,
	allocator: mem.Allocator,
}

preflight_json :: proc(data: string, bounds: JSON_Bounds, allocator: mem.Allocator) -> JSON_Result {
	if bounds.bytes <= 0 || bounds.depth < 1 || bounds.depth > 32 || bounds.nodes < 1 ||
	   bounds.members < 1 || bounds.key_bytes < 1 || len(data) > bounds.bytes {return .Limit}
	if !utf8.valid_string(data) || strings.has_prefix(data, "\xef\xbb\xbf") {return .Invalid}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scanner := Scanner{tokens = json.make_tokenizer(data, .JSON, true), bounds = bounds,
		allocator = mem.dynamic_arena_allocator(&arena)}
	token, err := json.get_token(&scanner.tokens)
	if err != nil {return .Invalid}
	result := json_value(&scanner, token, 0)
	if result != .Valid {return result}
	last, ended := json.get_token(&scanner.tokens)
	return .Valid if ended == .EOF && last.offset == len(data) else .Invalid
}

// Returned node borrows data and the caller's arena. Destroy the arena on
// failure as well as success. Numeric text retains its exact spelling.
decode_json :: proc(data: string, bounds: JSON_Bounds, allocator: mem.Allocator) -> (JSON_Node, JSON_Result) {
	result := preflight_json(data, bounds, allocator)
	if result != .Valid {return {}, result}
	root, ok := strict.parse(data, allocator)
	return root, (.Valid if ok else .Invalid)
}

@(private)
json_value :: proc(s: ^Scanner, first: json.Token, depth: int) -> JSON_Result {
	if s.nodes == s.bounds.nodes {return .Limit}
	s.nodes += 1
	#partial switch first.kind {
	case .String: return .Valid if valid_json_string(first) else .Invalid
	case .Integer:
		read: int
		_, ok := strconv.parse_u64(first.text, 10, &read)
		if first.text[0] == '-' {_, ok = strconv.parse_i64(first.text, 10, &read)}
		return .Valid if ok && read == len(first.text) else .Invalid
	case .Float:
		read: int
		n, ok := strconv.parse_f64(first.text, &read)
		return .Valid if ok && read == len(first.text) && !math.is_inf(n) && !math.is_nan(n) else .Invalid
	case .False, .True, .Null: return .Valid
	case .Open_Brace, .Open_Bracket: return json_container(s, first.kind == .Open_Brace, depth)
	}
	return .Invalid
}

@(private)
json_container :: proc(s: ^Scanner, object: bool, depth: int) -> JSON_Result {
	if depth == s.bounds.depth {return .Limit}
	end := json.Token_Kind.Close_Brace if object else .Close_Bracket
	current, err := json.get_token(&s.tokens)
	if err != nil {return .Invalid}
	if current.kind == end {return .Valid}
	keys: [dynamic]string
	keys.allocator = s.allocator
	members := 0
	for {
		if members == s.bounds.members {return .Limit}
		members += 1
		if object {
			if !valid_json_string(current) {return .Invalid}
			if len(current.text) - 2 > s.bounds.key_bytes {return .Limit}
			key, unquoted := json.unquote_string(current, .JSON, s.allocator)
			if unquoted != nil || !utf8.valid_string(key) {return .Invalid}
			if _, failed := append(&keys, key); failed != nil {return .Memory}
			colon, separator := json.get_token(&s.tokens)
			if separator != nil || colon.kind != .Colon {return .Invalid}
			current, err = json.get_token(&s.tokens)
			if err != nil {return .Invalid}
		}
		result := json_value(s, current, depth + 1)
		if result != .Valid {return result}
		current, err = json.get_token(&s.tokens)
		if err != nil {return .Invalid}
		if current.kind == end {break}
		if current.kind != .Comma {return .Invalid}
		current, err = json.get_token(&s.tokens)
		if err != nil {return .Invalid}
	}
	slice.sort(keys[:])
	for i in 1 ..< len(keys) {
		if keys[i-1] == keys[i] {return .Duplicate}
	}
	return .Valid
}

@(private)
valid_json_string :: proc(token: json.Token) -> bool {
	if token.kind != .String || len(token.text) < 2 || token.text[0] != '"' {return false}
	text := token.text[1:len(token.text)-1]
	for i := 0; i < len(text); i += 1 {
		if text[i] < 32 {return false}
		if text[i] != '\\' {continue}
		i += 1
		if i == len(text) {return false}
		if text[i] != 'u' {
			if strings.index_byte(`"\/bfnrt`, text[i]) < 0 {return false}
			continue
		}
		if len(text) - i < 5 {return false}
		word, ok := strconv.parse_u64(text[i+1:i+5], 16)
		if !ok || (word >= 0xdc00 && word <= 0xdfff) {return false}
		i += 4
		if word < 0xd800 || word > 0xdbff {continue}
		if len(text) - i < 7 || text[i+1:i+3] != "\\u" {return false}
		low, valid := strconv.parse_u64(text[i+3:i+7], 16)
		if !valid || low < 0xdc00 || low > 0xdfff {return false}
		i += 6
	}
	return true
}
