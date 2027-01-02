#+build darwin
package researchcli

import kn "../knowledge"
import rs "../research"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private)
TOOL_WIRE_BYTES :: 512 * 1024

// All decoded strings borrow the caller's request arena.
@(private)
decode_tool :: proc(wire: string, arena: mem.Allocator) -> (Command, bool) {
	if !kn.utf8_clean(wire, TOOL_WIRE_BYTES) {return {}, false}
	parser := json.make_parser(wire, .JSON, false, arena)
	if !json.allow_token(&parser, .Open_Brace) {return {}, false}
	cmd := Command{op = .Ask, output = "json", tool = true}
	Field :: enum {Operation, Run, Question, Topic, Thread}
	seen: bit_set[Field]
	for {
		key, key_error := json.parse_object_key(&parser, arena)
		if key_error != nil || !json.allow_token(&parser, .Colon) || parser.curr_token.kind != .String {return {}, false}
		raw, parse_error := json.parse_value(&parser)
		if parse_error != nil {return {}, false}
		value := string(raw.(json.String))
		if !kn.utf8_clean(value, TOOL_WIRE_BYTES) {return {}, false}
		field: Field
		switch key {
		case "operation":
			if value != "askRun" {return {}, false}
			field = .Operation
		case "run":
			id, ok := rs.positive_decimal(value)
			if !ok {return {}, false}
			cmd.run_id, field = id, .Run
		case "question":
			if len(strings.trim_space(value)) == 0 {return {}, false}
			cmd.argument, field = value, .Question
		case "topic":
			if _, ok := rs.topic_normalize(value); !ok {return {}, false}
			cmd.topic, field = value, .Topic
		case "thread":
			if _, ok := rs.thread_ref_parse(value); !ok {return {}, false}
			cmd.thread, field = value, .Thread
		case: return {}, false
		}
		if field in seen {return {}, false}
		seen += {field}
		if json.allow_token(&parser, .Close_Brace) {break}
		if !json.allow_token(&parser, .Comma) {return {}, false}
	}
	if parser.curr_token.kind != .EOF || parser.curr_token_err != .EOF ||
	   ({.Operation, .Run, .Question} & seen) != {.Operation, .Run, .Question} {return {}, false}
	return cmd, true
}

@(private)
read_tool :: proc(arena: mem.Allocator) -> (Command, string) {
	wire, allocated := make([]u8, TOOL_WIRE_BYTES + 1, arena)
	if allocated != nil {return {}, "failed"}
	at := 0
	for at < len(wire) {
		remaining: int = len(wire) - at
		n := posix.read(0, &wire[at], uint(remaining))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return {}, "failed"}
		if n == 0 {break}
		at += int(n)
	}
	if at > TOOL_WIRE_BYTES {return {}, "limit"}
	cmd, valid := decode_tool(string(wire[:at]), arena)
	if !valid {return {}, "invalid_request"}
	return cmd, ""
}

@(private)
tool_error :: proc(code: string) -> int {
	_ = write_fd(2, "{\"code\":\"")
	_ = write_fd(2, code)
	_ = write_fd(2, "\"}\n")
	return code == "invalid_request" ? 2 : 1
}

@(private)
ask_error :: proc(b: ^Binding, message: string) -> int {
	if !b.tool {
		code := b.reading_run && (message == "invalid research question" || message == "invalid topic") ? 2 : 1
		return fail(message, code)
	}
	switch message {
	case UNBOUND, NOT_FOUND, NOT_WRITABLE, "research topic is not available", RUN_UNAVAILABLE:
		return tool_error("unavailable")
	case "cancelled": return tool_error("cancelled")
	case THREAD_FULL, "research turn exceeds 64 KiB", "research round limit exceeded":
		return tool_error("limit")
	case "invalid research question", "invalid topic":
		return tool_error("invalid_request")
	}
	return tool_error("failed")
}
