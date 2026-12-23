// Package eventsserve holds the pure decisions of `noko events emit` and
// `noko events serve`. It takes values and returns values. It opens no file,
// socket or database and reads no clock or environment. Strings are borrowed
// from the caller unless a procedure takes an allocator.
package eventsserve

import "core:strings"

MIN_LIMIT :: 1
MAX_LIMIT :: 1000
CHANNEL_STDIN :: "stdin"

Verb :: enum u8 {
	Emit,
	Serve,
}

VERB_NAMES := [Verb]string {
	.Emit  = "emit",
	.Serve = "serve",
}

Scope :: enum u8 {
	Auto,
	Project,
	User,
}

Options :: struct {
	verb:          Verb,
	help:          bool,
	read_only:     bool, // --read-only or --dry-run
	scope:         Scope,
	output:        string,
	event_file:    string, // --event-file wins over --file
	file:          string,
	mock_scenario: string,
	channel:       string,
	has_channel:   bool,
	limit:         int, // zero when absent
	source:        string, // emit operand
}

// reason is static. name is the offending option without its dashes.
Fault :: struct {
	reason: string,
	name:   string,
}

@(private)
Value_Option :: enum u8 {
	Scope,
	Output,
	Event_File,
	File,
	Mock_Scenario,
	Status,
	Limit,
	Channel,
}

@(private)
VALUE_NAMES := [Value_Option]string {
	.Scope         = "scope",
	.Output        = "output",
	.Event_File    = "event-file",
	.File          = "file",
	.Mock_Scenario = "mock-scenario",
	.Status        = "status",
	.Limit         = "limit",
	.Channel       = "runtime-environment-channel",
}

@(private)
is_flag :: proc(arg: string) -> bool {
	return arg == "--help" || arg == "--read-only" || arg == "--dry-run"
}

// True when the first operand of an events tail is emit or serve. Option
// values are consumed first, so another verb whose argument says emit is not
// claimed.
claims :: proc(args: []string) -> bool {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if strings.has_prefix(arg, "--") {
			if !is_flag(arg) && strings.index_byte(arg, '=') < 0 && i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
				i += 1
			}
			continue
		}
		if arg == "-h" {
			continue
		}
		return arg == VERB_NAMES[.Emit] || arg == VERB_NAMES[.Serve]
	}
	return false
}

parse_limit :: proc(text: string) -> (int, bool) {
	if len(text) == 0 {
		return 0, false
	}
	n := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
		if n > MAX_LIMIT {
			return 0, false
		}
	}
	return n, n >= MIN_LIMIT
}

@(private)
apply_value :: proc(out: ^Options, option: Value_Option, value: string) -> string {
	switch option {
	case .Limit:
		n, ok := parse_limit(value)
		if !ok {
			return "--limit must be between 1 and 1000"
		}
		out.limit = n
	case .Output:
		if value != "json" && value != "jsonl" && value != "text" && value != "table" {
			return "invalid output format"
		}
		out.output = value
	case .Scope:
		switch value {
		case "project":
			out.scope = .Project
		case "user":
			out.scope = .User
		case "all", "auto":
			out.scope = .Auto
		case:
			return "invalid scope"
		}
	case .Status:
		if value != "dispatched" && value != "skipped" && value != "failed" {
			return "invalid event status"
		}
	case .Event_File:
		out.event_file = value
	case .File:
		out.file = value
	case .Mock_Scenario:
		out.mock_scenario = value
	case .Channel:
		// The serve host validates the channel before it binds.
		out.channel, out.has_channel = value, true
	}
	return ""
}

// args is the whole tail after `events`. An empty reason means success.
parse_args :: proc(args: []string) -> (out: Options, fault: Fault) {
	seen: bit_set[Value_Option]
	operands: [2]string
	count := 0
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "--help", "-h":
			out.help = true
			continue
		case "--read-only", "--dry-run":
			out.read_only = true
			continue
		}
		if len(arg) < 2 || arg[0] != '-' {
			if count < len(operands) {
				operands[count] = arg
			}
			count += 1
			continue
		}
		if len(arg) < 3 || arg[1] != '-' {
			return out, {reason = "invalid option"}
		}
		name, value := arg[2:], ""
		attached := strings.index_byte(name, '=')
		if attached >= 0 {
			name, value = name[:attached], name[attached + 1:]
			if value == "" {
				return out, {reason = "invalid option"}
			}
		}
		option: Value_Option
		known := false
		for candidate, each in VALUE_NAMES {
			if candidate == name {
				option, known = each, true
				break
			}
		}
		if !known {
			return out, {reason = "unknown option", name = name}
		}
		if attached < 0 {
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") || args[i + 1] == "" {
				return out, {reason = "option requires a value", name = name}
			}
			i += 1
			value = args[i]
		}
		if reason := apply_value(&out, option, value); reason != "" {
			return out, {reason = reason}
		}
		if option in seen {
			return out, {reason = "duplicate option", name = name}
		}
		seen += {option}
	}
	if count == 0 || (operands[0] != VERB_NAMES[.Emit] && operands[0] != VERB_NAMES[.Serve]) {
		return out, {reason = "invalid event command arguments"}
	}
	out.verb = .Emit if operands[0] == VERB_NAMES[.Emit] else .Serve
	if out.help {
		return out, {}
	}
	wanted := 2 if out.verb == .Emit else 1
	if count != wanted {
		return out, {reason = "invalid event command arguments"}
	}
	if out.verb == .Emit {
		out.source = operands[1]
	}
	return out, {}
}
