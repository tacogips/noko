package connector_googledocs

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import spec "spec"
import http "../../../vendor/odin-http-client/odin/http"

// Translate only after the pure saved contract has checked every option.
// Verify against the direct command table so changes to a legacy slot cannot
// silently select a different role, verb, host or spelling.
drive_saved_request :: proc(selection: spec.Selection) -> (Request, bool) {
	if !spec.drive_selection_valid(selection) {return {}, false}
	row := spec.drive_row(selection.operation)
	identity := spec.identity(selection.operation)
	for &command, op in COMMANDS {
		if command.group != row.group || command.verb != row.verb || command.id != identity.suffix {continue}
		if command.host != DRIVE_HOST || command.need.service != .Drive ||
		   (command.need.access == .Writer) != (identity.role == .Writer) ||
		   (command.change != .None) != (identity.effect == .Change) {return {}, false}
		r := Request{op = op, max_bytes = DEFAULT_MAX_BYTES, max_pages = DEFAULT_MAX_PAGES, seen = {.Account}}
		r.values[.Account] = selection.account
		allowed, required := options_of(op)
		for arg in selection.operands {
			name := spec.drive_option_name(arg.option)
			matched := false
			for flag, option in OPTION_NAMES {
				if flag[2:] != name {continue}
				if option not_in allowed || option in r.seen || arg.flag != (option in FLAGS) {return {}, false}
				if !arg.flag && !accept_value(&r, option, arg.value) {return {}, false}
				r.seen += {option}
				r.values[option] = arg.value
				matched = true
				break
			}
			if !matched {return {}, false}
		}
		return r, required - r.seen == {} && write_problem(&r) == ""
	}
	return {}, false
}

// Exact noncredential framing of the first request. For an upload the fixed
// protocol derives Content-Length here and Content-Range from the same frozen
// byte count for each part. A session URL never enters the preview.
drive_saved_wire :: proc(p: ^Prepared, length_buf: []u8, headers: ^[4]http.Field) -> (Saved_Request, bool) {
	if p == nil || headers == nil || p.request.op > max(Operation) {return {}, false}
	cmd := &COMMANDS[p.request.op]
	id := spec.identity(p.operation)
	if id.product != .Drive || cmd.id != id.suffix || cmd.host != DRIVE_HOST {return {}, false}
	n := 1
	headers[0] = {"Accept", "*/*" if .Media in cmd.traits else "application/json"}
	method := http.Method.GET
	#partial switch cmd.change {
	case .Post: method = .POST
	case .Patch: method = .PATCH
	case .Delete: method = .DELETE
	}
	if .Upload in cmd.traits {
		if len(length_buf) < 20 {return {}, false}
		headers[1] = {"Content-Type", "application/json; charset=UTF-8"}
		headers[2] = {"X-Upload-Content-Length", strconv.write_uint(length_buf, u64(len(p.upload)), 10)}
		headers[3] = {"X-Upload-Content-Type", "application/octet-stream"}
		n = 4
	} else if cmd.change != .None && cmd.change != .Delete {
		headers[1] = {"Content-Type", "application/json"}
		n = 2
	}
	return {
		method, cmd.host, p.url, p.request.values[.Account], cmd.need, id, headers[:n], p.body, p.upload, p.sink, p.input,
	}, true
}

// Receipts retain an ID only if a single top-level member carries a bounded
// provider identifier. The checked response remains owned by the worker.
drive_receipt_id :: proc(data: []u8) -> (id: [128]u8) {
	if !json.is_valid(data, .JSON) {return {}}
	tokens := json.make_tokenizer(string(data), .JSON)
	depth := 0
	last: json.Token_Kind
	key_is_id, found: bool
	for {
		token, err := json.get_token(&tokens)
		if token.kind == .EOF {break}
		if err != .None {return {}}
		if depth == 1 && last == .Colon && key_is_id {
			if found || token.kind != .String || len(token.text) <= 2 || len(token.text) > len(id)+2 {return {}}
			value := token.text[1:len(token.text)-1]
			if !valid_id(value) {return {}}
			copy(id[:], value)
			found, key_is_id = true, false
		}
		if depth == 1 && token.kind == .String && (last == .Open_Brace || last == .Comma) {
			key_is_id = token.text == `"id"`
			if !key_is_id && len(token.text) >= 4 && len(token.text) <= 14 && strings.index_byte(token.text, '\\') >= 0 {
				key, problem := json.unquote_string(token, .JSON, context.allocator)
				if problem != .None {return {}}
				key_is_id = key == "id"
				release_decoded(key)
			}
		}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		last = token.kind
	}
	return id
}
