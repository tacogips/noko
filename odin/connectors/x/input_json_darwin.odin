package x

import "core:encoding/json"
import "core:mem"
import cf "core:sys/darwin/CoreFoundation"
import soc "../soceffects"
import "spec"
import strict "../../authusers/strictjson"

// Aggregate comparison ceiling, charged before each key comparison. The
// normalized keys are temporary and never replace keys in the input.
INPUT_KEY_WORK :: 32 * 1024 * 1024

@(private)
canonical_input_key :: proc(key: string, a: mem.Allocator) -> (string, soc.JSON_Result) {
	ascii := true
	for c in transmute([]u8)key {
		if c >= 0x80 {ascii = false; break}
	}
	if ascii {return key, .Valid}
	encoding := cf.StringEncoding(cf.StringBuiltInEncodings.UTF8)
	original := cf.StringCreateWithBytes(nil, raw_data(key), cf.Index(len(key)), encoding, false)
	if original == nil {return "", .Memory}
	defer cf.Release(cf.TypeRef(original))
	normalized := cf.StringCreateMutableCopy(nil, 0, original)
	if normalized == nil {return "", .Memory}
	defer cf.Release(cf.TypeRef(normalized))
	cf.StringNormalize(normalized, .C)
	units := cf.StringGetLength(cf.StringRef(normalized))
	if units <= 0 || units > 4 * 4096 {return "", .Limit}
	bytes, err := make([]u8, int(units)*3, a)
	if err != nil {return "", .Memory}
	used: cf.Index
	done := cf.StringGetBytes(cf.StringRef(normalized), {0, units}, encoding, 0, false,
		raw_data(bytes), cf.Index(len(bytes)), &used)
	if done != units || used <= 0 || used > cf.Index(len(bytes)) {return "", .Invalid}
	return string(bytes[:used]), .Valid
}

@(private)
check_input_keys :: proc(tokens: ^json.Tokenizer, first: json.Token, work: ^int, members: int, a: mem.Allocator) -> soc.JSON_Result {
	object := first.kind == .Open_Brace
	if !object && first.kind != .Open_Bracket {return .Valid}
	end := .Close_Brace if object else json.Token_Kind.Close_Bracket
	current, err := json.get_token(tokens)
	if err != nil {return .Invalid}
	if current.kind == end {return .Valid}
	keys: [dynamic]string
	keys.allocator = a
	for {
		if object {
			if len(keys) == members {return .Limit}
			decoded, key_err := json.unquote_string(current, .JSON, a)
			if key_err == .Out_Of_Memory || key_err == .Invalid_Allocator {return .Memory}
			if key_err != nil {return .Invalid}
			key, result := canonical_input_key(decoded, a)
			if result != .Valid {return result}
			for prior in keys {
				charge := 1 + min(len(prior), len(key))
				if charge > work^ {return .Limit}
				work^ -= charge
				if prior == key {return .Duplicate}
			}
			if _, failure := append(&keys, key); failure != nil {return .Memory}
			colon, colon_err := json.get_token(tokens)
			if colon_err != nil || colon.kind != .Colon {return .Invalid}
			current, err = json.get_token(tokens)
			if err != nil {return .Invalid}
		}
		result := check_input_keys(tokens, current, work, members, a)
		if result != .Valid {return result}
		current, err = json.get_token(tokens)
		if err != nil {return .Invalid}
		if current.kind == end {return .Valid}
		if current.kind != .Comma {return .Invalid}
		current, err = json.get_token(tokens)
		if err != nil {return .Invalid}
	}
}

// Caller chooses the dedicated local limit explicitly. Ordinary embedded
// documents and CLI argument objects retain MAX_DOCUMENT and their old bounds.
preflight_input_json :: proc(raw: string, a: mem.Allocator, local: bool = false) -> soc.JSON_Result {
	bounds := soc.json_bounds(spec.MAX_LOCAL_INPUT if local else spec.MAX_DOCUMENT)
	if local {
		// The local byte limit already bounds the possible number of
		// tokens. Keep the separate canonical-comparison work ceiling.
		bounds.members = spec.MAX_LOCAL_INPUT
		bounds.nodes = spec.MAX_LOCAL_INPUT
	}
	result := soc.preflight_json(raw, bounds, a)
	if result != .Valid {return result}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	tokens := json.make_tokenizer(raw, .JSON, true)
	first, err := json.get_token(&tokens)
	if err != nil {return .Invalid}
	work := INPUT_KEY_WORK
	return check_input_keys(&tokens, first, &work, bounds.members, mem.dynamic_arena_allocator(&scratch))
}

@(private)
decode_input_json :: proc(raw: string, a: mem.Allocator) -> (soc.JSON_Node, bool) {
	if preflight_input_json(raw, a) != .Valid {return {}, false}
	// The original JSON spelling, including byte-distinct keys, is used.
	return strict.parse(raw, a)
}

// Called only after preflight. The returned token and value span borrow raw.
@(private)
next_input_member :: proc(tokens: ^json.Tokenizer, a: mem.Allocator) -> (name: string, token: json.Token, raw: string, ok: bool) {
	key, key_err := json.get_token(tokens)
	if key_err != nil {return}
	if key.kind == .Close_Brace {return "", key, "", true}
	if key.kind == .Comma {
		key, key_err = json.get_token(tokens)
		if key_err != nil {return}
	}
	k, unquote_err := json.unquote_string(key, .JSON, a)
	if unquote_err != nil {return}
	colon, colon_err := json.get_token(tokens)
	if colon_err != nil || colon.kind != .Colon {return}
	value, value_err := json.get_token(tokens)
	if value_err != nil {return}
	end := tokens.offset
	if value.kind == .Open_Brace || value.kind == .Open_Bracket {
		depth := 1
		for depth != 0 {
			next, err := json.get_token(tokens)
			if err != nil {return}
			#partial switch next.kind {
			case .Open_Brace, .Open_Bracket: depth += 1
			case .Close_Brace, .Close_Bracket: depth -= 1
			}
		}
		end = tokens.offset
	}
	return k, value, tokens.data[value.offset:end], true
}
