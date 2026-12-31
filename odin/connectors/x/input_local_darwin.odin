package x

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "spec"

@(private)
input_text :: proc(token: json.Token, a: mem.Allocator, limit: int, nonblank: bool = true) -> (string, bool) {
	if token.kind != .String {return "", false}
	text, err := json.unquote_string(token, .JSON, a)
	if err != nil || len(text) > limit || nonblank && strings.trim_space(text) == "" {return "", false}
	for c in transmute([]u8)text {
		if c < ' ' || c == 127 {return "", false}
	}
	return text, true
}

@(private)
collect_input_mode :: proc(raw: string, a: mem.Allocator) -> (spec.Local_Mode, bool) {
	tokens := json.make_tokenizer(raw, .JSON, true)
	first, err := json.get_token(&tokens)
	if err != nil || first.kind != .Open_Brace {return nil, false}
	mode: spec.Collect_Input_Mode
	for {
		key, token, value, ok := next_input_member(&tokens, a)
		if !ok {return nil, false}
		if token.kind == .Close_Brace {break}
		switch key {
		case "version":
			if version, valid := input_text(token, a, 1); !valid || version != "1" {return nil, false}
		case "context":
		case "userCache", "usageCache":
			if token.kind != .False && token.kind != .True {return nil, false}
			if key == "userCache" {mode.user_cache = token.kind == .True} else {mode.usage_cache = token.kind == .True}
		case "usageScope":
			text, valid := input_text(token, a, 128)
			if !valid {return nil, false}
			for c in transmute([]u8)text {
				if c == '_' || c == '-' || c == '.' || c >= '0' && c <= '9' ||
				   c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {continue}
				return nil, false
			}
		case "options":
			if token.kind != .Open_Brace {return nil, false}
			mode.mode = .Author
			options := json.make_tokenizer(value, .JSON, true)
			if opener, failure := json.get_token(&options); failure != nil || opener.kind != .Open_Brace {
				return nil, false
			}
			ids_present := false
			for {
				name, field, literal, found := next_input_member(&options, a)
				if !found {return nil, false}
				if field.kind == .Close_Brace {break}
				switch name {
				case "mode":
					if decoded, valid := input_text(field, a, 6); !valid || decoded != "lookup" {return nil, false}
					mode.mode = .Lookup
				case "ids":
					if field.kind != .Open_Bracket {return nil, false}
					ids_present = true
					mode.empty_lookup = strings.trim_space(literal[1:len(literal)-1]) == ""
				}
			}
			if (mode.mode == .Lookup) != ids_present {return nil, false}
		case: return nil, false
		}
	}
	return mode, mode.mode != .Invalid
}

@(private)
digest_setting :: proc(key: string) -> bool {
	switch key {
	case "stateBackend", "stateFile", "stateStoreId", "stateScope", "stateKey", "kvRoot": return true
	}
	return false
}

@(private)
digest_input_mode :: proc(raw: string, a: mem.Allocator) -> (spec.Local_Mode, bool) {
	tokens := json.make_tokenizer(raw, .JSON, true)
	first, err := json.get_token(&tokens)
	if err != nil || first.kind != .Open_Brace {return nil, false}
	action: spec.Digest_Action
	has_state := false
	for {
		key, token, value, ok := next_input_member(&tokens, a)
		if !ok {return nil, false}
		if token.kind == .Close_Brace {break}
		switch key {
		case "version":
			if version, valid := input_text(token, a, 1); !valid || version != "1" {return nil, false}
		case "operation":
			text, valid := input_text(token, a, spec.MAX_LOCAL_INPUT)
			if !valid {return nil, false}
			action = spec.resolve_digest_action(strings.trim_space(text))
		case "nowIso", "stepId", "workflowId":
			if _, valid := input_text(token, a, 64 if key == "nowIso" else 256); !valid {return nil, false}
		case "upstream":
			if token.kind != .Open_Bracket {return nil, false}
		case "workflowInput":
			if token.kind != .Open_Brace {return nil, false}
			has_state = true
			fields := json.make_tokenizer(value, .JSON, true)
			if opener, failure := json.get_token(&fields); failure != nil || opener.kind != .Open_Brace {
				return nil, false
			}
			for {
				name, field, _, found := next_input_member(&fields, a)
				if !found {return nil, false}
				if field.kind == .Close_Brace {break}
				if name != "accountUsername" && !digest_setting(name) {return nil, false}
				if _, valid := input_text(field, a, spec.MAX_LOCAL_INPUT, false); !valid {return nil, false}
			}
		case:
			if !digest_setting(key) {return nil, false}
			if _, valid := input_text(token, a, spec.MAX_LOCAL_INPUT, false); !valid {return nil, false}
			has_state = true
		}
	}
	return action, action != .Invalid && (!has_state || action == .Read_State || action == .Persist_State)
}

// A common envelope decoder for inline and bounded stdin input. The result
// borrows the exact input. Lane decoders own semantic options and downstream
// payload validation, then compare the frozen discriminator before binding.
decode_local_input :: proc(id: spec.ID, raw: string, a: mem.Allocator) -> (spec.Local_Input, bool) {
	if id != .collect && id != .digest || preflight_input_json(raw, a, true) != .Valid {return {}, false}
	allocations := Input_Allocations{backing = a}
	checked := input_allocator(&allocations)
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, checked, checked)
	tmp := mem.dynamic_arena_allocator(&scratch)
	mode: spec.Local_Mode
	ok: bool
	if id == .collect {mode, ok = collect_input_mode(raw, tmp)} else {mode, ok = digest_input_mode(raw, tmp)}
	mem.dynamic_arena_destroy(&scratch)
	if !ok || allocations.failed {return {}, false}
	return {source = spec.Inline_Local_Input(raw), mode = mode}, true
}

// Accept one source. File references require the explicit inputMode shape.
// Stdin carries an object directly, while inline bytes use the input wrapper.
decode_local_arguments :: proc(id: spec.ID, inline: string, input: []u8, a: mem.Allocator) -> (spec.Local_Input, bool) {
	if (inline == "") == (input == nil) {return {}, false}
	if input != nil {return decode_local_input(id, string(input), a)}
	if preflight_input_json(inline, a) != .Valid {return {}, false}
	allocations := Input_Allocations{backing = a}
	checked := input_allocator(&allocations)
	raw: string
	{
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch, checked, checked)
		defer mem.dynamic_arena_destroy(&scratch)
		tmp := mem.dynamic_arena_allocator(&scratch)
		tokens := json.make_tokenizer(inline, .JSON, true)
		opener, err := json.get_token(&tokens)
		if err != nil || opener.kind != .Open_Brace {return {}, false}
		key, token, span, ok := next_input_member(&tokens, tmp)
		if !ok {return {}, false}
		end, end_err := json.get_token(&tokens)
		if end_err == nil && end.kind == .Close_Brace && key == "input" && token.kind == .Open_Brace {
			raw = span
		}
	}
	if allocations.failed {return {}, false}
	if raw == "" {return decode_pinned_local(id, inline, a)}
	return decode_local_input(id, raw, a)
}

// Check that a decoder opening frozen input did not change the action, the
// cache-write mode, or whether a collection needs provider rights.
local_input_matches :: proc(id: spec.ID, expected: spec.Local_Input, raw: string, a: mem.Allocator) -> bool {
	decoded, ok := decode_local_input(id, raw, a)
	if !ok {return false}
	switch source in expected.source {
	case spec.Inline_Local_Input:
		if string(source) != raw {return false}
	case spec.File_Ref:
		// This checks the discriminator after the owner checks the pinned
		// file's length, digest and identity through the file capability.
		if !spec.file_ref_valid(source, spec.MAX_LOCAL_INPUT) || source.length != u64(len(raw)) {return false}
	case nil: return false
	}
	switch mode in expected.mode {
	case spec.Collect_Input_Mode:
		actual, found := decoded.mode.(spec.Collect_Input_Mode)
		return found && actual == mode
	case spec.Digest_Action:
		actual, found := decoded.mode.(spec.Digest_Action)
		return found && actual == mode
	case nil: return false
	}
	return false
}
