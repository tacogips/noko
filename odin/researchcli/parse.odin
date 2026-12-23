// Host of the `noko research` command: argument grammar, host binding,
// retrieval, one foreground agent turn and rendering.
package researchcli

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
