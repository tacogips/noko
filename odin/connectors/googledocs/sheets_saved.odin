package connector_googledocs

import "core:encoding/json"
import "core:mem"
import "core:strings"
import spec "spec"

SHEETS_SAVED_INPUT_LIMIT :: INPUT_LIMIT

// The direct builder owns request shape and preserves the caller's byte
// order. A saved batch additionally binds the effective formula mode, even
// when it came from the input document. Return one of two static spellings.
sheets_saved_value_input :: proc(id: spec.ID, body: []u8, option: string) -> (string, bool) {
	if id != .Values_Batch_Update && id != .Values_Filter_Update {return option, true}
	t := json.make_tokenizer(string(body), .JSON)
	depth := 0
	last: json.Token
	mode: string
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {break}
		if err != .None {return "", false}
		if token.kind == .Colon && depth == 1 && last.text == `"valueInputOption"` {
			if mode != "" {return "", false}
			value, read := json.get_token(&t)
			if read != .None || value.kind != .String {return "", false}
			buffer: [64]u8
			defer mem.zero_explicit(&buffer, size_of(buffer))
			arena: mem.Arena
			mem.arena_init(&arena, buffer[:])
			text, decoded := json.unquote_string(value, .JSON, mem.arena_allocator(&arena))
			if decoded != nil {return "", false}
			switch text {
			case "RAW": mode = "RAW"
			case "USER_ENTERED": mode = "USER_ENTERED"
			case: return "", false
			}
			token = value
		}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		last = token
	}
	return mode, mode != "" && (option == "" || option == mode)
}

// Assert the family route after the shared builder and before credentials
// or a claim can reach transport.
sheets_saved_request_valid :: proc(id: spec.ID, request: Saved_Request) -> bool {
	identity := spec.identity(id)
	if identity.product != .Sheets || request.identity != identity || request.host != spec.SHEETS_HOST ||
	   !strings.has_prefix(request.url, "https://" + spec.SHEETS_HOST + "/v4/spreadsheets") ||
	   request.sink != {} || len(request.upload) != 0 {return false}
	op: Operation
	found := false
	for command, candidate in COMMANDS {
		if command.id == identity.suffix && command.host == spec.SHEETS_HOST {
			op, found = candidate, true
			break
		}
	}
	if !found {return false}
	command := &COMMANDS[op]
	if request.need != command.need {return false}
	if command.change == .Put {return request.method == .PUT && len(request.body) != 0}
	if command.change == .Post || .Post in command.traits {return request.method == .POST && len(request.body) != 0}
	return command.change == .None && request.method == .GET && len(request.body) == 0
}

// A complete checked result may supply a provider ID and a count. Only
// known top-level fields are eligible for the private durable receipt.
sheets_saved_receipt_fields :: proc(id: spec.ID, body: []u8) -> ([128]u8, u64) {
	t := json.make_tokenizer(string(body), .JSON, parse_integers = true)
	depth := 0
	last: json.Token
	text_id: [128]u8
	count: u64
	id_seen, count_seen := false, false
	id_key := `"sheetId"` if id == .Sheet_Copy else `"spreadsheetId"`
	count_key: string
	#partial switch id {
	case .Values_Append, .Values_Update: count_key = `"updatedCells"`
	case .Values_Batch_Update, .Values_Filter_Update: count_key = `"totalUpdatedCells"`
	}
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {break}
		if err != .None {return {}, 0}
		if token.kind == .Colon && depth == 1 && (last.text == id_key || count_key != "" && last.text == count_key) {
			is_id := last.text == id_key
			value, read := json.get_token(&t)
			if read != .None {return {}, 0}
			if is_id {
				if id_seen {return {}, 0}
				id_seen = true
				if id == .Sheet_Copy && value.kind == .Integer {
					if _, valid := parse_number(value.text); valid && len(value.text) < len(text_id) {
						copy(text_id[:], value.text)
					}
				} else if value.kind == .String {
					scratch: [256]u8
					defer mem.zero_explicit(&scratch, size_of(scratch))
					arena: mem.Arena
					mem.arena_init(&arena, scratch[:])
					name, decoded := json.unquote_string(value, .JSON, mem.arena_allocator(&arena))
					if decoded == nil && len(name) < len(text_id) && valid_id(name) {copy(text_id[:], name)}
				}
			} else {
				if count_seen {return {}, 0}
				count_seen = true
				if value.kind == .Integer {
					if n, valid := parse_number(value.text); valid {count = n}
				}
			}
			token = value
		}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		last = token
	}
	return text_id, count
}
