// Host of the `noko research` command: argument grammar, host binding,
// retrieval, one foreground agent turn and rendering.
package researchcli

import rs "../research"
import "core:strings"

Op :: enum u8 {
	Ask,
	Show,
	Close,
	Promote,
}

Command :: struct {
	op:       Op,
	argument: string,
	topic:    Maybe(string),
	thread:   Maybe(string),
	output:   Maybe(string),
	title:    Maybe(string),
	page:     Maybe(rs.Page_Request),
}

@(private)
diagnostic :: proc(prefix, arg: string, allocator := context.allocator) -> string {
	out := strings.concatenate({prefix, arg}, allocator)
	return out
}

// Parse the tail after the exact `research` word. diag is empty on success and
// otherwise a diagnostic in the preserved order. Strings borrow from tail, and
// a diagnostic naming an argument is allocated with the caller's allocator.
parse :: proc(tail: []string, allocator := context.allocator) -> (cmd: Command, diag: string) {
	at := 0
	if len(tail) > 0 {
		switch tail[0] {
		case "--list": return parse_page(tail[1:])
		case "ask": cmd.op, at = .Ask, 1
		case "show": cmd.op, at = .Show, 1
		case "close": cmd.op, at = .Close, 1
		case "promote": cmd.op, at = .Promote, 1
		}
	}
	if at >= len(tail) || strings.has_prefix(tail[at], "-") {return cmd, "missing research argument"}
	cmd.argument = tail[at]
	at += 1
	for at < len(tail) {
		arg := tail[at]
		at += 1
		if !strings.has_prefix(arg, "--") {return cmd, diagnostic("invalid argument: ", arg, allocator)}
		slot: ^Maybe(string)
		switch arg {
		case "--topic": if cmd.op == .Ask {slot = &cmd.topic}
		case "--thread": if cmd.op == .Ask {slot = &cmd.thread}
		case "--output": if cmd.op == .Ask || cmd.op == .Show {slot = &cmd.output}
		case "--title": if cmd.op == .Promote {slot = &cmd.title}
		}
		if slot == nil || slot^ != nil {return cmd, diagnostic("invalid flag: ", arg, allocator)}
		if at >= len(tail) || strings.has_prefix(tail[at], "--") {
			return cmd, diagnostic("missing value for ", arg, allocator)
		}
		slot^ = tail[at]
		at += 1
	}
	if cmd.op == .Promote && cmd.title == nil {return cmd, "promote requires --title"}
	if format, ok := cmd.output.?; ok && format != "text" && format != "json" && format != "jsonl" {
		return cmd, "invalid output format"
	}
	return cmd, ""
}

@(private)
parse_page :: proc(args: []string) -> (Command, string) {
	page := rs.Page_Request{limit = rs.PAGE_DEFAULT}
	limit_seen, output_seen := false, false
	for i := 0; i < len(args); i += 2 {
		if i + 1 == len(args) {return {}, "missing research page option value"}
		value := args[i + 1]
		switch args[i] {
		case "--limit":
			if limit_seen {return {}, "duplicate research page option"}
			if len(value) == 0 || len(value) > 3 || value[0] == '0' {
				return {}, "invalid research page limit"
			}
			n := 0
			for j in 0 ..< len(value) {
				c := value[j]
				if c < '0' || c > '9' {return {}, "invalid research page limit"}
				n = 10 * n + int(c - '0')
			}
			if !rs.page_limit_valid(n) {return {}, "invalid research page limit"}
			page.limit, limit_seen = n, true
		case "--cursor":
			if page.cursor != nil {return {}, "duplicate research page option"}
			cursor, ok := rs.page_cursor_parse(value)
			if !ok {return {}, "invalid research page cursor"}
			page.cursor = cursor
		case "--output":
			if output_seen {return {}, "duplicate research page option"}
			if value != "json" {return {}, "invalid research page output format"}
			output_seen = true
		case:
			return {}, "invalid research page option"
		}
	}
	return Command{op = .Show, page = page}, ""
}
