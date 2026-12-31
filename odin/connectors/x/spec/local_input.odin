package x_spec

import "core:unicode/utf8"

MAX_LOCAL_INPUT :: 8_000_000

Collect_Mode :: enum u8 {Invalid, Lookup, Author}
Digest_Action :: enum u8 {
	Invalid, Read_State, Normalize_Fetched_Posts, Validate_Summary_Output, Persist_State, No_Digest_Output,
}

resolve_digest_action :: proc "contextless" (name: string) -> Digest_Action {
	switch name {
	case "read-state": return .Read_State
	case "normalize-fetched-posts": return .Normalize_Fetched_Posts
	case "validate-summary-output": return .Validate_Summary_Output
	case "persist-state": return .Persist_State
	case "no-digest-output": return .No_Digest_Output
	}
	return .Invalid
}

// Discriminators are frozen separately from the input source. The owner must
// decode the exact bytes and compare this value before binding or dispatch.
Collect_Input_Mode :: struct {
	mode: Collect_Mode,
	user_cache, usage_cache: bool,
	empty_lookup: bool,
}

Inline_Local_Input :: distinct string
Local_Source :: union {Inline_Local_Input, File_Ref}
Local_Mode :: union {Collect_Input_Mode, Digest_Action}
Local_Input :: struct {
	source: Local_Source,
	mode: Local_Mode,
}

@(private)
local_input_valid :: proc(id: ID, input: Local_Input) -> bool {
	switch source in input.source {
	case Inline_Local_Input:
		if len(source) == 0 || len(source) > MAX_LOCAL_INPUT || !utf8.valid_string(string(source)) {return false}
	case File_Ref:
		if !file_ref_valid(source, MAX_LOCAL_INPUT) {return false}
	case nil: return false
	}
	switch mode in input.mode {
	case Collect_Input_Mode: return id == .collect && (mode.mode == .Lookup || mode.mode == .Author && !mode.empty_lookup)
	case Digest_Action: return id == .digest && digest_action_right(mode).id != 0
	case nil: return false
	}
	return false
}
