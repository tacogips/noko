package imagenative

import dd "../../desktopdelivery"
import "core:strings"
import "core:unicode/utf8"

@(private)
Tool_Cursor :: struct { rest: string }

@(private)
tool_space :: proc(c: ^Tool_Cursor) {
	i := 0
	for i < len(c.rest) && (c.rest[i] == ' ' || c.rest[i] == '\t' ||
	                       c.rest[i] == '\n' || c.rest[i] == '\r') {
		i += 1
	}
	c.rest = c.rest[i:]
}

@(private)
tool_take :: proc(c: ^Tool_Cursor, text: string) -> bool {
	tool_space(c)
	if !strings.has_prefix(c.rest, text) do return false
	c.rest = c.rest[len(text):]
	return true
}

@(private)
hex_digit :: proc(c: u8) -> (u8, bool) {
	if '0' <= c && c <= '9' do return c - '0', true
	if 'a' <= c && c <= 'f' do return c - 'a' + 10, true
	if 'A' <= c && c <= 'F' do return c - 'A' + 10, true
	return 0, false
}

@(private)
notary_id :: proc(text: string) -> (dd.ID, bool) {
	if len(text) != 36 do return {}, false
	id: dd.ID
	pos := 0
	for i in 0 ..< len(id) {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			if text[pos] != '-' do return {}, false
			pos += 1
		}
		high, high_ok := hex_digit(text[pos])
		low, low_ok := hex_digit(text[pos+1])
		if !high_ok || !low_ok do return {}, false
		id[i] = high << 4 | low
		pos += 2
	}
	return id, id != (dd.ID{})
}

@(private)
json_code_unit :: proc(s: string) -> (value: u16, ok: bool) {
	if len(s) < 4 do return 0, false
	for i in 0 ..< 4 {
		digit, valid := hex_digit(s[i])
		if !valid do return 0, false
		value = (value << 4) | u16(digit)
	}
	return value, true
}

// For closed ASCII protocol fields, alternate escaped spellings are refused.
// The optional diagnostic message is syntactically consumed and discarded.
@(private)
notary_string :: proc(c: ^Tool_Cursor, escapes: bool) -> (string, bool) {
	if !tool_take(c, "\"") do return "", false
	s := c.rest
	i := 0
	for i < len(s) {
		ch := s[i]
		if ch == '"' {
			c.rest = s[i+1:]
			return s[:i], true
		}
		if ch < ' ' do return "", false
		i += 1
		if ch != '\\' do continue
		if !escapes || i == len(s) do return "", false
		switch s[i] {
		case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
			i += 1
		case 'u':
			unit, ok := json_code_unit(s[i+1:])
			if !ok || (0xdc00 <= unit && unit <= 0xdfff) do return "", false
			i += 5
			if 0xd800 <= unit && unit <= 0xdbff {
				if !strings.has_prefix(s[i:], "\\u") do return "", false
				low, low_ok := json_code_unit(s[i+2:])
				if !low_ok || low < 0xdc00 || low > 0xdfff do return "", false
				i += 6
			}
		case:
			return "", false
		}
	}
	return "", false
}

// Strict flat notarytool submit JSON. The returned ID is a diagnostic reply
// from stdout. Only interpret_tool_result can bind it to submitted bytes.
parse_notary_reply :: proc(stdout: []u8) -> (Notary_Reply, Tool_Error) {
	if len(stdout) > MAX_TOOL_STREAM do return {}, .Bounds
	c := Tool_Cursor{string(stdout)}
	if !utf8.valid_string(c.rest) || !tool_take(&c, "{") do return {}, .Malformed
	reply: Notary_Reply
	saw_message := false
	for {
		key, key_ok := notary_string(&c, false)
		if !key_ok || !tool_take(&c, ":") do return {}, .Malformed
		value, value_ok := notary_string(&c, key == "message")
		if !value_ok do return {}, .Malformed
		switch key {
		case "id":
			if reply.id != (dd.ID{}) do return {}, .Malformed
			id, ok := notary_id(value)
			if !ok do return {}, .Malformed
			reply.id = id
		case "status":
			if reply.verdict != .Invalid do return {}, .Malformed
			switch value {
			case "Accepted": reply.verdict = .Accepted
			case "Invalid", "Rejected", "In Progress", "Submitted": reply.verdict = .Denied
			case: return {}, .Malformed
			}
		case "message":
			if saw_message do return {}, .Malformed
			saw_message = true
		case:
			return {}, .Malformed
		}
		if tool_take(&c, "}") do break
		if !tool_take(&c, ",") do return {}, .Malformed
	}
	tool_space(&c)
	if c.rest != "" || reply.id == (dd.ID{}) || reply.verdict == .Invalid do return {}, .Malformed
	return reply, .None
}
